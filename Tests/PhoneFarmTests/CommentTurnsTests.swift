import XCTest
@testable import PhoneFarm

/// Turns by comments (`--rotate-profiles auto`): 3–4 comments per visit about two minutes apart, windows started
/// staggered over the 4-hour cycle so the phone keeps working, and a profile added later keeps the others' times.
/// The real Threads loop runs inside every visit on a fake clock; no phone or account is touched.
@MainActor
final class CommentTurnsTests: XCTestCase {
    private enum Stop: ThreadsLoopStop { case done }

    private final class Sim {
        var date = Date(timeIntervalSince1970: 1_800_000_000)
        var idle: TimeInterval = 0
        var comments: [(user: Int, at: Date)] = []
        var visits: [(user: Int, comments: Int)] = []
        var windowStarts: [(user: Int, at: Date)] = []
    }

    private func profile(_ user: Int) -> ROMProfile {
        .init(id: "profile-\(user)", userId: user, name: "P\(user)",
              proxy: .init(type: "http", host: "proxy\(user).example", port: 8080,
                           routing: "enforced", transport: "device", authenticated: true))
    }

    /// Runs `profiles` for `hours` of simulated time; `added` joins the rotation after `addAfter` hours.
    private func simulate(_ profiles: [ROMProfile], hours: Double, added: ROMProfile? = nil, addAfter: Double = 0) async throws -> Sim {
        let sim = Sim(), end = sim.date.addingTimeInterval(hours * 3600)
        var states: [String: ThreadsLoop.State] = [:]
        func run(_ list: [ROMProfile], until: Date) async throws {
            do {
                try await ROMProfileAlternation.run(profiles: list, startingAt: nil, prepare: { _ in
                    if sim.date >= until { throw Stop.done }
                    sim.date.addTimeInterval(180) // switching profiles
                }, runWindow: { profile, state in
                    states[profile.id] = state
                    var sent = 0
                    let windowStart = state.start
                    defer {
                        sim.visits.append((profile.userID, sent))
                        if let start = state.start, start != windowStart { sim.windowStarts.append((profile.userID, start)) }
                    }
                    try await ThreadsLoop.run(state: state, policy: .rotation, yieldAtCycleRest: true, round: { _, _, _, _, _ in
                        sim.date.addTimeInterval(280) // typing and sending one comment
                        sent += 1
                        sim.comments.append((profile.userID, sim.date))
                        return .init(submitted: true, readyForNext: true, message: "ok", postConfirmed: true)
                    }, closeThreads: {}, browse: { seconds in sim.date.addTimeInterval(TimeInterval(seconds)) },
                       event: { _ in }, cooldown: { 125 }, browsePass: { 120 }, now: { sim.date },
                       sleep: { sim.date.addTimeInterval(TimeInterval($0)) })
                }, stopSession: { _ in true }, event: { _ in }, store: memory.store, turns: .byComments(3...3), policy: .rotation,
                   browse: { _, until in sim.date = max(sim.date, until) },
                   now: { sim.date }, uptime: { sim.date.timeIntervalSince1970 },
                   sleepUntil: { until in sim.idle += max(0, until.timeIntervalSince(sim.date)); sim.date = max(sim.date, until) })
                XCTFail("Must stop")
            } catch Stop.done {}
        }
        if let added {
            try await run(profiles, until: sim.date.addingTimeInterval(addAfter * 3600))
            try await run(profiles + [added], until: end)
        } else {
            try await run(profiles, until: end)
        }
        return sim
    }

    private let memory = MemoryStore()
    private final class MemoryStore {
        var records: [String: ROMProfileSchedule.Record] = [:]
        var store: ROMProfileSchedule.Store {
            ROMProfileSchedule.Store(load: { [unowned self] in self.records[$0] }, save: { [unowned self] in self.records[$0] = $1 })
        }
    }

    func testThreeProfilesSendThreeCommentsPerVisitAndStaggerTheirWindows() async throws {
        let sim = try await simulate([profile(10), profile(18), profile(20)], hours: 24)
        let full = sim.visits.filter { $0.comments > 0 }
        XCTAssertGreaterThan(full.count, 10)
        // Three per visit; a window's last comment goes with the visit before it instead of costing a switch alone.
        XCTAssertTrue(full.allSatisfy { (3...4).contains($0.comments) }, "\(full.map(\.comments))")
        XCTAssertLessThan(sim.idle / (24 * 3600), 0.1, "The phone idles under a tenth of the day")
        // Window starts on the phone are at least 80 minutes apart (4-hour cycle / 3 profiles).
        let starts = sim.windowStarts.map(\.at).sorted()
        for (a, b) in zip(starts, starts.dropFirst()) { XCTAssertGreaterThanOrEqual(b.timeIntervalSince(a), 80 * 60 - 1) }
        // Comments of one profile in one visit are about two minutes of browsing apart, never back to back.
        for user in [10, 18, 20] {
            let times = sim.comments.filter { $0.user == user }.map(\.at)
            for (a, b) in zip(times, times.dropFirst()) { XCTAssertGreaterThanOrEqual(b.timeIntervalSince(a), 280 + 100) }
        }
        // Each profile fills its windows: 10 comments in each 4-hour cycle (six a day, a seventh may start by the end).
        for user in [10, 18, 20] { XCTAssertTrue((55...65).contains(sim.comments.filter { $0.user == user }.count)) }
    }

    func testFiveProfilesKeepThePhoneBusy() async throws {
        let sim = try await simulate((20..<25).map(profile), hours: 24)
        let idleShare = sim.idle / (24 * 3600)
        XCTAssertLessThan(idleShare, 0.05, "Phone idle \(Int(idleShare * 100))% of the day")
        XCTAssertGreaterThan(sim.comments.count, 180, "\(sim.comments.count) comments a day on one phone")
        let perUser = Dictionary(grouping: sim.comments, by: \.user).mapValues(\.count)
        XCTAssertLessThanOrEqual(perUser.values.max()! - perUser.values.min()!, 6, "Shared fairly: \(perUser)")
    }

    func testAProfileAddedLaterDoesNotMoveTheOthers() async throws {
        let base = [profile(10), profile(18), profile(20)]
        let alone = try await simulate(base, hours: 6)
        memory.records = [:]
        let joined = try await simulate(base, hours: 6, added: profile(30), addAfter: 4)
        // Before the new profile joined, the three ran exactly as without it.
        let cut = Date(timeIntervalSince1970: 1_800_000_000).addingTimeInterval(4 * 3600)
        XCTAssertEqual(alone.windowStarts.filter { $0.at < cut }.map(\.at), joined.windowStarts.filter { $0.at < cut }.map(\.at))
        // It starts its first window in a free place: spaced from the latest start, not stacked on one.
        let first = try XCTUnwrap(joined.windowStarts.first { $0.user == 30 }?.at)
        let before = joined.windowStarts.filter { $0.user != 30 && $0.at <= first }.map(\.at).max()!
        XCTAssertGreaterThanOrEqual(first.timeIntervalSince(before), 60 * 60 - 1, "4-hour cycle / 4 profiles")
    }
}

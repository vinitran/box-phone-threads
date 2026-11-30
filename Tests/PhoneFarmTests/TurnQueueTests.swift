import XCTest
@testable import PhoneFarm

/// "Luân phiên nhiều profile": turn length by how many profiles may run, turns that keep the phone until
/// they end, the queue (rested first, then due, then longest waiting) and no switch for a window that is
/// almost over. A fake clock and callbacks only; no phone or account is touched.
@MainActor
final class TurnQueueTests: XCTestCase {
    private enum Stop: ThreadsLoopStop { case done }

    private final class Clock {
        var date = Date(timeIntervalSince1970: 1_800_000_000)
        func advance(_ seconds: TimeInterval) { date.addTimeInterval(seconds) }
    }

    private final class MemoryStore {
        var records: [String: ROMProfileSchedule.Record] = [:]
        var store: ROMProfileSchedule.Store {
            ROMProfileSchedule.Store(load: { [unowned self] in self.records[$0] }, save: { [unowned self] in self.records[$0] = $1 })
        }
    }

    private func profile(_ user: Int) -> ROMProfile {
        .init(id: "profile-\(user)", userId: user, name: "P\(user)",
              proxy: .init(type: "http", host: "proxy\(user).example", port: 8080,
                           routing: "enforced", transport: "device", authenticated: true))
    }

    /// A window that started `ago` seconds before `date`, with its first comment still due.
    private func openWindow(at date: Date, ago: TimeInterval, browsed: Int = 0) -> ThreadsLoop.State.Snapshot {
        .init(start: date.addingTimeInterval(-ago),
              slots: (0..<5).map { .init(kind: .promotion, offset: $0 * 600, promotionNumber: $0 + 1) },
              browsedSeconds: browsed)
    }

    func testTurnLengthFollowsHowManyProfilesMayRun() {
        let turns = ROMProfileRotation.TurnLength.byProfiles
        for count in [1, 2] { XCTAssertEqual(turns.range(profiles: count), 2700...3600) }
        for count in [3, 4] { XCTAssertEqual(turns.range(profiles: count), 1500...2400) }
        for count in [5, 9, 16] { XCTAssertEqual(turns.range(profiles: count), 900...1500) }
        XCTAssertEqual(ROMProfileRotation.TurnLength.fixed(900...1200).range(profiles: 7), 900...1200)

        let lowest: (ClosedRange<TimeInterval>) -> TimeInterval = { $0.lowerBound }
        XCTAssertEqual(ROMProfileRotation.visitSeconds(turns, runnable: 2, switchSeconds: 150, random: lowest), 2700)
        XCTAssertEqual(ROMProfileRotation.visitSeconds(turns, runnable: 5, switchSeconds: 150, random: lowest), 900)
        // A slow switch lengthens short turns (6 × 200 s = 20 minutes), never beyond the top of the range.
        XCTAssertEqual(ROMProfileRotation.visitSeconds(turns, runnable: 5, switchSeconds: 200, random: lowest), 1200)
        XCTAssertEqual(ROMProfileRotation.visitSeconds(turns, runnable: 5, switchSeconds: 600, random: lowest), 1500)
    }

    /// Runs `profiles` for `visits` turns; every visit ends at its turn end. Returns (profile, turn length).
    private func visitLengths(_ profiles: [ROMProfile], visits: Int) async throws -> [(String, TimeInterval)] {
        let clock = Clock()
        var result: [(String, TimeInterval)] = []
        do {
            try await ROMProfileAlternation.run(profiles: profiles, startingAt: profiles[0].id, prepare: { _ in
                if result.count >= visits { throw Stop.done }
            }, runWindow: { profile, _ in
                let end = try XCTUnwrap(ThreadsRunContext.turnEnd)
                result.append((profile.id, end.timeIntervalSince(clock.date)))
                clock.date = end
                throw ThreadsLoop.TurnEnded()
            }, stopSession: { _ in true }, event: { _ in }, turns: .byProfiles, policy: .rotation,
               now: { clock.date }, uptime: { clock.date.timeIntervalSince1970 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        return result
    }

    func testTwoProfilesTakeLongTurnsAndFiveTakeShortOnes() async throws {
        let two = try await visitLengths([profile(10), profile(11)], visits: 8)
        XCTAssertTrue(two.allSatisfy { (2700...3600).contains($0.1) }, "\(two.map(\.1))")
        XCTAssertGreaterThan(Set(two.map { Int($0.1) }).count, 1, "Each visit draws its own length")

        let five = (20..<25).map(profile)
        let short = try await visitLengths(five, visits: 10)
        // 15–25 minutes, and at least 6 × the first switch estimate (3 minutes): 18 minutes.
        XCTAssertTrue(short.allSatisfy { (1080...1500).contains($0.1) }, "\(short.map(\.1))")
        XCTAssertEqual(short.map(\.0), (five + five).map(\.id), "Each profile in turn: the one that waited longest goes next")
    }

    /// Without an even spread (no caps): two comments per turn, then the profile browses until the turn ends.
    func testATurnKeepsThePhoneUntilItsEndAfterItsComments() async throws {
        let clock = Clock(), state = ThreadsLoop.State()
        let turnEnd = clock.date.addingTimeInterval(30 * 60)
        let uncapped = ThreadsLoop.Policy(activeSeconds: 2 * 3600, restSeconds: 2 * 3600, ordinaryPerPromotion: 1...1)
        var sent = 0, browsed = 0, finishing: [Date] = []
        do {
            try await ThreadsRunContext.$turnEnd.withValue(turnEnd) {
                try await ThreadsLoop.run(state: state, policy: uncapped, yieldAtCycleRest: true, round: { _, _, _, _, _ in
                    clock.advance(120)
                    sent += 1
                    return .init(submitted: true, readyForNext: true, message: "ok", postConfirmed: true)
                }, closeThreads: {}, browse: { seconds in
                    browsed += seconds
                    clock.advance(TimeInterval(seconds))
                }, event: { event in
                    if case let .finishingTurn(_, _, until) = event { finishing.append(until) }
                }, plan: {
                    // Five comments five minutes apart: more are due than one turn may send.
                    (0..<5).map { .init(kind: .promotion, offset: $0 * 300, promotionNumber: $0 + 1) }
                }, cooldown: { 180 }, browsePass: { 240 }, now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
            }
            XCTFail("The turn must end")
        } catch is ThreadsLoop.TurnEnded {}
        XCTAssertEqual(sent, ThreadsLoop.commentsPerTurn)
        XCTAssertEqual(finishing, [turnEnd])
        XCTAssertGreaterThanOrEqual(clock.date, turnEnd, "The profile kept the phone until its turn ended")
        XCTAssertGreaterThan(browsed, 20 * 60, "The rest of the turn was spent on the feed")
        XCTAssertEqual(state.nextSlot, 2, "The comments it did not send wait for its next visit")
    }

    /// The rotation shares 35 minutes of browsing between its 10 comments: a long turn sends as many as are due,
    /// each after about 3.5 minutes on the feed, instead of two and then browsing the rest of the turn away.
    func testALongTurnSpreadsBrowsingBetweenItsComments() async throws {
        let clock = Clock(), state = ThreadsLoop.State()
        var sentAt: [Date] = [], browsedBefore: [Int] = []
        do {
            try await ThreadsRunContext.$turnEnd.withValue(clock.date.addingTimeInterval(60 * 60)) {
                try await ThreadsLoop.run(state: state, policy: .rotation, yieldAtCycleRest: true, round: { _, _, _, _, _ in
                    browsedBefore.append(state.browsedSeconds)
                    clock.advance(180)
                    sentAt.append(clock.date)
                    return .init(submitted: true, readyForNext: true, message: "ok", postConfirmed: true)
                }, closeThreads: {}, browse: { seconds in clock.advance(TimeInterval(seconds)) }, event: { _ in },
                   plan: { ThreadsLoop.makePlan(policy: .rotation) { $0.lowerBound } },
                   cooldown: { 180 }, browsePass: { 240 }, now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
            }
            XCTFail("The turn must end")
        } catch is ThreadsLoop.TurnEnded {
        } catch is ThreadsLoop.CycleRest {}
        XCTAssertGreaterThan(sentAt.count, ThreadsLoop.commentsPerTurn, "More than two comments fit in an hour's turn")
        let gaps = zip(browsedBefore.dropFirst(), browsedBefore).map { $0 - $1 }
        XCTAssertTrue(gaps.allSatisfy { $0 <= 35 * 60 / 10 + 60 }, "About a tenth of the budget before each comment: \(gaps)")
        XCTAssertLessThanOrEqual(state.browsedSeconds, 35 * 60)
    }

    /// A whole rotation window with the real pause (3–5 minutes, here always 5): all ten comments are sent within
    /// the 35 minutes of browsing, and only then does the window end and rest.
    func testAWholeWindowSendsAllTenCommentsWithinTheBrowsingBudget() async throws {
        let clock = Clock(), state = ThreadsLoop.State()
        var sent = 0, limits: [String] = []
        do {
            try await ThreadsLoop.run(state: state, policy: .rotation, yieldAtCycleRest: true, round: { _, _, _, _, _ in
                clock.advance(200) // Reading the feed, AI, typing and posting.
                sent += 1
                return .init(submitted: true, readyForNext: true, message: "ok", postConfirmed: true)
            }, closeThreads: {}, browse: { seconds in clock.advance(TimeInterval(seconds)) }, event: { event in
                if case let .limitReached(_, _, reason, _) = event { limits.append(reason) }
            }, plan: { ThreadsLoop.makePlan(policy: .rotation) { $0.lowerBound } },
               cooldown: { 300 }, browsePass: { 240 }, now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
            XCTFail("The window must end")
        } catch is ThreadsLoop.CycleRest {}
        XCTAssertEqual(sent, 10)
        XCTAssertLessThanOrEqual(state.browsedSeconds, 35 * 60)
        XCTAssertEqual(limits, ["hết bình luận của khung"], "The window ends on its comments, not on browsing")
    }

    func testALongTurnEndsEarlierWhenTheBrowsingCapIsReached() async throws {
        let clock = Clock(), state = ThreadsLoop.State()
        let began = clock.date
        do {
            try await ThreadsRunContext.$turnEnd.withValue(clock.date.addingTimeInterval(60 * 60)) {
                try await ThreadsLoop.run(state: state, policy: .rotation, yieldAtCycleRest: true, round: { _, _, _, _, _ in
                    clock.advance(120)
                    return .init(submitted: true, readyForNext: true, message: "ok", postConfirmed: true)
                }, closeThreads: {}, browse: { seconds in clock.advance(TimeInterval(seconds)) }, event: { _ in }, plan: {
                    (0..<5).map { .init(kind: .promotion, offset: $0 * 300, promotionNumber: $0 + 1) }
                }, cooldown: { 180 }, browsePass: { 240 }, now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
            }
            XCTFail("The window must end")
        } catch let rest as ThreadsLoop.CycleRest {
            // A 60-minute turn of a profile alone: 35 minutes of browsing end its window first, and it rests two hours.
            XCTAssertLessThan(clock.date, began.addingTimeInterval(45 * 60))
            XCTAssertEqual(rest.until, clock.date.addingTimeInterval(2 * 3600))
            XCTAssertLessThanOrEqual(state.browsedSeconds, 35 * 60)
        }
    }

    func testACommentDueAfterTheTurnWaitsWhileTheProfileBrowses() async throws {
        let clock = Clock(), state = ThreadsLoop.State()
        let turnEnd = clock.date.addingTimeInterval(20 * 60)
        var sent = 0
        do {
            try await ThreadsRunContext.$turnEnd.withValue(turnEnd) {
                try await ThreadsLoop.run(state: state, policy: .rotation, yieldAtCycleRest: true, round: { _, _, _, _, _ in
                    clock.advance(120)
                    sent += 1
                    return .init(submitted: true, readyForNext: true, message: "ok", postConfirmed: true)
                }, closeThreads: {}, browse: { seconds in clock.advance(TimeInterval(seconds)) }, event: { _ in }, plan: {
                    [.init(kind: .promotion, offset: 0, promotionNumber: 1), .init(kind: .ordinary, offset: 3000, promotionNumber: 1)]
                }, cooldown: { 180 }, browsePass: { 240 }, now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
            }
            XCTFail("The turn must end")
        } catch is ThreadsLoop.TurnEnded {}
        XCTAssertEqual(sent, 1)
        XCTAssertGreaterThanOrEqual(clock.date, turnEnd)
        XCTAssertEqual(state.nextSlot, 1)
    }

    func testTheQueueServesARestedProfileFirstThenTheOneThatWaitedLongest() async throws {
        let a = profile(10), b = profile(11), c = profile(12), clock = Clock(), memory = MemoryStore()
        // A and C have comments due in open windows; A has waited an hour, C twenty minutes.
        // B's rest is over: it starts a fresh window, so it goes first although it had the phone last.
        memory.records[a.id] = .init(state: openWindow(at: clock.date, ago: 1800), lastVisit: clock.date.addingTimeInterval(-3600))
        memory.records[b.id] = .init(state: .init(start: clock.date.addingTimeInterval(-5 * 3600),
                                                  slots: [.init(kind: .promotion, offset: 0, promotionNumber: 1)], nextSlot: 1,
                                                  restUntil: clock.date.addingTimeInterval(-60)),
                                     lastVisit: clock.date.addingTimeInterval(-300))
        memory.records[c.id] = .init(state: openWindow(at: clock.date, ago: 1800), lastVisit: clock.date.addingTimeInterval(-1200))
        var visits: [String] = []
        do {
            try await ROMProfileAlternation.run(profiles: [a, b, c], startingAt: nil, prepare: { _ in
                if visits.count >= 3 { throw Stop.done }
            }, runWindow: { profile, state in
                visits.append(profile.id)
                // As the real loop: a profile whose rest is over starts its next window.
                if state.restUntil != nil {
                    state.restUntil = nil; state.start = nil; state.nextSlot = 0
                    state.beginIfNeeded(at: clock.date) { [.init(kind: .promotion, offset: 0, promotionNumber: 1)] }
                }
                clock.advance(60)
                throw ThreadsLoop.TurnEnded()
            }, stopSession: { _ in true }, event: { _ in }, store: memory.store, turns: .byProfiles, policy: .rotation,
               now: { clock.date }, uptime: { clock.date.timeIntervalSince1970 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        XCTAssertEqual(visits, [b.id, a.id, c.id])
        XCTAssertNotNil(memory.records[c.id]?.lastVisit, "When each profile last had the phone is saved")
    }

    /// B is the only profile due, but switching to it is not worth it; A rests until an hour from now.
    private func skippedWindow(_ b: ThreadsLoop.State.Snapshot, clock: Clock) async throws -> (prepared: [String], memory: MemoryStore, info: [String]) {
        let a = profile(10), bProfile = profile(11), memory = MemoryStore()
        memory.records[a.id] = .init(state: .init(start: clock.date.addingTimeInterval(-3 * 3600),
                                                  slots: [.init(kind: .promotion, offset: 0, promotionNumber: 1)], nextSlot: 1,
                                                  restUntil: clock.date.addingTimeInterval(3600)))
        memory.records[bProfile.id] = .init(state: b)
        var prepared: [String] = [], info: [String] = []
        do {
            try await ROMProfileAlternation.run(profiles: [a, bProfile], startingAt: nil, prepare: { target in
                prepared.append(target.id)
                throw Stop.done
            }, runWindow: { _, _ in throw ThreadsLoop.TurnEnded() }, stopSession: { _ in true }, event: { _ in },
               store: memory.store, info: { _, message in info.append(message) }, turns: .byProfiles, policy: .rotation,
               now: { clock.date }, uptime: { clock.date.timeIntervalSince1970 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        return (prepared, memory, info)
    }

    func testAWindowAboutToEndIsNotWorthASwitchAndRestsFromItsDeadline() async throws {
        let clock = Clock(), start = clock.date
        // Five minutes of its two-hour window left: about as long as the switch itself.
        let result = try await skippedWindow(openWindow(at: start, ago: 2 * 3600 - 300), clock: clock)
        XCTAssertEqual(result.prepared, ["profile-10"], "The phone waits for A instead of switching to B")
        let deadline = start.addingTimeInterval(300)
        XCTAssertEqual(result.memory.records["profile-11"]?.state.restUntil, deadline.addingTimeInterval(2 * 3600))
        XCTAssertTrue(result.info.contains { $0.contains("không đáng đổi profile") }, "\(result.info)")
    }

    func testAWindowWithItsBrowsingUsedUpIsNotWorthASwitchAndRestsNow() async throws {
        let clock = Clock(), start = clock.date
        // Half an hour into its window, but only five minutes of its 35 minutes of browsing left.
        let result = try await skippedWindow(openWindow(at: start, ago: 1800, browsed: 30 * 60), clock: clock)
        XCTAssertEqual(result.prepared, ["profile-10"])
        XCTAssertEqual(result.memory.records["profile-11"]?.state.restUntil, start.addingTimeInterval(2 * 3600))
    }

    func testAWindowWithTimeLeftIsStillVisited() async throws {
        let clock = Clock()
        let result = try await skippedWindow(openWindow(at: clock.date, ago: 1800), clock: clock)
        XCTAssertEqual(result.prepared, ["profile-11"])
        XCTAssertTrue(result.info.isEmpty)
    }

    func testRotateProfilesAcceptsAuto() throws {
        let auto = try AutomaticLaunchRequest.parse(["--rotate-profiles", "auto", "serial-1", "18", "19", "20"])
        XCTAssertEqual(auto?.turns, .byProfiles)
        XCTAssertEqual(auto?.users, [18, 19, 20])
        XCTAssertNil(auto?.minutes)
        XCTAssertEqual(try AutomaticLaunchRequest.parse(["--rotate-profiles", "auto", "serial-1", "18"])?.users, [18])
        XCTAssertEqual(try AutomaticLaunchRequest.parse(["--rotate-profiles", "15-20", "serial-1", "18"])?.turns, .fixed(900...1200))
        XCTAssertThrowsError(try AutomaticLaunchRequest.parse(["--rotate-profiles", "AUTO", "serial-1", "18"]))
    }

    func testSchedulesSavedBeforeLastVisitWasKeptStillLoad() throws {
        let old = #"{"state":{"cycle":1,"slots":[],"nextSlot":0,"counts":{"promotions":0,"ordinary":0},"earliestNext":0,"failedSlots":0},"health":{"failures":0,"disabled":false},"commentsToday":2}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let record = try decoder.decode(ROMProfileSchedule.Record.self, from: Data(old.utf8))
        XCTAssertNil(record.lastVisit)
        XCTAssertEqual(record.commentsToday, 2)
    }
}

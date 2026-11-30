import XCTest
@testable import PhoneFarm

/// The caps of a profile rotation: at most 10 comments and 35 minutes of browsing in a window of at most
/// two hours, then two hours of rest from the moment a cap is reached; visits of 15–20 minutes.
/// A fake clock and callbacks only; no phone or account is touched.
@MainActor
final class RotationPolicyTests: XCTestCase {
    private enum Stop: ThreadsLoopStop { case done }

    private final class Clock {
        var date = Date(timeIntervalSince1970: 1_800_000_000)
        func advance(_ seconds: TimeInterval) { date.addTimeInterval(seconds) }
    }

    private func profile(_ user: Int) -> ROMProfile {
        .init(id: "profile-\(user)", userId: user, name: "P\(user)",
              proxy: .init(type: "http", host: "proxy\(user).example", port: 8080,
                           routing: "enforced", transport: "device", authenticated: true))
    }

    func testRotationPlansTenCommentsInTwoHours() {
        let policy = ThreadsLoop.Policy.rotation
        for _ in 0..<50 {
            let plan = ThreadsLoop.makePlan(policy: policy)
            XCTAssertEqual(plan.count, 10)
            XCTAssertEqual(plan.filter { $0.kind == .promotion }.count, 5)
            XCTAssertEqual(plan.filter { $0.kind == .ordinary }.count, 5)
            XCTAssertTrue(plan.allSatisfy { $0.offset >= 0 && $0.offset < policy.activeSeconds })
        }
        // Running one profile alone is unchanged: 10–15 comments in three hours.
        XCTAssertTrue((10...15).contains(ThreadsLoop.makePlan().count))
        XCTAssertEqual(ThreadsLoop.Policy.single.activeSeconds, 3 * 3600)
        XCTAssertEqual(ThreadsLoop.Policy.single.restSeconds, 4 * 3600)
    }

    func testTenCommentsEndTheWindowAndTheRestStartsThen() async throws {
        let clock = Clock()
        let state = ThreadsLoop.State()
        var sent = 0
        var limits: [String] = []
        var closed = 0
        do {
            try await ThreadsLoop.run(state: state, policy: .rotation, yieldAtCycleRest: true, round: { _, _, _, _, _ in
                sent += 1
                clock.advance(60)
                return .init(submitted: true, readyForNext: true, message: "ok", postConfirmed: true)
            }, closeThreads: { closed += 1 }, event: { event in
                if case let .limitReached(_, _, reason, _) = event { limits.append(reason) }
            }, plan: { (0..<12).map { .init(kind: $0 % 2 == 0 ? .promotion : .ordinary, offset: $0 * 60, promotionNumber: $0 / 2 + 1) } },
               cooldown: { 180 }, now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
            XCTFail("A capped window must hand the phone over")
        } catch let rest as ThreadsLoop.CycleRest {
            XCTAssertEqual(sent, 10, "Never more than 10 comments in one window, even with more slots planned")
            XCTAssertEqual(limits, ["đã đủ 10 bình luận"])
            XCTAssertEqual(rest.until, clock.date.addingTimeInterval(2 * 3600), "Two hours of rest from the moment the cap was reached")
            XCTAssertLessThan(clock.date, state.start!.addingTimeInterval(2 * 3600), "Reached well before the two-hour deadline")
            XCTAssertGreaterThanOrEqual(closed, 1, "Threads is closed when the window ends")
        }
    }

    /// Planned 20 minutes apart, the five comments would need far more than 35 minutes of browsing. The budget is
    /// shared out instead: each comment comes after its part of the browsing left, so all five are sent.
    func testBrowsingIsSharedOutSoEveryCommentIsSent() async throws {
        let clock = Clock()
        let state = ThreadsLoop.State()
        var passes: [Int] = []
        var limits: [String] = []
        do {
            try await ThreadsLoop.run(state: state, policy: .rotation, yieldAtCycleRest: true, round: { _, _, _, _, _ in
                clock.advance(60)
                return .init(submitted: true, readyForNext: true, message: "ok", postConfirmed: true)
            }, closeThreads: {}, browse: { seconds in
                passes.append(seconds)
                clock.advance(TimeInterval(seconds))
            }, event: { event in
                if case let .limitReached(_, _, reason, _) = event { limits.append(reason) }
            }, plan: {
                // Comments 20 minutes apart: the waits between them are spent browsing.
                (0..<5).map { .init(kind: .promotion, offset: $0 * 1200, promotionNumber: $0 + 1) }
            }, cooldown: { 180 }, browsePass: { 240 }, now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
            XCTFail("A capped window must hand the phone over")
        } catch let rest as ThreadsLoop.CycleRest {
            let browsed = passes.reduce(0, +)
            XCTAssertLessThanOrEqual(browsed, 35 * 60, "Never more than 35 minutes of browsing in one window")
            XCTAssertEqual(state.browsedSeconds, browsed)
            XCTAssertEqual(state.counts.total, 5, "Every planned comment is sent before the browsing runs out")
            XCTAssertEqual(limits, ["hết bình luận của khung"])
            XCTAssertEqual(rest.until, clock.date.addingTimeInterval(2 * 3600))
        }
    }

    func testANewWindowAfterTheRestStartsWithFreshCaps() async throws {
        let clock = Clock()
        let start = clock.date.addingTimeInterval(-3 * 3600)
        let state = ThreadsLoop.State(.init(cycle: 3, start: start, slots: ThreadsLoop.makePlan(policy: .rotation) { $0.lowerBound },
                                            nextSlot: 10, counts: .init(promotions: 5, ordinary: 5),
                                            restUntil: clock.date.addingTimeInterval(-60), browsedSeconds: 35 * 60))
        var rounds = 0
        do {
            try await ThreadsLoop.run(state: state, policy: .rotation, round: { _, cycle, _, _, _ in
                XCTAssertEqual(cycle, 4)
                rounds += 1
                throw Stop.done
            }, closeThreads: {}, browse: { seconds in clock.advance(TimeInterval(seconds)) }, event: { _ in },
               cooldown: { 180 }, now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
        } catch Stop.done {}
        XCTAssertEqual(rounds, 1)
        XCTAssertEqual(state.counts.total, 0)
        XCTAssertLessThan(state.browsedSeconds, 35 * 60, "Browsing time starts again from zero in the new window")
        XCTAssertEqual(state.slots.count, 10)
    }

    func testSchedulesSavedBeforeBrowsingWasCountedStillLoad() throws {
        let old = #"{"cycle":2,"slots":[],"nextSlot":0,"counts":{"promotions":1,"ordinary":2},"earliestNext":0,"failedSlots":0}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let snapshot = try decoder.decode(ThreadsLoop.State.Snapshot.self, from: Data(old.utf8))
        XCTAssertNil(snapshot.browsedSeconds)
        XCTAssertEqual(ThreadsLoop.State(snapshot).browsedSeconds, 0)
        XCTAssertEqual(ThreadsLoop.State(snapshot).counts.total, 3)
    }

    func testRotateProfilesTakesARangeOfMinutes() throws {
        let ranged = try AutomaticLaunchRequest.parse(["--rotate-profiles", "15-20", "serial-1", "16", "17"])
        XCTAssertEqual(ranged?.minutes, 15)
        XCTAssertEqual(ranged?.maxMinutes, 20)
        let fixed = try AutomaticLaunchRequest.parse(["--rotate-profiles", "15", "serial-1", "16", "17"])
        XCTAssertEqual(fixed?.minutes, 15)
        XCTAssertNil(fixed?.maxMinutes)
        for bad in ["20-15", "15-", "-20", "15-20-25", "2-20", "15-90", "x"] {
            XCTAssertThrowsError(try AutomaticLaunchRequest.parse(["--rotate-profiles", bad, "serial-1", "16", "17"]), bad)
        }
    }

    func testTurnsMayRunOneProfileButRestWindowsNeedTwo() throws {
        let one = try AutomaticLaunchRequest.parse(["--rotate-profiles", "15-20", "serial-1", "18"])
        XCTAssertEqual(one?.users, [18])
        XCTAssertEqual(one?.maxMinutes, 20)
        XCTAssertThrowsError(try AutomaticLaunchRequest.parse(["--run-profiles", "serial-1", "18"]))
        XCTAssertThrowsError(try AutomaticLaunchRequest.parse(["--rotate-profiles", "15-20", "serial-1", "-1"]))
        XCTAssertThrowsError(try AutomaticLaunchRequest.parse(["--rotate-profiles", "15-20", "serial-1", "x"]))
        XCTAssertEqual(try ROMProfileRotation.ordered([profile(18)], startingAt: nil, minimum: 1).map(\.userID), [18])
        XCTAssertThrowsError(try ROMProfileRotation.ordered([profile(18)], startingAt: nil))
    }

    func testOneProfileTakesTurnsAloneAndRestsWhenACapIsReached() async throws {
        let a = profile(18), clock = Clock()
        var prepared = 0, rests: [Date] = []
        do {
            try await ROMProfileAlternation.run(profiles: [a], startingAt: a.id, prepare: { _ in
                prepared += 1
                if prepared > 40 { throw Stop.done }
            }, runWindow: { _, state in
                try await ThreadsLoop.run(state: state, policy: .rotation, yieldAtCycleRest: true, round: { _, _, _, _, _ in
                    clock.advance(240)
                    return .init(submitted: true, readyForNext: true, message: "ok", postConfirmed: true)
                }, closeThreads: {}, event: { event in
                    if case let .limitReached(_, _, _, until) = event { rests.append(until) }
                }, cooldown: { 180 }, now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
            }, stopSession: { _ in true }, event: { _ in }, turns: .fixed(15 * 60...20 * 60), policy: .rotation,
               browse: { _, until in clock.date = max(clock.date, until) },
               now: { clock.date }, uptime: { clock.date.timeIntervalSince1970 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        XCTAssertFalse(rests.isEmpty, "A lone profile still rests two hours once a cap is reached")
    }

    func testEveryVisitLastsBetweenFifteenAndTwentyMinutes() async throws {
        let a = profile(10), b = profile(11), clock = Clock()
        var visits: [TimeInterval] = []
        var prepared = 0
        do {
            try await ROMProfileAlternation.run(profiles: [a, b], startingAt: a.id, prepare: { _ in
                prepared += 1
                if prepared > 12 { throw Stop.done }
            }, runWindow: { _, _ in
                // A visit lasts until its turn end; record how long that was.
                let end = try XCTUnwrap(ThreadsRunContext.turnEnd)
                visits.append(end.timeIntervalSince(clock.date))
                clock.date = end
                throw ThreadsLoop.TurnEnded()
            }, stopSession: { _ in true }, event: { _ in }, turns: .fixed(15 * 60...20 * 60), policy: .rotation,
               now: { clock.date }, uptime: { clock.date.timeIntervalSince1970 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        XCTAssertEqual(visits.count, 12)
        XCTAssertTrue(visits.allSatisfy { (15 * 60...20 * 60).contains($0) }, "\(visits)")
        XCTAssertGreaterThan(Set(visits.map { Int($0) }).count, 1, "Each visit draws its own length")
    }

    /// A browsing cap without a comment cap (no even spread): waiting between turns is browsing and counts.
    func testBrowsingBetweenTurnsCountsAndEndsTheWindowAtThirtyFiveMinutes() async throws {
        let browseOnly = ThreadsLoop.Policy(activeSeconds: 2 * 3600, restSeconds: 2 * 3600, ordinaryPerPromotion: 1...1,
                                            maxBrowseSeconds: 35 * 60)
        let a = profile(10), b = profile(11), clock = Clock()
        var states: [String: ThreadsLoop.State] = [:]
        var browsedBetweenTurns: [String: TimeInterval] = [:]
        var notices: [String] = []
        var prepared = 0
        do {
            try await ROMProfileAlternation.run(profiles: [a, b], startingAt: a.id, prepare: { _ in
                prepared += 1
                if prepared > 8 { throw Stop.done }
            }, runWindow: { profile, state in
                states[profile.id] = state
                // One comment, then nothing due for an hour: the phone waits, browsing with this profile.
                state.beginIfNeeded(at: clock.date) {
                    [.init(kind: .promotion, offset: 0, promotionNumber: 1), .init(kind: .ordinary, offset: 3600, promotionNumber: 1)]
                }
                if state.nextSlot == 0 { state.nextSlot = 1; state.counts.record(.promotion) }
                clock.advance(120)
                throw ThreadsLoop.TurnEnded()
            }, stopSession: { _ in true }, event: { _ in }, info: { _, message in notices.append(message) },
               turns: .fixed(15 * 60...20 * 60), policy: browseOnly, browse: { profile, until in
                browsedBetweenTurns[profile.id, default: 0] += until.timeIntervalSince(clock.date)
                clock.date = until
            }, now: { clock.date }, uptime: { clock.date.timeIntervalSince1970 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        for (id, seconds) in browsedBetweenTurns {
            XCTAssertLessThanOrEqual(seconds, 35 * 60, "Browsing between turns never goes past the cap (\(id))")
            let state = try XCTUnwrap(states[id])
            XCTAssertLessThanOrEqual(state.browsedSeconds, 35 * 60)
        }
        let capped = states.values.filter { $0.browsedSeconds >= 35 * 60 - ThreadsLoop.browseMinimumSeconds }
        XCTAssertFalse(capped.isEmpty, "A profile waiting an hour uses up its browsing")
        for state in capped { XCTAssertNotNil(state.restUntil, "Its window ended and it rests") }
        XCTAssertTrue(notices.contains { $0.contains("đã lướt đủ 35 phút") }, "\(notices)")
    }
}

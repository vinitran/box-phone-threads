import XCTest
@testable import PhoneFarm

@MainActor
final class ROMProfileRotationTests: XCTestCase {
    private enum Stop: ThreadsLoopStop { case done }
    private final class Harness {
        var clock = Date(timeIntervalSince1970: 0)
        var trace: [String] = []
        var started = false
        var release: CheckedContinuation<Void, Never>?
        var stopCounts: [Int: Int] = [:]
        var cancelledWorker = false
    }
    private func profile(_ user: Int, host: String? = nil) -> ROMProfile {
        ROMProfile(id: UUID().uuidString, userId: user, name: "User \(user)",
                   proxy: ROMProxyStatus(type: "http", host: host ?? "proxy\(user).example", port: 8080,
                                         routing: "enforced", transport: "device", authenticated: true))
    }

    func testSelectionAllowsProtectedOwnerWithProxyButRejectsPendingDeletionAndSharedProxy() throws {
        let a = profile(10), b = profile(11)
        XCTAssertThrowsError(try ROMProfileRotation.ordered([a], startingAt: nil))
        XCTAssertThrowsError(try ROMProfileRotation.ordered([a, a], startingAt: nil))
        XCTAssertEqual(try ROMProfileRotation.ordered([profile(0), b], startingAt: nil).map(\.userID), [0, 11])
        XCTAssertThrowsError(try ROMProfileRotation.ordered([profile(10, host: "same.example"), profile(11, host: "same.example")], startingAt: nil))
        var pending = b; pending.state = "deleting"
        XCTAssertThrowsError(try ROMProfileRotation.ordered([a, pending], startingAt: nil))
    }

    func testPerProfileScheduleAndCountsSurviveFiveMinuteVisits() async throws {
        let state = ThreadsLoop.State(), h = Harness()
        var plans = 0, sent: [ThreadsCommentKind] = []
        func visit(at start: TimeInterval) async throws {
            h.clock = Date(timeIntervalSince1970: start)
            let end = h.clock.addingTimeInterval(300)
            do {
                try await ThreadsRunContext.$deadline.withValue(end) {
                    try await ThreadsLoop.run(state: state, round: { _, _, _, kind, deadline in
                        XCTAssertLessThan(h.clock, end)
                        XCTAssertEqual(deadline, end)
                        sent.append(kind); h.clock.addTimeInterval(30)
                        return .init(submitted: true, readyForNext: true, message: "fixture")
                    }, closeThreads: {}, event: { _ in }, plan: {
                        plans += 1; return ThreadsLoop.makePlan { $0.lowerBound }
                    }, cooldown: { 180 }, now: { h.clock }, sleep: { h.clock.addTimeInterval(TimeInterval($0)) })
                }
                XCTFail("Visit must expire")
            } catch is ThreadsLoop.SliceEnded {}
        }
        try await visit(at: 0)
        try await visit(at: 600)
        try await visit(at: 1080)
        XCTAssertEqual(plans, 1)
        XCTAssertEqual(sent, [.promotion, .ordinary])
        XCTAssertEqual(state.counts.total, 2)
        XCTAssertEqual(state.cycle, 1)
    }

    func testInterruptedRoundIsClaimedBeforePostingAndNotRepeatedOnReturn() async throws {
        let state = ThreadsLoop.State(), h = Harness()
        do {
            try await ThreadsRunContext.$deadline.withValue(Date(timeIntervalSince1970: 300)) {
                try await ThreadsLoop.run(state: state, round: { _, _, _, _, _ in
                    h.clock = Date(timeIntervalSince1970: 300)
                    throw ThreadsLoop.SliceEnded()
                }, closeThreads: {}, event: { _ in }, plan: { ThreadsLoop.makePlan { $0.lowerBound } },
                    now: { h.clock }, sleep: { h.clock.addTimeInterval(TimeInterval($0)) })
            }
        } catch is ThreadsLoop.SliceEnded {}
        h.clock = Date(timeIntervalSince1970: 1080)
        do {
            try await ThreadsLoop.run(state: state, round: { _, _, _, kind, _ in
                XCTAssertEqual(kind, .ordinary)
                throw Stop.done
            }, closeThreads: {}, event: { _ in }, plan: { XCTFail("Must keep original plan"); return [] },
                now: { h.clock }, sleep: { h.clock.addTimeInterval(TimeInterval($0)) })
        } catch Stop.done {}
    }

    func testFourHourRestIsNotResetByChangingProfiles() async throws {
        let state = ThreadsLoop.State(), h = Harness()
        var plans = 0
        func visit(start: TimeInterval, end: TimeInterval) async throws {
            h.clock = Date(timeIntervalSince1970: start)
            do {
                try await ThreadsRunContext.$deadline.withValue(Date(timeIntervalSince1970: end)) {
                    try await ThreadsLoop.run(state: state, round: { _, _, _, _, _ in
                        h.clock.addTimeInterval(10)
                        return .init(submitted: true, readyForNext: true, message: "fixture")
                    }, closeThreads: {}, event: { _ in }, plan: {
                        plans += 1; return ThreadsLoop.makePlan { $0.lowerBound }
                    }, cooldown: { 180 }, now: { h.clock }, sleep: { h.clock.addTimeInterval(TimeInterval($0)) })
                }
            } catch is ThreadsLoop.SliceEnded {}
        }
        try await visit(start: 0, end: 10860)
        XCTAssertEqual(state.restUntil, Date(timeIntervalSince1970: 25200))
        XCTAssertEqual(state.counts.promotions, 5)
        try await visit(start: 20000, end: 20300)
        XCTAssertEqual(state.restUntil, Date(timeIntervalSince1970: 25200))
        XCTAssertEqual(plans, 1)
        try await visit(start: 25200, end: 25500)
        XCTAssertEqual(state.cycle, 2)
        XCTAssertEqual(plans, 2)
        XCTAssertEqual(state.counts.promotions, 1)
    }

    func testSliceBoundaryBlocksActionsEvenWithoutAWindowDeadline() throws {
        let end = Date(timeIntervalSince1970: 300)
        try ThreadsRunContext.$deadline.withValue(end) {
            XCTAssertNoThrow(try ThreadsLoop.checkDeadline(nil, now: end.addingTimeInterval(-1)))
            XCTAssertThrowsError(try ThreadsLoop.checkDeadline(nil, now: end)) { XCTAssertTrue($0 is ThreadsLoop.SliceEnded) }
        }
    }
}

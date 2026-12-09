import XCTest
@testable import PhoneFarm

/// Threads' "Confirm you're human" screen: found from `dumpsys activity activities`, the profile is taken out of the
/// rotation at once (others keep running) and the Telegram message names the account. No phone is touched.
@MainActor
final class ThreadsVerificationTests: XCTestCase {
    private enum Stop: ThreadsLoopStop { case done }
    private struct ProxyDown: LocalizedError { var errorDescription: String? { "proxy không qua kiểm tra" } }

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

    func testChallengeActivityInFrontIsDetected() {
        // Read from the phone that showed "Confirm you're human to use your profile".
        let challenged = """
          mResumedActivity: ActivityRecord{6d46b0 u12 com.instagram.barcelona/com.instagram.challenge.activity.ChallengeActivity t1200099}
          mLastPausedActivity: ActivityRecord{1a2b3c u12 com.instagram.barcelona/com.instagram.barcelona.mainactivity.BarcelonaActivity t1200099}
        """
        XCTAssertTrue(ThreadsVerification.showsChallenge(challenged))
        XCTAssertTrue(ThreadsVerification.showsChallenge(
            "  topResumedActivity=ActivityRecord{5598e46 u12 com.instagram.barcelona/com.instagram.challenge.activity.ChallengeActivity t1}"))

        let feed = "  mResumedActivity: ActivityRecord{6d46b0 u12 com.instagram.barcelona/com.instagram.barcelona.mainactivity.BarcelonaActivity t1}"
        XCTAssertFalse(ThreadsVerification.showsChallenge(feed))
        // A paused challenge behind the feed, or another app's challenge, is not Threads asking now.
        XCTAssertFalse(ThreadsVerification.showsChallenge(feed + "\n  mLastPausedActivity: ActivityRecord{1 u12 com.instagram.barcelona/com.instagram.challenge.activity.ChallengeActivity t1}"))
        XCTAssertFalse(ThreadsVerification.showsChallenge("  mResumedActivity: ActivityRecord{1 u0 com.instagram.android/com.instagram.challenge.activity.ChallengeActivity t1}"))
        XCTAssertFalse(ThreadsVerification.showsChallenge(""))
    }

    func testMessageNamesAccountPhoneAndProfile() {
        let text = ThreadsVerification.message(account: "min.anh221", phone: "SM-G960N", profile: "Acc 3 (12)")
        XCTAssertTrue(text.contains("Confirm you're human"))
        XCTAssertTrue(text.contains("@min.anh221 · máy SM-G960N · profile Acc 3 (12)"))
        XCTAssertTrue(text.contains("tự xoá"))
        XCTAssertTrue(ThreadsVerification.deletedMessage(account: "min.anh221", phone: "SM-G960N", profile: "Acc 3 (12)")
            .contains("Đã xoá profile cần xác minh\n@min.anh221 · máy SM-G960N · profile Acc 3 (12)"))
        XCTAssertFalse(ThreadsVerification.message(account: nil, phone: " ", profile: nil).contains("@"))
        XCTAssertEqual(ThreadsVerificationRequired(account: "min.anh221").localizedDescription,
                       "Threads yêu cầu xác minh tài khoản @min.anh221 (Confirm you're human)")
    }

    func testWaitingProfileIsDeletedOnlyOnceThePhoneIsOnAnotherProfile() {
        let a = profile(10), b = profile(12)
        let pending = ThreadsVerification.Pending(id: b.id, user: 12, name: "P12", account: "min.anh221")
        // Still the profile in use: Android cannot remove it yet.
        var plan = ThreadsVerification.plan([pending], profiles: [a, b], activeUser: 12, canDelete: true)
        XCTAssertEqual(plan.wait, [pending]); XCTAssertTrue(plan.delete.isEmpty)
        // The rotation switched to A.
        plan = ThreadsVerification.plan([pending], profiles: [a, b], activeUser: 10, canDelete: true)
        XCTAssertEqual(plan.delete, [pending])
        // An engine without profile.delete keeps it waiting.
        plan = ThreadsVerification.plan([pending], profiles: [a, b], activeUser: 10, canDelete: false)
        XCTAssertEqual(plan.wait, [pending])
        // Already gone, or user 12 now holds another profile: never delete that one.
        plan = ThreadsVerification.plan([pending], profiles: [a], activeUser: 10, canDelete: true)
        XCTAssertEqual(plan.gone, [pending])
        let other = ROMProfile(id: "someone-else", userId: 12, name: "Mới",
                               proxy: .init(type: "http", host: "x.example", port: 1, routing: "enforced", transport: "device", authenticated: true))
        plan = ThreadsVerification.plan([pending], profiles: [a, other], activeUser: 10, canDelete: true)
        XCTAssertEqual(plan.gone, [pending]); XCTAssertTrue(plan.delete.isEmpty)
        // Owner (user 0) is never deleted.
        let owner = ThreadsVerification.Pending(id: "owner", user: 0, name: "Owner")
        let ownerProfile = ROMProfile(id: "owner", userId: 0, name: "Owner", proxy: nil)
        XCTAssertEqual(ThreadsVerification.plan([owner], profiles: [ownerProfile, a], activeUser: 10, canDelete: true).wait, [owner])
    }

    func testWaitingListSurvivesARestart() {
        let pending = [ThreadsVerification.Pending(id: "p", user: 12, name: "P12", account: "min.anh221", attempts: 1)]
        XCTAssertEqual(ThreadsVerification.decode(ThreadsVerification.encode(pending)), pending)
        XCTAssertEqual(ThreadsVerification.decode(nil), [])
        XCTAssertEqual(ThreadsVerification.decode("not json"), [])
    }

    func testVerificationIsAProfileFailure() {
        XCTAssertEqual(DeviceManager.failureScope(ThreadsVerificationRequired()), .profile)
        XCTAssertNil(ThreadsLoopStopCheck.ignoresStop(ThreadsVerificationRequired()))
    }

    func testChallengedProfileIsTurnedOffAtOnceWhileOthersKeepRunning() async throws {
        let a = profile(10), b = profile(11), c = profile(12), clock = Clock(), memory = MemoryStore()
        var windows: [String] = [], closed: [String] = [], notices: [String] = [], cFails = 1
        do {
            try await ROMProfileAlternation.run(profiles: [a, b, c], startingAt: a.id, prepare: { target in
                if windows.count == 6 { throw Stop.done }
                // Right after B is taken out, C's proxy fails once: one account plus one proxy is not a phone problem.
                if target.id == c.id, closed.contains(b.id), cFails > 0 { cFails -= 1; throw ProxyDown() }
            }, runWindow: { profile, state in
                windows.append(profile.id)
                if profile.id == b.id { throw ThreadsVerificationRequired(account: "min.anh221") }
                clock.advance(TimeInterval(ThreadsLoop.activeSeconds))
                state.restUntil = clock.date.addingTimeInterval(TimeInterval(ThreadsLoop.cycleRestSeconds))
                throw ThreadsLoop.CycleRest(until: state.restUntil!)
            }, stopSession: { closed.append($0.id); return true }, event: { _ in },
               store: memory.store,
               classify: { $0 is ProxyDown ? .profile : DeviceManager.failureScope($0) },
               notice: { _, message in notices.append(message) },
               now: { clock.date }, uptime: { clock.date.timeIntervalSince1970 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        XCTAssertEqual(windows.filter { $0 == b.id }.count, 1, "B never gets the phone again")
        XCTAssertTrue(windows.contains(a.id) && windows.contains(c.id))
        let health = try XCTUnwrap(memory.records[b.id]?.health)
        XCTAssertTrue(health.disabled)
        XCTAssertNil(health.retryAt)
        XCTAssertEqual(health.reason, "Threads yêu cầu xác minh tài khoản @min.anh221 (Confirm you're human)")
        XCTAssertTrue(closed.contains(b.id), "Threads is closed for B")
        XCTAssertTrue(notices[0].contains("P11 cần xác minh tài khoản nên đã bỏ khỏi luồng chạy"))
    }

    func testOnlyProfileChallengedStopsTheRun() async throws {
        let a = profile(10), clock = Clock(), memory = MemoryStore()
        var runs = 0
        do {
            try await ROMProfileAlternation.run(profiles: [a], startingAt: a.id, prepare: { _ in },
                runWindow: { _, _ in runs += 1; throw ThreadsVerificationRequired() },
                stopSession: { _ in true }, event: { _ in }, store: memory.store, classify: DeviceManager.failureScope,
                turns: .standard, policy: .rotation,
                now: { clock.date }, uptime: { 0 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch let error as ROMProfileAlternation.AllDisabled {
            XCTAssertTrue(error.localizedDescription.contains("cần xác minh"))
        }
        XCTAssertEqual(runs, 1)
        XCTAssertEqual(memory.records[a.id]?.health.disabled, true)
    }
}

/// `ThreadsVerificationRequired` must end the loop's retries (it is a `ThreadsLoopStop`).
private enum ThreadsLoopStopCheck {
    static func ignoresStop(_ error: Error) -> String? { error is ThreadsLoopStop ? nil : "retried" }
}

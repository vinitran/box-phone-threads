import XCTest
@testable import PhoneFarm

final class ROMDebugLogTests: XCTestCase {
    func testLinesOlderThanTheRetentionAreDropped() {
        let now = Date()
        let old = ROMDebugLog.format(serial: "S", message: "cũ", at: now.addingTimeInterval(-31 * 60))
        let fresh = ROMDebugLog.format(serial: "S", message: "mới", at: now.addingTimeInterval(-5 * 60))
        XCTAssertEqual(ROMDebugLog.prune([old, fresh], now: now, keeping: ROMDebugLog.phoneRetention), [fresh])
        XCTAssertEqual(ROMDebugLog.prune([old, fresh], now: now, keeping: ROMDebugLog.computerRetention), [old, fresh])
    }

    func testAMessageWithLineBreaksStaysOneLine() {
        let line = ROMDebugLog.format(serial: "S", message: "a\nb\n\n c ", at: Date())
        XCTAssertFalse(line.contains("\n"))
        XCTAssertTrue(line.hasSuffix("[S] a ⏎ b ⏎ c"))
    }

    func testTheTimeOfALineCanBeReadBack() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let line = ROMDebugLog.format(serial: "S", message: "x", at: date)
        XCTAssertEqual(try XCTUnwrap(ROMDebugLog.time(of: line)).timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 1)
    }

    @MainActor func testTheReasonIsPartOfTheLockedMessage() {
        let error = ROMError.notProtectedBecause("guard đang ở chế độ proxy, không phải chế độ USB")
        XCTAssertTrue(error.localizedDescription.contains("chế độ proxy"))
        XCTAssertTrue(error.localizedDescription.contains("Thao tác Threads đang khóa"))
        XCTAssertEqual(DeviceManager.failureScope(error), .profile)
    }

    func testTheVerifySummaryShowsWhichCheckFailed() {
        let reply = ROMReply(data: Data(#"{"ok":true,"passed":false,"report":{"dnsError":7,"httpConnected":false,"httpError":113}}"#.utf8))
        XCTAssertEqual(reply.verifySummary, "passed=false dnsError=7 httpConnected=false httpError=113 http=-")
    }

    func testThePhoneScriptDeletesOnlyThePhoneLog() {
        XCTAssertTrue(ROMDebugLog.reaperScript.contains("-mmin +30"))
        XCTAssertTrue(ROMDebugLog.reaperScript.contains(ROMDebugLog.phoneFile))
        XCTAssertFalse(ROMDebugLog.reaperScript.contains("rm -rf"))
    }
}

final class USBTetherUserTests: XCTestCase {
    // A line of `dumpsys connectivity` from a phone whose profile user 10 runs the tunnel.
    private let line = "NetworkAgentInfo{ ni{[type: VPN[], state: CONNECTED/CONNECTED]} lp{{InterfaceName: tun0 LinkAddresses: [ 10.0.0.2/32 ]}} nc{[ Transports: VPN Uids: <{1000000-1010252, 1010254-1099999}> EstablishingAppUid: 1010253]} Score{101} }"

    func testTheTunnelOfAnotherUserDoesNotCountForTheNewProfile() {
        XCTAssertTrue(USBTether.carriesUser(line, user: 10))
        XCTAssertFalse(USBTether.carriesUser(line, user: 0))
        XCTAssertFalse(USBTether.carriesUser(line, user: 11))
        XCTAssertFalse(USBTether.carriesUser(line, user: 13))
    }

    /// Profiles that start their tunnel after another one are on tun1, tun2…; they still have a network.
    func testATunnelOnTun1OrTun2CountsForItsOwnUser() {
        let onTun2 = line.replacingOccurrences(of: "tun0", with: "tun2")
        XCTAssertTrue(USBTether.isTunnelLine(line, user: 10))
        XCTAssertTrue(USBTether.isTunnelLine(onTun2, user: 10))
        XCTAssertFalse(USBTether.isTunnelLine(onTun2, user: 11))
        XCTAssertFalse(USBTether.isTunnelLine(line.replacingOccurrences(of: "CONNECTED/CONNECTED", with: "CONNECTING/CONNECTING"), user: 10))
        XCTAssertFalse(USBTether.isTunnelLine(line.replacingOccurrences(of: "InterfaceName: tun0", with: "InterfaceName: wlan0"), user: 10))
    }

    func testALineWithoutUidRangesIsTakenAsServingTheUser() {
        XCTAssertTrue(USBTether.carriesUser("NetworkAgentInfo{ VPN CONNECTED InterfaceName: tun0 }", user: 13))
    }
}

final class ROMEngineUpdaterTests: XCTestCase {
    func testOnlyAPhoneThatIsBehindIsUpdated() {
        XCTAssertTrue(ROMEngineUpdater.needsUpdate(phoneRevision: nil, bundledRevision: 3))
        XCTAssertTrue(ROMEngineUpdater.needsUpdate(phoneRevision: 2, bundledRevision: 3))
        XCTAssertFalse(ROMEngineUpdater.needsUpdate(phoneRevision: 3, bundledRevision: 3))
        XCTAssertFalse(ROMEngineUpdater.needsUpdate(phoneRevision: 9, bundledRevision: 3))
    }

    func testTheRevisionFileIsReadFromTheLastLine() {
        XCTAssertEqual(ROMEngineUpdater.parseRevision("3\n\n"), 3)
        XCTAssertNil(ROMEngineUpdater.parseRevision("\n"))
        XCTAssertNil(ROMEngineUpdater.parseRevision("cat: No such file\n"))
    }

    func testTheInstallKeepsTheOldFileAndRenamesTheNewOneIntoPlace() {
        let command = ROMEngineUpdater.installCommand(stagedAt: "/data/local/tmp/x.apk", revision: 3)
        XCTAssertTrue(command.contains("manager.apk.bak-app"))
        XCTAssertTrue(command.contains("mv /data/adb/romprofiles/manager.apk.new /data/adb/romprofiles/manager.apk"))
        XCTAssertTrue(command.contains("echo 3 > /data/adb/romprofiles/engine-revision"))
        XCTAssertFalse(command.contains("rm -rf"))
    }
}

final class ROMDetachedRPCTests: XCTestCase {
    func testOnlyChangingCallsAreDetached() {
        for operation in ["profile.create", "profile.activate", "profile.delete", "proxy.set", "proxy.transport", "profile.reconcile"] {
            XCTAssertTrue(ROMDetachedRPC.isDetached(operation: operation), operation)
        }
        for operation in ["profile.list", "network.verify", "proxy.egress", "proxy.test", "proxy.status"] {
            XCTAssertFalse(ROMDetachedRPC.isDetached(operation: operation), operation)
        }
    }

    func testOperationIsReadFromTheRequest() {
        XCTAssertEqual(ROMDetachedRPC.operation(of: Data(#"{"operation":"profile.delete","userId":19}"#.utf8)), "profile.delete")
        XCTAssertNil(ROMDetachedRPC.operation(of: Data("nope".utf8)))
    }

    func testTheRequestAndReplyStayInTheRootOnlyFolderAndTheRequestIsRemovedAtOnce() {
        let id = "abc123"
        let start = ROMDetachedRPC.startCommand(id: id)
        XCTAssertTrue(ROMDetachedRPC.storeCommand(id: id).contains("umask 077"))
        XCTAssertTrue(ROMDetachedRPC.storeCommand(id: id).contains("/data/adb/romprofiles/rpc-abc123.in"))
        XCTAssertTrue(start.contains("setsid"))
        XCTAssertTrue(start.contains("< /data/adb/romprofiles/rpc-abc123.in > /data/adb/romprofiles/rpc-abc123.out"))
        XCTAssertTrue(start.contains("rm -f /data/adb/romprofiles/rpc-abc123.in"))
        XCTAssertFalse(start.contains("/data/local/tmp"))
    }

    func testFinishedMeansThisCallsMarkerExists() {
        XCTAssertTrue(ROMDetachedRPC.finished("/data/adb/romprofiles/rpc-abc.done\n", id: "abc"))
        XCTAssertFalse(ROMDetachedRPC.finished("", id: "abc"))
        XCTAssertFalse(ROMDetachedRPC.finished("/data/adb/romprofiles/rpc-other.done", id: "abc"))
    }
}

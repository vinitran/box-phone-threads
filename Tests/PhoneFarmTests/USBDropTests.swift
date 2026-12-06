import XCTest
@testable import PhoneFarm

/// A phone whose USB link resets for a second (adbd restarts, adb exits 255) must not lose a half-typed comment,
/// fail its photo import, or be taken for another profile.
@MainActor
final class USBDropTests: XCTestCase {
    private var folders: [URL] = []

    override func tearDown() async throws {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        ROMRuntime.foregroundRetryDelay = .seconds(2)
    }

    /// A fake adb: `body` is shell code run with `$4` = the command given to `adb -s SERIAL shell`.
    private func fakeADB(_ body: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("usb-drop-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        let script = """
        #!/bin/sh
        qa_dir='\(folder.path)'
        printf '%s\\n' "$*" >> "$qa_dir/log"
        count() { n=0; [ -f "$qa_dir/$1" ] && n=$(cat "$qa_dir/$1"); n=$((n + 1)); printf '%s' "$n" > "$qa_dir/$1"; echo "$n"; }
        \(body)
        """
        let adb = folder.appendingPathComponent("adb")
        XCTAssertTrue(FileManager.default.createFile(atPath: adb.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]))
        return adb
    }

    private func log(_ adb: URL) -> String {
        (try? String(contentsOf: adb.deletingLastPathComponent().appendingPathComponent("log"), encoding: .utf8)) ?? ""
    }

    // MARK: Typing outside the adb session

    func testTheStartScriptRunsTheTypingAsTheShellUserOutsideTheAdbSession() {
        let script = DetachedHelper.startScript(remotePath: "/data/local/tmp/x.dex", launch: "CLASSPATH=/data/local/tmp/x.dex timeout 90 app_process /system/bin KeyboardReader type /data/local/tmp/x.dex.json")
        XCTAssertTrue(script.hasPrefix("chmod 444 /data/local/tmp/x.dex && su 2000 -c \""))
        XCTAssertTrue(script.contains("> /data/local/tmp/x.dex.out 2>&1; echo \\$? > /data/local/tmp/x.dex.exit.tmp; mv /data/local/tmp/x.dex.exit.tmp /data/local/tmp/x.dex.exit"))
        XCTAssertTrue(script.hasSuffix("< /dev/null > /dev/null 2>&1 &\""))
    }

    func testAPollTellsRunningFinishedAndNotStartedApart() {
        let running = DetachedHelper.parse("\(DetachedHelper.separator)\n{\"event\":\"progress\"}\n")
        XCTAssertNil(running.exit)
        XCTAssertTrue(running.started)
        XCTAssertEqual(running.output, "{\"event\":\"progress\"}\n")
        let finished = DetachedHelper.parse("0\n\(DetachedHelper.separator)\n{\"typingStatus\":\"typed\"}\n")
        XCTAssertEqual(finished.exit, 0)
        let missing = DetachedHelper.parse("\(DetachedHelper.separator)\n\(DetachedHelper.notStarted)\n")
        XCTAssertFalse(missing.started)
        XCTAssertNil(missing.exit)
    }

    func testTypingGoesOnThroughADroppedPollAndReportsEveryKeyOnce() async throws {
        let progress = { (done: Int) in "{\"event\":\"progress\",\"stage\":\"typing\",\"completed\":\(done),\"total\":3}" }
        let adb = try fakeADB("""
        case "$4" in
          *"su 2000"*) exit 0 ;;
          *\(DetachedHelper.separator)*)
            n=$(count polls)
            if [ "$n" = 1 ]; then exit 255; fi
            if [ "$n" = 2 ]; then printf '\(DetachedHelper.separator)\\n\(progress(1))\\n\(progress(2))'; exit 0; fi
            printf '0\\n\(DetachedHelper.separator)\\n\(progress(1))\\n\(progress(2))\\n\(progress(3))\\n{"typingStatus":"typed"}\\n'; exit 0 ;;
        esac
        exit 0
        """)
        let seen = Seen()
        let result = await DetachedHelper.run(adb: adb, serial: "QA-" + UUID().uuidString, remotePath: "/data/local/tmp/x.dex",
                                              launch: "true", timeout: 30, pollInterval: .milliseconds(10)) { update in
            await seen.add(update.completed ?? -1)
        }
        XCTAssertEqual(result?.status, 0)
        XCTAssertEqual(result?.output.split(whereSeparator: \.isNewline).last, #"{"typingStatus":"typed"}"#)
        let keys = await seen.values
        XCTAssertEqual(keys, [1, 2, 3], "the line still being written on poll 2 is reported once, when complete")
    }

    func testARefusedSuFallsBackWithoutStartingAnything() async throws {
        let adb = try fakeADB("""
        case "$4" in *"su 2000"*) echo "Permission denied"; exit 1 ;; esac
        exit 0
        """)
        let result = await DetachedHelper.run(adb: adb, serial: "QA-" + UUID().uuidString, remotePath: "/data/local/tmp/x.dex",
                                              launch: "true", timeout: 30, pollInterval: .milliseconds(10), onProgress: nil)
        XCTAssertNil(result)
        XCTAssertFalse(log(adb).contains(DetachedHelper.separator), "no poll after a refused start")
    }

    func testAStartLostWithTheUsbLinkEndsAsAnAdbFailureAndIsNotStartedTwice() async throws {
        let adb = try fakeADB("""
        case "$4" in
          *"su 2000"*) exit 255 ;;
          *\(DetachedHelper.separator)*) printf '\(DetachedHelper.separator)\\n\(DetachedHelper.notStarted)\\n'; exit 0 ;;
        esac
        exit 0
        """)
        let result = await DetachedHelper.run(adb: adb, serial: "QA-" + UUID().uuidString, remotePath: "/data/local/tmp/x.dex",
                                              launch: "true", timeout: 30, pollInterval: .milliseconds(10), startGrace: 0.3, onProgress: nil)
        XCTAssertEqual(result?.status, 255)
        XCTAssertEqual(log(adb).components(separatedBy: "su 2000").count - 1, 1)
    }

    // MARK: Profile check and photo steps

    func testAnUnansweredProfileCheckIsAskedAgainBeforeCallingItAnotherProfile() async throws {
        ROMRuntime.foregroundRetryDelay = .milliseconds(10)
        let adb = try fakeADB("""
        if [ "$4" = am ]; then n=$(count am); if [ "$n" -le 2 ]; then exit 255; fi; echo 17; fi
        exit 0
        """)
        try await ROMRuntime.checkForeground(ROMSession(profileID: "p", userID: 17), adb: adb, serial: "QA")
        XCTAssertEqual(log(adb).components(separatedBy: "get-current-user").count - 1, 3)
    }

    func testAnotherProfileAnsweringIsNeverRetried() async throws {
        ROMRuntime.foregroundRetryDelay = .milliseconds(10)
        let adb = try fakeADB("""
        if [ "$4" = am ]; then echo 18; fi
        exit 0
        """)
        do {
            try await ROMRuntime.checkForeground(ROMSession(profileID: "p", userID: 17), adb: adb, serial: "QA")
            XCTFail("must refuse another profile")
        } catch { XCTAssertEqual(error as? ROMError, .wrongProfile) }
        XCTAssertEqual(log(adb).components(separatedBy: "get-current-user").count - 1, 1)
    }

    func testAPhoneThatStaysGoneIsStillRefused() async throws {
        ROMRuntime.foregroundRetryDelay = .milliseconds(10)
        let adb = try fakeADB("exit 255")
        do {
            try await ROMRuntime.checkForeground(ROMSession(profileID: "p", userID: 17), adb: adb, serial: "QA")
            XCTFail("must fail")
        } catch { XCTAssertEqual(error as? ROMError, .wrongProfile) }
        XCTAssertEqual(log(adb).components(separatedBy: "get-current-user").count - 1, 3)
    }

    func testAMediaScanLostWithTheUsbLinkIsSentAgain() async throws {
        ROMRuntime.foregroundRetryDelay = .milliseconds(10)
        ThreadsAttachments.transportRetryDelay = .milliseconds(10)
        defer { ThreadsAttachments.transportRetryDelay = .seconds(2) }
        let serial = "QA-" + UUID().uuidString
        ROMRuntime.shared.set(serial, managed: true, session: ROMSession(profileID: "p", userID: 17))
        defer { ROMRuntime.shared.set(serial, managed: false, session: nil) }
        let adb = try fakeADB("""
        if [ "$4" = am ]; then echo 17; exit 0; fi
        if [ "$4" = su ]; then n=$(count su); if [ "$n" = 1 ]; then exit 255; fi; fi
        exit 0
        """)
        _ = try await ThreadsAttachments.command(adb, serial, ["shell", "mkdir -p /storage/emulated/17/Pictures/PF-QA"])
        XCTAssertEqual(log(adb).components(separatedBy: " su -c ").count - 1, 2, "sent again once after the drop")
    }
}

private actor Seen {
    var values: [Int] = []
    func add(_ value: Int) { values.append(value) }
}

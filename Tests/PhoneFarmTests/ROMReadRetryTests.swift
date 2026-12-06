import XCTest
@testable import PhoneFarm

final class ROMReadRetryTests: XCTestCase {
    private actor Counter { var calls = 0; func next() -> Int { calls += 1; return calls } }

    private func ok(_ extra: String = "") -> CommandResult {
        CommandResult(status: 0, data: Data(#"{"apiVersion":1,"ok":true\#(extra)}"#.utf8))
    }

    override func setUp() { ROMProfilesClient.readRetryDelay = .milliseconds(1) }
    override func tearDown() { ROMProfilesClient.readRetryDelay = .seconds(2) }

    /// adb dropped for a moment right after a switch (exit 255, nothing read): a read is simply asked again.
    func testReadIsRetriedAfterAdbDrop() async throws {
        let counter = Counter()
        let client = ROMProfilesClient { _, _ in
            let call = await counter.next()
            return call < 3 ? CommandResult(status: 255, data: Data()) : self.ok()
        }
        _ = try await client.call(ROMRequest(operation: "proxy.status"))
        let calls = await counter.calls
        XCTAssertEqual(calls, 3)
    }

    func testReadGivesUpAfterTwoRetries() async {
        let counter = Counter()
        let client = ROMProfilesClient { _, _ in _ = await counter.next(); return CommandResult(status: 255, data: Data()) }
        do { _ = try await client.call(ROMRequest(operation: "proxy.status")); XCTFail("should fail") }
        catch { XCTAssertEqual(error as? ROMError, .resultUnknown) }
        let calls = await counter.calls
        XCTAssertEqual(calls, 3)
    }

    /// A change may have committed before the transport failed, so it is never repeated.
    func testChangesAreNeverRetried() async {
        for operation in ["profile.activate", "profile.create", "profile.delete", "proxy.transport"] {
            let counter = Counter()
            let client = ROMProfilesClient { _, _ in _ = await counter.next(); return CommandResult(status: 255, data: Data()) }
            do { _ = try await client.call(ROMRequest(operation: operation)); XCTFail("should fail") }
            catch { XCTAssertEqual(error as? ROMError, .resultUnknown, operation) }
            let calls = await counter.calls
            XCTAssertEqual(calls, 1, operation)
        }
    }
}

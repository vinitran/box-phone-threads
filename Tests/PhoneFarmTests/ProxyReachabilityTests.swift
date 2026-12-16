import XCTest
@testable import PhoneFarm

final class ProxyReachabilityTests: XCTestCase {
    private func proxy() throws -> ROMProxyConfiguration {
        try ROMProxyConfiguration(host: "proxy.example.com", port: "3128", username: "user", password: "pa\"ss\\word",
                                  resolve: { _ in "203.0.113.9" })
    }

    func testConfigUsesTheResolvedAddressAndKeepsTheLoginOutOfArguments() throws {
        let config = ProxyReachability.curlConfig(for: try proxy())
        XCTAssertTrue(config.contains("proxy = \"http://203.0.113.9:3128\""))
        XCTAssertTrue(config.contains("proxy-user = \"user:pa\\\"ss\\\\word\""))
        XCTAssertTrue(config.contains("https://www.google.com/generate_204"))
    }

    /// A dead proxy of a USB-only profile is reported in seconds from this computer, before the phone's slow DNS check.
    func testPortReachabilityFromCurlExitCodes() {
        XCTAssertEqual(ProxyReachability.portReachable(exitCode: 0), true)      // answered, 407 included
        XCTAssertEqual(ProxyReachability.portReachable(exitCode: 7), false)     // refused
        XCTAssertEqual(ProxyReachability.portReachable(exitCode: 28), false)    // nothing answers
        XCTAssertEqual(ProxyReachability.portReachable(exitCode: 6), false)     // host not found
        XCTAssertNil(ProxyReachability.portReachable(exitCode: 56))             // connected, failed later: phone decides
    }

    @MainActor func testClosedLocalPortIsUnreachableAndOnlyLocksThatProfile() async {
        let reachable = await ProxyReachability.portReachable(host: "127.0.0.1", port: 1)
        XCTAssertEqual(reachable, false)
        let error = ROMError.proxyPortClosed("165.101.252.105:3464")
        XCTAssertEqual(DeviceManager.failureScope(error), .profile)
        XCTAssertTrue(error.localizedDescription.contains("165.101.252.105:3464"))
    }

    func testOutcomesMapToReasons() {
        XCTAssertNil(ProxyReachability.problem(httpStatus: 204, exitCode: 0))
        XCTAssertEqual(ProxyReachability.problem(httpStatus: 407, exitCode: 0), .proxyAuthentication)
        XCTAssertEqual(ProxyReachability.problem(httpStatus: 0, exitCode: 28), .proxyNotWorking("proxy không trả lời kịp (quá thời gian chờ)"))
        XCTAssertEqual(ProxyReachability.problem(httpStatus: 0, exitCode: 7), .proxyNotWorking("không kết nối được tới proxy (bị từ chối)"))
        XCTAssertNotNil(ProxyReachability.problem(httpStatus: 502, exitCode: 0))
    }

    func testDeadProxyIsReportedWithoutTouchingThePhone() async throws {
        // Port 1 on the loopback address refuses at once: the check fails with a readable reason.
        let dead = try ROMProxyConfiguration(host: "127.0.0.1", port: "1", username: "", password: "", resolve: { _ in "127.0.0.1" })
        do { try await ProxyReachability.check(dead); XCTFail("A refused connection must not pass") }
        catch let error as ROMError { if case .proxyNotWorking = error {} else { XCTFail("\(error)") } }
    }
}

final class VietnameseFilterTests: XCTestCase {
    func testOnlyVietnamesePostsPass() {
        XCTAssertTrue(ThreadsReplyAI.isVietnamese("Hôm nay trời đẹp quá, đi cà phê thôi mọi người"))
        XCTAssertFalse(ThreadsReplyAI.isVietnamese("Just shipped a new feature today, so happy"))
        XCTAssertFalse(ThreadsReplyAI.isVietnamese("今天天气很好 café résumé"))
        XCTAssertFalse(ThreadsReplyAI.isVietnamese(""))
    }
}

import XCTest
@testable import PhoneFarm

final class AutomaticLaunchTests: XCTestCase {
    func testLaunchRequiresExplicitFlagAndTwoDistinctNumericUsers() throws {
        XCTAssertNil(try AutomaticLaunchRequest.parse([]))
        XCTAssertNil(try AutomaticLaunchRequest.parse(["ordinary-launch"]))
        XCTAssertEqual(try AutomaticLaunchRequest.parse(["--run-two-profiles", "test-device", "16", "17"]),
                       AutomaticLaunchRequest(serial: "test-device", users: [16, 17]))
        for args in [
            ["--run-two-profiles", "test-device", "16", "16"],
            ["--run-two-profiles", "test-device", "-1", "17"],
            ["--run-two-profiles", "bad;command", "16", "17"],
            ["--run-two-profiles", "test-device", "16", "17", "password-must-not-be-an-argument"],
            ["--run-two-profiles", "test-device", "16"]
        ] { XCTAssertThrowsError(try AutomaticLaunchRequest.parse(args)) }
    }

    func testRunProfilesAcceptsTwoOrMoreDistinctUsers() throws {
        XCTAssertEqual(try AutomaticLaunchRequest.parse(["--run-profiles", "test-device", "16", "17", "18"]),
                       AutomaticLaunchRequest(serial: "test-device", users: [16, 17, 18]))
        XCTAssertEqual(try AutomaticLaunchRequest.parse(["--run-profiles", "test-device", "16", "17"])?.users, [16, 17])
        for args in [
            ["--run-profiles", "test-device", "16"],
            ["--run-profiles", "test-device", "16", "17", "16"],
            ["--run-profiles", "test-device", "16", "17", "x"],
            ["--run-profiles", "test-device", "16", "-17"],
            ["--run-profiles", "bad;command", "16", "17"],
            ["--run-profiles", "test-device"] + (0...AutomaticLaunchRequest.maxProfiles).map(String.init)
        ] { XCTAssertThrowsError(try AutomaticLaunchRequest.parse(args)) }
    }

    func testRotateProfilesTakesMinutesThenTheSameProfileArguments() throws {
        XCTAssertEqual(try AutomaticLaunchRequest.parse(["--rotate-profiles", "15", "test-device", "16", "17"]),
                       AutomaticLaunchRequest(serial: "test-device", users: [16, 17], turns: .fixed(900...900)))
        XCTAssertNil(try AutomaticLaunchRequest.parse(["--run-profiles", "test-device", "16", "17"])?.minutes)
        // Turns may run one profile alone (rest windows still need two).
        XCTAssertEqual(try AutomaticLaunchRequest.parse(["--rotate-profiles", "15", "test-device", "16"]),
                       AutomaticLaunchRequest(serial: "test-device", users: [16], turns: .fixed(900...900)))
        for args in [
            ["--rotate-profiles", "test-device", "16", "17"],
            ["--rotate-profiles", "4", "test-device", "16", "17"],
            ["--rotate-profiles", "61", "test-device", "16", "17"],
            ["--rotate-profiles", "15", "bad;command", "16"],
            ["--rotate-profiles", "15", "test-device", "16", "16"],
            ["--rotate-profiles", "15"]
        ] { XCTAssertThrowsError(try AutomaticLaunchRequest.parse(args)) }
    }
}

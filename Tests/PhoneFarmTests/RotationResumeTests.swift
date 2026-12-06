import XCTest
@testable import PhoneFarm

/// A rotation the app stops by itself (USB gone, profile changed) or that fails rests and starts again;
/// only Stop, every profile locked, or a selection that no longer fits ends it for good.
@MainActor
final class RotationResumeTests: XCTestCase {
    func testTheRestGrowsWithEachRestartInARow() {
        XCTAssertEqual(DeviceManager.resumeDelay(attempt: 1), 60)
        XCTAssertEqual(DeviceManager.resumeDelay(attempt: 2), 120)
        XCTAssertEqual(DeviceManager.resumeDelay(attempt: 3), 300)
        XCTAssertEqual(DeviceManager.resumeDelay(attempt: 4), 600)
        XCTAssertEqual(DeviceManager.resumeDelay(attempt: 9), 900)
    }

    func testAFailingPhoneIsTriedAgain() {
        XCTAssertNotNil(DeviceManager.resumableFailure(ROMProfileRotation.RotationError.couldNotStop))
        XCTAssertNotNil(DeviceManager.resumableFailure(ROMError.wrongProfile))
    }

    func testARestartThatCannotHelpIsNotTried() {
        XCTAssertNil(DeviceManager.resumableFailure(CancellationError()))
        XCTAssertNil(DeviceManager.resumableFailure(ROMProfileAlternation.SelectionError()))
        XCTAssertNil(DeviceManager.resumableFailure(ROMProfileRotation.RotationError.invalidSelection))
    }
}

import XCTest
@testable import PhoneFarm

final class MediaPermissionsTests: XCTestCase {
    func testGrantsPhotoAccessToThreadsAndInstagramForTheGivenUser() {
        let script = MediaPermissions.script(user: 19)
        XCTAssertTrue(script.hasPrefix("u=19; "))
        for package in ["com.instagram.barcelona", "com.instagram.android"] {
            XCTAssertTrue(script.contains("pm grant --user $u \(package) android.permission.READ_EXTERNAL_STORAGE"), package)
            XCTAssertTrue(script.contains("pm grant --user $u \(package) android.permission.READ_MEDIA_IMAGES"), package)
        }
        XCTAssertFalse(script.contains("CAMERA"), "Only photo access, nothing else")
        XCTAssertTrue(script.hasSuffix("; true"), "A permission the phone does not have never fails the step")
    }

    func testWithoutAUserItGrantsTheForegroundUser() {
        XCTAssertTrue(MediaPermissions.script(user: nil).hasPrefix("u=$(am get-current-user); "))
    }
}

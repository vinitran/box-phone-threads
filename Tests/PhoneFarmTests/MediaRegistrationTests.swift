import XCTest
@testable import PhoneFarm

final class MediaRegistrationTests: XCTestCase {
    /// A first image in a new album can sit at is_pending=1 on Android 10 secondary users; it still has to count as
    /// received, otherwise the avatar/comment flow stops with "Android chưa nhận ảnh".
    func testPendingRowsCountAsRegistered() {
        let output = """
            Row: 0 _id=15, _display_name=aaa-pixels-v1.png, width=NULL, height=NULL, is_pending=1
            Row: 1 _id=16, _display_name=bbb-pixels-v1.png, width=564, height=564, is_pending=0
            """
        XCTAssertEqual(ThreadsAttachments.parseRegistered(output), ["aaa-pixels-v1.png": 15, "bbb-pixels-v1.png": 16])
    }

    func testExplicitlyBadSizeAndEmptyOutputAreRejected() {
        XCTAssertEqual(ThreadsAttachments.parseRegistered("Row: 0 _id=3, _display_name=x.png, width=0, height=10, is_pending=0"), [:])
        XCTAssertEqual(ThreadsAttachments.parseRegistered("No result found."), [:])
    }

    /// A normal broadcast queues behind hundreds of Google Play Services intents on some profiles and times out.
    func testMediaScanUsesTheForegroundBroadcastQueue() {
        XCTAssertTrue(ThreadsAttachments.scanCommand.hasPrefix("am broadcast --receiver-foreground "))
        XCTAssertTrue(ThreadsAttachments.scanCommand.contains("MEDIA_SCANNER_SCAN_FILE"))
    }
}

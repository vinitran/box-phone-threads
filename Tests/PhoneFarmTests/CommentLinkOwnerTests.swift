import XCTest
@testable import PhoneFarm

/// A reply that failed to upload still has a Share button, and it copies the post the reply answers. Such a link names
/// another account and must not be kept as the comment's link.
final class CommentLinkOwnerTests: XCTestCase {
    func testTheAccountIsReadFromAPostLink() {
        XCTAssertEqual(ThreadsAutomation.linkAccount("https://www.threads.com/@llam.a0412/post/Dgm4bqFkVvm?xmt=AQG0&slof=1"), "llam.a0412")
        XCTAssertEqual(ThreadsAutomation.linkAccount("https://www.threads.net/@mai.huong.73/post/Dgm5MkXE2kN"), "mai.huong.73")
    }

    func testAShortShareLinkNamesNoAccount() {
        XCTAssertNil(ThreadsAutomation.linkAccount("https://www.threads.com/share/_rR5krTkY"))
        XCTAssertNil(ThreadsAutomation.linkAccount("https://www.threads.com/@"))
        XCTAssertNil(ThreadsAutomation.linkAccount("not a link"))
    }
}

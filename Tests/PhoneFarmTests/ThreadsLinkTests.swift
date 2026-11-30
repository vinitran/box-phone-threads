import XCTest
@testable import PhoneFarm

final class ThreadsLinkTests: XCTestCase {
    func testTagsKeepTheirHandleAndTypeOnlyATelexSafeStart() {
        XCTAssertEqual(Telex.mentionHandle("@meta.ai"), "meta.ai")
        XCTAssertEqual(Telex.mentionHandle("@thu.trang.63."), "thu.trang.63", "A sentence's period is not part of the handle")
        XCTAssertNil(Telex.mentionHandle("meta.ai"))
        XCTAssertNil(Telex.mentionHandle("@bad!name"))
        XCTAssertEqual(Telex.mentionPrefix("meta.ai"), "meta.ai")
        XCTAssertEqual(Telex.mentionPrefix("thu.trang.63"), "thu.trang.63")
        XCTAssertEqual(Telex.mentionPrefix("maitrangg.27"), "mait", "r after a vowel would add a tone mark")
        XCTAssertEqual(Telex.mentionPrefix("lelinhfon381"), "lelinh")
        XCTAssertEqual(Telex.mentionPrefix("ddaaoo"), "d", "dd would become đ")
        XCTAssertEqual(Telex.mentionPrefix("saoo"), "sao", "a doubled o would become ô")
        XCTAssertEqual(Telex.mentionPrefix("hoaww"), "hoa")
    }

    func testPostLinksAreReadFromBothDomainsAndRejectOtherPages() {
        let link = ThreadsComment.PostLink(URL(string: "https://www.threads.com/@thu.trang.63/post/Df3bLfhDzYN?xmt=AQG0P52")!)
        XCTAssertEqual(link?.author, "thu.trang.63")
        XCTAssertEqual(link?.code, "Df3bLfhDzYN")
        XCTAssertEqual(link?.url, "https://www.threads.com/@thu.trang.63/post/Df3bLfhDzYN")
        XCTAssertNotNil(ThreadsComment.PostLink(URL(string: "https://www.threads.net/@meta.ai/post/Abc_12-xyz")!))
        XCTAssertNil(ThreadsComment.PostLink(URL(string: "https://www.threads.com/share/HfyBEXSxk")!), "A share link needs its redirect first")
        XCTAssertNil(ThreadsComment.PostLink(URL(string: "https://example.com/@a/post/Df3bLfhDzYN")!))
        // The deep link that opened this comment's page on the phone.
        XCTAssertEqual(link?.mediaID, 4032811528344253965)
        XCTAssertEqual(link?.appURL, "barcelona://media?id=4032811528344253965")
        XCTAssertNil(ThreadsComment.PostLink(author: "a", code: "zzzzzzzzzzzz").mediaID, "Too long for 64 bits")
    }

    func testClipboardParcelOutputGivesTheCopiedLink() {
        let output = Self.parcel(for: "text/plain\u{0}https://www.threads.com/share/BArf1-wMuy")
        XCTAssertEqual(ThreadsAutomation.threadsLink(inClipboardParcel: output), "https://www.threads.com/share/BArf1-wMuy")
        let denied = Self.parcel(for: "com.android.shell from uid 1700000 not allowed to perform READ_CLIPBOARD")
        XCTAssertNil(ThreadsAutomation.threadsLink(inClipboardParcel: denied))
    }

    func testAccountLabelsGiveTheirHandle() {
        XCTAssertEqual(ThreadsAutomation.handle(fromLabel: "@maitrangg.27 · Mai Trang"), "maitrangg.27")
        XCTAssertEqual(ThreadsAutomation.handle(fromLabel: "@thi.hoai.763"), "thi.hoai.763")
        XCTAssertNil(ThreadsAutomation.handle(fromLabel: "someone@example.com"))
        XCTAssertNil(ThreadsAutomation.handle(fromLabel: ""))
    }

    func testOwnReplyIsFoundByItsLastWords() {
        XCTAssertEqual(ThreadsAutomation.AfterPostOptions.snippet("@meta.ai cảm ơn nha"), "cảm ơn nha")
        XCTAssertEqual(ThreadsAutomation.AfterPostOptions.snippet("ok"), "ok")
        XCTAssertEqual(ThreadsAutomation.AfterPostOptions.snippet("mình thấy hợp lý phết, giá cả phải chăng"), "cả phải chăng")
        XCTAssertLessThanOrEqual(ThreadsAutomation.AfterPostOptions.snippet("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa").count, 24)
    }

    func testLinkRepliesKeepTagsAndTypeTheRestLikeComments() {
        XCTAssertEqual(ThreadsComment.linkReplyText("@meta.ai kiểm tra giúp mình có chuẩn không?"),
                       "@meta.ai kiểm tra giúp mình có chuẩn không")
        XCTAssertEqual(ThreadsComment.linkReplyText("  @meta.ai   "), "@meta.ai")
    }

    /// `service call` prints a Parcel as 32-bit words, four per line, each in hex.
    private static func parcel(for text: String) -> String {
        var bytes = [UInt8](repeating: 0, count: 8)
        for unit in text.utf16 { bytes.append(UInt8(unit & 0xff)); bytes.append(UInt8(unit >> 8)) }
        while bytes.count % 16 != 0 { bytes.append(0) }
        var lines = ["Result: Parcel("]
        for offset in stride(from: 0, to: bytes.count, by: 16) {
            let words = (0..<4).map { index -> String in
                let start = offset + index * 4
                let value = UInt32(bytes[start]) | UInt32(bytes[start + 1]) << 8 | UInt32(bytes[start + 2]) << 16 | UInt32(bytes[start + 3]) << 24
                return String(format: "%08x", value)
            }
            lines.append(String(format: "  0x%08x: ", offset) + words.joined(separator: " ") + " '................'")
        }
        lines.append(")")
        return lines.joined(separator: "\n")
    }
}

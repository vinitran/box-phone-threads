import XCTest
@testable import PhoneFarm

final class ThreadsCommentStyleTests: XCTestCase {
    func testEachAccountKeepsOneVoiceAndAccountsDiffer() {
        XCTAssertEqual(ThreadsCommentStyle.persona(seed: "S1:11"), ThreadsCommentStyle.persona(seed: "S1:11"))
        let voices = Set((0..<12).map { ThreadsCommentStyle.personaText(ThreadsCommentStyle.persona(seed: "S\($0):1")) })
        XCTAssertGreaterThanOrEqual(voices.count, 10)
        XCTAssertTrue(voices.allSatisfy { $0.contains("không emoji") })
    }

    func testPromotionBriefChangesEveryTurnButAlwaysAsksForTheAppBasics() {
        var rng = ThreadsCommentStyle.SeededRandom(seed: "brief")
        let briefs = (0..<20).map { _ in ThreadsCommentStyle.promotionBrief(using: &rng) }
        XCTAssertGreaterThanOrEqual(Set(briefs).count, 18)
        for brief in briefs {
            XCTAssertTrue(brief.contains("tên Hoàn Xu đúng 1 lần"))
            XCTAssertTrue(brief.contains("rủ tải hoặc dùng thử"))
            XCTAssertTrue(brief.contains("ý được hoàn tiền"))
            XCTAssertTrue(brief.contains("Không kể mình hay mua"))
            XCTAssertTrue(brief.contains("Lượt này không dùng các cụm"))
        }
    }

    func testOrdinaryVariationSaysNothingAboutTheApp() {
        let text = ThreadsCommentStyle.variation(kind: .ordinary, context: .init(seed: "S:1", recent: ["món này ngon ghê"]))
        XCTAssertNil(text.range(of: #"(?i)hoàn\s*xu|tải|hoàn tiền"#, options: .regularExpression), text)
        XCTAssertTrue(text.contains("món này ngon ghê"))
    }

    func testRecentCommentsAreListedWithTheirOpeners() {
        let text = ThreadsCommentStyle.recentText(["T thấy ship 25k chát ghê", "ủa 7 đơn hả bà", "", "a", "b", "c", "d"], kind: .promotion)
        XCTAssertFalse(text.contains("T thấy ship"), "only the last 5 comments are sent")
        XCTAssertTrue(text.contains("5. d"))
        XCTAssertTrue(text.contains("Không mở đầu bằng: "))
        XCTAssertEqual(ThreadsCommentStyle.recentText([], kind: .promotion), "")
    }

    @MainActor
    func testChooseSendsTheAccountVoiceAndRecentCommentsAfterThePrompt() async throws {
        let settings = ThreadsSettings(topics: "mua sắm", replyPrompt: "PROMO_SENTINEL", imageFolder: "", environment: .production)
        let posts = [ThreadsReplyAI.Candidate(index: 1, text: "Mình cần tìm chiếc ba lô nhẹ.", canLike: false, canReply: true)]
        let style = ThreadsCommentStyle.Context(seed: "S:1", recent: ["câu cũ nè"])
        _ = try await ThreadsReplyAI.choose(from: posts, key: "unused", settings: settings, style: style, completion: { system, _ in
            let prompt = try XCTUnwrap(system.range(of: "PROMO_SENTINEL"))
            let voice = try XCTUnwrap(system.range(of: "GIỌNG RIÊNG CỦA TÀI KHOẢN NÀY"))
            let rules = try XCTUnwrap(system.range(of: "QUY TẮC TÍCH HỢP CỦA ỨNG DỤNG"))
            XCTAssertTrue(prompt.upperBound <= voice.lowerBound && voice.upperBound <= rules.lowerBound)
            XCTAssertTrue(system.contains("câu cũ nè"))
            return #"{"like":null,"reply":{"index":1,"text":"ba lô nhẹ thì coi quai đeo êm nha, tải Hoàn Xu thử đi"}}"#
        })
    }

    @MainActor
    func testCommentTextsAreKeptPerAccountAndKind() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pf-style-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try PhoneFarmStore(databaseURL: folder.appendingPathComponent("test.sqlite3"))
        for index in 1...35 { try store.saveCommentText(serial: "S", profileID: "11", kind: .promotion, text: "giới thiệu \(index)") }
        try store.saveCommentText(serial: "S", profileID: "11", kind: .ordinary, text: "trả lời")
        try store.saveCommentText(serial: "S", profileID: "12", kind: .promotion, text: "profile khác")
        XCTAssertEqual(try store.recentCommentTexts(serial: "S", profileID: "11", kind: .promotion),
                       (31...35).map { "giới thiệu \($0)" })
        XCTAssertEqual(try store.recentCommentTexts(serial: "S", profileID: "11", kind: .ordinary), ["trả lời"])
        XCTAssertEqual(try store.recentCommentTexts(serial: "S", profileID: "11", kind: .promotion, limit: 50).count, 30)
    }

    func testOnlyAnUntouchedOldDefaultPromptIsReplaced() throws {
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        git.arguments = ["git", "show", "f24bdba:Resources/ThreadsDefaults/prompt.txt"]
        git.currentDirectoryURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let pipe = Pipe()
        git.standardOutput = pipe
        git.standardError = Pipe()
        try git.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        git.waitUntilExit()
        guard git.terminationStatus == 0 else { throw XCTSkip("old prompt not in this checkout") }
        let old = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(ThreadsSettings.isLegacyDefaultPrompt(old))
        XCTAssertTrue(ThreadsSettings.isLegacyDefaultPrompt("\n" + old.replacingOccurrences(of: "\n", with: "\r\n") + "  \n"))
        XCTAssertFalse(ThreadsSettings.isLegacyDefaultPrompt(old + " sửa thêm"))
        XCTAssertFalse(ThreadsSettings.isLegacyDefaultPrompt(""))
        let fresh = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/ThreadsDefaults/prompt.txt"), encoding: .utf8)
        XCTAssertFalse(ThreadsSettings.isLegacyDefaultPrompt(fresh))
        XCTAssertNil(fresh.range(of: "🐟"))
    }
}

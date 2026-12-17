import XCTest
@testable import PhoneFarm

final class ThreadsPostQualityTests: XCTestCase {
    private typealias Q = ThreadsPostQuality

    private func post(_ key: String, _ author: String, _ text: String, media: Bool = false,
                      likes: Int? = 25, replies: Int? = 4, age: Int? = 120) -> Q.Post {
        .init(key: key, author: author, text: text, hasMedia: media, signals: .init(likes: likes, replies: replies, ageMinutes: age))
    }

    func testAgeIsReadFromTheHeaderLabel() {
        XCTAssertEqual(Q.ageMinutes("now"), 0)
        XCTAssertEqual(Q.ageMinutes("45s"), 0)
        XCTAssertEqual(Q.ageMinutes("12m"), 12)
        XCTAssertEqual(Q.ageMinutes("3h"), 180)
        XCTAssertEqual(Q.ageMinutes("2 giờ"), 120)
        XCTAssertEqual(Q.ageMinutes("1d"), 1440)
        XCTAssertEqual(Q.ageMinutes("1w"), 10080)
        XCTAssertNil(Q.ageMinutes("12/05/25"))
        XCTAssertNil(Q.ageMinutes(nil))
    }

    func testPromotionsWantRealEngagementOnARecentPost() {
        XCTAssertNil(Q.promotionGate(.init(likes: 25, replies: 0, ageMinutes: 120)))
        XCTAssertNil(Q.promotionGate(.init(likes: 0, replies: 3, ageMinutes: 120)))
        XCTAssertEqual(Q.promotionGate(.init(likes: 2, replies: 1, ageMinutes: 120)), .low)
        XCTAssertNil(Q.promotionGate(.init(likes: 2, replies: 1, ageMinutes: 20)), "gaining likes in its first hour")
        XCTAssertEqual(Q.promotionGate(.init(likes: 500, replies: 3, ageMinutes: 25 * 60)), .old)
        XCTAssertEqual(Q.promotionGate(.init(likes: 900, replies: 400, ageMinutes: 60)), .crowded)
        XCTAssertNil(Q.promotionGate(.init(likes: nil, replies: nil, ageMinutes: 60)), "numbers not shown: left to the AI")
    }

    func testBaitIsAShortPriceOrLinkAskOrAProductPhotoAskingWhereToBuy() {
        for text in ["Giá bao nhiêu vậy mn", "cho mình xin link với ạ", "ib giá nha", "Em này bn tiền vậy shop", "gia bao nhieu z", "check ib giúp em"] {
            XCTAssertTrue(Q.isBait(text: text, hasMedia: false), text)
        }
        XCTAssertTrue(Q.isBait(text: "Ai biết shop nào bán cái này không", hasMedia: true))
        XCTAssertFalse(Q.isBait(text: "Ai biết shop nào bán cái này không", hasMedia: false))
        for text in ["Mình tham gia nhiều hội nhóm mà chưa thấy ai review nồi chiên",
                     "Mua sắm quần áo mới ở đâu đẹp các bạn",
                     "Tháng này lỡ chốt 7 đơn trên sàn, ví khóc thật sự",
                     "Mình đang muốn mua máy hút bụi cho căn hộ 50m2, nhà có 2 bé mèo rụng lông nhiều, ngân sách tầm 3 triệu, đang phân vân giữa Xiaomi với Deerma, mọi người thấy giá bao nhiêu là hợp lý"] {
            XCTAssertFalse(Q.isBait(text: text, hasMedia: true), text)
        }
    }

    func testTheSameTextFromSeveralAuthorsIsSeeding() {
        let a = post("a", "a", "Có ai biết em váy hoa nhí này mua ở shop nào không ạ")
        let b = post("b", "b", "có ai biết em váy hoa nhí này mua ở shop nào không ạ")
        let c = post("c", "a", "Có ai biết em váy hoa nhí này mua ở shop nào không ạ")
        XCTAssertEqual(Q.repeatedAcrossAuthors([a, b]), ["a", "b"])
        XCTAssertEqual(Q.repeatedAcrossAuthors([a, c]), [])
        XCTAssertEqual(Q.repeatedAcrossAuthors([post("x", "x", "đẹp quá"), post("y", "y", "đẹp quá")]), [])
    }

    func testScreeningDropsFakePostsAuthorsToAvoidAndQuietPostsForPromotions() {
        let now = Date()
        let posts = [
            post("good", "good", "Sắp sinh nhật bạn thân mà chưa biết mua quà gì, tầm 300k thì nên chọn gì"),
            post("low", "low", "Đang phân vân mua nồi chiên không dầu loại nào cho nhà 3 người", likes: 1, replies: 0),
            post("bait", "seller", "giá bao nhiêu vậy ạ"),
            post("bait2", "seller", "Đồ ngủ lụa mặc mát lắm mọi người ơi"),
            post("recent", "recent", "Có nên mua máy lọc không khí cho phòng ngủ nhỏ không ta"),
            post("unknown", "unknown", "Tết này mua gì biếu bố mẹ cho ý nghĩa nhỉ", likes: nil, replies: nil),
        ]
        let memory = ["recent": Q.AuthorMark(commentedAt: now.addingTimeInterval(-60))]
        let promo = Q.screen(posts, promotion: true, memory: memory, now: now)
        XCTAssertEqual(promo.dropped, ["low": .low, "bait": .bait, "bait2": .baitAuthor, "recent": .recentAuthor])
        XCTAssertEqual(promo.baitAuthors, ["seller"])
        XCTAssertTrue(promo.summary.contains("1 bài mồi hỏi giá/xin link"))
        let ordinary = Q.screen(posts, promotion: false, memory: memory, now: now)
        XCTAssertNil(ordinary.dropped["low"], "ordinary replies do not need engagement")
        XCTAssertTrue(Q.Reason.bait.blocksLike)
        XCTAssertFalse(Q.Reason.low.blocksLike)
        XCTAssertNil(Q.authorBlock("recent", memory: memory, now: now.addingTimeInterval(Q.authorCooldown + 1)))
    }

    @MainActor
    func testAuthorMarksAreSharedByEveryPhoneAndExpire() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pf-authors-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try PhoneFarmStore(databaseURL: folder.appendingPathComponent("test.sqlite3"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try store.rememberThreadAuthor("mai", bait: false, serial: "A", at: now)
        try store.rememberThreadAuthor("mai", bait: false, serial: "B", at: now.addingTimeInterval(-500))
        try store.rememberThreadAuthor("seed", bait: true, reason: "bait", serial: "B", at: now)
        let memory = try store.threadAuthorMemory(now: now)
        XCTAssertEqual(memory["mai"], .init(commentedAt: now, baitAt: nil))
        XCTAssertEqual(memory["seed"], .init(commentedAt: nil, baitAt: now))
        XCTAssertEqual(try store.threadAuthorMemory(now: now.addingTimeInterval(Q.baitBlock + 1)), [:])
    }

    func testTheAIGetsTheFeedFactsOfEachPost() throws {
        let candidate = ThreadsReplyAI.Candidate(index: 1, text: "x", canLike: true, canReply: true, author: "mai", ageMinutes: 30, likes: 12, replies: nil)
        let json = String(decoding: try JSONEncoder().encode(candidate), as: UTF8.self)
        XCTAssertTrue(json.contains(#""author":"mai""#) && json.contains(#""likes":12"#) && json.contains(#""ageMinutes":30"#))
        XCTAssertFalse(json.contains("replies"))
    }
}

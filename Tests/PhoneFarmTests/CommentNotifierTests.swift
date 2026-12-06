import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PhoneFarm

/// Each new comment link goes to the "comment-threads" Telegram topic through notify.hoanxu.com.
final class CommentNotifierTests: XCTestCase {
    override func tearDown() {
        StubNotify.reset()
        super.tearDown()
    }

    func testTheMessageNamesTheAccountPhoneProfileLinkAndText() {
        let text = CommentNotifier.message(.init(kind: "Giới thiệu", link: "https://www.threads.com/@hang.hang812/post/DgABC",
                                                 account: "hang.hang812", phone: "S9-02", profile: "Hằng (16)",
                                                 text: "  Bài viết hay quá bạn ơi  "))
        XCTAssertEqual(text, """
        Bình luận mới · Giới thiệu
        @hang.hang812 · máy S9-02 · profile Hằng (16)
        https://www.threads.com/@hang.hang812/post/DgABC

        Bài viết hay quá bạn ơi
        """)
    }

    func testMissingPartsAreLeftOutAndALinkReplyNamesThePostAnswered() {
        let text = CommentNotifier.message(.init(kind: "Trả lời theo link", link: "https://www.threads.com/share/_rR5krTkY",
                                                 account: " ", replyTo: "meta.ai", text: nil))
        XCTAssertEqual(text, """
        Bình luận mới · Trả lời theo link
        Trả lời bài của @meta.ai
        https://www.threads.com/share/_rR5krTkY
        """)
    }

    func testAVeryLongCommentStaysUnderTelegramsLimit() {
        let text = CommentNotifier.message(.init(kind: "Thông thường", link: "https://x", text: String(repeating: "a", count: 9000)))
        XCTAssertLessThanOrEqual(text.count, 4096)
        XCTAssertTrue(text.hasSuffix("…"))
    }

    func testTelegramsWaitIsRead() {
        XCTAssertEqual(CommentNotifier.retryAfter("Too Many Requests: retry after 7"), 7)
        XCTAssertNil(CommentNotifier.retryAfter("Bad Request: chat not found"))
        XCTAssertNil(CommentNotifier.retryAfter(nil))
    }

    func testTheRequestCarriesTheKeyTopicAndText() async throws {
        StubNotify.replies = [(200, #"{"ok":true,"message_id":41,"thread_id":5,"topic":"comment-threads"}"#)]
        let outcome = await CommentNotifier.deliver("Bình luận mới", topic: "comment-threads", key: "k123",
                                                    session: StubNotify.session, delays: [])
        XCTAssertEqual(outcome, .sent(messageID: 41))
        let request = try XCTUnwrap(StubNotify.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url, CommentNotifier.endpoint)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer k123")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: StubNotify.bodies.first ?? Data()) as? [String: String])
        XCTAssertEqual(body, ["text": "Bình luận mới", "topic": "comment-threads"])
    }

    func testABriefTelegramOutageIsRetried() async {
        StubNotify.replies = [(502, #"{"ok":false,"error":"Bad Gateway"}"#), (200, #"{"ok":true,"message_id":7}"#)]
        let outcome = await CommentNotifier.deliver("x", topic: "t", key: "k", session: StubNotify.session,
                                                    delays: [.milliseconds(1), .milliseconds(1)])
        XCTAssertEqual(outcome, .sent(messageID: 7))
        XCTAssertEqual(StubNotify.requests.count, 2)
    }

    func testTooManyRequestsWaitsAndSendsAgain() async {
        StubNotify.replies = [(400, #"{"ok":false,"error":"Too Many Requests: retry after 0"}"#), (200, #"{"ok":true,"message_id":8}"#)]
        let outcome = await CommentNotifier.deliver("x", topic: "t", key: "k", session: StubNotify.session, delays: [.milliseconds(1)])
        XCTAssertEqual(outcome, .sent(messageID: 8))
        XCTAssertEqual(StubNotify.requests.count, 2)
    }

    func testAWrongKeyIsNotRetried() async {
        StubNotify.replies = [(401, #"{"ok":false,"error":"Unauthorized"}"#), (200, #"{"ok":true}"#)]
        let outcome = await CommentNotifier.deliver("x", topic: "t", key: "bad", session: StubNotify.session,
                                                    delays: [.milliseconds(1), .milliseconds(1)])
        XCTAssertEqual(outcome, .failed("HTTP 401 · Unauthorized"))
        XCTAssertEqual(StubNotify.requests.count, 1)
    }

    func testItGivesUpAfterTheLastTry() async {
        StubNotify.replies = Array(repeating: (503, "{}"), count: 5)
        let outcome = await CommentNotifier.deliver("x", topic: "t", key: "k", session: StubNotify.session,
                                                    delays: [.milliseconds(1), .milliseconds(1)])
        XCTAssertEqual(outcome, .failed("HTTP 503"))
        XCTAssertEqual(StubNotify.requests.count, 3)
    }

    /// Sends one real message. Runs only with `PHONE_FARM_NOTIFY_LIVE_PASSWORD` (the app password, which opens
    /// the committed `Resources/notify-key.enc.json`) or `PHONE_FARM_NOTIFY_LIVE_KEY` set;
    /// `PHONE_FARM_NOTIFY_LIVE_TOPIC` sends it somewhere else than comment-threads.
    func testLiveMessageReachesTelegram() async throws {
        let environment = ProcessInfo.processInfo.environment
        var key = environment["PHONE_FARM_NOTIFY_LIVE_KEY"] ?? ""
        if let password = environment["PHONE_FARM_NOTIFY_LIVE_PASSWORD"], !password.isEmpty {
            let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent(CommentNotifier.repositoryPath)
            key = try EncryptedKey.decrypt(Data(contentsOf: file), password: password).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !key.isEmpty else { throw XCTSkip("no live key") }
        let topic = environment["PHONE_FARM_NOTIFY_LIVE_TOPIC"] ?? CommentNotifier.defaultTopic
        let text = CommentNotifier.message(.init(kind: "Thử kết nối (không phải bình luận thật)", link: environment["PHONE_FARM_NOTIFY_LIVE_LINK"] ?? "https://www.threads.com/",
                                                 phone: "Phone Farm test"))
        let outcome = await CommentNotifier.deliver(text, topic: topic, key: key)
        guard case .sent = outcome else { return XCTFail("\(outcome)") }
    }
}

/// Answers notify requests from a list, recording each request and its body.
private final class StubNotify: URLProtocol {
    nonisolated(unsafe) static var replies: [(Int, String)] = []
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var bodies: [Data] = []
    private static let lock = NSLock()

    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubNotify.self]
        return URLSession(configuration: configuration)
    }

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        replies = []; requests = []; bodies = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request)
        Self.bodies.append(request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data())
        let (status, body) = Self.replies.isEmpty ? (500, "{}") : Self.replies.removeFirst()
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open(); defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Sends each new comment's link to the "comment-threads" topic of the Telegram group, through the
/// notify.hoanxu.com worker (noti-tele/TICH-HOP.md). The worker's API key ships encrypted like the AI key
/// (`notify-key.enc.json`, opened with the same app password) and stays in memory; `PHONE_FARM_NOTIFY_KEY`
/// overrides it. Without a key nothing is sent. Sending never blocks or fails a comment round.
@MainActor
enum CommentNotifier {
    nonisolated static let fileName = "notify-key.enc"
    nonisolated static let repositoryPath = "Resources/notify-key.enc.json"
    nonisolated static let endpoint = URL(string: "https://notify.hoanxu.com/send")!
    nonisolated static let defaultTopic = "comment-threads"

    private static var unlocked: String?

    private static var environmentKey: String? {
        let key = ProcessInfo.processInfo.environment["PHONE_FARM_NOTIFY_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return key?.isEmpty == false ? key : nil
    }

    static var topic: String {
        let topic = ProcessInfo.processInfo.environment["PHONE_FARM_NOTIFY_TOPIC"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return topic?.isEmpty == false ? topic! : defaultTopic
    }

    static var key: String? { environmentKey ?? unlocked }

    /// Opens the bundled key with the app password. A missing file or another password only turns sending off.
    static func unlock(password: String) async {
        guard environmentKey == nil, let url = AppResources.url(fileName, ext: "json") else { return }
        do {
            let data = try Data(contentsOf: url)
            let key = try await Task.detached(priority: .utility) { try EncryptedKey.decrypt(data, password: password) }.value
            unlocked = key.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            RunLog.error("Telegram: không mở được khóa gửi thông báo (\(error.localizedDescription))")
        }
    }

    /// The same for a terminal command, which reads the password from standard input and has no run loop yet.
    static func unlockNow(password: String) {
        guard environmentKey == nil, let url = AppResources.url(fileName, ext: "json") else { return }
        do {
            unlocked = try EncryptedKey.decrypt(Data(contentsOf: url), password: password).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            RunLog.error("Telegram: không mở được khóa gửi thông báo (\(error.localizedDescription))")
        }
    }

    struct Comment: Sendable, Equatable {
        /// "Giới thiệu", "Thông thường" or "Trả lời theo link".
        var kind: String
        var link: String
        /// The Threads handle, without "@".
        var account: String? = nil
        var phone: String? = nil
        var profile: String? = nil
        /// The account whose post was answered, for a reply made from a link.
        var replyTo: String? = nil
        var text: String? = nil
    }

    /// Sends in the background. The task is returned so a terminal command can wait for it before it exits.
    @discardableResult
    static func send(_ comment: Comment, serial: String) -> Task<Void, Never>? {
        guard let key else { return nil }
        let text = message(comment), topic = Self.topic
        return Task.detached(priority: .utility) {
            let outcome = await deliver(text, topic: topic, key: key)
            switch outcome {
            case .sent: ROMDebugLog.record(serial, "Telegram: đã gửi link bình luận vào topic \(topic)")
            case .failed(let reason): ROMDebugLog.record(serial, "Telegram: chưa gửi được link bình luận · \(reason)")
            }
            RunLog.info("Telegram notify: \(outcome)")
        }
    }

    /// Any other message (an account that needs verifying…) to its own topic, in the background like `send`.
    @discardableResult
    static func sendAlert(_ text: String, topic: String, serial: String) -> Task<Void, Never>? {
        guard let key else {
            ROMDebugLog.record(serial, "Telegram: chưa có khóa gửi thông báo, không gửi được cảnh báo")
            return nil
        }
        return Task.detached(priority: .utility) {
            let outcome = await deliver(String(text.prefix(4000)), topic: topic, key: key)
            switch outcome {
            case .sent: ROMDebugLog.record(serial, "Telegram: đã gửi cảnh báo vào topic \(topic)")
            case .failed(let reason): ROMDebugLog.record(serial, "Telegram: chưa gửi được cảnh báo · \(reason)")
            }
            RunLog.info("Telegram alert: \(outcome)")
        }
    }

    // MARK: Message

    nonisolated static func message(_ comment: Comment) -> String {
        func clean(_ value: String?) -> String? {
            let value = value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        var lines = ["Bình luận mới · \(comment.kind)"]
        let who = [clean(comment.account).map { "@" + $0 }, clean(comment.phone).map { "máy " + $0 },
                   clean(comment.profile).map { "profile " + $0 }].compactMap { $0 }
        if !who.isEmpty { lines.append(who.joined(separator: " · ")) }
        if let replyTo = clean(comment.replyTo) { lines.append("Trả lời bài của @" + replyTo) }
        lines.append(comment.link)
        if let text = clean(comment.text) {
            lines.append("")
            lines.append(text.count > 1500 ? String(text.prefix(1500)) + "…" : text)
        }
        // Telegram takes at most 4096 characters.
        return String(lines.joined(separator: "\n").prefix(4000))
    }

    // MARK: Delivery

    enum Outcome: Equatable, CustomStringConvertible {
        case sent(messageID: Int?)
        case failed(String)

        var description: String {
            switch self {
            case .sent(let id): return "sent \(id.map(String.init) ?? "-")"
            case .failed(let reason): return "failed: \(reason)"
            }
        }
    }

    private struct Reply: Decodable {
        let ok: Bool
        let message_id: Int?
        let error: String?
    }

    /// Posts the text to `/send` as JSON. Tries again (after each of `delays`) on a network error, a 502/503/504,
    /// or Telegram's "Too Many Requests: retry after N" (after N seconds); any other refusal is final.
    nonisolated static func deliver(_ text: String, topic: String, key: String,
                                    session: URLSession = .shared, endpoint: URL = endpoint,
                                    delays: [Duration] = [.seconds(3), .seconds(10)]) async -> Outcome {
        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let body = try? JSONSerialization.data(withJSONObject: ["text": text, "topic": topic]) else {
            return .failed("không tạo được nội dung")
        }
        request.httpBody = body
        var last = "không rõ"
        var pause: Duration?
        for attempt in 0...delays.count {
            if let pause {
                guard (try? await Task.sleep(for: pause)) != nil else { return .failed("đã dừng") }
            }
            let next = attempt < delays.count ? delays[attempt] : nil
            let status: Int
            let reply: Reply?
            do {
                let (data, response) = try await session.data(for: request)
                status = (response as? HTTPURLResponse)?.statusCode ?? 0
                reply = try? JSONDecoder().decode(Reply.self, from: data)
            } catch {
                last = error.localizedDescription
                pause = next
                continue
            }
            if status == 200, reply?.ok == true { return .sent(messageID: reply?.message_id) }
            last = "HTTP \(status)" + (reply?.error.map { " · " + $0 } ?? "")
            if let wait = retryAfter(reply?.error), next != nil {
                pause = .seconds(min(wait, 60))
            } else if [502, 503, 504].contains(status) {
                pause = next
            } else {
                return .failed(last)
            }
        }
        return .failed(last)
    }

    /// N in Telegram's "Too Many Requests: retry after N".
    nonisolated static func retryAfter(_ error: String?) -> Int? {
        guard let error, let range = error.range(of: #"retry after (\d+)"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return Int(error[range].split(separator: " ").last ?? "")
    }
}

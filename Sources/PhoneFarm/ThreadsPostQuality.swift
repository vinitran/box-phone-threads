import Foundation

/// Screens feed posts before the AI picks one, so accounts stop commenting on fake posts: short price or link asks
/// and "ib" (the usual seeding bait), the same text posted by several authors, authors caught posting bait or
/// commented by one of the farm's accounts in the last 3 days, and, for promotions, posts nobody engages with.
/// Mirrors HoanXu GPM's extension/post-quality.js.
enum ThreadsPostQuality {
    static let minPromotionLikes = 10
    static let minPromotionReplies = 3
    static let maxPostAgeMinutes = 24 * 60
    static let crowdedReplies = 150
    static let freshMinutes = 60
    static let freshMinEngagement = 3
    static let authorCooldown: TimeInterval = 3 * 24 * 60 * 60
    static let baitBlock: TimeInterval = 30 * 24 * 60 * 60

    enum Reason: String {
        case low, old, crowded, bait, seeding, baitAuthor = "bait-author", recentAuthor = "recent-author"

        var title: String {
            switch self {
            case .low: return "ít tương tác"
            case .old: return "bài quá cũ"
            case .crowded: return "quá đông bình luận"
            case .bait: return "bài mồi hỏi giá/xin link"
            case .seeding: return "nội dung trùng giữa nhiều tác giả"
            case .baitAuthor: return "tác giả từng đăng bài mồi"
            case .recentAuthor: return "đã comment tác giả này trong 3 ngày"
            }
        }

        /// Fake posts are not liked either; the others are only kept from comments.
        var blocksLike: Bool { self == .bait || self == .seeding || self == .baitAuthor }
    }

    struct AuthorMark: Equatable {
        var commentedAt: Date?
        var baitAt: Date?
    }

    struct Signals: Equatable {
        var likes: Int?
        var replies: Int?
        var ageMinutes: Int?
    }

    struct Post {
        let key: String
        let author: String
        let text: String
        let hasMedia: Bool
        let signals: Signals
    }

    struct Screened {
        /// Reason per post key; posts without one are kept.
        var dropped: [String: Reason] = [:]
        var baitAuthors: [String] = []
        var summary: String {
            var counts: [Reason: Int] = [:]
            for reason in dropped.values { counts[reason, default: 0] += 1 }
            return counts.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key.rawValue < $1.key.rawValue) }
                .map { "\($0.value) \($0.key.title)" }.joined(separator: ", ")
        }
    }

    /// The post's age from its header label: "now", "45s", "3m", "2h", "1d", "1w" or the Vietnamese words; nil otherwise.
    static func ageMinutes(_ label: String?) -> Int? {
        guard let text = label?.trimmingCharacters(in: .whitespaces).lowercased(), !text.isEmpty else { return nil }
        if ["now", "just now", "vừa xong", "bây giờ"].contains(text) { return 0 }
        let pattern = try? NSRegularExpression(pattern: #"^(\d+)\s*(s|giây|m|phút|h|giờ|d|ngày|w|tuần)$"#)
        let range = NSRange(text.startIndex..., in: text)
        guard let match = pattern?.firstMatch(in: text, range: range),
              let number = Range(match.range(at: 1), in: text), let unitRange = Range(match.range(at: 2), in: text)
        else { return nil }
        let value = Int(text[number]) ?? 0
        switch String(text[unitRange]) {
        case "s", "giây": return 0
        case "m", "phút": return value
        case "h", "giờ": return value * 60
        case "d", "ngày": return value * 24 * 60
        default: return value * 7 * 24 * 60
        }
    }

    /// Why the post is not fit for a promotion, or nil when it is (or when its numbers could not be read).
    static func promotionGate(_ s: Signals) -> Reason? {
        if let age = s.ageMinutes, age > maxPostAgeMinutes { return .old }
        if s.likes == nil && s.replies == nil { return nil }
        let likes = s.likes ?? 0, replies = s.replies ?? 0
        if replies > crowdedReplies { return .crowded }
        if likes >= minPromotionLikes || replies >= minPromotionReplies { return nil }
        if let age = s.ageMinutes, age < freshMinutes, likes + replies >= freshMinEngagement { return nil }
        return .low
    }

    /// Lowercase, without Vietnamese accents.
    static func fold(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "vi_VN"))
            .replacingOccurrences(of: "đ", with: "d").replacingOccurrences(of: "Đ", with: "d").lowercased()
    }

    static func plainWords(_ text: String) -> [String] {
        let folded = fold(text)
            .replacingOccurrences(of: #"https?://\S+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[#@]\S+"#, with: " ", options: .regularExpression)
        return folded.split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) }).map(String.init)
    }

    private static let strong: [String] = [
        #"\bgia bao nhieu\b"#, #"\bbao nhieu tien\b"#, #"\bbn tien\b"#,
        #"(?<!\b(?:tham|quoc|chuyen|an) )\bgia (bn|nhieu|sao|ntn|the nao)\b"#,
        #"\b(xin|check|bao) gia\b"#, #"\bxin (cai |cho )?link\b"#, #"\bcho (minh |em |tui |t )?xin link\b"#,
        #"\blink (dau|mua|sp|shop|o dau)\b"#, #"\bai co link\b"#, #"\bcheck (ib|inbox)\b"#, #"\b(ib|inbox)\b"#,
        #"\bxin (info|ten sp|ten san pham)\b"#,
    ]
    private static let weak: [String] = [
        #"\bmua (o )?dau\b"#, #"\bshop nao\b"#, #"\bten shop\b"#, #"\bai biet (mua|shop|ten|cho|o dau)\b"#,
        #"\b(order|dat) o dau\b"#, #"\b(cho nao|o dau) ban\b"#, #"\bten (sp|san pham)\b"#,
    ]

    private static func matches(_ text: String, _ patterns: [String]) -> Bool {
        patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    /// A short post that only asks the price, a link or "ib", or a product photo asking where to buy it.
    static func isBait(text: String, hasMedia: Bool) -> Bool {
        let words = plainWords(text)
        guard !words.isEmpty else { return false }
        let joined = words.joined(separator: " ")
        if words.count <= 25 && matches(joined, strong) { return true }
        return words.count <= 14 && hasMedia && matches(joined, weak)
    }

    /// Keys of posts whose text another author also posted (4+ words, at least 80% of the words shared).
    static func repeatedAcrossAuthors(_ posts: [Post]) -> Set<String> {
        let items = posts.map { ($0, Set(plainWords($0.text))) }.filter { $0.1.count >= 4 }
        var hit = Set<String>()
        for i in items.indices {
            for j in items.indices where j > i {
                let (a, wa) = items[i], (b, wb) = items[j]
                guard !a.author.isEmpty, a.author != b.author else { continue }
                let shared = wa.intersection(wb).count
                if Double(shared) / Double(wa.count + wb.count - shared) >= 0.8 {
                    hit.insert(a.key)
                    hit.insert(b.key)
                }
            }
        }
        return hit
    }

    static func authorBlock(_ author: String, memory: [String: AuthorMark], now: Date) -> Reason? {
        guard let mark = memory[author] else { return nil }
        if let at = mark.baitAt, now.timeIntervalSince(at) < baitBlock { return .baitAuthor }
        if let at = mark.commentedAt, now.timeIntervalSince(at) < authorCooldown { return .recentAuthor }
        return nil
    }

    static func screen(_ posts: [Post], promotion: Bool, memory: [String: AuthorMark], now: Date = Date()) -> Screened {
        var result = Screened()
        let repeated = repeatedAcrossAuthors(posts)
        var baitAuthors: [String] = []
        for post in posts {
            let reason = (post.author.isEmpty ? nil : authorBlock(post.author, memory: memory, now: now))
                ?? (isBait(text: post.text, hasMedia: post.hasMedia) ? .bait : nil)
                ?? (repeated.contains(post.key) ? .seeding : nil)
                ?? (promotion ? promotionGate(post.signals) : nil)
            guard let reason else { continue }
            result.dropped[post.key] = reason
            if (reason == .bait || reason == .seeding) && !post.author.isEmpty && !baitAuthors.contains(post.author) {
                baitAuthors.append(post.author)
            }
        }
        // Other posts of an author caught posting bait in this same screen are dropped too.
        for post in posts where result.dropped[post.key] == nil && baitAuthors.contains(post.author) {
            result.dropped[post.key] = .baitAuthor
        }
        result.baitAuthors = baitAuthors
        return result
    }
}

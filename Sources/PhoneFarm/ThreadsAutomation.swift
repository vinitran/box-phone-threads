import Foundation
#if canImport(OSLog)
import OSLog
#endif

enum ThreadsAutomation {
    private static let logger = Logger(subsystem: "local.phonefarm.mac", category: "Threads")
    private struct Post: Decodable {
        let stableID: String
        let text: String?
        let engagement: [String: String]
        var author: String?
        var timeLabel: String?
        var mediaTypes: [String]?
        /// Numbers shown beside like/reply ("like": 12), when the reader could see them.
        var counts: [String: Int]?
    }

    private struct Feed: Decodable {
        let requested: Int
        let posts: [Post]
        let stopReason: String
    }

    private struct Action: Encodable {
        let id: String
        let action: String
        let reply: String?
        let stable = true
        let forward: Bool
    }

    private struct ActionResult: Decodable {
        let actionStatus: String
        /// What the phone showed when the action failed (see screenSummary in ThreadsReader).
        var screen: String?
        /// After Post: whether Threads showed its posting notice and how long the phone waited for it.
        var upload: Upload?
        /// After Post with link capture: "copied" when the new comment's link went to the clipboard.
        var link: String?
        /// Which post the link was copied from (page, author, age, positions), for the debug log.
        var linkNote: String?
    }

    private struct Upload: Decodable {
        let postingSeen: Bool
        let postedSeen: Bool
        let stillPosting: Bool
        let waitMilliseconds: Int
        /// Short texts about posting seen on screen meanwhile (to find a notice that was missed).
        var notices: [String]?
        /// Threads said "not posted" / "couldn't post" and never "Posted" afterwards.
        var failedSeen: Bool?
        /// The "Agree to Meta AI terms" sheet showed and was accepted.
        var termsAccepted: Bool?
    }

    private struct ScrollResult: Decodable { let scrolled: Bool }

    struct Result {
        var message: String
        var hasIssue: Bool
        var submitted = false
        var feedReady = false
        /// Post was tapped but Threads did not confirm it, so the round must not be retried.
        var mayHavePosted = false
        /// Threads showed "Posted" after Post, so the upload is done and Threads may close soon after.
        var postConfirmed = false
        /// The posted comment's link, copied from Threads (Share > Link) after "Posted".
        var link: String?
        /// The comment as it was typed.
        var commentText: String?
    }

    private struct Interactions {
        var likes = 0
        var replies = 0
        var warning: String?
        var needsNewPosts = false
        var mayHavePosted = false
        /// The reply text that went out, to recognise our comment when its link is copied.
        var postedText: String?
    }

    @MainActor
    static func run(adb: URL, serial: String, key: String,
                    prepareFeed: Bool = true,
                    kind: ThreadsCommentKind = .promotion, deadline: Date? = nil,
                    ownUsername: String? = nil,
                    progress: @escaping @MainActor @Sendable (DeviceProgress) -> Void) async throws -> Result {
        try ThreadsLoop.checkDeadline(deadline)
        let settings = try PhoneFarmStore.shared.get().threadsSettings().validated(validateImages: kind.photoCount > 0)
        // The first comment of a profile opens Gboard's settings and relaunches Threads, which can reload the feed.
        // Done here, before the feed is read, the post the AI picks is still on screen when the reply is written.
        try await GboardSetup.ensure(adb: adb, serial: serial) { message in progress(DeviceProgress(message: message)) }
        if prepareFeed {
            progress(DeviceProgress(message: "Đang bấm Trang chủ và chờ feed"))
            let refresh: ActionResult = try await read(adb: adb, serial: serial, entry: .threadsRefresh, progress: progress)
            guard refresh.actionStatus == "home_ready" else {
                if refresh.actionStatus == "draft_exists" {
                    return Result(message: "Threads đang có bình luận chưa gửi. Hãy xử lý bản nháp trên điện thoại.", hasIssue: true)
                }
                return Result(message: await feedFailure(refresh, adb: adb, serial: serial), hasIssue: true)
            }
        }
        progress(DeviceProgress(message: "Feed đã sẵn sàng · đang chọn ngẫu nhiên 5–10 bài để đọc"))
        var feed: Feed = try await read(adb: adb, serial: serial, entry: .threadsAutoFeed, progress: progress)
        logger.info("Feed returned \(feed.posts.count) posts, status \(feed.stopReason, privacy: .public)")
        if feed.stopReason == "feed_unavailable" {
            return Result(message: "Không mở được Trang chủ Threads.", hasIssue: true)
        }
        if feed.stopReason == "draft_exists" {
            return Result(message: "Threads đang có bình luận chưa gửi. Hãy xử lý bản nháp trên điện thoại.", hasIssue: true)
        }
        var interactions = try await interact(with: feed, adb: adb, serial: serial, key: key, settings: settings, kind: kind, deadline: deadline, progress: progress)
        for _ in 0..<3 where interactions.needsNewPosts {
            progress(DeviceProgress(message: "Các bài này đã được xử lý · đang lướt tìm bài mới"))
            let scroll: ScrollResult = try await read(adb: adb, serial: serial, entry: .threadsScroll, progress: progress)
            guard scroll.scrolled else { break }
            feed = try await read(adb: adb, serial: serial, entry: .threadsAutoFeed, progress: progress)
            interactions = try await interact(with: feed, adb: adb, serial: serial, key: key, settings: settings, kind: kind, deadline: deadline, progress: progress)
        }
        let scanWarning = feed.posts.count < feed.requested ? "Feed dừng trước số bài đã chọn." : nil
        let summary = "Đã đọc \(feed.posts.count)/\(feed.requested) bài · \(interactions.likes) lượt thích · Đã bấm Đăng \(interactions.replies) lần"
        let warning = interactions.warning ?? scanWarning
        var result = Result(message: summary + (warning.map { " · " + $0 } ?? ""), hasIssue: warning != nil,
                            submitted: interactions.replies > 0)
        result.mayHavePosted = interactions.mayHavePosted
        result.commentText = interactions.postedText
        if result.submitted {
            progress(DeviceProgress(message: "Đã bấm Đăng · đang về Trang chủ và làm mới"))
            do {
                // The new comment's link is copied right after "Posted"; the clipboard is read before and after,
                // so a link left there earlier is never taken for this comment's.
                let before = await clipboardLink(adb: adb, serial: serial)
                let options = AfterPostOptions(author: ownUsername ?? "", snippet: AfterPostOptions.snippet(interactions.postedText ?? ""))
                let home: ActionResult = try await read(adb: adb, serial: serial, entry: .threadsHomeAfterPost,
                                                        payload: JSONEncoder().encode(options), progress: progress)
                let copied = home.link == "copied" ? await clipboardLink(adb: adb, serial: serial) : nil
                if let link = copied, link != before {
                    if let owner = linkAccount(link), let own = ownUsername, owner.lowercased() != own.lowercased() {
                        // Share on a reply that never uploaded copies the post it answers: not this comment's link.
                        ROMDebugLog.record(serial, "Threads: link chép được là bài của @\(owner), không phải của @\(own) · không lưu · \(home.linkNote ?? "-")")
                        result.message += " · Link chép được không phải bình luận của tài khoản này, có thể bình luận chưa đăng lên được."
                        result.hasIssue = true
                    } else {
                        result.link = link
                        logger.info("Comment link: \(link, privacy: .public)")
                        ROMDebugLog.record(serial, "Threads: đã chép link bình luận · \(home.linkNote ?? "-")")
                        do { try PhoneFarmStore.shared.get().setLatestCommentURL(serial: serial, url: link) }
                        catch { logger.error("Could not save the comment link") }
                    }
                } else if home.link == "upload_failed" {
                    ROMDebugLog.record(serial, "Threads: bình luận hiện \"failed to upload\" (chưa đăng lên được)")
                    result.message += " · Threads báo bình luận chưa tải lên được (failed to upload)."
                    result.hasIssue = true
                } else if let status = home.link, !status.isEmpty {
                    logger.info("Comment link not copied: \(status, privacy: .public)")
                    ROMDebugLog.record(serial, "Threads: chưa lấy được link bình luận (\(status))" + (ownUsername == nil ? " · chưa biết tên tài khoản" : "")
                                       + " · \(home.linkNote ?? "-")")
                }
                result.postConfirmed = home.upload?.postedSeen ?? false
                if let upload = home.upload {
                    logger.info("After post: waited \(upload.waitMilliseconds) ms, posting seen \(upload.postingSeen), posted seen \(upload.postedSeen), still posting \(upload.stillPosting), failed \(upload.failedSeen ?? false), Meta AI terms accepted \(upload.termsAccepted ?? false), seen: \((upload.notices ?? []).joined(separator: " | "), privacy: .public)")
                }
                result.feedReady = home.actionStatus == "home_ready"
                if !result.feedReady {
                    let kept = result
                    result = Result(message: summary + " · Chưa về được Trang chủ sau khi bấm Đăng.", hasIssue: true, submitted: true)
                    result.postConfirmed = kept.postConfirmed
                    // The link was copied before the way Home failed: still this comment's.
                    result.link = kept.link
                    result.commentText = kept.commentText
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                result = Result(message: summary + " · " + error.localizedDescription, hasIssue: true, submitted: true)
            }
        }
        return result
    }

    /// What the phone does right after Post: copy the new comment's link, found by its author or text.
    struct AfterPostOptions: Encodable {
        let captureLink = true
        let author: String
        let snippet: String

        /// The last words of a reply (Gboard rarely changes them), to tell it from the account's other replies.
        static func snippet(_ text: String) -> String {
            let words = text.split(separator: " ").suffix(3).joined(separator: " ")
            return String(words.suffix(24))
        }
    }

    /// The account a copied link names ("https://www.threads.com/@name/post/…"); nil for a short "/share/…" link,
    /// which does not say.
    static func linkAccount(_ link: String) -> String? {
        guard let url = URL(string: link), let first = url.pathComponents.dropFirst().first, first.hasPrefix("@"), first.count > 1 else { return nil }
        return String(first.dropFirst())
    }

    /// The handle in a stored account label such as "@maitrangg.27 · Mai Trang".
    static func handle(fromLabel label: String) -> String? {
        let first = label.components(separatedBy: " · ").first?.trimmingCharacters(in: .whitespaces) ?? ""
        let handle = first.hasPrefix("@") ? String(first.dropFirst()) : first
        return handle.range(of: #"^[A-Za-z0-9._]{1,30}$"#, options: .regularExpression) != nil ? handle : nil
    }

    /// The Threads link on the clipboard of the phone's current Android user, or nil. Android 10 lets the
    /// ADB shell user read it (`service call clipboard 3` is getPrimaryClip there).
    static func clipboardLink(adb: URL, serial: String) async -> String? {
        var user = ((try? ROMRuntime.shared.session(serial)) ?? nil)?.userID
        if user == nil, let current = try? RunningCommand(adb, arguments: ["-s", serial, "shell", "am", "get-current-user"]) {
            user = Int(await current.result(timeout: 8).output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard let user, let command = try? RunningCommand(adb, arguments: ["-s", serial, "shell", "service", "call", "clipboard", "3",
                                                                           "s16", "com.android.shell", "i32", String(user)]) else { return nil }
        return threadsLink(inClipboardParcel: await command.result(timeout: 10).output)
    }

    /// Decodes `service call` output (32-bit words of a Parcel, UTF-16 strings) and finds a Threads link in it.
    static func threadsLink(inClipboardParcel output: String) -> String? {
        var bytes: [UInt8] = []
        for line in output.split(whereSeparator: \.isNewline) {
            guard let colon = line.range(of: ": ") else { continue }
            let words = line[colon.upperBound...].prefix { $0 != "'" }
            for word in words.split(separator: " ") where word.count == 8 {
                guard let value = UInt32(word, radix: 16) else { continue }
                withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
            }
        }
        var units: [UInt16] = []
        var index = 0
        while index + 1 < bytes.count {
            units.append(UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8)
            index += 2
        }
        let text = String(decoding: units, as: UTF16.self)
        guard let range = text.range(of: #"https://(www\.)?threads\.(com|net)/[A-Za-z0-9/@._?=&%+-]+"#, options: .regularExpression) else { return nil }
        return String(text[range])
    }

    /// While browsing between comments: the chance to like a newly seen post once enough time has
    /// passed since the last like, and that gap in seconds. About 20–30 likes an hour.
    static let browseLikeChance = 0.3
    static let browseLikeGapSeconds = 60...180

    struct BrowsePass {
        var seen = 0
        var likes = 0
        /// How long the next pass must still wait before it may like a post.
        var nextLikeIn: TimeInterval = 0
        /// Why the pass stopped before its time was up.
        var issue: String?
    }

    struct BrowseProgress: Sendable {
        let step: String
        let seen: Int
        let likes: Int
    }

    struct BrowseError: LocalizedError { let errorDescription: String? }

    /// The Threads account signed in on the phone's current Android user.
    struct ThreadsAccount: Sendable, Equatable {
        let username: String
        let fullName: String?
        /// How the profile label shows it, e.g. "@maitrangg.27 · Mai Trang".
        var label: String { "@" + username + (fullName.map { " · " + $0 } ?? "") }
    }

    private struct AccountResult: Decodable {
        let actionStatus: String
        var username: String?
        var fullName: String?
    }

    /// Opens the Profile tab, reads the handle under the name and the display name, and goes back Home.
    @MainActor
    static func readAccount(adb: URL, serial: String) async throws -> ThreadsAccount {
        let output = try await AndroidAccessibility.read(adb: adb, serial: serial, entry: .threadsUsername, timeout: 40)
        try Task.checkCancellation()
        guard output.status == 0, let line = output.output.split(whereSeparator: \.isNewline).last,
              let result = try? JSONDecoder().decode(AccountResult.self, from: Data(line.utf8)) else {
            throw DiagnosticLog.adbFailure("đọc username Threads", serial: serial, result: output, timeout: 40)
        }
        guard result.actionStatus == "username_read", let username = result.username, !username.isEmpty else {
            throw BrowseError(errorDescription: "Chưa đọc được username trên trang cá nhân Threads (\(result.actionStatus)).")
        }
        let name = result.fullName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ThreadsAccount(username: username, fullName: name?.isEmpty == false ? name : nil)
    }

    private struct BrowseRequest: Encodable {
        let seconds: Int
        let likeDelay: Int
        let likeChance: Double
        let likeGapMin: Int
        let likeGapMax: Int
    }

    private struct BrowseResult: Decodable {
        let actionStatus: String
        var stopReason: String?
        var seen: Int?
        var likes: Int?
        var nextLikeIn: Int?
    }

    /// Scrolls the Home feed for about `seconds`: starts from the newest posts at the top, reads
    /// each screen and likes an occasional post. Used to fill the waits between comments.
    @MainActor
    static func browse(adb: URL, serial: String, seconds: Int, likeDelay: TimeInterval,
                       progress: @escaping @MainActor @Sendable (BrowseProgress) -> Void) async throws -> BrowsePass {
        let request = BrowseRequest(seconds: seconds, likeDelay: Int(max(0, likeDelay) * 1000), likeChance: browseLikeChance,
                                    likeGapMin: browseLikeGapSeconds.lowerBound, likeGapMax: browseLikeGapSeconds.upperBound)
        // The pass begins with a feed refresh (up to 30 seconds) and can end in the middle of a like.
        let timeout = seconds + 90
        let output = try await AndroidAccessibility.read(adb: adb, serial: serial, entry: .threadsBrowse,
                                                         timeout: timeout, payload: JSONEncoder().encode(request)) { update in
            let step: String
            switch update.stage {
            case "browse_refreshing": step = "Đang về Trang chủ xem bài mới"
            case "browse_liking": step = "Đang thả tim"
            case "browsing": step = "Đang lướt feed"
            default: return
            }
            await progress(BrowseProgress(step: step, seen: update.completed ?? 0, likes: update.total ?? 0))
        }
        try Task.checkCancellation()
        guard output.status == 0, let line = output.output.split(whereSeparator: \.isNewline).last,
              let result = try? JSONDecoder().decode(BrowseResult.self, from: Data(line.utf8)) else {
            throw DiagnosticLog.adbFailure("lướt feed", serial: serial, result: output, timeout: timeout)
        }
        guard result.actionStatus == "browsed" else {
            let reason = switch result.actionStatus {
            case "draft_exists": "Threads đang có bình luận chưa gửi"
            case "refresh_timeout": "feed chưa tải xong sau 30 giây"
            default: "không thấy feed Trang chủ (\(result.actionStatus))"
            }
            throw BrowseError(errorDescription: reason)
        }
        var pass = BrowsePass(seen: result.seen ?? 0, likes: result.likes ?? 0,
                              nextLikeIn: TimeInterval(result.nextLikeIn ?? 0) / 1000)
        logger.info("Browsed \(pass.seen) posts, \(pass.likes) likes, stop \(result.stopReason ?? "?", privacy: .public)")
        switch result.stopReason {
        case "time_up", "cancelled", nil: break
        case "feed_lost": pass.issue = "Threads rời khỏi feed trong lúc lướt"
        case "scroll_unavailable": pass.issue = "không vuốt được feed"
        case let reason?: pass.issue = "feed dừng giữa chừng (\(reason))"
        }
        return pass
    }

    @MainActor
    private static func interact(with feed: Feed, adb: URL, serial: String, key: String,
                                 settings: ThreadsSettings, kind: ThreadsCommentKind, deadline: Date?,
                                 progress: @escaping @MainActor @Sendable (DeviceProgress) -> Void) async throws -> Interactions {
        var interactions = Interactions()
        let storage = try PhoneFarmStore.shared.get()
        let attempted = try storage.attemptedReplies(serial: serial)
        let counts = Dictionary(grouping: feed.posts, by: \.stableID)
        let readable = feed.posts.filter { post in
            guard counts[post.stableID]?.count == 1, let text = post.text, !text.isEmpty else { return false }
            return ThreadsReplyAI.isVietnamese(text)
        }
        // Threads shows no number for 0, so once this feed shows any count, a missing one means 0.
        let countsShown = feed.posts.contains { $0.counts?["like"] != nil || $0.counts?["reply"] != nil }
        let signals = { (post: Post) in
            ThreadsPostQuality.Signals(likes: countsShown ? post.counts?["like"] ?? 0 : nil,
                                       replies: countsShown ? post.counts?["reply"] ?? 0 : nil,
                                       ageMinutes: ThreadsPostQuality.ageMinutes(post.timeLabel))
        }
        // Screen before the AI: bait and seeding posts, authors to avoid and, for promotions, posts nobody engages with.
        let screened = ThreadsPostQuality.screen(readable.map { post in
            ThreadsPostQuality.Post(key: post.stableID, author: post.author ?? "", text: post.text ?? "",
                                    hasMedia: !(post.mediaTypes ?? []).isEmpty, signals: signals(post))
        }, promotion: kind == .promotion, memory: (try? storage.threadAuthorMemory()) ?? [:])
        for author in screened.baitAuthors {
            try? storage.rememberThreadAuthor(author, bait: true, reason: "bait", serial: serial)
        }
        if !screened.dropped.isEmpty {
            logger.info("Screened out \(screened.dropped.count) of \(readable.count) posts: \(screened.summary, privacy: .public)")
            progress(DeviceProgress(message: "Lọc trước AI: bỏ \(screened.dropped.count)/\(readable.count) bài (\(screened.summary))"))
        }
        let candidates = feed.posts.enumerated().compactMap { index, post -> ThreadsReplyAI.Candidate? in
            guard counts[post.stableID]?.count == 1, let text = post.text, !text.isEmpty,
                  ThreadsReplyAI.isVietnamese(text) else { return nil }
            let dropped = screened.dropped[post.stableID]
            let label = post.engagement["like"]?.lowercased() ?? ""
            let canLike = (label.hasPrefix("like") || label.hasPrefix("thích")) && dropped?.blocksLike != true
            let canReply = post.engagement["reply"] != nil && !attempted.contains(post.stableID) && dropped == nil
            guard canLike || canReply else { return nil }
            let facts = signals(post)
            return .init(index: index + 1, text: text, canLike: canLike, canReply: canReply,
                         author: post.author, ageMinutes: facts.ageMinutes, likes: facts.likes, replies: facts.replies)
        }
        guard candidates.contains(where: \.canReply) else {
            interactions.warning = screened.dropped.isEmpty
                ? "Chưa có bài tiếng Việt mới đủ nội dung để bình luận."
                : "Chưa có bài phù hợp sau khi lọc: \(screened.summary)."
            interactions.needsNewPosts = true
            return interactions
        }
        try ThreadsLoop.checkDeadline(deadline)
        progress(DeviceProgress(message: kind == .promotion ? "AI đang soạn bình luận giới thiệu" : "AI đang soạn trả lời thông thường · không quảng bá"))
        // Mỗi tài khoản (máy + profile ROM) một giọng riêng; 5 bình luận cùng loại gần nhất giúp AI tránh lặp câu chữ.
        let profileID = (try? ROMRuntime.shared.session(serial)?.profileID) ?? ""
        let style = ThreadsCommentStyle.Context(seed: serial + ":" + profileID,
                                                recent: (try? storage.recentCommentTexts(serial: serial, profileID: profileID, kind: kind)) ?? [])
        let decision = try await ThreadsReplyAI.choose(from: candidates, key: key, settings: settings, kind: kind, style: style, deadline: deadline) { message in
            await progress(DeviceProgress(message: message))
        }
        try ThreadsLoop.checkDeadline(deadline)
        let allowed = Dictionary(uniqueKeysWithValues: candidates.map { ($0.index, $0) })
        let reply = decision.reply
        guard allowed[reply.index]?.canReply == true else {
            interactions.warning = "AI chưa trả về đúng bài để bình luận."
            return interactions
        }
        let likes = [decision.like].compactMap { $0 }.filter {
            $0 != reply.index && allowed[$0]?.canLike == true
        }
        logger.info("Selected \(likes.count) likes, reply selected: true")
        var position = feed.posts.count
        for index in likes {
            try ThreadsLoop.checkDeadline(deadline)
            progress(DeviceProgress(message: "Đang tìm bài \(index)/\(feed.posts.count) để thả tim"))
            let action = Action(id: feed.posts[index - 1].stableID, action: "like", reply: nil, forward: index > position)
            let status = try await perform(action, adb: adb, serial: serial, progress: progress)
            logger.info("Like result: \(status, privacy: .public)")
            if status == "liked" || status == "already_liked" {
                position = index
                if status == "liked" { interactions.likes += 1 }
            } else {
                interactions.warning = "Threads chưa xác nhận lượt thích."
            }
        }
        let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.unicodeScalars.count <= 500,
              kind.allows(text),
              text.range(of: #"(?i)https?://|www\.|@"#, options: .regularExpression) == nil else {
            interactions.warning = "Nội dung AI trả về chưa hợp lệ để đăng."
            return interactions
        }
        _ = try Telex.keys(for: text)
        let id = feed.posts[reply.index - 1].stableID
        progress(DeviceProgress(message: "Đã chọn bài \(reply.index)/\(feed.posts.count) · \(kind.title)"))
        try ThreadsLoop.checkDeadline(deadline)
        // Reserve before sending so an interrupted ADB call cannot cause a duplicate.
        guard try storage.reserveReply(serial: serial, postID: id) else {
            interactions.warning = "Bài này đã có lượt bình luận được ghi nhận."
            return interactions
        }
        try? storage.saveCommentText(serial: serial, profileID: profileID, kind: kind, text: text)
        let status = try await ThreadsComment.send(adb: adb, serial: serial, id: id, text: text,
                                                   stable: true, forward: reply.index > position, kind: kind, deadline: deadline, progress: progress)
        logger.info("Reply result: \(status, privacy: .public)")
        if status == "reply_submitted" || status == "post_unconfirmed", let author = feed.posts[reply.index - 1].author {
            // No account of the farm comments this author again for 3 days.
            try? storage.rememberThreadAuthor(author, bait: false, serial: serial)
        }
        switch status {
        case "reply_submitted":
            interactions.replies += 1
            interactions.postedText = text
        case "draft_exists":
            interactions.warning = "Bài đã chọn đang có bình luận chưa gửi."
        case "draft_failed":
            interactions.warning = "Chưa đăng được. Kiểm tra nội dung trong ô bình luận trên điện thoại."
        case "post_unconfirmed":
            interactions.mayHavePosted = true
            interactions.warning = "Đã bấm Đăng nhưng Threads chuyển sang màn hình khác. Kiểm tra bình luận trên điện thoại."
        case "not_found":
            interactions.warning = "Chưa tìm lại được bài đã chọn trong feed."
        case "ambiguous", "target_changed":
            interactions.warning = "Đã thấy bài nhưng chưa xác minh được tác giả và nội dung ở màn hình trả lời."
        case "composer_unavailable", "control_unavailable":
            interactions.warning = "Đã thấy bài nhưng chưa mở được ô bình luận."
        case "feed_unavailable":
            interactions.warning = "Chưa trở về được feed để tìm bài bình luận."
        case "invalid_reply":
            interactions.warning = "Nội dung bình luận không hợp lệ."
        case "photos_failed", "photos_changed":
            interactions.warning = kind == .promotion
                ? "Chưa xác nhận đủ ba ảnh đúng thứ tự. Bình luận chưa được đăng."
                : "Ô trả lời có ảnh ngoài dự kiến. Chưa đăng bình luận thông thường."
        case "permission_required":
            interactions.warning = "Threads cần quyền truy cập ảnh trên điện thoại. Bình luận chưa được đăng."
        case "gallery_unavailable":
            interactions.warning = "Chưa mở được thư viện ảnh. Nội dung còn trong bản nháp, chưa đăng bình luận."
        default:
            interactions.warning = "Threads chưa xác nhận bình luận."
        }
        let unsent = ["draft_exists", "not_found", "ambiguous", "target_changed",
                      "control_unavailable", "composer_unavailable", "feed_unavailable", "invalid_reply"]
        if unsent.contains(status) {
            try storage.releaseReply(serial: serial, postID: id)
        }
        return interactions
    }

    private static func perform(_ action: Action, adb: URL, serial: String,
                                progress: @escaping @MainActor @Sendable (DeviceProgress) -> Void) async throws -> String {
        let result: ActionResult = try await read(adb: adb, serial: serial, entry: .threadsAction,
                                                 payload: JSONEncoder().encode(action), progress: progress)
        return result.actionStatus
    }

    /// Says why the feed did not load, checks whether the phone still reaches the internet
    /// through its proxy, and logs what was on screen.
    private static func feedFailure(_ refresh: ActionResult, adb: URL, serial: String) async -> String {
        let reason = switch refresh.actionStatus {
        case "feed_unavailable": "Không thấy feed Trang chủ trên màn hình Threads"
        case "refresh_timeout": "Feed Threads vẫn chưa tải xong sau 30 giây"
        case "refresh_failed": "Không vuốt được feed Threads"
        default: "Feed chưa tải xong sau khi làm mới (\(refresh.actionStatus))"
        }
        let ip = await USBTether.publicIP(adb: adb, serial: serial)
        let network = ip == nil
            ? "Điện thoại không ra được internet qua proxy, app sẽ nối lại mạng trước khi thử lại."
            : "Mạng qua proxy vẫn hoạt động."
        DiagnosticLog.record("Feed lỗi", reason: "\(reason) (\(refresh.actionStatus)). " + (ip.map { "IP qua proxy: \($0)" } ?? "Không ra được internet qua proxy"),
                             raw: refresh.screen ?? "(điện thoại không gửi ảnh chụp màn hình)", serial: serial)
        return reason + ". " + network
    }

    private static func read<Result: Decodable>(
        adb: URL, serial: String, entry: AndroidAccessibility.Entry, payload: Data? = nil,
        progress: @escaping @MainActor @Sendable (DeviceProgress) -> Void
    ) async throws -> Result {
        try Task.checkCancellation()
        let timeout: Int
        switch entry {
        case .threadsRefresh: timeout = 60
        // Up to a minute for Threads to finish posting, the feed refresh, then 10–15 s on Home.
        case .threadsHomeAfterPost: timeout = 150
        case .threadsAutoFeed: timeout = 180
        case .threadsAction: timeout = 120
        default: timeout = 20
        }
        let output = try await AndroidAccessibility.read(adb: adb, serial: serial, entry: entry,
                                                         timeout: timeout, payload: payload) { update in
            await progress(update.deviceProgress)
        }
        guard output.status == 0, let line = output.output.split(whereSeparator: \.isNewline).last else {
            // Was "The file couldn't be opened.", which hid an adb session lost with the USB link (exit 255).
            throw DiagnosticLog.adbFailure("thao tác Threads (\(entry.rawValue))", serial: serial, result: output, timeout: timeout)
        }
        return try JSONDecoder().decode(Result.self, from: Data(line.utf8))
    }
}

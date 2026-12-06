import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(OSLog)
import OSLog
#endif

enum ThreadsComment {
    private static let logger = Logger(subsystem: "local.phonefarm.mac", category: "Threads")
    private struct Request: Encodable {
        let id: String
        let action: String
        let reply: String
        let stable: Bool
        let forward: Bool
    }

    private struct Submission: Encodable {
        let action = "submit_reply"
        let target: String
        let author: String
        let reply: String
        let photoCount: Int
        let composer: String
        let deadline: Double?
    }

    private struct AttachmentRequest: Encodable {
        let action: String
        let target: String
        let author: String
        let reply: String
        let composer: String
        let postID: String
        let photos: ThreadsAttachments.Batch
    }

    // MARK: Replying to a link

    /// A Threads post link: the author's handle and the post code. A /share/ short link redirects to one.
    struct PostLink: Sendable, Equatable {
        let author: String
        let code: String
        var url: String { "https://www.threads.com/@\(author)/post/\(code)" }
        /// The post code is the media ID in base 64 (Instagram's shortcode alphabet). Nil if it does not fit.
        var mediaID: UInt64? {
            let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
            var id: UInt64 = 0
            for character in code {
                guard let digit = alphabet.firstIndex(of: character) else { return nil }
                let (shifted, overflow) = id.multipliedReportingOverflow(by: 64)
                guard !overflow else { return nil }
                id = shifted + UInt64(digit)
            }
            return id
        }
        /// Opens the post's own page in Threads; the https link alone only brings the app forward.
        var appURL: String { mediaID.map { "barcelona://media?id=\($0)" } ?? url }

        init(author: String, code: String) { self.author = author; self.code = code }

        init?(_ url: URL) {
            guard let host = url.host?.lowercased(), host.hasSuffix("threads.com") || host.hasSuffix("threads.net") else { return nil }
            let parts = url.path.split(separator: "/").map(String.init)
            guard parts.count >= 3, parts[0].hasPrefix("@"), parts[1] == "post" else { return nil }
            let author = String(parts[0].dropFirst())
            guard author.range(of: #"^[A-Za-z0-9._]{1,30}$"#, options: .regularExpression) != nil,
                  parts[2].range(of: #"^[A-Za-z0-9_-]{5,40}$"#, options: .regularExpression) != nil else { return nil }
            self.author = author
            code = parts[2]
        }

        /// The post a link points to, following a /share/ link's redirect.
        static func resolve(_ text: String) async throws -> PostLink {
            guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let host = url.host?.lowercased(), host.hasSuffix("threads.com") || host.hasSuffix("threads.net") else {
                throw LinkError.invalid
            }
            if let link = PostLink(url) { return link }
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.setValue("Mozilla/5.0 (Linux; Android 10)", forHTTPHeaderField: "User-Agent")
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let final = response.url, let link = PostLink(final) else { throw LinkError.unresolved }
            return link
        }
    }

    enum LinkError: LocalizedError {
        case invalid, unresolved, emptyReply
        var errorDescription: String? {
            switch self {
            case .invalid: return "Link không phải link bài Threads (threads.com/@tên/post/… hoặc threads.com/share/…)."
            case .unresolved: return "Chưa mở được link rút gọn Threads thành link bài."
            case .emptyReply: return "Nội dung trả lời trống hoặc dài quá 500 ký tự."
            }
        }
    }

    struct LinkReply: Sendable {
        let status: String
        let target: PostLink
        var link: String?
        var message: String
    }

    private struct ClearReplyRequest: Encodable { let action = "clear_reply" }
    private struct DiscardDraftRequest: Encodable { let action = "discard_draft" }

    private struct LinkTargetRequest: Encodable {
        let action = "link_target"
        let author: String
    }

    private struct AfterPost: Decodable {
        let actionStatus: String
        var link: String?
    }

    /// The reply text the keyboard can type: tags ("@meta.ai") stay, every other word gets the comment
    /// rules (numbers spelled out, "?" and "!" become periods, untypable characters dropped).
    static func linkReplyText(_ text: String) -> String {
        let words = text.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
        let typed = words.map { Telex.mentionHandle($0) != nil ? $0 : Telex.typable($0) }.filter { !$0.isEmpty }
        return ThreadsCommentText.prepared(typed.joined(separator: " "))
    }

    /// Opens the post or reply a Threads link points to and replies to it: tags such as "@meta.ai" are picked
    /// from Threads' suggestions, the rest is typed like any comment. Waits for "Posted", then copies the new
    /// reply's link. `ownUsername` (when known) recognises our reply on its page.
    @MainActor
    static func replyToLink(adb: URL, serial: String, link text: String, reply: String, ownUsername: String?,
                            progress: @escaping @MainActor @Sendable (DeviceProgress) -> Void) async throws -> LinkReply {
        let target = try await PostLink.resolve(text)
        let body = linkReplyText(reply)
        guard !body.isEmpty, body.unicodeScalars.count <= 500 else { throw LinkError.emptyReply }
        try await GboardSetup.ensure(adb: adb, serial: serial) { message in progress(DeviceProgress(message: message)) }
        progress(DeviceProgress(message: "Đang mở \(target.url)"))
        let user = ((try? ROMRuntime.shared.session(serial)) ?? nil)?.userID
        // Quoted for the phone's shell ("?" in the deep link).
        let open = try RunningCommand(adb, arguments: ["-s", serial, "shell", "am", "start", "-W", "--user", user.map(String.init) ?? "current",
                                                       "-a", "android.intent.action.VIEW", "-c", "android.intent.category.BROWSABLE",
                                                       "-n", "com.instagram.barcelona/.url.BarcelonaUrlHandlerActivity", "-d", "'" + target.appURL + "'"])
        let opened = await open.result(timeout: 25)
        guard opened.status == 0 else { throw DiagnosticLog.adbFailure("mở link Threads", serial: serial, result: opened, timeout: 25) }
        progress(DeviceProgress(message: "Đang tìm bài của @\(target.author)"))
        let prepared = try await perform(LinkTargetRequest(author: target.author), adb: adb, serial: serial, progress: progress)
        guard prepared.actionStatus == "reply_ready", let replyTarget = prepared.target, let author = prepared.author else {
            return LinkReply(status: prepared.actionStatus, target: target, message: "Chưa mở được ô trả lời cho bài này (\(prepared.actionStatus)).")
        }
        progress(DeviceProgress(message: "Đang đọc vị trí phím Gboard"))
        let typing = TelexTyping(adb: adb, serial: serial)
        do {
            let context = try await typing.prepare(for: body.contains("\n") ? [KeyboardLayout.enter] : [])
            try await typing.typeText(body, context: context, pauseMilliseconds: 140...260, requireEmpty: true) { done, total in
                progress(DeviceProgress(message: "Đang gõ · \(done)/\(total) phím", completed: done, total: total))
            }
        } catch {
            // Never leave a half-typed reply behind as a draft.
            _ = try? await perform(ClearReplyRequest(), adb: adb, serial: serial, progress: progress)
            throw error
        }
        let submitted = try await perform(Submission(target: replyTarget, author: author, reply: body, photoCount: 0,
                                                     composer: prepared.composer ?? "inline", deadline: nil),
                                          adb: adb, serial: serial, progress: progress)
        guard submitted.actionStatus == "reply_submitted" else {
            return LinkReply(status: submitted.actionStatus, target: target, message: "Chưa đăng được trả lời (\(submitted.actionStatus)).")
        }
        do { try PhoneFarmStore.shared.get().recordComment(serial: serial) }
        catch { logger.error("Could not record submitted comment") }
        progress(DeviceProgress(message: "Đã bấm Đăng · chờ Threads báo Posted rồi lấy link"))
        let before = await ThreadsAutomation.clipboardLink(adb: adb, serial: serial)
        let options = ThreadsAutomation.AfterPostOptions(author: ownUsername ?? "", snippet: ThreadsAutomation.AfterPostOptions.snippet(body))
        let output = try await AndroidAccessibility.read(adb: adb, serial: serial, entry: .threadsHomeAfterPost, timeout: 200,
                                                          payload: JSONEncoder().encode(options)) { update in await progress(update.deviceProgress) }
        let after = output.output.split(whereSeparator: \.isNewline).last
            .flatMap { try? JSONDecoder().decode(AfterPost.self, from: Data($0.utf8)) }
        var result = LinkReply(status: "reply_submitted", target: target, message: "Đã đăng trả lời cho @\(target.author)")
        if after?.link == "copied", let link = await ThreadsAutomation.clipboardLink(adb: adb, serial: serial), link != before {
            result.link = link
            result.message += " · link: " + link
            do { try PhoneFarmStore.shared.get().setLatestCommentURL(serial: serial, url: link) }
            catch { logger.error("Could not save the comment link") }
        } else {
            result.message += " · chưa lấy được link (\(after?.link ?? after?.actionStatus ?? "không rõ"))"
        }
        return result
    }

    private struct Response: Decodable {
        let actionStatus: String
        let target: String?
        let author: String?
        let composer: String?
        let postID: String?
        let phase: String?
        let reason: String?
        /// What the phone showed when an action failed (see screenSummary in ThreadsReader).
        var screen: String?
    }

    @MainActor
    static func send(
        adb: URL, serial: String, id: String, text: String,
        stable: Bool = false, forward: Bool = false,
        kind: ThreadsCommentKind = .promotion, deadline: Date? = nil,
        progress: @escaping @MainActor @Sendable (DeviceProgress) -> Void
    ) async throws -> String {
        let text = ThreadsCommentText.prepared(text)
        guard !text.isEmpty else { return "invalid_reply" }
        let keys = try Telex.keys(for: text)
        try ThreadsLoop.checkDeadline(deadline)
        guard kind.allows(text) else { return "invalid_reply" }
        try await GboardSetup.ensure(adb: adb, serial: serial) { message in progress(DeviceProgress(message: message)) }
        try await ThreadsAttachments.cleanupSubmitted(adb: adb, serial: serial)
        let batch: ThreadsAttachments.Batch?
        if kind.photoCount > 0 {
            // Without photo access Android asks inside Threads' gallery, after the picker already looks open, and the
            // comment ends as "photos_changed". A profile not activated through the app (or by an older version) lacks it.
            await MediaPermissions.grant(adb: adb, serial: serial, user: nil)
            let settings = try PhoneFarmStore.shared.get().threadsSettings().validated()
            batch = try await ThreadsAttachments.prepare(adb: adb, serial: serial, images: settings.pickImages(), progress: progress)
        } else { batch = nil }
        do { try ThreadsLoop.checkDeadline(deadline) }
        catch {
            if let batch { _ = await Task.detached { await ThreadsAttachments.remove(batch, adb: adb, serial: serial) }.value }
            throw error
        }
        progress(DeviceProgress(message: "Đang tìm bài để bình luận"))
        let request = Request(id: id, action: "reply",
                              reply: text, stable: stable, forward: forward)
        var prepared = try await perform(request, adb: adb, serial: serial, progress: progress)
        if prepared.actionStatus == "draft_exists" {
            // A failed attempt on this post left its text and photos behind: drop that draft and open the post again.
            progress(DeviceProgress(message: "Bài đang có bản nháp cũ chưa gửi · đang bỏ bản nháp"))
            let discarded = try await perform(DiscardDraftRequest(), adb: adb, serial: serial, progress: progress)
            if discarded.actionStatus == "draft_discarded" {
                prepared = try await perform(request, adb: adb, serial: serial, progress: progress)
            }
        }
        guard prepared.actionStatus == "reply_ready", let target = prepared.target, let author = prepared.author,
              let postID = prepared.postID
        else {
            if let batch { await ThreadsAttachments.remove(batch, adb: adb, serial: serial) }
            return prepared.actionStatus
        }
        if !keys.isEmpty {
            do {
                progress(DeviceProgress(message: "Đang đọc vị trí phím Gboard"))
                let typing = TelexTyping(adb: adb, serial: serial)
                let context = try await typing.prepare(for: keys)
                try await typing.typeText(text, context: context, pauseMilliseconds: 140...260, requireEmpty: true) { done, total in
                    progress(DeviceProgress(message: "Đang gõ Telex · \(done)/\(total) phím",
                                            completed: done, total: total))
                }
            } catch {
                // Nothing was posted: do not leave the three prepared photos in the gallery.
                if let batch { _ = await Task.detached { await ThreadsAttachments.remove(batch, adb: adb, serial: serial) }.value }
                throw error
            }
        }
        try ThreadsLoop.checkDeadline(deadline)
        var finalTarget = target
        var composer = prepared.composer ?? "inline"
        if let batch {
            progress(DeviceProgress(message: "Đang đính kèm 3 ảnh · app_store.png ở giữa"))
            try await ThreadsAttachments.verify(batch, adb: adb, serial: serial)
            let opened = try await perform(AttachmentRequest(action: "attach_reply", target: target, author: author, reply: text,
                                                                composer: composer, postID: postID, photos: batch),
                                             adb: adb, serial: serial, progress: progress)
            guard opened.actionStatus == "reply_picker_open" else { return opened.actionStatus }
            try await ThreadsAttachments.verify(batch, adb: adb, serial: serial)
            let attached = try await perform(AttachmentRequest(action: "select_reply_photos", target: target, author: author, reply: text,
                                                               composer: composer, postID: postID, photos: batch),
                                            adb: adb, serial: serial, progress: progress)
            guard attached.actionStatus == "reply_ready", let attachedTarget = attached.target else { return attached.actionStatus }
            finalTarget = attachedTarget
            composer = attached.composer ?? "full"
        }
        try ThreadsLoop.checkDeadline(deadline)
        let result = try await perform(Submission(target: finalTarget, author: author, reply: text,
                                                   photoCount: kind.photoCount, composer: composer, deadline: deadline?.timeIntervalSince1970),
                                       adb: adb, serial: serial, progress: progress)
        if result.actionStatus == "posting_window_ended" { throw ThreadsLoop.WindowEnded() }
        if result.actionStatus == "reply_submitted" {
            do { try PhoneFarmStore.shared.get().recordComment(serial: serial) }
            catch { logger.error("Could not record submitted comment") }
            if let batch {
                do { try PhoneFarmStore.shared.get().queueSubmittedPhotos(batch, serial: serial) }
                catch { logger.error("Could not queue submitted photo cleanup") }
            }
        }
        return result.actionStatus
    }

    private static func perform<Request: Encodable>(
        _ request: Request, adb: URL, serial: String,
        progress: @escaping @MainActor @Sendable (DeviceProgress) -> Void
    ) async throws -> Response {
        let output = try await AndroidAccessibility.read(
            adb: adb, serial: serial, entry: .threadsAction, timeout: 120,
            payload: JSONEncoder().encode(request)
        ) { update in await progress(update.deviceProgress) }
        guard output.status == 0, let line = output.output.split(whereSeparator: \.isNewline).last,
              let response = try? JSONDecoder().decode(Response.self, from: Data(line.utf8)) else {
            let action = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])?["action"] as? String
            throw DiagnosticLog.adbFailure("thao tác Threads \(action ?? "")", serial: serial, result: output, timeout: 120)
        }
        if response.actionStatus == "gallery_unavailable" {
            DiagnosticLog.record("Thư viện ảnh lỗi", reason: "Chưa mở được thư viện ảnh ở bước \(response.phase ?? "?")",
                                 raw: response.screen ?? "(điện thoại không gửi ảnh chụp màn hình)", serial: serial)
            logger.error("Gallery failed at \(response.phase ?? "unknown", privacy: .public): \((response.screen ?? "").replacingOccurrences(of: "\n", with: " | "), privacy: .public)")
        }
        if response.actionStatus != "gallery_unavailable", let screen = response.screen, !screen.isEmpty {
            // What the phone showed when this step failed, so "chưa mở được ô bình luận" can be traced to its cause.
            let action = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])?["action"] as? String
            ROMDebugLog.record(serial, "Threads \(action ?? "?") → \(response.actionStatus) · \(response.phase ?? "-") · \(response.reason ?? "-") · "
                + screen.replacingOccurrences(of: "\n", with: " | "))
            logger.error("Threads \(action ?? "?", privacy: .public) failed: \(response.actionStatus, privacy: .public)")
        }
        if response.actionStatus == "target_changed" {
            logger.error("Reply verification failed at \(response.phase ?? "unknown", privacy: .public): \(response.reason ?? "unknown", privacy: .public)")
        }
        return response
    }
}

import Foundation

/// Threads put the account behind its "Confirm you're human" check (Instagram's ChallengeActivity). Nothing can run
/// for this account until someone passes it on the phone, so a rotation turns the profile off at once (no retries,
/// no one-hour lock, not counted as a phone problem), a message goes to Telegram, and the profile is deleted from the
/// phone as soon as the phone is on another profile (`ThreadsVerification.Pending`).
struct ThreadsVerificationRequired: LocalizedError, ThreadsLoopStop {
    var account: String? = nil
    var errorDescription: String? {
        "Threads yêu cầu xác minh tài khoản" + (account.map { " @" + $0 } ?? "") + " (Confirm you're human)"
    }
}

enum ThreadsVerification {
    nonisolated static let defaultTopic = "threads-verify"
    /// The same profile is reported again only after this long (a profile turned back on before it was verified).
    nonisolated static let repeatSeconds: TimeInterval = 30 * 60

    static var topic: String {
        let topic = ProcessInfo.processInfo.environment["PHONE_FARM_ALERT_TOPIC"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return topic?.isEmpty == false ? topic! : defaultTopic
    }

    /// Whether Threads' screen in front is its challenge (checkpoint) activity, read from `dumpsys activity activities`:
    /// `mResumedActivity: ActivityRecord{… u12 com.instagram.barcelona/com.instagram.challenge.activity.ChallengeActivity …}`.
    nonisolated static func showsChallenge(_ activities: String) -> Bool {
        activities.split(whereSeparator: \.isNewline).contains { line in
            line.contains("ResumedActivity") && line.contains("com.instagram.barcelona/")
                && line.range(of: "challenge", options: .caseInsensitive) != nil
        }
    }

    nonisolated static func message(account: String?, phone: String?, profile: String?) -> String {
        var lines = ["⚠️ Threads yêu cầu xác minh tài khoản (Confirm you're human)"]
        if let who = who(account: account, phone: phone, profile: profile) { lines.append(who) }
        lines.append("Đã bỏ profile này khỏi luồng chạy, các profile khác vẫn chạy tiếp.")
        lines.append("Profile sẽ tự xoá khỏi điện thoại khi máy chuyển sang profile khác.")
        return lines.joined(separator: "\n")
    }

    nonisolated static func deletedMessage(account: String?, phone: String?, profile: String?) -> String {
        var lines = ["🗑 Đã xoá profile cần xác minh"]
        if let who = who(account: account, phone: phone, profile: profile) { lines.append(who) }
        return lines.joined(separator: "\n")
    }

    nonisolated static func notDeletedMessage(account: String?, phone: String?, profile: String?, reason: String) -> String {
        var lines = ["❗ Chưa xoá được profile cần xác minh sau \(deleteAttempts) lần thử"]
        if let who = who(account: account, phone: phone, profile: profile) { lines.append(who) }
        lines.append("Lỗi cuối: " + reason)
        lines.append("Profile vẫn ở ngoài luồng chạy. Xoá tay trong mục ROM Profiles.")
        return lines.joined(separator: "\n")
    }

    private nonisolated static func who(account: String?, phone: String?, profile: String?) -> String? {
        func clean(_ value: String?) -> String? {
            let value = value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        let who = [clean(account).map { "@" + $0 }, clean(phone).map { "máy " + $0 },
                   clean(profile).map { "profile " + $0 }].compactMap { $0 }
        return who.isEmpty ? nil : who.joined(separator: " · ")
    }

    // MARK: Deleting the profile

    /// Tries per profile before giving up and asking for a manual delete.
    nonisolated static let deleteAttempts = 3

    /// A profile Threads asked to verify, waiting to be deleted once the phone is on another profile (Android cannot
    /// remove the user in use). Kept in SQLite per phone so a restart still deletes it.
    struct Pending: Codable, Equatable, Sendable {
        var id: String
        var user: Int
        var name: String
        var account: String?
        var attempts = 0
    }

    nonisolated static func settingKey(serial: String) -> String { "rom.verifyDelete.\(serial)" }

    nonisolated static func decode(_ text: String?) -> [Pending] {
        guard let data = text?.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([Pending].self, from: data)) ?? []
    }

    nonisolated static func encode(_ pending: [Pending]) -> String {
        (try? JSONEncoder().encode(pending)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    /// What to do with each waiting profile now: delete it, forget it (already gone from the phone, or its user now
    /// holds another profile), or wait (it is the profile in use, being deleted, or the engine cannot delete).
    nonisolated static func plan(_ pending: [Pending], profiles: [ROMProfile], activeUser: Int, canDelete: Bool)
        -> (delete: [Pending], gone: [Pending], wait: [Pending]) {
        var result: (delete: [Pending], gone: [Pending], wait: [Pending]) = ([], [], [])
        for item in pending {
            guard let profile = profiles.first(where: { $0.userID == item.user }), profile.id == item.id else {
                result.gone.append(item)
                continue
            }
            if canDelete, item.user > 0, item.user != activeUser, !profile.isDeleting { result.delete.append(item) }
            else { result.wait.append(item) }
        }
        return result
    }
}

import Foundation

/// Threads put the account behind its "Confirm you're human" check (Instagram's ChallengeActivity). Nothing can run
/// for this account until someone passes it on the phone, so a rotation turns the profile off at once (no retries,
/// no one-hour lock, not counted as a phone problem) and a message goes to Telegram. "Bật lại" puts it back.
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
        func clean(_ value: String?) -> String? {
            let value = value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        var lines = ["⚠️ Threads yêu cầu xác minh tài khoản (Confirm you're human)"]
        let who = [clean(account).map { "@" + $0 }, clean(phone).map { "máy " + $0 },
                   clean(profile).map { "profile " + $0 }].compactMap { $0 }
        if !who.isEmpty { lines.append(who.joined(separator: " · ")) }
        lines.append("Đã bỏ profile này khỏi luồng chạy, các profile khác vẫn chạy tiếp.")
        lines.append("Xác minh trên điện thoại rồi bấm Bật lại cho profile này.")
        return lines.joined(separator: "\n")
    }
}

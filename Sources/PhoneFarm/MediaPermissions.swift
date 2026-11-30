import Foundation

/// Threads and Instagram read photos from shared storage (comment photos, the new profile picture). A profile
/// asks for that the first time it is used, and a dialog in the middle of an automatic run or a profile update
/// breaks it. The app grants it ahead with `pm grant` for the Android user in use; the user would tap Allow anyway.
enum MediaPermissions {
    static let packages = ["com.instagram.barcelona", "com.instagram.android"]
    /// Android 10–12 storage, plus Android 13+'s photo permission; one the phone does not have is skipped.
    static let permissions = [
        "android.permission.READ_EXTERNAL_STORAGE", "android.permission.WRITE_EXTERNAL_STORAGE",
        "android.permission.ACCESS_MEDIA_LOCATION", "android.permission.READ_MEDIA_IMAGES",
    ]

    /// The shell command for `user`, or for the foreground user when nil. Best effort: a missing app or
    /// permission only makes its own `pm grant` fail.
    static func script(user: Int?) -> String {
        let target = user.map(String.init) ?? "$(am get-current-user)"
        let grants = packages.flatMap { package in
            permissions.map { "pm grant --user $u \(package) \($0) 2>/dev/null" }
        }
        return "u=\(target); " + grants.joined(separator: "; ") + "; true"
    }

    static func grant(adb: URL, serial: String, user: Int?) async {
        _ = await (try? RunningCommand(adb, arguments: ["-s", serial, "shell", script(user: user)]))?.result(timeout: 30)
    }
}

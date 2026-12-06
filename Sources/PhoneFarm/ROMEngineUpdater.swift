import Foundation

/// Keeps the ROM Profiles engine on the phone at the version this app was tested with.
///
/// The engine is a root program on the phone (`/data/adb/romprofiles/manager.apk`). Older builds of it wait forever
/// on Samsung's `am start-user -w` / `am stop-user -w` and then fail with "Timed out: am". The fixed engine ships inside
/// the app (`rom-profiles-engine.apk`); before the app changes a phone's profiles it compares the phone's engine
/// revision with the bundled one and replaces only that one file when the phone is behind. The old file is kept as
/// `manager.apk.bak-app`. The installer button copies an engine from the Mac's own folder, which may be older, so this
/// runs after it as well and the phone ends up on the bundled one.
enum ROMEngineUpdater {
    /// Raise this whenever `Resources/rom-profiles-engine.apk` changes.
    static let bundledRevision = 3
    static let phoneDirectory = "/data/adb/romprofiles"
    static let phoneRevisionFile = phoneDirectory + "/engine-revision"

    static var bundledEngine: URL? { AppResources.url("rom-profiles-engine", ext: "apk") }

    /// Only a phone that is behind is updated; a phone that is ahead (a newer engine installed by hand) is left alone.
    static func needsUpdate(phoneRevision: Int?, bundledRevision: Int = bundledRevision) -> Bool {
        (phoneRevision ?? 0) < bundledRevision
    }

    static func parseRevision(_ output: String) -> Int? {
        Int(output.split(whereSeparator: \.isNewline).last?.trimmingCharacters(in: .whitespaces) ?? "")
    }

    /// The commands that replace the file: copy next to it, then rename, so a reader never sees half a file.
    static func installCommand(stagedAt staged: String, revision: Int = bundledRevision) -> String {
        "cp -p \(phoneDirectory)/manager.apk \(phoneDirectory)/manager.apk.bak-app 2>/dev/null; "
            + "cp \(staged) \(phoneDirectory)/manager.apk.new && chmod 600 \(phoneDirectory)/manager.apk.new && "
            + "mv \(phoneDirectory)/manager.apk.new \(phoneDirectory)/manager.apk && "
            + "echo \(revision) > \(phoneRevisionFile) && chmod 600 \(phoneRevisionFile); rm -f \(staged)"
    }

    /// Returns true when the phone was updated. Never throws: a phone that cannot be updated keeps working as it was.
    @discardableResult
    static func updateIfNeeded(adb: URL, serial: String) async -> Bool {
        guard let apk = bundledEngine else { return false }
        func run(_ arguments: [String], timeout: TimeInterval = 30) async -> CommandResult? {
            guard let command = try? RunningCommand(adb, arguments: ["-s", serial] + arguments) else { return nil }
            return await command.result(timeout: timeout)
        }
        guard let read = await run(["shell", "su", "-c", "'cat \(phoneRevisionFile) 2>/dev/null; echo'"], timeout: 15), read.status == 0 else { return false }
        let phoneRevision = parseRevision(read.output)
        guard needsUpdate(phoneRevision: phoneRevision) else { return false }
        let staged = "/data/local/tmp/romprofiles-engine-update.apk"
        ROMDebugLog.record(serial, "engine: trên máy bản \(phoneRevision.map(String.init) ?? "cũ") < \(bundledRevision), cập nhật engine kèm theo app")
        let push = await run(["push", apk.path, staged], timeout: 60)
        guard push?.status == 0 else {
            ROMDebugLog.record(serial, "engine: không đẩy được file lên máy · \(push?.diagnostics ?? "lệnh adb push lỗi")")
            return false
        }
        let result = await run(["shell", "su", "-c", "'" + installCommand(stagedAt: staged) + "'"], timeout: 30)
        let confirmed = await run(["shell", "su", "-c", "'cat \(phoneRevisionFile)'"], timeout: 15).flatMap { parseRevision($0.output) }
        guard result?.status == 0, confirmed == bundledRevision else {
            ROMDebugLog.record(serial, "engine: cập nhật không thành công · \(result?.diagnostics ?? "không chạy được lệnh")")
            return false
        }
        ROMDebugLog.record(serial, "engine: đã cập nhật lên bản \(bundledRevision) (bản cũ giữ ở manager.apk.bak-app)")
        return true
    }
}

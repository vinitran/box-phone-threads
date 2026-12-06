import Foundation

/// Runs a changing engine call (create, switch, delete…) on the phone detached from the USB session, then reads the
/// reply from a file.
///
/// Creating, switching and deleting an Android user can make adbd drop the session for a while ("device not found",
/// exit 255, no output) even though the engine goes on and finishes. Reading the reply from the engine's own stdout
/// then turned a call that worked into "Chưa xác định được kết quả trên điện thoại". Here the engine writes its
/// reply to a file that only root can read, the app polls for it and rides out the dropped session, and the file is
/// removed once read. The request (which can hold a proxy login) is also kept only in that root-only folder, and the
/// engine's shell deletes it as soon as the engine has read it.
enum ROMDetachedRPC {
    static let directory = "/data/adb/romprofiles"

    /// Quick reads stay on the plain pipe; everything that changes the phone goes through a file.
    static func isDetached(operation: String) -> Bool {
        ["profile.create", "profile.activate", "profile.delete", "profile.restore", "profile.backup",
         "profile.reconcile", "proxy.transport", "proxy.set"].contains(operation)
    }

    static func operation(of request: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: request) as? [String: Any])?["operation"] as? String
    }

    static func path(_ id: String, _ suffix: String) -> String { "\(directory)/rpc-\(id).\(suffix)" }

    /// `su -c` argument that stores the request (read from stdin) with owner-only permissions.
    static func storeCommand(id: String) -> String { "'umask 077; cat > \(path(id, "in"))'" }

    /// `su -c` argument that starts the engine on its own, apart from the adb session, and drops old leftovers.
    static func startCommand(id: String) -> String {
        let inner = "umask 077; CLASSPATH=\(directory)/manager.apk /system/bin/app_process / vn.romprofiles.Backend rpc 0 "
            + "< \(path(id, "in")) > \(path(id, "out")) 2>&1; rm -f \(path(id, "in")); touch \(path(id, "done"))"
        return "'find \(directory) -name \"rpc-*\" -mmin +120 -delete 2>/dev/null; setsid sh -c \"\(inner)\" > /dev/null 2>&1 &'"
    }

    static func finished(_ listing: String, id: String) -> Bool { listing.contains("rpc-\(id).done") }

    static func run(adb: URL, serial: String, data: Data, timeout: TimeInterval) async -> CommandResult {
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        func adbRun(_ arguments: [String], input: Data? = nil, timeout: TimeInterval = 20) async -> CommandResult? {
            guard let command = try? RunningCommand(adb, arguments: ["-s", serial] + arguments, input: input) else { return nil }
            return await command.result(timeout: timeout, outputLimit: 2_000_000)
        }
        guard let stored = await adbRun(["shell", "su", "-c", storeCommand(id: id)], input: data), stored.status == 0,
              let started = await adbRun(["shell", "su", "-c", startCommand(id: id)]), started.status == 0 else {
            return CommandResult(status: 255, data: Data())
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled { return CommandResult(status: 130, data: Data()) }
            try? await Task.sleep(for: .seconds(2))
            guard let listing = await adbRun(["shell", "su", "-c", "'ls \(path(id, "done")) 2>/dev/null'"], timeout: 15),
                  finished(listing.output, id: id) else { continue }
            for _ in 0..<5 {
                if let reply = await adbRun(["shell", "su", "-c", "'cat \(path(id, "out"))'"]), reply.status == 0 {
                    _ = await adbRun(["shell", "su", "-c", "'rm -f \(path(id, "out")) \(path(id, "done"))'"], timeout: 15)
                    return CommandResult(status: 0, data: reply.data)
                }
                try? await Task.sleep(for: .seconds(2))
            }
            return CommandResult(status: 255, data: Data())
        }
        return CommandResult(status: 124, data: Data())
    }
}

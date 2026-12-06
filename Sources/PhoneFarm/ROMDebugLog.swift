import Foundation

/// A step-by-step trail of every ROM profile operation (switch, create, verify, bridge, poll), so a failure
/// such as "Chưa xác minh được proxy…" can be read back with the exact check that failed.
///
/// It is kept in two places, and both trim themselves:
/// - on the computer: `rom-debug.log` in the app's support folder, the last 6 hours (under 1 MB);
/// - on the phone: `/data/local/tmp/phonefarm-debug.log`, a copy of this phone's last 30 minutes, which a small
///   script on the phone deletes once it has not been written for 30 minutes (read it with `adb shell cat`).
///
/// It never holds a proxy username or password, profile names or account names: only user ids, proxy host:port,
/// and the result of each check.
enum ROMDebugLog {
    static let phoneRetention: TimeInterval = 30 * 60
    static let computerRetention: TimeInterval = 6 * 60 * 60
    static let maxBytes = 1_000_000
    static let phoneFile = "/data/local/tmp/phonefarm-debug.log"
    static let phoneReaper = "/data/local/tmp/phonefarm-debug-reaper.sh"

    static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Phone Farm")
            .appendingPathComponent("rom-debug.log")
    }

    /// Deletes the phone's copy once it is 30 minutes old, then stops. Started once; a second start exits at once.
    static let reaperScript = """
        #!/system/bin/sh
        F=\(phoneFile)
        P=/data/local/tmp/phonefarm-debug.pid
        if [ -f "$P" ] && kill -0 "$(cat "$P")" 2>/dev/null; then exit 0; fi
        echo $$ > "$P"
        while [ -f "$F" ]; do
          sleep 60
          if [ -n "$(find "$F" -mmin +30 2>/dev/null)" ]; then rm -f "$F"; fi
        done
        rm -f "$P"

        """

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var mirroring = Set<String>()
        var dirty = Set<String>()
    }
    private static let state = State()
    private static let queue = DispatchQueue(label: "local.phonefarm.rom-debug-log")

    // MARK: Writing

    static func record(_ serial: String, _ message: String) {
        let line = format(serial: serial, message: message, at: Date())
        let target = file
        queue.async {
            try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let existing = (try? String(contentsOf: target, encoding: .utf8)) ?? ""
            var lines = existing.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            lines.append(line)
            lines = prune(lines, now: Date(), keeping: computerRetention)
            while lines.count > 1, lines.reduce(0, { $0 + $1.utf8.count + 1 }) > maxBytes { lines.removeFirst(lines.count / 2) }
            try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: target, options: .atomic)
        }
    }

    /// One line per entry: a message with line breaks stays on one line so trimming by age never cuts it in half.
    static func format(serial: String, message: String, at date: Date) -> String {
        let flat = message.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ⏎ ")
        return "\(stamp(date)) [\(serial)] \(flat)"
    }

    static func stamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        return formatter.string(from: date)
    }

    static func time(of line: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        return formatter.date(from: String(line.prefix { $0 != " " }))
    }

    /// Lines newer than `keeping` seconds. A line without a readable time is kept rather than guessed about.
    static func prune(_ lines: [String], now: Date, keeping: TimeInterval) -> [String] {
        lines.filter { line in
            guard let date = time(of: line) else { return true }
            return now.timeIntervalSince(date) <= keeping
        }
    }

    // MARK: Reading

    /// The newest lines (about 30 KB), optionally of one phone only, whole lines only.
    static func recent(serial: String? = nil, within: TimeInterval = computerRetention, limit: Int = 30_000) -> String {
        queue.sync {}
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return "" }
        var lines = prune(text.split(separator: "\n").map(String.init), now: Date(), keeping: within)
        if let serial { lines = lines.filter { $0.contains("[\(serial)]") } }
        var kept: [String] = []
        var size = 0
        for line in lines.reversed() {
            size += line.utf8.count + 1
            if size > limit { break }
            kept.append(line)
        }
        return kept.reversed().joined(separator: "\n")
    }

    // MARK: The phone's copy

    /// Copies this phone's last 30 minutes to the phone, in the background. Best effort: a phone that is switching
    /// users or unplugged is skipped, and a call made while another is running only asks that one to run again.
    static func mirrorLater(adb: URL, serial: String) {
        state.lock.lock()
        if state.mirroring.contains(serial) {
            state.dirty.insert(serial)
            state.lock.unlock()
            return
        }
        state.mirroring.insert(serial)
        state.lock.unlock()
        Task.detached {
            while true {
                await mirror(adb: adb, serial: serial)
                if !finishMirror(serial) { break }
            }
        }
    }

    /// True when another call arrived meanwhile and the copy has to run again.
    private static func finishMirror(_ serial: String) -> Bool {
        state.lock.lock()
        defer { state.lock.unlock() }
        let again = state.dirty.remove(serial) != nil
        if !again { state.mirroring.remove(serial) }
        return again
    }

    private static func mirror(adb: URL, serial: String) async {
        let body = recent(serial: serial, within: phoneRetention, limit: 200_000)
        guard !body.isEmpty else { return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("phonefarm-debug-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil else { return }
        let log = directory.appendingPathComponent("log")
        let script = directory.appendingPathComponent("reaper.sh")
        let header = "# Phone Farm \(AppResources.version) · bản sao \(stamp(Date())) · tự xoá sau 30 phút không ghi thêm\n"
        guard (try? Data((header + body + "\n").utf8).write(to: log)) != nil,
              (try? Data(reaperScript.utf8).write(to: script)) != nil else { return }
        func run(_ arguments: [String]) async -> CommandResult? {
            guard let command = try? RunningCommand(adb, arguments: ["-s", serial] + arguments) else { return nil }
            return await command.result(timeout: 20)
        }
        guard let pushed = await run(["push", log.path, phoneFile]), pushed.status == 0 else { return }
        _ = await run(["push", script.path, phoneReaper])
        _ = await run(["shell", "su", "-c", "'setsid sh \(phoneReaper) > /dev/null 2>&1 &'"])
    }
}

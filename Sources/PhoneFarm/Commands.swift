import Foundation

enum ToolPaths {
    static func adb() -> URL? {
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        let sdkDirectories: [String?] = [
            environment["ANDROID_HOME"],
            environment["ANDROID_SDK_ROOT"],
            home.appendingPathComponent("Library/Android/sdk").path,
            home.appendingPathComponent("Android/Sdk").path
        ]
        let sdkPaths = sdkDirectories.compactMap { $0 }.map { $0 + "/platform-tools/adb" }
        return find("adb", override: "ADB", extraPaths: sdkPaths)
    }

    static func scrcpy() -> URL? {
        find("scrcpy", override: "SCRCPY")
    }

    private static func find(_ name: String, override: String, extraPaths: [String] = []) -> URL? {
        let environment = ProcessInfo.processInfo.environment
        let shellDirectories = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let directories = shellDirectories + ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin", "/snap/bin"]
        let candidates = [environment[override]].compactMap { $0 }
            + directories.map { $0 + "/" + name } + extraPaths
        return candidates.first { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }
}

struct CommandResult: Sendable {
    let status: Int32
    let data: Data

    var output: String { String(decoding: data, as: UTF8.self) }

    var diagnostics: String {
        output.split(whereSeparator: \.isNewline).suffix(6).joined(separator: "\n")
    }
}

struct DeviceProgress: Sendable {
    let message: String
    var completed: Int? = nil
    var total: Int? = nil

    var fraction: Double? {
        guard let completed, let total, total > 0 else { return nil }
        return min(1, max(0, Double(completed) / Double(total)))
    }
}

enum AndroidAccessibility {
    struct Progress: Decodable, Sendable {
        let event: String
        let stage: String
        let completed: Int?
        let total: Int?

        var deviceProgress: DeviceProgress {
            let count = completed ?? 0
            let target = total ?? 0
            let message: String
            switch stage {
            case "opening_home": message = "Đang bấm Trang chủ"
            case "initial_swipe": message = "Đang vuốt lên một lần để bắt đầu đọc"
            case "returning_top": message = "Đang trở về đầu feed"
            case "refreshing": message = "Đang kéo làm mới feed"
            case "waiting_feed": message = "Đang đợi Threads tải feed mới"
            case "pausing_feed": message = "Đang chờ nhịp đọc trước khi vuốt"
            case "reading": message = "Đang đọc \(count)/\(target) bài"
            case "swiping": message = "Đang lướt · đã đọc \(count)/\(target) bài"
            case "locating_like": message = "Đang tìm bài để thả tim · \(count) lần vuốt"
            case "locating_reply": message = "Đang tìm bài để bình luận · \(count) lần vuốt"
            case "liking": message = "Đang thả tim"
            case "opening_composer": message = "Đang mở ô bình luận"
            case "opening_photos": message = "Đang mở thư viện ảnh"
            case "waiting_photo_permission": message = "Chờ bạn cấp quyền ảnh trên điện thoại · còn \(max(0, (total ?? 15) - (completed ?? 0))) giây"
            case "granting_photo_permission": message = "Đang cho phép Threads truy cập ảnh"
            case "selecting_photos": message = "Đang chọn \(count)/3 ảnh · app_store.png ở giữa"
            case "photos_ready": message = "Đã kiểm tra đủ 3 ảnh đúng thứ tự"
            case "sending_reply": message = "Đang gửi bình luận"
            case "post_settling": message = "Đã bấm Đăng · chờ Threads báo Posted"
            case "post_uploading": message = "Threads đang đăng (Posting…)"
            case "post_done": message = "Threads báo đã đăng (Posted)"
            case "meta_ai_terms": message = "Đã tự đồng ý điều khoản Meta AI (lần đầu dùng Meta AI) · Threads đang đăng lại"
            case "home_settling": message = "Đã về Trang chủ · dừng một chút"
            default: message = "Đang thao tác Threads"
            }
            return DeviceProgress(message: message, completed: completed, total: total)
        }
    }

    enum Entry: String {
        case keyboard = "KeyboardReader"
        case keyboardType = "KeyboardReader type"
        case threads = "ThreadsReader"
        case threadsAutoFeed = "ThreadsReader auto_feed"
        case threadsRefresh = "ThreadsReader refresh"
        case threadsHomeAfterPost = "ThreadsReader home_after_post"
        case threadsScroll = "ThreadsReader scroll"
        case threadsBrowse = "ThreadsReader browse"
        case threadsUsername = "ThreadsReader username"
        case threadsAction = "ThreadsReader action"
        case threadsProfile = "ThreadsReader profile"
        case proxyCheck = "ProxyCheck"
        case deviceProfile = "DeviceProfileReader"
        case gboardSetup = "GboardSetup"
        case gboardSelect = "GboardSetup select"

        /// Steps that take long enough to meet a USB reset (typing, reading the feed, acting in Threads, setting up
        /// Gboard) run apart from the adb session on a rooted phone; quick reads stay on the plain pipe.
        var runsDetached: Bool {
            switch self {
            case .keyboard, .proxyCheck, .deviceProfile, .gboardSelect: return false
            default: return true
            }
        }
    }

    static func read(adb: URL, serial: String, entry: Entry, timeout: Int = 8, payload: Data? = nil, readerURL: URL? = nil, expectedUser: Int? = nil,
                     onProgress: (@Sendable (Progress) async -> Void)? = nil) async throws -> CommandResult {
        let session = try ROMRuntime.shared.session(serial)
        try await ROMRuntime.checkForeground(session, adb: adb, serial: serial)
        guard let reader = readerURL ?? AppResources.url("KeyboardReader", ext: "dex") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let remotePath = "/data/local/tmp/phone-farm-\(UUID().uuidString).dex"
        let device = ["-s", serial]
        defer {
            if let cleanup = try? RunningCommand(adb, arguments: device + ["shell", "rm", "-f", remotePath, remotePath + ".json",
                                                                          remotePath + ".out", remotePath + ".exit", remotePath + ".exit.tmp"]) {
                Task { _ = await cleanup.result(timeout: 8) }
            }
        }
        let push = try RunningCommand(adb, arguments: device + ["push", reader.path, remotePath])
        let uploaded = await push.result(timeout: 8)
        if uploaded.status != 0 { return uploaded }
        try Task.checkCancellation()
        let argument: String
        if entry == .keyboardType, let payload {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
            defer { try? FileManager.default.removeItem(at: file) }
            FileManager.default.createFile(atPath: file.path, contents: payload, attributes: [.posixPermissions: 0o600])
            let upload = try RunningCommand(adb, arguments: device + ["push", file.path, remotePath + ".json"])
            let result = await upload.result(timeout: 8)
            guard result.status == 0 else { return result }
            argument = " " + remotePath + ".json"
        } else {
            argument = payload.map { " " + $0.base64EncodedString() } ?? ""
        }
        if let expectedUser {
            guard expectedUser >= 0 else { throw ROMError.wrongProfile }
            let foreground = await (try RunningCommand(adb, arguments: device + ["shell", "am", "get-current-user"])).result(timeout: 8)
            guard foreground.status == 0, Int(foreground.output.trimmingCharacters(in: .whitespacesAndNewlines)) == expectedUser,
                  session == nil || session?.userID == expectedUser else { throw ROMError.wrongProfile }
        }
        let userEnvironment = (session?.userID ?? expectedUser).map { "PF_EXPECTED_USER=\($0) " } ?? ""
        let timeEnvironment = ThreadsRunContext.deadline.map { "PF_ACTION_DEADLINE=\($0.timeIntervalSince1970) " } ?? ""
        let launch = "\(userEnvironment)\(timeEnvironment)CLASSPATH=\(remotePath) timeout \(timeout) app_process /system/bin \(entry.rawValue)\(argument)"
        try Task.checkCancellation()
        let result: CommandResult
        if entry.runsDetached, session != nil,
           let detached = await DetachedHelper.run(adb: adb, serial: serial, remotePath: remotePath, launch: launch,
                                                   timeout: timeout, step: entry.rawValue, onProgress: onProgress) {
            result = detached
        } else {
            let command = try RunningCommand(adb, arguments: device + ["shell", "chmod 444 \(remotePath) && \(launch)"])
            let read = { @Sendable in await command.result(timeout: TimeInterval(timeout + 2), outputLimit: 256_000) { line in
                guard let onProgress, let update = progressUpdate(line) else { return }
                await onProgress(update)
            } }
            result = await withTaskCancellationHandler(operation: read, onCancel: {
                if let cancel = try? RunningCommand(adb, arguments: device + ["shell", "rm", "-f", remotePath]) {
                    Task { _ = await cancel.result(timeout: 8) }
                }
                if entry != .keyboardType { command.stop() }
            })
        }
        if session != nil && result.output.contains(#"{"error":"profile_changed"}"#) { throw ROMError.wrongProfile }
        if result.output.contains(#"{"error":"session_expired"}"#) { throw ThreadsLoop.SliceEnded() }
        return result
    }

    static func progressUpdate(_ line: String) -> Progress? {
        guard let update = try? JSONDecoder().decode(Progress.self, from: Data(line.utf8)), update.event == "progress" else { return nil }
        return update
    }
}

/// When the phone's USB link resets, adbd restarts and Android kills every process the adb session started (even
/// `setsid` ones), so a comment stopped half typed ("gõ bình luận: mã thoát 255") or a feed read ended as an unreadable
/// reply; seen every few minutes on a phone whose USB-C power negotiation kept firing. On a rooted phone the helper is
/// started through `su 2000`: the same shell user, outside adbd's process group, so it goes on through such a drop. Its
/// output is read back from files, and the USB proxy path the drop removed is pointed at the phone again.
enum DetachedHelper {
    static let separator = "__PF_HELPER_OUTPUT__"
    static let notStarted = "__PF_NO_OUTPUT__"

    static func startScript(remotePath: String, launch: String) -> String {
        let output = remotePath + ".out", exit = remotePath + ".exit"
        let inner = "\(launch) > \(output) 2>&1; echo \\$? > \(exit).tmp; mv \(exit).tmp \(exit)"
        return "chmod 444 \(remotePath) && su 2000 -c \"sh -c '\(inner)' < /dev/null > /dev/null 2>&1 &\""
    }

    static func pollScript(remotePath: String) -> String {
        "cat \(remotePath).exit 2>/dev/null; echo \(separator); cat \(remotePath).out 2>/dev/null || echo \(notStarted)"
    }

    /// The exit status once the helper ended (nil while it runs), what it printed so far, and whether it has started.
    static func parse(_ poll: String) -> (exit: Int32?, output: String, started: Bool) {
        guard let range = poll.range(of: separator + "\n") ?? poll.range(of: separator) else { return (nil, "", false) }
        let status = Int32(poll[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines))
        let output = String(poll[range.upperBound...])
        if output.trimmingCharacters(in: .whitespacesAndNewlines) == notStarted { return (status, "", false) }
        return (status, output, true)
    }

    /// nil when `su` is missing or refused: nothing was started and the caller runs the helper over the adb session instead.
    static func run(adb: URL, serial: String, remotePath: String, launch: String, timeout: Int, step: String = "trình trợ giúp",
                    pollInterval: Duration = .milliseconds(700), startGrace: TimeInterval = 12,
                    onProgress: (@Sendable (AndroidAccessibility.Progress) async -> Void)?) async -> CommandResult? {
        func shell(_ script: String) async -> CommandResult {
            guard let command = try? RunningCommand(adb, arguments: ["-s", serial, "shell", script]) else { return CommandResult(status: 255, data: Data()) }
            return await command.result(timeout: 15, outputLimit: 2_000_000)
        }
        let started = await shell(startScript(remotePath: remotePath, launch: launch))
        // 255 is adb losing the phone, not su refusing: the helper may have started, so it is looked for, never started twice.
        if started.status != 0 && started.status != 255 { return nil }
        let begun = Date()
        let deadline = begun.addingTimeInterval(TimeInterval(timeout + 20))
        var dropped = started.status == 255
        var seen = false
        var delivered = 0
        var output = ""
        func finish(_ status: Int32) async -> CommandResult {
            if dropped {
                ROMDebugLog.record(serial, "\(step): USB rớt giữa chừng, điện thoại vẫn làm tiếp · kết thúc mã \(status)")
                await USBProxyBridge.restoreAfterDrop(adb: adb, serial: serial)
            }
            return CommandResult(status: status, data: Data(output.utf8))
        }
        while Date() < deadline {
            if Task.isCancelled {
                _ = await shell("rm -f \(remotePath)") // the helper exits as soon as its own file is gone
                return CommandResult(status: 130, data: Data(output.utf8))
            }
            try? await Task.sleep(for: pollInterval)
            let poll = await shell(pollScript(remotePath: remotePath))
            guard poll.status == 0 else { dropped = true; continue }
            let state = parse(poll.output)
            if state.started {
                seen = true
                output = state.output
                let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
                let complete = max(0, lines.count - 1)
                if let onProgress {
                    for line in lines[min(delivered, complete)..<complete] {
                        if let update = AndroidAccessibility.progressUpdate(String(line)) { await onProgress(update) }
                    }
                }
                delivered = max(delivered, complete)
            } else if !seen, Date().timeIntervalSince(begun) > startGrace {
                return await finish(255) // never started (the start was lost with the USB link)
            }
            if let exit = state.exit { return await finish(exit) }
        }
        return await finish(124)
    }
}

final class RunningCommand: Sendable {
    private let process: Process
    private let output = Pipe()
    private let exited = DispatchGroup()

    init(_ executable: URL, arguments: [String], environment: [String: String]? = nil, input: Data? = nil) throws {
        process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        let inputPipe = input.map { _ in Pipe() }
        process.standardInput = inputPipe ?? (FileHandle.nullDevice as Any)
        process.standardOutput = output
        process.standardError = output
        exited.enter()
        process.terminationHandler = { [exited] _ in exited.leave() }
        do {
            try process.run()
            if let inputPipe, let input {
                DispatchQueue.global().async {
                    try? inputPipe.fileHandleForWriting.write(contentsOf: input)
                    try? inputPipe.fileHandleForWriting.close()
                }
            }
        } catch {
            exited.leave()
            throw error
        }
    }

    func stop() {
        if process.isRunning { process.interrupt() }
    }

    func result(timeout: TimeInterval? = nil, outputLimit: Int? = nil,
                onLine: (@Sendable (String) async -> Void)? = nil) async -> CommandResult {
        if let timeout {
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, self.process.isRunning else { return }
                self.process.terminate()
            }
        }
        let (lines, lineContinuation) = AsyncStream<String>.makeStream()
        let updates = Task {
            for await line in lines { await onLine?(line) }
        }
        let result: CommandResult = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let reader = self.output.fileHandleForReading
                var bytes = Data()
                var pendingLine = Data()
                while true {
                    let chunk = reader.availableData
                    if chunk.isEmpty { break }
                    bytes.append(chunk)
                    if onLine != nil {
                        pendingLine.append(chunk)
                        while let newline = pendingLine.firstIndex(of: 10) {
                            lineContinuation.yield(String(decoding: pendingLine[..<newline], as: UTF8.self))
                            pendingLine.removeSubrange(...newline)
                        }
                    }
                    if let outputLimit, bytes.count > outputLimit {
                        bytes.removeFirst(bytes.count - outputLimit)
                    }
                }
                if !pendingLine.isEmpty { lineContinuation.yield(String(decoding: pendingLine, as: UTF8.self)) }
                // Close the read end now instead of on deallocation: on Linux it otherwise stays open after
                // every command, and a long run reaches the 1024 open-file limit ("Bad file descriptor").
                try? reader.close()
                self.exited.notify(queue: .global()) { [bytes] in
                    lineContinuation.finish()
                    continuation.resume(returning: CommandResult(
                        status: self.process.terminationStatus,
                        data: bytes
                    ))
                }
            }
        }
        await updates.value
        return result
    }
}

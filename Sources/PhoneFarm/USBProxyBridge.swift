import Foundation

/// The computer's side of a profile that may only use the USB cable. The phone reaches its proxy through
/// `adb reverse` to a loopback bridge on this computer (usb_proxy_bridge.py from the ROM Profiles project), which
/// connects onward to the proxy. Without the cable, or without this bridge, the phone has no way out: the engine's
/// firewall rejects everything except loopback. Each phone gets its own bridge port. The bridge runs on its own
/// (detached from this app and from the terminal that started it), so a one-off command or closing the app does not
/// cut the phone off; it keeps `adb reverse` in place by itself when the phone is plugged in again.
enum USBProxyBridge {
    struct BridgeError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// The phone always reaches the bridge at its own 127.0.0.1:19081 (fixed in the engine).
    static let phonePort = 19_081
    /// This computer's ports for the bridges, one per phone, from here upwards.
    static let firstPort = 19_200
    static let script = "usb_proxy_bridge.py"

    struct State: Codable, Equatable {
        let serial: String
        let pid: Int32
        let port: Int
    }

    // MARK: Pure parts

    static func arguments(script: URL, serial: String, port: Int) -> [String] {
        [script.path, "--serial", serial, "--port", String(port), "--detach"]
    }

    /// The first port from `first` that no other phone's bridge holds and nothing else listens on.
    static func choosePort(taken: Set<Int>, first: Int = firstPort, isFree: (Int) -> Bool) -> Int? {
        for port in first..<(first + 200) where !taken.contains(port) && isFree(port) { return port }
        return nil
    }

    /// `adb reverse --list` lines look like "UsbFfs tcp:19081 tcp:19200".
    static func reverseIsSet(_ list: String, port: Int) -> Bool {
        list.split(whereSeparator: \.isNewline).contains { line in
            let parts = line.split(separator: " ")
            return parts.count >= 3 && parts[parts.count - 2] == "tcp:\(phonePort)" && parts[parts.count - 1] == "tcp:\(port)"
        }
    }

    static func stateFile(serial: String, directory: URL = supportDirectory) -> URL {
        let safe = String(serial.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        return directory.appendingPathComponent("usb-bridge-\(safe).json")
    }

    // MARK: Files

    static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Phone Farm")
    }

    static func readState(serial: String, directory: URL = supportDirectory) -> State? {
        guard let data = try? Data(contentsOf: stateFile(serial: serial, directory: directory)),
              let state = try? JSONDecoder().decode(State.self, from: data), state.serial == serial else { return nil }
        return state
    }

    private static func otherPorts(excluding serial: String, directory: URL = supportDirectory) -> Set<Int> {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var ports = Set<Int>()
        for name in files where name.hasPrefix("usb-bridge-") && name.hasSuffix(".json") {
            if let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
               let state = try? JSONDecoder().decode(State.self, from: data), state.serial != serial { ports.insert(state.port) }
        }
        return ports
    }

    // MARK: Process and sockets

    /// A bridge of this app still running under that pid (not a reused pid of something else).
    static func isOurBridge(pid: Int32) async -> Bool {
        guard pid > 1, kill(pid, 0) == 0,
              let command = try? RunningCommand(URL(fileURLWithPath: "/bin/ps"), arguments: ["-p", String(pid), "-o", "command="]) else { return false }
        let result = await command.result(timeout: 5)
        return result.status == 0 && String(decoding: result.data, as: UTF8.self).contains(script)
    }

    /// True when something accepts connections on this computer's loopback port.
    static func isListening(port: Int) -> Bool {
        #if os(Linux)
        let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_in()
        #if !os(Linux)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7f00_0001).bigEndian)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } == 0
        }
    }

    static func python() -> URL? {
        ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// The bridge script shipped inside the app (the same file as the ROM Profiles project's); a copy in the ROM
    /// project folder is only a fallback, so the app does not depend on that folder existing on this computer.
    static func scriptURL(projectDirectory: URL = DeviceManager.romProjectDirectory) -> URL? {
        if let bundled = AppResources.url("usb_proxy_bridge", ext: "py") { return bundled }
        let fallback = projectDirectory.appendingPathComponent(script)
        return FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil
    }

    /// Makes sure this phone's bridge runs and `adb reverse` points the phone at it; returns the bridge's port on this computer.
    @discardableResult
    static func ensure(adb: URL, serial: String, projectDirectory: URL = DeviceManager.romProjectDirectory,
                       directory: URL = supportDirectory, firstPort: Int = firstPort) async throws -> Int {
        guard let bridge = scriptURL(projectDirectory: projectDirectory) else {
            throw BridgeError("Không thấy \(script) trong app (thiếu trong gói cài) lẫn trong \(projectDirectory.path). Cài bản Phone Farm mới nhất.")
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var port: Int
        if let state = readState(serial: serial, directory: directory), isListening(port: state.port), await isOurBridge(pid: state.pid) {
            port = state.port
            ROMDebugLog.record(serial, "cầu USB: dùng lại cầu đang chạy (cổng \(port), pid \(state.pid))")
        } else {
            guard let python = python() else { throw BridgeError("Cần python3 để chạy cầu USB.") }
            guard let free = choosePort(taken: otherPorts(excluding: serial, directory: directory), first: firstPort, isFree: { !isListening(port: $0) }) else {
                throw BridgeError("Không còn cổng trống để chạy cầu USB.")
            }
            port = free
            let log = directory.appendingPathComponent("usb-bridge.log")
            if let size = (try? FileManager.default.attributesOfItem(atPath: log.path))?[.size] as? Int, size > 1_000_000 { try? FileManager.default.removeItem(at: log) }
            if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
            let process = Process()
            process.executableURL = python
            process.arguments = arguments(script: bridge, serial: serial, port: port)
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = adb.deletingLastPathComponent().path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            if let handle = try? FileHandle(forWritingTo: log) { _ = try? handle.seekToEnd(); process.standardOutput = handle; process.standardError = handle }
            do { try process.run() } catch { throw BridgeError("Không chạy được cầu USB: \(error.localizedDescription)") }
            for _ in 0..<50 where !isListening(port: port) { try await Task.sleep(for: .milliseconds(100)) }
            guard isListening(port: port) else {
                process.terminate()
                throw BridgeError("Cầu USB không khởi động được. Xem \(log.path).")
            }
            ROMDebugLog.record(serial, "cầu USB: đã khởi động cầu mới (cổng \(port), pid \(process.processIdentifier))")
            let state = State(serial: serial, pid: process.processIdentifier, port: port)
            try? JSONEncoder().encode(state).write(to: stateFile(serial: serial, directory: directory), options: .atomic)
        }
        do { try await pointPhoneAtBridge(adb: adb, serial: serial, port: port) }
        catch {
            ROMDebugLog.record(serial, "cầu USB: adb reverse lỗi · \(error.localizedDescription)")
            throw error
        }
        ROMDebugLog.record(serial, "cầu USB: adb reverse tcp:\(phonePort) → tcp:\(port) đã nối")
        return port
    }

    /// adb forgets its `adb reverse` mappings when the phone's adbd restarts (the USB link reset), and a USB-only
    /// profile then has no way out to its proxy. Points the phone at this computer's bridge again when one runs for
    /// it; a phone that never used the cable path is left alone.
    static func restoreAfterDrop(adb: URL, serial: String, directory: URL = supportDirectory) async {
        guard let state = readState(serial: serial, directory: directory), isListening(port: state.port),
              await isOurBridge(pid: state.pid) else { return }
        do {
            try await pointPhoneAtBridge(adb: adb, serial: serial, port: state.port)
            ROMDebugLog.record(serial, "cầu USB: đã nối lại adb reverse sau khi USB rớt (cổng \(state.port))")
        } catch {
            ROMDebugLog.record(serial, "cầu USB: chưa nối lại được adb reverse sau khi USB rớt · \(error.localizedDescription)")
        }
    }

    /// What decides whether the cable's proxy path works, written to the debug log when a check fails:
    /// the bridge (pid, port, listening, last lines of its log), the `adb reverse` mappings, and the phone's tun0 network.
    static func recordEnvironment(adb: URL, serial: String, directory: URL = supportDirectory) async {
        if let state = readState(serial: serial, directory: directory) {
            let alive = await isOurBridge(pid: state.pid)
            ROMDebugLog.record(serial, "môi trường: cầu USB pid \(state.pid) cổng \(state.port) · đang chạy=\(alive) · đang nghe=\(isListening(port: state.port))")
        } else {
            ROMDebugLog.record(serial, "môi trường: chưa có cầu USB cho máy này trên máy tính (không có file trạng thái)")
        }
        let bridgeLog = directory.appendingPathComponent("usb-bridge.log")
        if let text = try? String(contentsOf: bridgeLog, encoding: .utf8) {
            let tail = text.split(whereSeparator: \.isNewline).suffix(8).joined(separator: " | ")
            ROMDebugLog.record(serial, "môi trường: usb-bridge.log cuối · \(tail.isEmpty ? "(trống)" : String(tail.suffix(1200)))")
        }
        if let command = try? RunningCommand(adb, arguments: ["-s", serial, "reverse", "--list"]) {
            let result = await command.result(timeout: 10)
            ROMDebugLog.record(serial, "môi trường: adb reverse --list · \(result.output.isEmpty ? "(trống)" : result.output)")
        }
        let tun = await USBTether.isConnected(adb: adb, serial: serial)
        ROMDebugLog.record(serial, "môi trường: điện thoại có mạng tun0 đã kết nối=\(tun)")
        if let command = try? RunningCommand(adb, arguments: ["-s", serial, "shell", "dumpsys", "connectivity"]) {
            let output = await command.result(timeout: 10, outputLimit: 400_000).output
            let vpn = output.split(whereSeparator: \.isNewline).filter { $0.contains("NetworkAgentInfo{") && $0.contains("InterfaceName: tun") }
                .map { line -> String in
                    let uids = line.range(of: "Uids: <").map { String(line[$0.lowerBound...].prefix(70)) } ?? "không có Uids"
                    return (line.contains("CONNECTED/CONNECTED") ? "CONNECTED" : "chưa CONNECTED") + " " + uids
                }
            ROMDebugLog.record(serial, "môi trường: mạng tun0 · \(vpn.isEmpty ? "không có" : vpn.joined(separator: " | "))")
        }
        if let command = try? RunningCommand(adb, arguments: ["-s", serial, "shell", "am", "get-current-user"]) {
            let result = await command.result(timeout: 10)
            ROMDebugLog.record(serial, "môi trường: user Android đang chạy · \(result.output)")
        }
    }

    // MARK: A network for Android, carried by nothing

    /// Android needs some connected network before an app may open a socket at all: with no Wi-Fi and no SIM data
    /// every connection fails with "unreachable" before the firewall's redirect to the proxy can happen. The
    /// gnirehtet VPN app gives the profile's user such a network over the cable. No relay is started for it: the
    /// VPN has nowhere to send packets, and the engine's firewall already redirects each TCP connection and DNS
    /// query to the loopback proxy and rejects the rest, so this network carries nothing and cannot be a way around the proxy.
    static func ensureNetwork(adb: URL, serial: String, user: Int, apk: URL? = USBTether.Tools.bundled?.apk) async throws {
        if await USBTether.isConnected(adb: adb, serial: serial, user: user) { return }
        guard let apk else { throw BridgeError("Bản Phone Farm này thiếu gnirehtet.apk. Hãy cập nhật app.") }
        func adbRun(_ arguments: [String], timeout: TimeInterval = 30) async -> CommandResult? {
            guard let command = try? RunningCommand(adb, arguments: ["-s", serial] + arguments) else { return nil }
            return await command.result(timeout: timeout)
        }
        let package = USBTether.package
        let listed = await adbRun(["shell", "pm", "list", "packages", "--user", String(user), package])
        let installedForUser = listed.map { String(decoding: $0.data, as: UTF8.self).contains("package:" + package) } ?? false
        let installedCode = await USBTether.installedVersionCode(serial: serial, adb: adb)
        if !installedForUser || installedCode < USBTether.apkVersionCode {
            var install = await adbRun(["install", "--user", String(user), "-r", apk.path], timeout: 120)
            if install?.status != 0, install?.diagnostics.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE") == true {
                _ = await adbRun(["shell", "pm", "uninstall", package], timeout: 60)
                install = await adbRun(["install", "--user", String(user), apk.path], timeout: 120)
            }
            guard install?.status == 0 else {
                throw BridgeError("Không cài được app mạng USB lên điện thoại. " + (install?.diagnostics ?? ""))
            }
        }
        // Granting the VPN consent here avoids the "Connection request" dialog.
        _ = await adbRun(["shell", "appops", "set", "--user", String(user), package, "ACTIVATE_VPN", "allow"], timeout: 10)
        _ = await adbRun(["shell", "am", "force-stop", package], timeout: 15)
        // The tunnel app can take a while to come up on a user that has only just started, so a second try follows the first.
        for attempt in 1...2 {
            if attempt > 1 {
                ROMDebugLog.record(serial, "mạng USB (tun0) user \(user): chưa lên sau lần \(attempt - 1), khởi động lại app mạng USB")
                _ = await adbRun(["shell", "am", "force-stop", package], timeout: 15)
            }
            let start = await adbRun(["shell", "am", "start", "--user", String(user), "-a", "com.genymobile.gnirehtet.START",
                                      "-n", USBTether.activity, "--esa", "dnsServers", "8.8.8.8,1.1.1.1"])
            guard start?.status == 0, start?.output.contains("Error") != true else {
                ROMDebugLog.record(serial, "mạng USB (tun0) user \(user): am start lỗi · \(start?.diagnostics ?? "không chạy được lệnh")")
                throw BridgeError("Không bật được mạng USB trên điện thoại. " + (start?.diagnostics ?? ""))
            }
            for _ in 0..<40 {
                if await USBTether.isConnected(adb: adb, serial: serial, user: user) { return }
                try await Task.sleep(for: .milliseconds(500))
            }
        }
        throw BridgeError("Mạng USB trên điện thoại chưa bật. Mở khóa điện thoại và thử lại.")
    }

    /// `adb reverse tcp:19081 tcp:PORT`, replacing a mapping left by another port; checked by reading it back.
    static func pointPhoneAtBridge(adb: URL, serial: String, port: Int) async throws {
        func adbRun(_ arguments: [String]) async -> CommandResult? {
            guard let command = try? RunningCommand(adb, arguments: ["-s", serial] + arguments) else { return nil }
            return await command.result(timeout: 15)
        }
        if let list = await adbRun(["reverse", "--list"]), reverseIsSet(String(decoding: list.data, as: UTF8.self), port: port) { return }
        _ = await adbRun(["reverse", "--remove", "tcp:\(phonePort)"])
        _ = await adbRun(["reverse", "tcp:\(phonePort)", "tcp:\(port)"])
        guard let list = await adbRun(["reverse", "--list"]), reverseIsSet(String(decoding: list.data, as: UTF8.self), port: port) else {
            throw BridgeError("Chưa nối được cổng USB tới điện thoại \(serial) (adb reverse). Kiểm tra cáp và ADB.")
        }
    }
}

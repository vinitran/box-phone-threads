import Foundation

/// Checks a proxy from this computer (an HTTPS request through it) before it is saved for a profile.
/// It needs neither the phone's network nor the profile to be the one in use, so a proxy can be added or replaced for
/// any profile and is simply used the next time the phone switches to it.
enum ProxyReachability {
    static let testURL = "https://www.google.com/generate_204"

    /// curl config read from stdin, so the proxy login never appears in the process arguments.
    static func curlConfig(for proxy: ROMProxyConfiguration) -> String {
        func quoted(_ value: String) -> String {
            "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var lines = ["proxy = " + quoted("http://\(proxy.serverIp ?? proxy.host):\(proxy.port)")]
        if !proxy.username.isEmpty || !proxy.password.isEmpty { lines.append("proxy-user = " + quoted("\(proxy.username):\(proxy.password)")) }
        lines += ["silent", "show-error", "max-time = 20", "connect-timeout = 10", "output = \"/dev/null\"",
                  "write-out = \"%{http_code}\"", "url = " + quoted(testURL)]
        return lines.joined(separator: "\n") + "\n"
    }

    /// Turns curl's HTTP status and exit code into nil (proxy works) or the reason it does not.
    static func problem(httpStatus: Int, exitCode: Int32, detail: String = "") -> ROMError? {
        if httpStatus == 407 { return .proxyAuthentication }
        if exitCode == 0, (200..<400).contains(httpStatus) { return nil }
        let reason: String
        switch exitCode {
        case 7: reason = "không kết nối được tới proxy (bị từ chối)"
        case 28: reason = "proxy không trả lời kịp (quá thời gian chờ)"
        case 5, 6: reason = "không tìm thấy máy chủ proxy"
        case 56, 35, 52: reason = "proxy ngắt kết nối giữa chừng"
        default: reason = exitCode == 0 ? "proxy trả về mã HTTP \(httpStatus)" : "lỗi \(exitCode)\(detail.isEmpty ? "" : ": " + detail)"
        }
        return .proxyNotWorking(reason)
    }

    static func check(_ proxy: ROMProxyConfiguration, curl: String = "/usr/bin/curl") async throws {
        let config = curlConfig(for: proxy)
        let outcome: (Int, Int32, String) = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                let executable = FileManager.default.isExecutableFile(atPath: curl) ? curl : "/usr/bin/env"
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = (executable == curl ? [] : ["curl"]) + ["-K", "-"]
                let input = Pipe(), output = Pipe(), errors = Pipe()
                process.standardInput = input; process.standardOutput = output; process.standardError = errors
                do { try process.run() } catch { return continuation.resume(throwing: ROMError.proxyNotWorking("không chạy được curl để kiểm tra")) }
                input.fileHandleForWriting.write(Data(config.utf8)); try? input.fileHandleForWriting.close()
                let out = output.fileHandleForReading.readDataToEndOfFile()
                let err = errors.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let status = Int(String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                let detail = String(decoding: err, as: UTF8.self).replacingOccurrences(of: proxy.password.isEmpty ? "\u{0}" : proxy.password, with: "***")
                continuation.resume(returning: (status, process.terminationStatus, String(detail.prefix(120))))
            }
        }
        if let error = problem(httpStatus: outcome.0, exitCode: outcome.1, detail: outcome.2) { throw error }
    }

    /// What curl's exit code says about whether a proxy's port can be reached at all: false when nothing
    /// answers there (refused, timed out, host not found), true when the proxy answered (any HTTP status,
    /// 407 included), nil when it connected but failed later and the phone's own check should decide.
    static func portReachable(exitCode: Int32) -> Bool? {
        switch exitCode {
        case 0: return true
        case 5, 6, 7, 28: return false
        default: return nil
        }
    }

    /// Whether this computer can reach a proxy's host:port, without its login (a live proxy answers 407).
    /// For a USB-only profile the bridge on this computer is what connects to the proxy, so an unreachable port
    /// here is a dead proxy, known in seconds instead of after the phone's DNS check times out three times.
    /// nil when it could not tell.
    static func portReachable(host: String, port: Int, curl: String = "/usr/bin/curl") async -> Bool? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                let executable = FileManager.default.isExecutableFile(atPath: curl) ? curl : "/usr/bin/env"
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = (executable == curl ? [] : ["curl"]) + ["-s", "-o", "/dev/null", "--connect-timeout", "6",
                    "--max-time", "12", "-x", "http://\(host):\(port)", "http://www.google.com/generate_204"]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do { try process.run() } catch { return continuation.resume(returning: nil) }
                process.waitUntilExit()
                continuation.resume(returning: portReachable(exitCode: process.terminationStatus))
            }
        }
    }
}

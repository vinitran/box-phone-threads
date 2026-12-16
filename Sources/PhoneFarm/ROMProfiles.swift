import Foundation

struct ROMProfile: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let userId: Int
    let name: String
    let proxy: ROMProxyStatus?
    var state: String? = nil
    var userID: Int { userId }
    var isDeleting: Bool { state == "deleting" }
    var canRotate: Bool { userID >= 0 && (state == nil || state == "ready") && proxy?.enforced == true }
    /// The profile's proxy is reached only through the USB cable and the bridge on the computer.
    var usesUSB: Bool { proxy?.usesUSB == true }
}

struct ROMProxyStatus: Decodable, Equatable, Sendable {
    let type: String
    let host: String?
    let port: Int?
    let routing: String?
    let transport: String?
    let authenticated: Bool?
    var address: String? { host.flatMap { host in port.map { "\(host):\($0)" } } }
    /// "device": the phone connects to the proxy itself. "adb-reverse": only through the USB cable and the computer.
    var enforced: Bool { type == "http" && routing == "enforced" && (transport == "device" || transport == "adb-reverse") }
    var usesUSB: Bool { type == "http" && routing == "enforced" && transport == "adb-reverse" }
}

struct ROMNetworkGuard: Decodable, Equatable, Sendable {
    let required: Bool?
    let engineRunning: Bool?
    let ipv4Guard: Bool?
    let ipv6Guard: Bool?
    let tcpDnsRedirect: Bool?
    let protectedUserId: Int?
    let inactiveUserApps: String?
    /// "proxy" (the phone reaches the proxy), "usb" (loopback only: through the cable) or "sim".
    var mode: String? = nil
    func protects(_ user: Int) -> Bool {
        required == true && engineRunning == true && ipv4Guard == true && ipv6Guard == true
            && tcpDnsRedirect == true && protectedUserId == user && inactiveUserApps == "blocked"
    }
}

struct ROMProfileList: Decodable, Sendable {
    let activeUser: Int
    let profiles: [ROMProfile]
    let maxProfiles: Int
    let networkGuard: ROMNetworkGuard?
    var capabilities: [String]? = nil
    var active: ROMProfile? { profiles.first { $0.userId == activeUser } }
}

/// Secrets travel only over stdin to the phone's root API; never persist this request on the Mac.
struct ROMProxyConfiguration: Encodable, Sendable {
    let type = "http"
    let host: String
    let port: Int
    let username: String
    let password: String
    let exclusions: [String] = []
    /// "adb-reverse" keeps a USB-only profile USB-only when its proxy is replaced.
    var transport = "device"
    let routing = "enforced"
    /// IPv4 of the proxy, looked up here. When the profile in use has a dead proxy the phone has no DNS, so it
    /// could not resolve a new proxy's host name and the test would fail; with the address given it connects directly.
    let serverIp: String?

    /// First IPv4 address of `host` as this computer sees it; nil when it is already an IP or cannot be resolved.
    static func resolveIPv4(_ host: String) -> String? {
        var hints = addrinfo(); hints.ai_family = AF_INET
        #if os(Linux)
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #else
        hints.ai_socktype = SOCK_STREAM
        #endif
        var found: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &found) == 0, let first = found else { return nil }
        defer { freeaddrinfo(found) }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard var address = first.pointee.ai_addr?.withMemoryRebound(to: sockaddr_in.self, capacity: 1, { $0.pointee.sin_addr }),
              inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return String(cString: buffer)
    }

    init(line: String) throws {
        guard let proxy = ProxyProfile(line: line) else { throw ROMError.invalidProxy }
        try self.init(host: proxy.endpoint.host, port: String(proxy.endpoint.port),
                      username: proxy.login?.username ?? "", password: proxy.login?.password ?? "")
    }

    init(host: String, port: String, username: String, password: String,
         resolve: (String) -> String? = ROMProxyConfiguration.resolveIPv4) throws {
        guard let proxy = ProxyProfile(host: host, port: port, username: username, password: password),
              username.utf16.count <= 256, password.utf16.count <= 1024 else {
            throw ROMError.invalidProxy
        }
        self.host = proxy.endpoint.host; self.port = proxy.endpoint.port
        self.username = username; self.password = password
        self.serverIp = resolve(proxy.endpoint.host)
    }
}

enum ROMError: LocalizedError, Equatable {
    case unavailable, busy, resultUnknown, invalidResponse, invalidProxy, proxyRequired, proxyTestFailed, duplicateProxy, proxyAuthentication, failed, switchTimedOut, wrongProfile, notProtected, notProtectedBecause(String), proxyUnreachable, proxyNotWorking(String), proxyPortClosed(String)
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Chưa kết nối được ROM Profiles API v1. Kiểm tra root và engine trên điện thoại."
        case .busy: return "Điện thoại đang xử lý tác vụ khác. Chờ hoàn tất rồi làm mới."
        case .resultUnknown: return "Chưa xác định được kết quả trên điện thoại. Bấm Làm mới để đối chiếu trước khi thử lại; app không tự tạo hoặc chuyển thêm profile."
        case .invalidResponse: return "Engine trả về dữ liệu không hợp lệ hoặc phiên bản API chưa được hỗ trợ."
        case .invalidProxy: return "Dán proxy HTTP dạng host:port:username:password hoặc host:port, với cổng 1–65535."
        case .proxyRequired: return "Profile mới bắt buộc có proxy HTTP riêng. Dán proxy và kiểm tra trước khi tạo."
        case .proxyTestFailed: return "Không gọi được HTTPS để đọc IP qua proxy. Đã dừng trước khi lưu proxy hoặc tạo profile; kiểm tra proxy, mạng hoặc thử lại."
        case .duplicateProxy: return "Host:cổng proxy này đã thuộc profile khác. Hãy dùng một proxy riêng cho profile này."
        case .proxyAuthentication: return "Proxy từ chối xác thực (HTTP 407). Kiểm tra lại username/mật khẩu hoặc thay proxy cho profile này."
        case .failed: return "Engine không hoàn tất thao tác. Kiểm tra trạng thái trên điện thoại rồi làm mới."
        case .switchTimedOut: return "Điện thoại không chuyển hoặc dừng được người dùng Android kịp thời, nên engine đã lùi về profile cũ. Profile đã tạo vẫn còn. Làm mới rồi chọn lại profile; nếu vẫn lỗi, cài lại engine ROM Profiles bản mới nhất lên điện thoại."
        case .wrongProfile: return "Profile trên điện thoại đã thay đổi. Tác vụ đã dừng để tránh dùng nhầm tài khoản."
        case .notProtected: return "Chưa xác minh được proxy và chặn mạng giữa các profile. Thao tác Threads đang khóa."
        case .notProtectedBecause(let reason): return "Chưa xác minh được proxy và chặn mạng giữa các profile (\(reason)). Thao tác Threads đang khóa."
        case .proxyNotWorking(let reason): return "Proxy này không dùng được: \(reason). Chưa lưu gì cho profile; kiểm tra lại proxy rồi thử lại."
        case .proxyUnreachable: return "Proxy của profile này không ra được internet (quá thời gian chờ hoặc bị lỗi). Chưa mở Threads cho profile này."
        case .proxyPortClosed(let address): return "Máy tính không kết nối được tới proxy \(address) của profile này: proxy đã chết, hết hạn hoặc đổi cổng. Thay proxy khác cho profile này. Chưa mở Threads cho profile này."
        }
    }
}

struct ROMRequest: Encodable, Sendable {
    let apiVersion = 1
    let operation: String
    var userId: Int? = nil
    var backupCurrent: Bool? = nil
    var proxy: ROMProxyConfiguration? = nil
    var expectedProfileId: String? = nil
    var confirmDeletion: Bool? = nil
    var name: String? = nil
    /// proxy.transport: "adb-reverse" (USB cable and computer only) or "device" (the phone's own network).
    var transport: String? = nil
}

struct ROMReply: Sendable {
    let data: Data
    func decode<T: Decodable>(_ type: T.Type) throws -> T { try JSONDecoder().decode(type, from: data) }
    var passed: Bool { (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["passed"] as? Bool == true }
    /// The checks of a network.verify reply in one line, for the debug log (no body, no addresses but the egress IP).
    var verifySummary: String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "không đọc được phản hồi" }
        let report = object["report"] as? [String: Any] ?? [:]
        func value(_ key: String) -> String { report[key].map { "\($0)" } ?? "-" }
        let status = (report["httpResponse"] as? String)?.split(separator: "\r\n").first.map(String.init) ?? "-"
        return "passed=\(object["passed"] as? Bool == true) dnsError=\(value("dnsError")) httpConnected=\((report["httpConnected"] as? Bool).map(String.init(describing:)) ?? "-") httpError=\(value("httpError")) http=\(status)"
    }
    var egressIP: String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let report = object["report"] as? [String: Any], report["httpStatus"] as? Int == 200 else { return nil }
        return (report["egress"] as? [String: Any])?["ip"] as? String
    }
}

struct ROMProfilesClient: Sendable {
    typealias Transport = @Sendable (Data, TimeInterval) async throws -> CommandResult
    private let transport: Transport
    /// Set for a real phone: every call is then written to the debug log (operation, result, time), never its content.
    private let logSerial: String?
    init(transport: @escaping Transport) { self.transport = transport; logSerial = nil }
    init(adb: URL, serial: String) {
        logSerial = serial
        transport = { data, timeout in
            if let operation = ROMDetachedRPC.operation(of: data), ROMDetachedRPC.isDetached(operation: operation) {
                return await ROMDetachedRPC.run(adb: adb, serial: serial, data: data, timeout: timeout)
            }
            let command = try RunningCommand(adb, arguments: ["-s", serial, "shell", "su", "-c",
                "'CLASSPATH=/data/adb/romprofiles/manager.apk /system/bin/app_process / vn.romprofiles.Backend rpc 0'"], input: data)
            return await command.result(timeout: timeout, outputLimit: 2_000_000)
        }
    }
    func call(_ request: ROMRequest, timeout: TimeInterval = 240, busyRetries: Int = 3) async throws -> ROMReply {
        let data = try JSONEncoder().encode(request)
        let started = Date()
        func note(_ outcome: String) {
            guard let logSerial, request.operation != "profile.list" || outcome != "ok" else { return }
            let user = request.userId.map { " user=\($0)" } ?? ""
            ROMDebugLog.record(logSerial, "rpc \(request.operation)\(user) → \(outcome) (\(Int(Date().timeIntervalSince(started))) s)")
        }
        var busyUsed = 0
        var transportRetries = 0
        while true {
            try Task.checkCancellation()
            let result: CommandResult
            do { result = try await transport(data, timeout) }
            catch { note("không chạy được lệnh trên điện thoại"); throw ROMError.resultUnknown }
            // A transport failure can happen after a mutation committed. Never retry it.
            struct Envelope: Decodable { let apiVersion: Int; let ok: Bool; let errorCode: String?; let error: String? }
            guard let envelope = try? JSONDecoder().decode(Envelope.self, from: result.data) else {
                note("phản hồi không đọc được (mã thoát \(result.status), \(result.data.count) byte)")
                // adb can drop for a second right after a profile switch. A read changes nothing, so it is asked again.
                if Self.readOnlyOperations.contains(request.operation), result.status != 0, transportRetries < Self.readRetries {
                    transportRetries += 1
                    try await Task.sleep(for: Self.readRetryDelay)
                    continue
                }
                throw result.status == 0 ? ROMError.invalidResponse : ROMError.resultUnknown
            }
            guard envelope.apiVersion == 1 else { note("apiVersion \(envelope.apiVersion)"); throw ROMError.invalidResponse }
            if envelope.ok {
                guard result.status == 0 else { note("ok nhưng mã thoát \(result.status)"); throw ROMError.resultUnknown }
                note("ok")
                return ROMReply(data: result.data)
            }
            // The engine's own words are kept for the log only; the app shows fixed messages.
            note("lỗi \(envelope.errorCode ?? "-"): \(String((envelope.error ?? "").prefix(160)))")
            if envelope.errorCode == "BUSY" {
                guard busyUsed < busyRetries else { throw ROMError.busy }
                busyUsed += 1
                try await Task.sleep(for: .seconds(1))
                continue
            }
            if envelope.errorCode == "RESULT_UNKNOWN" { throw ROMError.resultUnknown }
            if envelope.error?.contains("Profile UUID changed") == true || envelope.error?.contains("Android user generation changed") == true { throw ROMError.wrongProfile }
            // Map known errors to fixed messages; never echo potentially sensitive backend text.
            if envelope.error?.contains("CONNECT status 407") == true { throw ROMError.proxyAuthentication }
            if envelope.errorCode == "PROXY_REQUIRED" { throw ROMError.proxyRequired }
            if envelope.errorCode == "PROXY_TEST_FAILED" { throw ROMError.proxyTestFailed }
            if envelope.errorCode == "DUPLICATE_PROXY" { throw ROMError.duplicateProxy }
            // The engine ran an Android `am` command (switch or stop a user) that never finished and rolled back.
            if envelope.error?.hasPrefix("Timed out: am") == true { throw ROMError.switchTimedOut }
            throw ROMError.failed
        }
    }
    /// Operations that only read the phone. Never add one that creates, switches, deletes or edits a profile: a
    /// failed transport can happen after such a change committed.
    static let readOnlyOperations: Set<String> = ["profile.list", "proxy.status", "network.verify", "proxy.egress"]
    static let readRetries = 2
    static var readRetryDelay: Duration = .seconds(2)
    /// Moves the profile's saved proxy between the phone's own network and the USB cable. The bridge on the computer
    /// has to be running first for "adb-reverse": the engine tries the proxy through it before it changes anything.
    func setTransport(user: Int, usb: Bool) async throws {
        _ = try await call(ROMRequest(operation: "proxy.transport", userId: user, transport: usb ? "adb-reverse" : "device"), timeout: 150)
    }
    func list() async throws -> ROMProfileList {
        let list = try await call(ROMRequest(operation: "profile.list"), timeout: 20).decode(ROMProfileList.self)
        guard list.active != nil, !list.profiles.isEmpty, list.profiles.allSatisfy({ $0.userID >= 0 && UUID(uuidString: $0.id) != nil }),
              Set(list.profiles.map(\.id)).count == list.profiles.count,
              Set(list.profiles.map(\.userID)).count == list.profiles.count else { throw ROMError.invalidResponse }
        return list
    }
}

struct ROMSession: Equatable, Sendable {
    let profileID: String
    let userID: Int
    var mediaRoot: String { "/storage/emulated/\(userID)/Pictures/" }
}

/// Task-local bindings pin a whole automation to its original account. The registry fences manual
/// actions too, and is locked before any engine mutation, including across async suspension points.
enum ROMTaskContext { @TaskLocal static var session: ROMSession? }
final class ROMRuntime: @unchecked Sendable {
    static let shared = ROMRuntime()
    private let lock = NSLock()
    private var managed: Set<String> = []
    private var sessions: [String: ROMSession] = [:]
    func set(_ serial: String, managed: Bool, session: ROMSession?) {
        lock.lock(); defer { lock.unlock() }
        if managed { self.managed.insert(serial) } else { self.managed.remove(serial) }
        sessions[serial] = session
    }
    func session(_ serial: String) throws -> ROMSession? {
        lock.lock(); defer { lock.unlock() }
        if managed.contains(serial) && sessions[serial] == nil { throw ROMError.busy }
        if let expected = ROMTaskContext.session, expected != sessions[serial] { throw ROMError.wrongProfile }
        return ROMTaskContext.session ?? sessions[serial]
    }
    func namespace(_ serial: String) throws -> String {
        let session = try self.session(serial)
        return session.map { serial + ".rom." + $0.profileID } ?? serial
    }
    static func checkForeground(_ session: ROMSession?, adb: URL, serial: String) async throws {
        guard let session else { return }
        // No answer is not another profile: the USB link can reset for a second or two (adbd restarts), so ask again.
        for attempt in 0...foregroundRetries {
            let result = await (try RunningCommand(adb, arguments: ["-s", serial, "shell", "am", "get-current-user"])).result(timeout: 8)
            if result.status == 0 {
                guard Int(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) == session.userID else { throw ROMError.wrongProfile }
                return
            }
            if attempt < foregroundRetries { try await Task.sleep(for: foregroundRetryDelay) }
        }
        throw ROMError.wrongProfile
    }
    static let foregroundRetries = 2
    static var foregroundRetryDelay: Duration = .seconds(2)
}

import Foundation
#if canImport(Combine)
import Combine
#endif

@MainActor
final class DeviceManager: ObservableObject {
    @Published private(set) var devices: [AndroidDevice] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var hasLoaded = false
    @Published private(set) var adbError: String?
    @Published private(set) var scrcpyAvailable = false
    @Published private(set) var sessions: [String: RunningCommand] = [:]
    @Published private(set) var stopping: Set<String> = []
    @Published private(set) var runningThreads: Set<String> = []
    @Published private(set) var stoppingThreads: Set<String> = []
    @Published private(set) var profileRotation: [String: ROMProfileRotation.Status] = [:]
    /// Per-profile table of the rest-window runner: who is active, resting, locked or turned off.
    @Published private(set) var profileSchedules: [String: [ROMProfileSchedule.Entry]] = [:]
    @Published private(set) var installingAPK: Set<String> = []
    @Published private(set) var updatingProfile: Set<String> = []
    /// Identity files read from each phone (/sdcard/PhoneFarm/device.json), kept while offline.
    @Published private(set) var identities: [String: DeviceIdentity] = [:]
    @Published private(set) var romDevices: Set<String> = []
    @Published private(set) var romChecking: Set<String> = []
    @Published private(set) var romNeedsReconcile: Set<String> = []
    @Published private(set) var romBusy: Set<String> = []
    @Published private(set) var romInstalling: Set<String> = []
    @Published private(set) var romProfiles: [String: ROMProfileList] = [:]
    @Published private(set) var romErrors: [String: String] = [:]
    @Published private(set) var romVerified: Set<String> = []
    @Published var manualDevices: Set<String> = []
    private var romGenerations: [String: Int] = [:]
    private var romLastPoll: [String: Date] = [:]
    /// Background profile-list checks that failed in a row. One adb or engine hiccup must not stop a run.
    private var romPollFailures: [String: Int] = [:]
    /// Set when a failed round found the active profile's proxy without internet.
    private var romProxyDown: Set<String> = []
    /// When each phone's network and exit IP were last checked during a Threads run (every 15 minutes).
    private var lastNetworkCheck: [String: Date] = [:]
    private var identitiesChecked: Set<String> = []
    /// Phones whose display panel is kept off ("Tắt màn hình"), from each phone's identity file.
    @Published private(set) var screenOff: Set<String> = []
    @Published private(set) var screenBusy: Set<String> = []
    @Published private(set) var screenErrors: [String: String] = [:]
    /// When the panel was last turned off and under which profile, to turn it off again after a switch.
    private var screenApplied: [String: (at: Date, user: Int?)] = [:]
    nonisolated static let screenReapplyInterval: TimeInterval = 30

    enum TetherState: Equatable {
        case starting
        /// Online through the phone's proxy; ip is the address websites see.
        case on(ip: String?)
        /// No proxy saved: the phone gets no internet and no action runs on it.
        case needsProxy
        case failed(String)
        /// Through the proxy over the phone's own Wi-Fi or SIM; ip is nil until it is checked.
        case phoneNetwork(ip: String?)
    }
    /// How a phone reaches the internet, chosen per phone with the button on its card.
    enum NetworkMode: String {
        /// Over the USB cable through the phone's proxy; Wi-Fi and SIM are turned off.
        case usb
        /// The phone's own Wi-Fi or SIM, still through the phone's proxy.
        case phone
    }
    /// Internet over the USB cable per connected phone, started automatically on connect.
    @Published private(set) var tether: [String: TetherState] = [:]
    /// Phones switched to their own network; every other phone uses the USB tunnel.
    @Published private(set) var phoneNetworkDevices: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: "phoneNetworkDevices") ?? [])
    private var relays: [String: RunningCommand] = [:]
    private var relayPorts: [String: Int] = [:]
    /// Required apps (Gboard, Threads, Instagram) missing on each connected phone, checked once per connection.
    /// An empty list means the phone was checked and has all of them; no entry means not checked yet.
    @Published private(set) var missingApps: [String: [AppBundles.App]] = [:]
    private var appsChecked: Set<String> = []

    enum BundleStatus: Equatable {
        case idle, working(String), ready(String), failed(String)
    }
    /// Whether the Threads/Instagram APKs are downloaded on this Mac and ready to install.
    @Published private(set) var bundleStatus: BundleStatus = .idle
    private var bundlesTask: Task<[AppBundles.Prepared], Error>?
    private var bundlesPreparedAt: Date?
    @Published private(set) var nextThreadsRun: [String: Date] = [:]
    @Published private(set) var activities: [String: Activity] = [:]
    /// When each "serial/profile" was last reported to Telegram as needing verification.
    private var verificationReported: [String: Date] = [:]
    @Published private(set) var storageError: String?
    @Published private(set) var savedProxies: [String: PhoneFarmStore.SavedProxy] = [:]
    /// Comments submitted since local midnight, keyed by serial.
    @Published private(set) var commentsToday: [String: Int] = [:]
    @Published var actionError: ActionError?

    private let storage: PhoneFarmStore?
    private var threadsSessions: [String: ROMSession] = [:]
    private var threadsTasks: [String: Task<Void, Never>] = [:]
    private var photoCleanupTasks: [String: Task<Void, Never>] = [:]
    /// Why the app itself stopped a device's run (USB gone, profile changed…), as opposed to the Stop button.
    private var autoStopReasons: [String: String] = [:]
    /// Rotation runs waiting to start again after such a stop or an error, and how many times in a row.
    private var waitingToResume: Set<String> = []
    private var rotationResumeAttempts: [String: Int] = [:]

    init() {
        switch PhoneFarmStore.shared {
        case .success(let store):
            storage = store
            do {
                devices = try store.devices()
                try reloadSavedProxies()
                reloadCommentCounts()
            } catch {
                storageError = error.localizedDescription
            }
        case .failure(let error):
            storage = nil
            storageError = error.localizedDescription
        }
    }

    func reloadSavedProxies() throws {
        guard let storage else { return }
        var saved: [String: PhoneFarmStore.SavedProxy] = [:]
        for device in devices { saved[device.id] = try storage.savedProxy(serial: device.serial) }
        savedProxies = saved
    }

    func reloadCommentCounts() {
        guard let storage else { return }
        do {
            let counts = try storage.commentCounts(since: Calendar.current.startOfDay(for: Date()))
            if counts != commentsToday { commentsToday = counts }
        } catch {
            storageError = error.localizedDescription
        }
    }

    private func recordResult(_ device: AndroidDevice, runID: String, message: String, hasIssue: Bool) {
        if hasIssue { RunLog.error("Kết quả lượt: " + message) } else { RunLog.info("Kết quả lượt: " + message) }
        do { try storage?.finishRun(id: runID, message: message, hasIssue: hasIssue) }
        catch { storageError = error.localizedDescription }
        updateThreadsActivity(device, progress: DeviceProgress(message: message), hasIssue: hasIssue)
        reloadCommentCounts()
    }

    struct ActionError: Identifiable {
        let id = UUID()
        let title: String
        let details: String
    }

    struct Activity {
        let progress: DeviceProgress
        var hasIssue = false
        var startedAt: Date?
    }

    func reportActivity(_ device: AndroidDevice, progress: DeviceProgress, hasIssue: Bool = false) {
        guard !runningThreads.contains(device.id) else { return }
        activities[device.id] = Activity(progress: progress, hasIssue: hasIssue)
    }

    private func updateThreadsActivity(_ device: AndroidDevice, progress: DeviceProgress, hasIssue: Bool = false) {
        activities[device.id] = Activity(progress: progress, hasIssue: hasIssue,
                                         startedAt: activities[device.id]?.startedAt)
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer {
            hasLoaded = true
            isRefreshing = false
        }
        scrcpyAvailable = ToolPaths.scrcpy() != nil

        guard let adb = ToolPaths.adb() else {
            adbError = "Chưa tìm thấy ADB. Cài Android Platform Tools bằng lệnh brew install --cask android-platform-tools."
            return
        }

        do {
            let command = try RunningCommand(adb, arguments: ["devices", "-l"])
            let result = await command.result(timeout: 8)
            guard result.status == 0, let discovered = AndroidDevice.parseList(result.output) else {
                adbError = result.diagnostics.isEmpty
                    ? "ADB không trả về danh sách thiết bị. Hãy thử làm mới." : result.diagnostics
                return
            }
            if let storage {
                do {
                    try storage.remember(discovered)
                    let connected = Set(discovered.map(\.serial))
                    devices = (discovered + (try storage.devices()).filter { !connected.contains($0.serial) })
                        .sorted { $0.serial < $1.serial }
                    try reloadSavedProxies()
                    storageError = nil
                    reloadCommentCounts()
                } catch {
                    devices = discovered
                    storageError = error.localizedDescription
                }
            } else {
                devices = discovered
            }
            checkInstalledApps()
            checkIdentities()
            adbError = nil
            pollROMProfiles()
            keepScreensOff(adb: adb)
            cleanSubmittedPhotos(adb: adb)
        } catch {
            adbError = error.localizedDescription
        }
    }

    private func cleanSubmittedPhotos(adb: URL) {
        guard let storage else { return }
        for device in devices where device.isReady && photoCleanupTasks[device.serial] == nil && !romChecking.contains(device.id) && !romBusy.contains(device.id) {
            if romDevices.contains(device.id) && !romVerified.contains(device.id) { continue }
            do {
                guard try storage.submittedPhotos(serial: device.serial).contains(where: { $0.removeAfter <= Date() }) else { continue }
            } catch {
                storageError = error.localizedDescription
                continue
            }
            photoCleanupTasks[device.serial] = Task {
                defer { photoCleanupTasks.removeValue(forKey: device.serial) }
                do { try await ThreadsAttachments.cleanupSubmitted(adb: adb, serial: device.serial) }
                catch is CancellationError { }
                catch { storageError = error.localizedDescription }
            }
        }
    }

    /// The phone's own proxy comes first, so a phone keeps its proxy on another Mac.
    func proxyAddress(_ device: AndroidDevice) -> String? {
        if romDevices.contains(device.id) { return romProfiles[device.id]?.active?.proxy?.address }
        if let address = identities[device.id]?.proxyAddress { return address }
        guard let saved = savedProxies[device.id], saved.isActive else { return nil }
        return saved.endpoint?.address
    }

    /// The proxy the phone's USB tunnel goes through, with its login. The phone's file comes first.
    func tunnelProxy(_ device: AndroidDevice) throws -> ProxyProfile? {
        if let line = identities[device.id]?.proxy, let profile = ProxyProfile(line: line) { return profile }
        guard let saved = savedProxies[device.id], saved.isActive else { return nil }
        guard let profile = saved.profile else {
            // Never fall back to the Mac's own network for a phone that has a proxy.
            throw USBTether.TetherError("Chưa có mật khẩu proxy \(saved.endpoint?.address ?? "") (bản cũ lưu trong Keychain). Bấm Proxy và nhập lại proxy.")
        }
        return profile
    }

    // MARK: Internet over USB through the phone's proxy, or the phone's own network

    func networkMode(_ device: AndroidDevice) -> NetworkMode {
        romDevices.contains(device.id) || phoneNetworkDevices.contains(device.id) ? .phone : .usb
    }

    /// Switches the phone between the USB tunnel and its own Wi-Fi/SIM, and remembers the choice.
    func setNetworkMode(_ device: AndroidDevice, _ mode: NetworkMode) async {
        guard !romDevices.contains(device.id), !romChecking.contains(device.id) else { return }
        guard tether[device.id] != .starting, !runningThreads.contains(device.id) else { return }
        if mode == .phone { phoneNetworkDevices.insert(device.id) } else { phoneNetworkDevices.remove(device.id) }
        UserDefaults.standard.set(phoneNetworkDevices.sorted(), forKey: "phoneNetworkDevices")
        await startTether(device)
    }

    /// Brings up the phone's chosen network. Also used after the proxy changes: the phone's
    /// tunnel reconnects to the new relay by itself.
    func startTether(_ device: AndroidDevice) async {
        guard !romChecking.contains(device.id) else { return }
        if romDevices.contains(device.id) { await refreshROMProfiles(device); return }
        guard device.isReady, tether[device.id] != .starting, let adb = ToolPaths.adb() else { return }
        if networkMode(device) == .phone {
            await usePhoneNetwork(device, adb: adb)
            return
        }
        guard let tools = USBTether.Tools.bundled else {
            tether[device.id] = .failed("Bản Phone Farm này thiếu gnirehtet. Hãy cập nhật app.")
            return
        }
        tether[device.id] = .starting
        USBTether.log(device.serial, "start")
        // Re-read the phone's file, which may have a newer proxy than the one loaded on connect.
        await loadIdentity(device)
        do {
            guard let proxy = try tunnelProxy(device) else {
                // Phones never go online through the Mac's own network, nor without a proxy.
                relays.removeValue(forKey: device.id)?.stop()
                await USBTether.cutNetwork(serial: device.serial, adb: adb)
                USBTether.log(device.serial, "no proxy")
                tether[device.id] = .needsProxy
                return
            }
            USBTether.log(device.serial, "proxy " + proxy.endpoint.address)
            let port = relayPort(device)
            relays.removeValue(forKey: device.id)?.stop()
            // Let the old relay release the port before the new one listens on it.
            try await Task.sleep(for: .milliseconds(400))
            let relay = try USBTether.startRelay(tools: tools, adb: adb, port: port, proxy: proxy)
            relays[device.id] = relay
            watch(relay, device)
            try await Task.sleep(for: .milliseconds(300))
            try await USBTether.connect(serial: device.serial, tools: tools, adb: adb, port: port)
            guard relays[device.id] === relay else { return }
            tether[device.id] = .on(ip: nil)
            let ip = await USBTether.publicIP(adb: adb, serial: device.serial)
            guard relays[device.id] === relay else { return }
            USBTether.log(device.serial, "connected, ip " + (ip ?? "unknown"))
            tether[device.id] = ip == nil
                ? .failed("Đã bật VPN qua cáp nhưng điện thoại chưa ra được internet qua proxy \(proxy.endpoint.address). Kiểm tra proxy.")
                : .on(ip: ip)
        } catch {
            USBTether.log(device.serial, "failed: " + error.localizedDescription)
            tether[device.id] = .failed(error.localizedDescription)
        }
    }

    /// Runs the relay inside the phone's VPN app, over the phone's own Wi-Fi or SIM, still through its proxy.
    private func usePhoneNetwork(_ device: AndroidDevice, adb: URL) async {
        guard let tools = USBTether.Tools.bundled else {
            tether[device.id] = .failed("Bản Phone Farm này thiếu app VPN. Hãy cập nhật app.")
            return
        }
        tether[device.id] = .starting
        USBTether.log(device.serial, "phone network")
        relays.removeValue(forKey: device.id)?.stop()
        await loadIdentity(device)
        do {
            guard let proxy = try tunnelProxy(device) else {
                // Without a proxy the phone gets no internet at all.
                await USBTether.cutNetwork(serial: device.serial, adb: adb)
                USBTether.log(device.serial, "no proxy")
                tether[device.id] = .needsProxy
                return
            }
            USBTether.log(device.serial, "phone network, proxy " + proxy.endpoint.address)
            try await USBTether.connectLocal(serial: device.serial, tools: tools, adb: adb, proxy: proxy)
            guard networkMode(device) == .phone, relays[device.id] == nil else { return }
            tether[device.id] = .phoneNetwork(ip: nil)
            // Wi-Fi needs a few seconds to join its network after it is turned on.
            for attempt in 0..<4 {
                if attempt > 0 { try await Task.sleep(for: .seconds(3)) }
                let ip = await USBTether.publicIP(adb: adb, serial: device.serial)
                guard networkMode(device) == .phone, relays[device.id] == nil, tether[device.id] == .phoneNetwork(ip: nil) else { return }
                if let ip {
                    USBTether.log(device.serial, "phone network ip " + ip)
                    tether[device.id] = .phoneNetwork(ip: ip)
                    watchPhoneNetwork(device, adb: adb)
                    return
                }
            }
            USBTether.log(device.serial, "phone network: no internet through the proxy")
            tether[device.id] = .failed("Đã bật VPN nhưng điện thoại chưa ra được internet qua proxy \(proxy.endpoint.address) bằng Wi-Fi/SIM. Kiểm tra Wi-Fi và proxy.")
        } catch {
            USBTether.log(device.serial, "phone network failed: " + error.localizedDescription)
            await USBTether.cutNetwork(serial: device.serial, adb: adb)
            tether[device.id] = .failed(error.localizedDescription)
        }
    }

    /// With Wi-Fi/SIM on, a VPN that stops would let apps out without the proxy, so Phone Farm checks
    /// it every 15 seconds and turns Wi-Fi and data off when it is gone.
    private func watchPhoneNetwork(_ device: AndroidDevice, adb: URL) {
        Task {
            while case .phoneNetwork = tether[device.id], networkMode(device) == .phone, !romDevices.contains(device.id) {
                try? await Task.sleep(for: .seconds(15))
                guard !romDevices.contains(device.id), case .phoneNetwork = tether[device.id], networkMode(device) == .phone,
                      devices.contains(where: { $0.id == device.id && $0.isReady }) else { return }
                if await USBTether.isConnected(adb: adb, serial: device.serial) { continue }
                guard case .phoneNetwork = tether[device.id], networkMode(device) == .phone else { return }
                await USBTether.cutNetwork(serial: device.serial, adb: adb)
                USBTether.log(device.serial, "phone network: VPN gone, network cut")
                tether[device.id] = .failed("VPN trên điện thoại đã tắt nên Phone Farm đã tắt Wi-Fi/SIM để không ra internet ngoài proxy. Chuột phải biểu tượng mạng → Nối lại mạng.")
                return
            }
        }
    }

    private func relayPort(_ device: AndroidDevice) -> Int {
        if let port = relayPorts[device.id] { return port }
        let port = USBTether.firstPort + relayPorts.count
        relayPorts[device.id] = port
        return port
    }

    private func watch(_ relay: RunningCommand, _ device: AndroidDevice) {
        Task {
            let result = await relay.result(outputLimit: 16_000)
            USBTether.log(device.serial, "relay exited \(result.status): " + result.diagnostics)
            guard relays[device.id] === relay else { return }
            relays.removeValue(forKey: device.id)
            let reason = result.status == 3 ? "Không phân giải được địa chỉ proxy." : result.diagnostics
            tether[device.id] = .failed("Relay trên Mac đã dừng. " + reason)
        }
    }

    /// Every action on a phone needs its proxy: the tunnel must be up through it, over the USB
    /// cable or over the phone's own Wi-Fi/SIM.
    func isProxyReady(_ device: AndroidDevice) -> Bool {
        proxyBlockReason(device) == nil
    }

    /// Why actions are locked on this phone, or nil when its network is ready.
    func proxyBlockReason(_ device: AndroidDevice) -> String? {
        if romChecking.contains(device.id) { return "Đang nhận diện engine profile trên điện thoại." }
        if romDevices.contains(device.id) {
            if romBusy.contains(device.id) { return "Đang xử lý profile; các thao tác trên máy đang khóa." }
            if !romVerified.contains(device.id) { return romErrors[device.id] ?? "Mở Profiles để gắn và xác minh proxy riêng của profile đang dùng." }
        }
        switch tether[device.id] {
        case .on, .phoneNetwork(ip: .some): return nil
        case .phoneNetwork(ip: nil): return "Đang kiểm tra internet qua proxy bằng Wi-Fi/SIM của điện thoại."
        case .starting:
            return networkMode(device) == .phone
                ? "Đang nối internet qua proxy bằng Wi-Fi/SIM của điện thoại. Chờ một chút."
                : "Đang nối internet qua cáp USB và proxy. Chờ biểu tượng cáp chuyển xanh."
        case .failed(let message):
            return networkMode(device) == .phone
                ? "Chưa có internet qua proxy bằng Wi-Fi/SIM: \(message)"
                : "Chưa có internet qua proxy: \(message)"
        case .needsProxy, nil:
            return "Máy chưa gắn proxy. Bấm Proxy để gắn proxy trước khi thao tác."
        }
    }

    /// Shows why the action cannot run and returns false when the phone's proxy is not ready.
    private func requireProxy(_ device: AndroidDevice) -> Bool {
        guard let reason = proxyBlockReason(device) else { return true }
        actionError = ActionError(title: "\(displayName(device)): cần proxy", details: reason)
        return false
    }

    // MARK: Identity file on the phone

    func displayName(_ device: AndroidDevice) -> String {
        let name = identities[device.id]?.name?.trimmingCharacters(in: .whitespaces)
        return name?.isEmpty == false ? name! : device.name
    }

    private func checkIdentities() {
        let ready = Set(devices.filter(\.isReady).map(\.id))
        identitiesChecked.formIntersection(ready)
        for device in devices where device.isReady && !identitiesChecked.contains(device.id) {
            identitiesChecked.insert(device.id)
            romChecking.insert(device.id)
            Task {
                await detectROMProfiles(device)
                romChecking.remove(device.id)
                if romDevices.contains(device.id) {
                    await loadIdentity(device)
                    await refreshROMProfiles(device)
                    return
                }
                await loadIdentity(device)
                // The phone's own proxy is read first, so the tunnel starts with the right one.
                await startTether(device)
            }
        }
        for id in romDevices where !ready.contains(id) {
            romVerified.remove(id)
            ROMRuntime.shared.set(id, managed: true, session: nil)
            stopThreadsByID(id, reason: "Điện thoại mất kết nối USB")
        }
        for id in relays.keys where !ready.contains(id) {
            relays.removeValue(forKey: id)?.stop()
            tether.removeValue(forKey: id)
        }
    }

    func loadIdentity(_ device: AndroidDevice) async {
        guard let adb = ToolPaths.adb() else { return }
        if let identity = await DeviceIdentity.read(adb: adb, serial: device.serial) {
            identities[device.id] = identity
        } else {
            identities.removeValue(forKey: device.id)
        }
        // A phone that comes back (USB, reboot) gets its panel turned off again at once.
        if identities[device.id]?.screenOff == true { screenOff.insert(device.id) } else { screenOff.remove(device.id) }
        screenApplied.removeValue(forKey: device.id)
    }

    /// "Tắt màn hình" / "Bật màn hình". The choice is saved on the phone, so it holds through profile switches,
    /// reboots and another computer; the panel is turned off again whenever Android lights it.
    func setScreenOff(_ device: AndroidDevice, _ off: Bool) async {
        guard device.isReady, let adb = ToolPaths.adb(), screenBusy.insert(device.id).inserted else { return }
        defer { screenBusy.remove(device.id) }
        do {
            var identity = await DeviceIdentity.read(adb: adb, serial: device.serial) ?? DeviceIdentity()
            identity.screenOff = off ? true : nil
            try await DeviceIdentity.write(identity, adb: adb, serial: device.serial)
            identities[device.id] = identity
            if off { screenOff.insert(device.id) } else { screenOff.remove(device.id) }
            try await ScreenPower.set(on: !off, adb: adb, serial: device.serial)
            screenErrors.removeValue(forKey: device.id)
            if off { screenApplied[device.id] = (Date(), romProfiles[device.id]?.activeUser) } else { screenApplied.removeValue(forKey: device.id) }
            RunLog.info("Màn hình \(device.serial): \(off ? "tắt (máy vẫn chạy)" : "bật")")
        } catch {
            screenErrors[device.id] = error.localizedDescription
            actionError = ActionError(title: "Chưa \(off ? "tắt" : "bật") được màn hình \(displayName(device))", details: error.localizedDescription)
        }
    }

    /// Turns the panel off again on phones that should keep it off: right after the active profile changed,
    /// and every `screenReapplyInterval` seconds otherwise (Android lights it on a switch, wake or scrcpy exit).
    private func keepScreensOff(adb: URL) {
        for device in devices where device.isReady && screenOff.contains(device.id) && !screenBusy.contains(device.id)
            && !romBusy.contains(device.id) && !romChecking.contains(device.id) {
            let user = romProfiles[device.id]?.activeUser
            if let last = screenApplied[device.id], last.user == user,
               Date().timeIntervalSince(last.at) < Self.screenReapplyInterval { continue }
            // After a switch Android may light the panel once more as the new profile comes up: look again in 10 s.
            let switched = screenApplied[device.id].map { $0.user != user } ?? false
            screenApplied[device.id] = (switched ? Date().addingTimeInterval(10 - Self.screenReapplyInterval) : Date(), user)
            screenBusy.insert(device.id)
            Task {
                defer { screenBusy.remove(device.id) }
                do {
                    try await ScreenPower.set(on: false, adb: adb, serial: device.serial)
                    screenErrors.removeValue(forKey: device.id)
                } catch {
                    if screenErrors[device.id] == nil { ROMDebugLog.record(device.serial, error.localizedDescription) }
                    screenErrors[device.id] = error.localizedDescription
                }
            }
        }
    }

    /// Writes name and number to the phone, keeping its proxy.
    func saveIdentity(_ device: AndroidDevice, name: String, number: Int?) async throws {
        guard let adb = ToolPaths.adb() else { throw DeviceIdentity.IdentityError("Không tìm thấy ADB.") }
        var identity = await DeviceIdentity.read(adb: adb, serial: device.serial) ?? DeviceIdentity()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        identity.name = trimmed.isEmpty ? nil : trimmed
        identity.number = number
        try await DeviceIdentity.write(identity, adb: adb, serial: device.serial)
        await loadIdentity(device)
    }

    /// Records the proxy applied from the Proxy window (nil after removing it) in the phone's file.
    func recordProxy(_ device: AndroidDevice, line: String?) async {
        guard !romDevices.contains(device.id), let adb = ToolPaths.adb() else { return }
        var identity = await DeviceIdentity.read(adb: adb, serial: device.serial) ?? DeviceIdentity()
        identity.proxy = line?.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await DeviceIdentity.write(identity, adb: adb, serial: device.serial)
            await loadIdentity(device)
        } catch {
            actionError = ActionError(title: "Chưa ghi được proxy vào \(device.name)", details: error.localizedDescription)
        }
    }

    func open(_ device: AndroidDevice) {
        guard device.isReady, adbError == nil, sessions[device.id] == nil, requireProxy(device) else { return }
        guard let adb = ToolPaths.adb(), let scrcpy = ToolPaths.scrcpy() else {
            actionError = ActionError(title: "Không thể chạy scrcpy cho \(device.name)",
                                      details: "Cần cài ADB và scrcpy để mở cửa sổ điều khiển.")
            return
        }

        var environment = ProcessInfo.processInfo.environment
        environment["ADB"] = adb.path
        let title = device.name == device.serial ? device.serial : "\(device.name) · \(device.serial)"
        do {
            let command = try RunningCommand(scrcpy, arguments: [
                "--serial", device.serial, "--window-title", title, "--no-audio"
            ], environment: environment)
            sessions[device.id] = command
            reportActivity(device, progress: DeviceProgress(message: "Đang xem màn hình bằng scrcpy"))
            Task {
                let result = await command.result(outputLimit: 32_768)
                sessions.removeValue(forKey: device.id)
                screenApplied.removeValue(forKey: device.id) // scrcpy lights the panel when it ends
                let wasStopped = stopping.remove(device.id) != nil
                reportActivity(device, progress: DeviceProgress(message: "Đã đóng scrcpy"))
                if result.status != 0, !wasStopped {
                    let details = result.diagnostics.isEmpty ? "Mã thoát \(result.status)." : result.diagnostics
                    actionError = ActionError(title: "Không thể chạy scrcpy cho \(device.name)", details: details)
                }
            }
        } catch {
            actionError = ActionError(title: "Không thể chạy scrcpy cho \(device.name)", details: error.localizedDescription)
        }
    }

    func openThreads(_ device: AndroidDevice) async -> Bool {
        guard device.isReady, adbError == nil, requireProxy(device), runningThreads.insert(device.id).inserted else { return false }
        defer { runningThreads.remove(device.id) }
        activities[device.id] = Activity(progress: DeviceProgress(message: "Đang mở Threads"), startedAt: Date())
        do {
            try await launchThreads(device)
            updateThreadsActivity(device, progress: DeviceProgress(message: "Đang điều khiển Threads thủ công"))
            return true
        } catch {
            updateThreadsActivity(device, progress: DeviceProgress(message: error.localizedDescription), hasIssue: true)
            actionError = ActionError(title: "Không thể mở Threads trên \(device.name)", details: error.localizedDescription)
            return false
        }
    }

    private func checkInstalledApps() {
        let ready = Set(devices.filter(\.isReady).map(\.id))
        appsChecked.formIntersection(ready)
        missingApps = missingApps.filter { ready.contains($0.key) }
        for device in devices where device.isReady && !appsChecked.contains(device.id) {
            appsChecked.insert(device.id)
            Task { await refreshInstalledApps(device) }
        }
    }

    private func refreshInstalledApps(_ device: AndroidDevice) async {
        guard let adb = ToolPaths.adb(), let packages = await AppBundles.installedPackages(adb: adb, serial: device.serial) else {
            appsChecked.remove(device.id)
            missingApps.removeValue(forKey: device.id)
            return
        }
        missingApps[device.id] = AppBundles.apps.filter { !packages.contains($0.package) }
    }

    /// Downloads missing APKs once; concurrent callers share the same download.
    /// A successful result is reused for 6 hours, then R2 is checked again for a newer version.
    @discardableResult
    func prepareBundledApps(force: Bool = false) async throws -> [AppBundles.Prepared] {
        if force || (bundlesPreparedAt.map { Date().timeIntervalSince($0) > 6 * 60 * 60 } ?? false) {
            if bundlesPreparedAt != nil { bundlesTask = nil }
        }
        if let task = bundlesTask { return try await task.value }
        bundleStatus = .working("Đang kiểm tra APK Threads & Instagram…")
        let task = Task { @MainActor in
            try await AppBundles.prepare { self.bundleStatus = .working($0) }
        }
        bundlesTask = task
        do {
            let prepared = try await task.value
            bundlesPreparedAt = Date()
            bundleStatus = .ready(prepared.map { "\($0.app.name) \($0.manifest.versionName)" }.joined(separator: " · "))
            return prepared
        } catch {
            bundlesTask = nil
            bundlesPreparedAt = nil
            bundleStatus = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Installs Threads and Instagram from the APKs hosted on R2 (cached on the Mac).
    func installBundledApps(_ device: AndroidDevice) async {
        guard device.isReady, adbError == nil, !runningThreads.contains(device.id), requireProxy(device),
              installingAPK.insert(device.id).inserted else { return }
        defer { installingAPK.remove(device.id) }
        guard let adb = ToolPaths.adb() else { return }
        do {
            reportActivity(device, progress: DeviceProgress(message: "Đang chuẩn bị APK Threads & Instagram…"))
            let prepared = try await prepareBundledApps()
            let summary = try await AppBundles.install(prepared, on: device.serial, adb: adb) { message in
                self.reportActivity(device, progress: DeviceProgress(message: message))
            }
            try await syncInstalledROMApps(device, adb: adb)
            reportActivity(device, progress: DeviceProgress(message: "Đã cài · " + summary))
        } catch {
            reportActivity(device, progress: DeviceProgress(message: "Chưa cài được: " + error.localizedDescription), hasIssue: true)
            actionError = ActionError(title: "Không thể cài Threads & Instagram lên \(device.name)", details: error.localizedDescription)
        }
        await refreshInstalledApps(device)
    }

    /// One click: AI bio plus a random avatar, saved in Threads without further confirmation.
    func autoUpdateProfile(_ device: AndroidDevice) async {
        guard device.isReady, adbError == nil, !runningThreads.contains(device.id), requireProxy(device),
              updatingProfile.insert(device.id).inserted else { return }
        defer { updatingProfile.remove(device.id) }
        guard let key = ThreadsKey.load() else {
            actionError = ActionError(title: "Không thể đổi hồ sơ trên \(device.name)", details: "Chưa có khóa AI.")
            return
        }
        reportActivity(device, progress: DeviceProgress(message: "Đang mở Threads để đổi ảnh đại diện và bio…"))
        do {
            // Picking the new picture needs photo access; grant it so a new profile is not asked the first time.
            if let adb = ToolPaths.adb() {
                await MediaPermissions.grant(adb: adb, serial: device.serial, user: romProfiles[device.id]?.activeUser)
            }
            let adb = try await launchThreads(device)
            let summary = try await ProfileAutomation.run(adb: adb, serial: device.serial, key: key) { message in
                self.reportActivity(device, progress: DeviceProgress(message: message))
            }
            reportActivity(device, progress: DeviceProgress(message: summary))
        } catch {
            reportActivity(device, progress: DeviceProgress(message: "Chưa đổi được hồ sơ: " + error.localizedDescription), hasIssue: true)
            actionError = ActionError(title: "Không thể đổi ảnh đại diện và bio trên \(device.name)", details: error.localizedDescription)
        }
    }

    func installAPK(_ device: AndroidDevice, files: [URL]) async {
        guard device.isReady, adbError == nil, !files.isEmpty, !runningThreads.contains(device.id), requireProxy(device),
              installingAPK.insert(device.id).inserted else { return }
        defer { installingAPK.remove(device.id) }
        guard let adb = ToolPaths.adb() else {
            actionError = ActionError(title: "Không thể cài APK lên \(device.name)", details: "Không tìm thấy ADB.")
            return
        }
        let name = files.count == 1 ? files[0].lastPathComponent : "\(files.count) file"
        reportActivity(device, progress: DeviceProgress(message: "Đang cài \(name)…"))
        do {
            let installed = try await APKInstaller.install(files, adb: adb, serial: device.serial)
            try await syncInstalledROMApps(device, adb: adb)
            let threads = await APKInstaller.installedVersion(of: "com.instagram.barcelona", adb: adb, serial: device.serial)
            reportActivity(device, progress: DeviceProgress(message: "Đã cài \(installed)" + (threads.map { " · Threads \($0)" } ?? "")))
            await refreshInstalledApps(device)
        } catch {
            reportActivity(device, progress: DeviceProgress(message: "Chưa cài được APK: \(error.localizedDescription)"), hasIssue: true)
            actionError = ActionError(title: "Không thể cài APK lên \(device.name)", details: error.localizedDescription)
        }
    }

    func canStopThreads(_ device: AndroidDevice) -> Bool { threadsTasks[device.id] != nil }

    /// Stops the cycle and closes Threads on the phone completely (force-stop).
    func stopThreads(_ device: AndroidDevice) {
        guard stoppingThreads.insert(device.id).inserted else { return }
        // Stop pressed by hand: no automatic restart.
        autoStopReasons.removeValue(forKey: device.id)
        rotationResumeAttempts.removeValue(forKey: device.id)
        let task = threadsTasks[device.id]
        let expectedUser = threadsSessions[device.id]?.userID
        task?.cancel()
        nextThreadsRun.removeValue(forKey: device.id)
        updateThreadsActivity(device, progress: DeviceProgress(message: "Đang dừng chu kỳ và tắt Threads…"))
        Task {
            defer { stoppingThreads.remove(device.id) }
            await forceStopThreads(device, expectedUser: expectedUser)
            // Again once the cycle has unwound, in case a step reopened Threads meanwhile.
            await task?.value
            let closed = await forceStopThreads(device, expectedUser: romProfiles[device.id]?.activeUser ?? expectedUser)
            reportActivity(device, progress: DeviceProgress(message: closed ? "Đã dừng chu kỳ và tắt Threads."
                                                                            : "Đã dừng chu kỳ nhưng chưa tắt được Threads trên điện thoại."),
                           hasIssue: !closed)
        }
    }

    /// Ends this phone's helper processes first: the typing helper keeps running after its task is
    /// cancelled and, once Threads is gone, its key taps would land on the home screen. A helper started through
    /// `su` (to outlive a USB reset) cannot be killed from the adb shell; removing its file makes it exit by itself.
    @discardableResult
    private func forceStopThreads(_ device: AndroidDevice, expectedUser: Int? = nil) async -> Bool {
        let user = expectedUser.map(String.init) ?? "current"
        let script = "rm -f /data/local/tmp/phone-farm-*.dex; pkill -f 'app_process /system/bin (KeyboardReader|ThreadsReader)'; "
            + "sleep 1; am force-stop --user \(user) com.instagram.barcelona"
        guard let adb = ToolPaths.adb(),
              let command = try? RunningCommand(adb, arguments: ["-s", device.serial, "shell", script])
        else { return false }
        return await command.result(timeout: 10).status == 0
    }

    /// Threads may only run after the phone was checked and has Gboard, Threads and Instagram.
    func hasRequiredApps(_ device: AndroidDevice) -> Bool { missingApps[device.id]?.isEmpty == true }
    func canPrepareThreads(_ device: AndroidDevice) -> Bool {
        missingApps[device.id].map { $0.allSatisfy { $0 == AppBundles.gboard } } ?? false
    }

    func runThreads(_ device: AndroidDevice) {
        guard !stoppingThreads.contains(device.id), romCanMutate(device) else { return }
        guard requireProxy(device) else { return }
        guard canPrepareThreads(device) else {
            let missing = missingApps[device.id].map { $0.map(\.name).joined(separator: ", ") } ?? "chưa kiểm tra"
            actionError = ActionError(title: "Chưa chạy được Threads trên \(device.name)",
                                      details: "Cần cài đủ Gboard, Threads và Instagram trước (còn thiếu: \(missing)). Bấm Cài trên thẻ máy.")
            return
        }
        guard device.isReady, adbError == nil, runningThreads.insert(device.id).inserted else { return }
        activities[device.id] = Activity(progress: DeviceProgress(message: "Đang mở Threads"), startedAt: Date())
        let session = try? ROMRuntime.shared.session(device.serial)
        threadsSessions[device.id] = session
        threadsTasks[device.id] = Task {
            await ROMTaskContext.$session.withValue(session) { await self.executeThreadsLoop(device) }
        }
    }

    private func executeThreadsLoop(_ device: AndroidDevice) async {
        defer { finishThreadsTask(device) }
        // A phone pressed to run Threads on its own behaves as one profile of a rotation run: the same window
        // policy (10 comments, 35 minutes of browsing, two-hour rest) and the same browsing between comments.
        do { try await runThreadsLoopBody(device, browsing: BrowseSession(), policy: .rotation) }
        catch {
            updateThreadsActivity(device, progress: DeviceProgress(message: Task.isCancelled ? "Đã dừng chu kỳ Threads." : error.localizedDescription),
                                  hasIssue: !Task.isCancelled)
        }
    }

    private func finishThreadsTask(_ device: AndroidDevice) {
        threadsTasks.removeValue(forKey: device.id)
        autoStopReasons.removeValue(forKey: device.id)
        threadsSessions.removeValue(forKey: device.id)
        runningThreads.remove(device.id)
        nextThreadsRun.removeValue(forKey: device.id)
        profileRotation.removeValue(forKey: device.id)
        profileSchedules.removeValue(forKey: device.id)
    }

    /// Browsing between comments in a profile-rotation run: what the card shows during a wait, what was
    /// seen and liked, and when the next like is allowed (one gap for the phone, across its profiles).
    @MainActor final class BrowseSession {
        var label = ""
        var issue: String?
        var posts = 0
        var likes = 0
        var nextLikeAt = Date.distantPast
    }

    /// Before touching the phone: still connected, the proxy usable and the expected ROM profile in front.
    private func checkThreadsReady(_ device: AndroidDevice) async throws {
        guard devices.contains(where: { $0.serial == device.serial && $0.isReady }) else {
            throw ThreadsLaunchError(errorDescription: "Điện thoại đang ngắt kết nối ADB.")
        }
        if romProxyDown.remove(device.id) != nil { throw ProfileProxyDown() }
        if let reason = proxyBlockReason(device) {
            // A tunnel that is reconnecting or dropped can come back; only a phone without a proxy stops the loop.
            switch tether[device.id] {
            case .needsProxy, nil: throw ThreadsStopError(errorDescription: reason + " Chu kỳ đã dừng.")
            default: throw ThreadsLaunchError(errorDescription: reason)
            }
        }
        do {
            let session = try ROMRuntime.shared.session(device.serial)
            if let session, let adb = ToolPaths.adb() {
                try await ROMRuntime.checkForeground(session, adb: adb, serial: device.serial)
                let client = ROMProfilesClient(adb: adb, serial: device.serial)
                let current: ROMProfileList
                do { current = try await client.list() } catch {
                    try await Task.sleep(for: .seconds(5)) // One hiccup must not end the whole run.
                    current = try await client.list()
                }
                guard current.active?.id == session.profileID, current.networkGuard?.protects(session.userID) == true else { throw ROMError.wrongProfile }
            }
        } catch { throw ThreadsStopError(errorDescription: error.localizedDescription) }
        try await checkNetworkIfDue(device)
    }

    nonisolated static let networkCheckSeconds: TimeInterval = 15 * 60

    /// Every 15 minutes of a Threads run (before a comment or a browsing pass, never in the middle of one): is the
    /// phone still online through its proxy? Logs the exit IP. When it is not, the profile's proxy is applied again,
    /// then Wi-Fi is turned off and on and the proxy applied once more; still offline locks this profile (rotation)
    /// or stops the run. A phone on the computer's tunnel has its tunnel restarted instead.
    private func checkNetworkIfDue(_ device: AndroidDevice) async throws {
        if let last = lastNetworkCheck[device.id], Date().timeIntervalSince(last) < Self.networkCheckSeconds { return }
        lastNetworkCheck[device.id] = Date()
        guard let adb = ToolPaths.adb() else { return }
        guard let session = (try? ROMRuntime.shared.session(device.serial)) ?? nil else {
            // Not a ROM profile: a phone online through the computer's tunnel.
            guard case .on = tether[device.id] else { return }
            if let ip = await USBTether.publicIP(adb: adb, serial: device.serial) {
                RunLog.info("[net] mạng ổn · IP \(ip)")
                return
            }
            RunLog.error("[net] điện thoại không ra được internet · khởi động lại VPN và relay")
            DiagnosticLog.record("Nối lại mạng", reason: "Kiểm tra định kỳ: điện thoại không ra được internet",
                                 raw: "Khởi động lại VPN và relay của điện thoại.", serial: device.serial)
            await startTether(device)
            return
        }
        let user = session.userID
        let client = ROMProfilesClient(adb: adb, serial: device.serial)
        func egress() async -> String? {
            try? await client.call(ROMRequest(operation: "proxy.egress", userId: user), timeout: 60).egressIP
        }
        if let ip = await egress() {
            RunLog.info("[net] user \(user) mạng ổn · IP \(ip)")
            return
        }
        let usb = romProfiles[device.id]?.profiles.first(where: { $0.userID == user })?.usesUSB == true
        for step in 0..<2 {
            try Task.checkCancellation()
            let action = usb ? (step == 0 ? "dựng lại cầu USB" : "áp lại proxy qua USB")
                             : (step == 0 ? "áp lại proxy" : "tắt/bật Wi-Fi rồi áp lại proxy")
            RunLog.error("[net] user \(user) không ra được internet qua proxy · \(action)")
            updateThreadsActivity(device, progress: DeviceProgress(message: "Mất mạng qua proxy · đang \(action)"), hasIssue: true)
            if usb {
                do { try await USBProxyBridge.ensure(adb: adb, serial: device.serial) }
                catch { RunLog.error("[net] user \(user) chưa dựng lại được cầu USB: \(error.localizedDescription)") }
            } else if step == 1 { await Self.restartWifi(adb: adb, serial: device.serial) }
            if !usb || step == 1 {
                do { try await reapplyROMProxy(client: client, adb: adb, serial: device.serial, user: user, usb: usb) }
                catch { RunLog.error("[net] user \(user) chưa áp lại được proxy: \(error.localizedDescription)") }
            }
            try await Task.sleep(for: .seconds(5))
            if let ip = await egress() {
                RunLog.info("[net] user \(user) đã nối lại mạng (\(action)) · IP \(ip)")
                DiagnosticLog.record("Nối lại mạng", reason: "Kiểm tra định kỳ: proxy không ra internet",
                                     raw: "User \(user): đã \(action), IP \(ip).", serial: device.serial)
                return
            }
        }
        lastNetworkCheck[device.id] = nil // Check again on the next visit.
        DiagnosticLog.record("Proxy không ra internet", reason: "Kiểm tra định kỳ",
                             raw: "User \(user): áp lại proxy và tắt/bật Wi-Fi vẫn không ra internet.", serial: device.serial)
        throw ProfileProxyDown()
    }

    /// Applies the profile's saved proxy again (read on the phone, sent back through stdin; never logged).
    private func reapplyROMProxy(client: ROMProfilesClient, adb: URL, serial: String, user: Int, usb: Bool = false) async throws {
        let read = try RunningCommand(adb, arguments: ["-s", serial, "shell", "su", "-c",
                                                       "'cat /data/adb/romprofiles/profiles/user-\(user).json'"])
        let result = await read.result(timeout: 20)
        guard result.status == 0, let object = try? JSONSerialization.jsonObject(with: result.data) as? [String: Any],
              let proxy = object["proxy"] as? [String: Any], let host = proxy["host"] as? String,
              let port = (proxy["port"] as? NSNumber)?.intValue else { throw ROMError.proxyRequired }
        var config = try ROMProxyConfiguration(host: host, port: String(port), username: proxy["username"] as? String ?? "",
                                               password: proxy["password"] as? String ?? "")
        if usb { config.transport = "adb-reverse" }
        _ = try await client.call(ROMRequest(operation: "proxy.set", userId: user, proxy: config), timeout: 120)
    }

    /// Wi-Fi off and on (only when it is on), then time to reconnect. The phone's Wi-Fi can stop answering after
    /// a few hours while still showing connected; this is what brings it back.
    private static func restartWifi(adb: URL, serial: String) async {
        let state = await (try? RunningCommand(adb, arguments: ["-s", serial, "shell", "settings", "get", "global", "wifi_on"]))?.result(timeout: 10)
        guard let state, String(decoding: state.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "1" else { return }
        _ = await (try? RunningCommand(adb, arguments: ["-s", serial, "shell", "svc wifi disable; sleep 3; svc wifi enable"]))?.result(timeout: 20)
        try? await Task.sleep(for: .seconds(25))
    }

    /// One browsing pass of about `seconds`: open Threads, scroll from the newest posts and like an
    /// occasional one, showing the wait's label with what was seen and liked so far.
    private func browseFeedPass(_ device: AndroidDevice, seconds: Int, browsing: BrowseSession) async throws {
        let began = Date()
        try await checkThreadsReady(device)
        let adb = try await launchThreads(device)
        // Opening Threads comes out of the pass, so it still ends before the next comment.
        let left = seconds - Int(Date().timeIntervalSince(began).rounded(.up))
        guard left >= 20 else { return }
        let label = browsing.label, issue = browsing.issue
        let postsBefore = browsing.posts, likesBefore = browsing.likes
        let pass: ThreadsAutomation.BrowsePass
        do {
            pass = try await ThreadsAutomation.browse(adb: adb, serial: device.serial, seconds: left,
                                                      likeDelay: browsing.nextLikeAt.timeIntervalSinceNow) { update in
                let parts = [label, "\(update.step) · đã xem \(postsBefore + update.seen) bài · thả tim \(likesBefore + update.likes)", issue]
                self.updateThreadsActivity(device, progress: DeviceProgress(message: parts.compactMap { $0 }.joined(separator: " · ")))
            }
        } catch {
            if !Task.isCancelled { try await checkThreadsVerification(device, adb: adb) }
            throw error
        }
        browsing.posts += pass.seen
        browsing.likes += pass.likes
        browsing.nextLikeAt = Date().addingTimeInterval(pass.nextLikeIn)
        if let problem = pass.issue {
            try await checkThreadsVerification(device, adb: adb)
            throw ThreadsAutomation.BrowseError(errorDescription: problem)
        }
    }

    /// `browsing` (profile-rotation runs only) keeps Threads open between comments to scroll the feed and
    /// like an occasional post; a plain run closes Threads during its waits.
    private func runThreadsLoopBody(_ device: AndroidDevice, state: ThreadsLoop.State? = nil, yieldAtCycleRest: Bool = false,
                                    browsing: BrowseSession? = nil, policy: ThreadsLoop.Policy = .single) async throws {
        guard let storage else {
            throw ThreadsLaunchError(errorDescription: storageError ?? "Chưa mở được dữ liệu SQLite.")
        }
        guard let key = ThreadsKey.load() else {
            throw ThreadsLaunchError(errorDescription: "Chưa có khóa AI. Tạo file khóa mã hóa bằng lệnh --encrypt-threads-key rồi build lại app.")
        }
        guard let adb = ToolPaths.adb() else { throw TypingError.unavailable }
        try await GboardSetup.ensure(adb: adb, serial: device.serial) { message in
            self.updateThreadsActivity(device, progress: DeviceProgress(message: message))
        }
        await refreshInstalledApps(device)
        let environment = try storage.threadsSettings().runEnvironment
        var lastIssue: String?
        // The card during a wait: what the loop waits for, then what browsing is doing, then any issue.
        let card = browsing ?? BrowseSession()
        func showWait(_ detail: String? = nil) {
            let parts = [card.label, detail, card.issue].compactMap { $0 }
            self.updateThreadsActivity(device, progress: DeviceProgress(message: parts.joined(separator: " · ")))
        }
        let browse: ((Int) async throws -> Void)? = browsing.map { session in
            { seconds in try await self.browseFeedPass(device, seconds: seconds, browsing: session) }
        }
        try await ThreadsLoop.run(state: state, policy: policy, yieldAtCycleRest: yieldAtCycleRest, round: { prepareFeed, cycle, ordinal, kind, deadline in
            try Task.checkCancellation()
            try await self.checkThreadsReady(device)
            let runID = try storage.startRun(device: device)
            let prefix = "Chu kỳ \(cycle) · \(kind.title) · Lượt \(ordinal) · "
            do {
                let adb = try await self.launchThreads(device)
                try await ThreadsAttachments.cleanupSubmitted(adb: adb, serial: device.serial)
                let ownUsername = ((try? ROMRuntime.shared.session(device.serial)) ?? nil)
                    .flatMap { ThreadsAutomation.handle(fromLabel: self.romThreadsUsername(serial: device.serial, profileID: $0.profileID)) }
                let result = try await ThreadsAutomation.run(adb: adb, serial: device.serial, key: key,
                                                             prepareFeed: prepareFeed, kind: kind, deadline: deadline,
                                                             ownUsername: ownUsername) { progress in
                    self.updateThreadsActivity(device, progress: DeviceProgress(message: prefix + progress.message,
                                                                               completed: progress.completed, total: progress.total))
                }
                if !result.submitted { try await self.checkThreadsVerification(device, adb: adb) }
                self.recordResult(device, runID: runID, message: prefix + result.message, hasIssue: result.hasIssue)
                if let link = result.link {
                    RunLog.info("[link] \(link)")
                    self.notifyComment(device, link: link, kind: kind.title, text: result.commentText)
                }
                return ThreadsLoop.Round(submitted: result.submitted, readyForNext: result.feedReady, message: result.message,
                                         retryable: !result.mayHavePosted, postConfirmed: result.postConfirmed)
            } catch {
                var error = error
                // A round that broke on Threads' "Confirm you're human" screen ends the profile's run instead of retrying.
                if !Task.isCancelled, !(error is ThreadsVerificationRequired), let adb = ToolPaths.adb() {
                    do { try await self.checkThreadsVerification(device, adb: adb) } catch let found as ThreadsVerificationRequired { error = found } catch {}
                }
                self.recordResult(device, runID: runID, message: prefix + (Task.isCancelled ? "Đã dừng." : error.localizedDescription), hasIssue: true)
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        }, closeThreads: {
            guard let adb = ToolPaths.adb() else { throw ThreadsLaunchError(errorDescription: "Không tìm thấy ADB.") }
            let session = try ROMRuntime.shared.session(device.serial)
            try await ROMRuntime.checkForeground(session, adb: adb, serial: device.serial)
            // A plain run closes Threads after the one-minute post-send grace period; a rotation run only
            // after a skipped slot and at the end of the 3-hour window, since it spends its waits browsing.
            let user = session.map { String($0.userID) } ?? "current"
            let command = try RunningCommand(adb, arguments: ["-s", device.serial, "shell", "am", "force-stop", "--user", user, "com.instagram.barcelona"])
            let result = await command.result(timeout: 10)
            guard result.status == 0 else { throw ThreadsLaunchError(errorDescription: "Chưa đóng được Threads để nghỉ.") }
        }, recover: { reason in
            if self.romDevices.contains(device.id) {
                let user = self.threadsSessions[device.id]?.userID
                _ = await self.forceStopThreads(device, expectedUser: user)
                // A dead proxy fails every retry. Find out now instead of spending the window on it.
                if yieldAtCycleRest, let user, let adb = ToolPaths.adb(),
                   await !self.romProxyReachable(adb: adb, serial: device.serial, user: user) {
                    DiagnosticLog.record("Proxy không ra internet", reason: reason,
                                         raw: "User \(user): proxy.egress thất bại 2 lần liền sau một lượt lỗi.", serial: device.serial)
                    self.romProxyDown.insert(device.id)
                }
                return
            }
            guard let adb = ToolPaths.adb() else { return }
            DiagnosticLog.record("Khởi động lại", reason: reason,
                                 raw: "Dừng tiến trình điều khiển còn treo trên điện thoại và tắt Threads trước khi thử lại.", serial: device.serial)
            // A reader the Mac gave up on can stay alive holding UiAutomation, which makes every later reader
            // fail. The bracket keeps the pattern from matching this shell's own command line.
            let restart = "pkill -f '[/]data/local/tmp/phone-farm-'; am force-stop --user current com.instagram.barcelona"
            _ = await (try? RunningCommand(adb, arguments: ["-s", device.serial, "shell", restart]))?.result(timeout: 15)
            // No internet through the proxy (or a dropped tunnel): bring the VPN and relay up again.
            guard self.devices.contains(where: { $0.id == device.id && $0.isReady }), self.tether[device.id] != .starting else { return }
            var offline = false
            if case .failed = self.tether[device.id] { offline = true }
            if !offline { offline = await USBTether.publicIP(adb: adb, serial: device.serial) == nil }
            guard offline else { return }
            DiagnosticLog.record("Nối lại mạng", reason: "Điện thoại không ra được internet qua proxy",
                                 raw: "Khởi động lại VPN và relay của điện thoại trước khi thử lại.", serial: device.serial)
            await self.startTether(device)
        }, browse: browse, event: { event in
            switch event {
            case let .waiting(cycle, counts, slot, until):
                self.nextThreadsRun[device.id] = until
                card.label = "Chu kỳ \(cycle) · \(counts.label) · Chờ lượt \(slot.kind.title.lowercased())"
                card.issue = nil
                showWait()
            case let .starting(cycle, counts, slot, _):
                self.nextThreadsRun.removeValue(forKey: device.id)
                self.activities[device.id]?.startedAt = Date()
                self.updateThreadsActivity(device, progress: DeviceProgress(message: "\(environment.title) · Chu kỳ \(cycle) · \(counts.label) · Đang chạy lượt \(slot.kind.title.lowercased())"))
            case let .submitted(cycle, counts):
                lastIssue = nil
                self.updateThreadsActivity(device, progress: DeviceProgress(message: "Chu kỳ \(cycle) · \(counts.label)"))
            case let .keepingOpen(cycle, counts, until):
                self.nextThreadsRun[device.id] = until
                if browsing != nil {
                    card.label = "Chu kỳ \(cycle) · \(counts.label) · Vừa đăng · giữ Threads mở ít nhất 1 phút"
                    card.issue = nil
                    showWait()
                } else {
                    self.updateThreadsActivity(device, progress: DeviceProgress(message: "Chu kỳ \(cycle) · \(counts.label) · Giữ Threads mở 1 phút trước khi thoát"))
                }
            case let .finishingWindow(cycle, counts, until):
                self.nextThreadsRun[device.id] = until
                card.label = "Chu kỳ \(cycle) · \(counts.label) · " + (browsing != nil ? "Chờ hết khung \(policy.windowLabel)" : "Đã tắt Threads · chờ hết khung \(policy.windowLabel)")
                card.issue = lastIssue
                showWait()
            case let .cycleResting(cycle, counts, until):
                self.nextThreadsRun[device.id] = until
                self.updateThreadsActivity(device, progress: DeviceProgress(message: "Chu kỳ \(cycle) · \(counts.label) · Hết khung \(policy.windowLabel) · nghỉ \(policy.restLabel) trước chu kỳ \(cycle + 1)"
                                                                           + (lastIssue.map { " · " + $0 } ?? "")))
            case let .retrying(cycle, counts, attempt, total, reason, until):
                self.nextThreadsRun[device.id] = until
                card.label = "Chu kỳ \(cycle) · \(counts.label) · Lỗi: \(reason) · Đã khởi động lại Threads, thử lại lần \(attempt)/\(total)"
                card.issue = nil
                showWait()
            case let .skipped(cycle, counts, reason):
                lastIssue = "Lượt trước bị bỏ qua sau \(ThreadsLoop.retryDelays.count) lần thử lại. Lỗi cuối: \(reason)"
                self.updateThreadsActivity(device, progress: DeviceProgress(message: "Chu kỳ \(cycle) · \(counts.label) · " + lastIssue!))
            case let .windowAbandoned(_, _, reason):
                lastIssue = "\(ThreadsLoop.failedSlotsBeforeRest) lượt liên tiếp lỗi, nghỉ đến chu kỳ sau rồi tự chạy lại. Lỗi cuối: \(reason)"
            case let .ordinaryDropped(cycle, counts, left):
                self.updateThreadsActivity(device, progress: DeviceProgress(
                    message: "Chu kỳ \(cycle) · \(counts.label) · Đang trễ lịch: bỏ một lượt thông thường để kịp \(left) lượt giới thiệu còn lại"))
            case let .browseFailed(reason, retryAt):
                let seconds = max(1, Int(retryAt.timeIntervalSinceNow.rounded()))
                showWait("Chưa lướt được feed: \(reason) · thử lại sau \(seconds) giây")
            case let .finishingTurn(cycle, counts, until):
                self.nextThreadsRun[device.id] = until
                card.label = "Chu kỳ \(cycle) · \(counts.label) · Đủ bình luận của lượt · lướt feed đến hết lượt \(ROMProfileSchedule.Entry.time(until))"
                card.issue = nil
                showWait()
            case let .limitReached(cycle, counts, reason, until):
                self.nextThreadsRun[device.id] = until
                let browsed = (state?.browsedSeconds).map { " · đã lướt \($0 / 60) phút" } ?? ""
                self.updateThreadsActivity(device, progress: DeviceProgress(
                    message: "Chu kỳ \(cycle) · \(counts.label)\(browsed) · Chạm giới hạn (\(reason)) · nghỉ \(policy.restLabel) đến \(ROMProfileSchedule.Entry.time(until))"))
            }
            let shown = self.activities[device.id]?.progress.message ?? ""
            switch event {
            case .retrying, .skipped, .windowAbandoned, .browseFailed:
                RunLog.error("[\(RunLog.caseName(event))] \(shown)" + (lastIssue.map { " · " + $0 } ?? ""))
            default:
                RunLog.info("[\(RunLog.caseName(event))] \(shown)")
            }
        })
    }

    private struct ThreadsLaunchError: LocalizedError {
        let errorDescription: String?
    }

    /// A problem retrying cannot fix (missing proxy settings), so the loop stops and shows it.
    private struct ThreadsStopError: LocalizedError, ThreadsLoopStop {
        let errorDescription: String?
    }

    @discardableResult
    private func launchThreads(_ device: AndroidDevice) async throws -> URL {
        let session = try ROMRuntime.shared.session(device.serial)
        if let adb = ToolPaths.adb() { try await ROMRuntime.checkForeground(session, adb: adb, serial: device.serial) }
        guard let adb = ToolPaths.adb() else {
            throw ThreadsLaunchError(errorDescription: "Không tìm thấy ADB.")
        }
        let shell = ["-s", device.serial, "shell"]
        // Android does not resume Threads while the screen is off, so `am start -W` hangs until the
        // timeout. Keep the screen on while plugged in, wake it and dismiss a non-secure lock screen.
        _ = await (try? RunningCommand(adb, arguments: shell + [
            "settings put global stay_on_while_plugged_in 7; input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard"
        ]))?.result(timeout: 10)
        let power = await (try? RunningCommand(adb, arguments: shell + ["dumpsys", "power"]))?.result(timeout: 10)
        if let power, power.output.contains("mWakefulness="), !power.output.contains("mWakefulness=Awake") {
            throw ThreadsLaunchError(errorDescription: "Màn hình điện thoại đang tắt và không bật lên được. Hãy bật màn hình.")
        }
        // Close the notification shade if someone left it open; it covers Threads and the keyboard.
        _ = await (try? RunningCommand(adb, arguments: shell + ["cmd", "statusbar", "collapse"]))?.result(timeout: 8)
        let package = "com.instagram.barcelona"
        let launcher = ["-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER"]
        let lookup = try RunningCommand(adb, arguments: shell + [
            "cmd", "package", "resolve-activity", "--brief", "--user", "current"
        ] + launcher + ["-p", package])
        let resolved = await lookup.result(timeout: 8)
        guard resolved.status == 0,
              let component = resolved.output.split(whereSeparator: \.isNewline)
                .first(where: { $0.hasPrefix(package + "/") }) else {
            let details = resolved.output.contains("No activity found")
                ? "Hãy cài hoặc bật ứng dụng Threads trong hồ sơ Android hiện tại."
                : (resolved.diagnostics.isEmpty ? "Android không trả về thông tin ứng dụng." : resolved.diagnostics)
            throw ThreadsLaunchError(errorDescription: details)
        }
        let quotedComponent = "'" + component.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let command = try RunningCommand(adb, arguments: shell + [
            "am", "start", "-W", "--user", "current"
        ] + launcher + ["-n", quotedComponent])
        let result = await command.result(timeout: 20)
        if result.status == 0, result.output.split(whereSeparator: \.isNewline).contains("Status: ok") {
            try await checkThreadsVerification(device, adb: adb)
            return adb
        }
        // `am start -W` can time out on a slow phone even though Threads did open.
        let activities = await (try? RunningCommand(adb, arguments: shell + ["dumpsys", "activity", "activities"]))?
            .result(timeout: 10, outputLimit: 512_000)
        let resumed = activities?.output.split(whereSeparator: \.isNewline)
            .contains { $0.contains("ResumedActivity") && $0.contains(package + "/") } ?? false
        guard resumed else {
            throw ThreadsLaunchError(errorDescription: "Android chưa mở được Threads sau 20 giây. Hãy kiểm tra màn hình điện thoại đang bật và không bị khoá.")
        }
        try await checkThreadsVerification(device, adb: adb)
        return adb
    }

    /// Throws `ThreadsVerificationRequired` when Threads shows its "Confirm you're human" screen, and tells the
    /// Telegram topic (once per profile in `ThreadsVerification.repeatSeconds`). Any other screen passes.
    func checkThreadsVerification(_ device: AndroidDevice, adb: URL) async throws {
        let dump = await (try? RunningCommand(adb, arguments: ["-s", device.serial, "shell", "dumpsys", "activity", "activities"]))?
            .result(timeout: 10, outputLimit: 512_000)
        guard let dump, ThreadsVerification.showsChallenge(dump.output) else { return }
        let session = (try? ROMRuntime.shared.session(device.serial)) ?? nil
        let profiles = romProfiles[device.id]
        let profile = session.flatMap { session in profiles?.profiles.first { $0.id == session.profileID } } ?? profiles?.active
        let account = session.flatMap { ThreadsAutomation.handle(fromLabel: romThreadsUsername(serial: device.serial, profileID: $0.profileID)) }
        let error = ThreadsVerificationRequired(account: account)
        let key = device.serial + "/" + (profile?.id ?? "-")
        if verificationReported[key].map({ Date().timeIntervalSince($0) >= ThreadsVerification.repeatSeconds }) ?? true {
            verificationReported[key] = Date()
            // Only the profile's name and user number: the hand-typed label is often the login e-mail.
            CommentNotifier.sendAlert(ThreadsVerification.message(account: account, phone: displayName(device),
                                                                  profile: profile.map { "\($0.name) (\($0.userID))" }),
                                      topic: ThreadsVerification.topic, serial: device.serial)
            DiagnosticLog.record("Threads cần xác minh", reason: error.localizedDescription,
                                 raw: profile.map { "User \($0.userID) · \($0.id)" } ?? "Không rõ profile", serial: device.serial)
        }
        if let profile, profile.userID > 0 {
            var pending = verificationDeletions(device.serial)
            if !pending.contains(where: { $0.id == profile.id }) {
                pending.append(.init(id: profile.id, user: profile.userID, name: profile.name, account: account))
                saveVerificationDeletions(device.serial, pending)
            }
        }
        RunLog.error("[verify] " + (profile.map { "user \($0.userID): " } ?? "") + error.localizedDescription)
        throw error
    }

    func verificationDeletions(_ serial: String) -> [ThreadsVerification.Pending] {
        ThreadsVerification.decode(try? storage?.setting(ThreadsVerification.settingKey(serial: serial)))
    }

    private func saveVerificationDeletions(_ serial: String, _ pending: [ThreadsVerification.Pending]) {
        do { try storage?.saveSetting(ThreadsVerification.settingKey(serial: serial), value: ThreadsVerification.encode(pending)) }
        catch { RunLog.error("[verify] chưa lưu được danh sách profile chờ xoá: \(error.localizedDescription)") }
    }

    /// Deletes the profiles Threads asked to verify, now that the phone is on another profile. Never fails the
    /// switch: a refusal is logged and tried again at the next switch, and after `deleteAttempts` Telegram is told.
    private func deleteProfilesAwaitingVerification(_ device: AndroidDevice, client: ROMProfilesClient) async {
        let pending = verificationDeletions(device.serial)
        guard !pending.isEmpty, let list = try? await client.list() else { return }
        let plan = ThreadsVerification.plan(pending, profiles: list.profiles, activeUser: list.activeUser,
                                            canDelete: list.capabilities?.contains("profile.delete") == true)
        var remaining = plan.wait
        for item in plan.gone { RunLog.info("[verify] user \(item.user) (\(item.name)) không còn trên máy · bỏ khỏi danh sách chờ xoá") }
        let label = { (item: ThreadsVerification.Pending) in "\(item.name) (\(item.user))" }
        for var item in plan.delete {
            updateThreadsActivity(device, progress: DeviceProgress(message: "Đang xoá profile \(label(item)) vì Threads yêu cầu xác minh"))
            ROMDebugLog.record(device.serial, "xoá profile cần xác minh: user \(item.user) · \(item.id)")
            do {
                _ = try await client.call(ROMRequest(operation: "profile.delete", userId: item.user, expectedProfileId: item.id,
                                                     confirmDeletion: true), timeout: 600)
                RunLog.info("[verify] đã xoá user \(item.user) (\(item.name))")
                DiagnosticLog.record("Đã xoá profile cần xác minh", reason: "Threads yêu cầu xác minh tài khoản",
                                     raw: "User \(item.user) · \(item.id)", serial: device.serial)
                CommentNotifier.sendAlert(ThreadsVerification.deletedMessage(account: item.account, phone: displayName(device), profile: label(item)),
                                          topic: ThreadsVerification.topic, serial: device.serial)
            } catch {
                item.attempts += 1
                RunLog.error("[verify] chưa xoá được user \(item.user) (lần \(item.attempts)): \(error.localizedDescription)")
                if item.attempts >= ThreadsVerification.deleteAttempts {
                    CommentNotifier.sendAlert(ThreadsVerification.notDeletedMessage(account: item.account, phone: displayName(device),
                                                                                    profile: label(item), reason: error.localizedDescription),
                                              topic: ThreadsVerification.topic, serial: device.serial)
                } else {
                    remaining.append(item)
                }
            }
        }
        saveVerificationDeletions(device.serial, remaining)
        if let list = try? await client.list() { romProfiles[device.id] = list }
    }

    func close(_ device: AndroidDevice) {
        guard let command = sessions[device.id], stopping.insert(device.id).inserted else { return }
        command.stop()
    }

    func stopAll() {
        // Phones keep Wi-Fi and data off: without Phone Farm they stay offline rather than leave without the proxy.
        for relay in relays.values { relay.stop() }
        relays.removeAll()
        for task in threadsTasks.values { task.cancel() }
        for task in photoCleanupTasks.values { task.cancel() }
        for command in sessions.values {
            command.stop()
        }
    }
}


// Real Android-user profiles, managed by the installed ROM engine. No legacy VPN/identity writes.
extension DeviceManager {
    func romCanMutate(_ device: AndroidDevice) -> Bool {
        device.isReady && !romBusy.contains(device.id) && !romChecking.contains(device.id)
            && !runningThreads.contains(device.id) && !stoppingThreads.contains(device.id) && !installingAPK.contains(device.id)
            && !updatingProfile.contains(device.id) && !manualDevices.contains(device.id)
    }

    /// Why a multi-profile run cannot start on this phone right now, in words for the operator (nil when it can).
    /// Covers every condition of `romCanMutate` plus a pending reconcile, so a greyed-out Start button always says why.
    func rotationStartBlocker(_ device: AndroidDevice) -> String? {
        if !device.isReady { return "Điện thoại chưa sẵn sàng (adb: \(device.status)). Kiểm tra cáp USB và USB debugging." }
        if stoppingThreads.contains(device.id) { return "Đang dừng luồng Threads trên máy này, đợi vài giây." }
        if waitingToResume.contains(device.id) {
            let at = nextThreadsRun[device.id].map { " sau khoảng \(max(1, Int(($0.timeIntervalSinceNow / 60).rounded(.up)))) phút" } ?? ""
            return "Luân phiên trước trên máy này đã dừng vì lỗi và đang chờ tự chạy lại\(at). Muốn chạy ngay với lựa chọn mới: bấm Dừng luân phiên ở thẻ điện thoại rồi mở lại cửa sổ này."
        }
        if runningThreads.contains(device.id) { return "Máy này đang chạy Threads. Bấm Dừng ở thẻ điện thoại trước." }
        if romBusy.contains(device.id) || romChecking.contains(device.id) {
            return "Đang đọc profile và kiểm tra mạng của profile đang chạy trên điện thoại. Mạng lỗi thì bước này có thể mất 1–2 phút."
        }
        if installingAPK.contains(device.id) { return "Đang cài app lên điện thoại, đợi cài xong." }
        if updatingProfile.contains(device.id) { return "Đang cập nhật thông tin profile, đợi xong." }
        if manualDevices.contains(device.id) { return "Cửa sổ thao tác Threads bằng tay của máy này đang mở. Đóng cửa sổ đó trước." }
        if romNeedsReconcile.contains(device.id) { return "Thao tác profile trước chưa rõ kết quả. Mở Profiles của máy, bấm Làm mới rồi thử lại." }
        return nil
    }

    /// Stops a run because of the phone's state, not the Stop button; a rotation run rests and starts again.
    /// A rotation already waiting to restart keeps waiting (it checks the phone itself before it starts).
    private func stopThreadsByID(_ id: String, reason: String) {
        guard let task = threadsTasks[id], !waitingToResume.contains(id) else { return }
        if autoStopReasons[id] == nil { autoStopReasons[id] = reason }
        task.cancel()
    }

    private func detectROMProfiles(_ device: AndroidDevice) async {
        guard let adb = ToolPaths.adb() else { return }
        let probe = await (try? RunningCommand(adb, arguments: ["-s", device.serial, "shell", "pm", "list", "packages", "vn.romprofiles"]))?.result(timeout: 10)
        // Failure to identify a device is not permission to start a competing VPN.
        guard let probe, probe.status == 0 else {
            romDevices.insert(device.id)
            ROMRuntime.shared.set(device.serial, managed: true, session: nil)
            romErrors[device.id] = ROMError.unavailable.localizedDescription
            return
        }
        if probe.output.contains("package:") {
            romDevices.insert(device.id)
            ROMRuntime.shared.set(device.serial, managed: true, session: nil)
            relays.removeValue(forKey: device.id)?.stop()
        } else {
            romDevices.remove(device.id)
            ROMRuntime.shared.set(device.serial, managed: false, session: nil)
        }
    }

    /// Reads the profile list again for a picker, without re-checking the running profile's network: a rotation
    /// activates and verifies every profile itself before using it, and that check takes minutes on a dead proxy,
    /// which kept the Start button greyed out. Does a full refresh when nothing was read yet, a reconcile is
    /// pending, or the phone's running profile changed (its verification no longer holds).
    func reloadROMProfileList(_ device: AndroidDevice) async {
        guard let previous = romProfiles[device.id], romDevices.contains(device.id), !romNeedsReconcile.contains(device.id) else {
            return await refreshROMProfiles(device)
        }
        guard romCanMutate(device), let adb = ToolPaths.adb() else { return }
        romGenerations[device.id, default: 0] += 1
        romBusy.insert(device.id)
        var activeChanged = false
        do {
            let list = try await ROMProfilesClient(adb: adb, serial: device.serial).list()
            activeChanged = list.active?.id != previous.active?.id || list.activeUser != previous.activeUser
            romProfiles[device.id] = list
        } catch {
            romErrors[device.id] = error.localizedDescription
        }
        romBusy.remove(device.id)
        if activeChanged { await refreshROMProfiles(device) }
    }

    func refreshROMProfiles(_ device: AndroidDevice) async {
        guard romCanMutate(device), let adb = ToolPaths.adb() else { return }
        if !romDevices.contains(device.id) { await detectROMProfiles(device) }
        guard romDevices.contains(device.id) else {
            romErrors[device.id] = "Máy chưa cài ROM Profiles. Cài engine có sẵn trong Documents/rom trên máy đã hỗ trợ root trước."
            return
        }
        romGenerations[device.id, default: 0] += 1
        romBusy.insert(device.id)
        ROMRuntime.shared.set(device.serial, managed: true, session: nil)
        romVerified.remove(device.id)
        defer { romBusy.remove(device.id) }
        do {
            await ROMEngineUpdater.updateIfNeeded(adb: adb, serial: device.serial)
            let client = ROMProfilesClient(adb: adb, serial: device.serial)
            romProfiles[device.id] = try await client.list()
            if romProfiles[device.id]?.active?.usesUSB == true { try await USBProxyBridge.ensure(adb: adb, serial: device.serial) }
            if romProfiles[device.id]?.capabilities?.contains("profile.reconcile") == true {
                _ = try await client.call(ROMRequest(operation: "profile.reconcile"), timeout: 90)
                romProfiles[device.id] = try await client.list()
                guard romProfiles[device.id]?.profiles.contains(where: \.isDeleting) != true else { throw ROMError.resultUnknown }
            }
            _ = try await client.call(ROMRequest(operation: "proxy.status", userId: romProfiles[device.id]?.activeUser), timeout: 20)
            romNeedsReconcile.remove(device.id)
            try await verifyROMNetwork(device, client: client)
            await refreshInstalledApps(device)
        } catch {
            romErrors[device.id] = error.localizedDescription
            tether[device.id] = .failed(error.localizedDescription)
        }
    }

    private func verifyROMNetwork(_ device: AndroidDevice, client: ROMProfilesClient) async throws {
        ROMDebugLog.record(device.serial, "verify: bắt đầu")
        do {
            try await verifyROMNetworkSteps(device, client: client)
            ROMDebugLog.record(device.serial, "verify: ĐẠT")
        } catch {
            ROMDebugLog.record(device.serial, "verify: TRƯỢT · \(RunLog.caseName(error)) · \(error.localizedDescription)")
            if let adb = ToolPaths.adb() { await USBProxyBridge.recordEnvironment(adb: adb, serial: device.serial) }
            throw error
        }
    }

    private func verifyROMNetworkSteps(_ device: AndroidDevice, client: ROMProfilesClient) async throws {
        let serial = device.serial
        let list = try await client.list()
        romProfiles[device.id] = list
        let guardState = list.networkGuard
        ROMDebugLog.record(serial, "verify: danh sách · active=user \(list.activeUser) proxy=\(list.active?.proxy?.address ?? "-") transport=\(list.active?.proxy?.transport ?? "-") routing=\(list.active?.proxy?.routing ?? "-") · guard mode=\(guardState?.mode ?? "-") protectedUser=\(guardState?.protectedUserId.map(String.init) ?? "-") required=\(guardState?.required.map(String.init(describing:)) ?? "-") engineRunning=\(guardState?.engineRunning.map(String.init(describing:)) ?? "-") ipv4=\(guardState?.ipv4Guard.map(String.init(describing:)) ?? "-") ipv6=\(guardState?.ipv6Guard.map(String.init(describing:)) ?? "-") tcpDns=\(guardState?.tcpDnsRedirect.map(String.init(describing:)) ?? "-") inactiveUserApps=\(guardState?.inactiveUserApps ?? "-")")
        guard let active = list.active else { throw ROMError.notProtectedBecause("không thấy profile đang chạy") }
        guard active.proxy?.enforced == true else { throw ROMError.notProtectedBecause("profile đang chạy chưa bật proxy bắt buộc") }
        guard guardState?.protects(active.userID) == true else {
            throw ROMError.notProtectedBecause("guard mạng chưa bảo vệ user \(active.userID): đang bảo vệ user \(guardState?.protectedUserId.map(String.init) ?? "không ai"), engine \(guardState?.engineRunning == true ? "chạy" : "không chạy")")
        }
        // USB-only means the guard lets nothing but loopback out; any other mode would let the phone reach the proxy itself.
        if active.usesUSB {
            guard guardState?.mode == "usb" else { throw ROMError.notProtectedBecause("guard đang ở chế độ \(guardState?.mode ?? "?"), không phải chế độ USB") }
        }
        if active.usesUSB, let adb = ToolPaths.adb() {
            // Apps need a connected network to open any socket; the cable provides one that carries nothing.
            do { try await USBProxyBridge.ensureNetwork(adb: adb, serial: serial, user: active.userID) }
            catch {
                ROMDebugLog.record(serial, "verify: mạng USB (tun0) lỗi · \(error.localizedDescription)")
                throw error
            }
            ROMDebugLog.record(serial, "verify: mạng USB (tun0) sẵn sàng")
        }
        // A USB-only profile reaches its proxy through the bridge on this computer, so a proxy this computer cannot
        // reach is dead for the phone too: say so in seconds, instead of after three DNS checks of ~35 s each.
        if active.usesUSB, let host = active.proxy?.host, let port = active.proxy?.port {
            var reachable = await ProxyReachability.portReachable(host: host, port: port)
            if reachable == false {
                try await Task.sleep(for: .seconds(2))
                reachable = await ProxyReachability.portReachable(host: host, port: port)
            }
            if reachable == false {
                ROMDebugLog.record(serial, "verify: máy tính không kết nối được tới proxy \(host):\(port) (2 lần)")
                throw ROMError.proxyPortClosed("\(host):\(port)")
            }
        }
        let ip: String
        do {
            // Right after the tunnel comes up the first check can still fail; look again before locking Threads.
            var verified = try await client.call(ROMRequest(operation: "network.verify", userId: active.userID), timeout: 90)
            ROMDebugLog.record(serial, "verify: network.verify · \(verified.verifySummary)")
            for attempt in 1..<Self.networkVerifyAttempts where !verified.passed {
                try await Task.sleep(for: .seconds(3))
                if active.usesUSB, let adb = ToolPaths.adb() { try await USBProxyBridge.ensureNetwork(adb: adb, serial: serial, user: active.userID) }
                verified = try await client.call(ROMRequest(operation: "network.verify", userId: active.userID), timeout: 90)
                ROMDebugLog.record(serial, "verify: network.verify lần \(attempt + 1) · \(verified.verifySummary)")
            }
            guard verified.passed else { throw ROMError.notProtectedBecause("kiểm tra mạng của profile thất bại: \(verified.verifySummary)") }
            let egress = try await client.call(ROMRequest(operation: "proxy.egress", userId: active.userID), timeout: 60)
            ROMDebugLog.record(serial, "verify: proxy.egress · ip=\(egress.egressIP ?? "không đọc được")")
            guard let egressIP = egress.egressIP else { throw ROMError.proxyUnreachable }
            ip = egressIP
        } catch ROMError.resultUnknown, ROMError.invalidResponse {
            // Both checks only read. A timeout here is a slow or dead proxy, not an engine change that
            // needs reconciling; the guard keeps blocking traffic either way.
            throw ROMError.proxyUnreachable
        }
        let final = try await client.list()
        guard final.active?.id == active.id, final.networkGuard?.protects(active.userID) == true else { throw ROMError.wrongProfile }
        romProfiles[device.id] = final
        ROMRuntime.shared.set(device.serial, managed: true, session: ROMSession(profileID: active.id, userID: active.userID))
        romVerified.insert(device.id)
        romErrors.removeValue(forKey: device.id)
        tether[device.id] = .phoneNetwork(ip: ip)
        romLastPoll[device.id] = Date()
    }

    /// Mutations are locked per physical device. A failed/unknown result stays blocked until a
    /// subsequent explicit refresh verifies what the engine actually committed.
    func performROM(_ device: AndroidDevice, request: ROMRequest) async {
        guard romDevices.contains(device.id), !romNeedsReconcile.contains(device.id), romCanMutate(device), let adb = ToolPaths.adb() else { return }
        romGenerations[device.id, default: 0] += 1
        romBusy.insert(device.id)
        romVerified.remove(device.id)
        // Finish any photo cleanup before switching the Android user it belongs to.
        await photoCleanupTasks[device.serial]?.value
        ROMRuntime.shared.set(device.serial, managed: true, session: nil)
        romErrors.removeValue(forKey: device.id)
        reportActivity(device, progress: DeviceProgress(message: "Đang xử lý profile · giữ kết nối USB"))
        defer {
            romBusy.remove(device.id)
            ROMDebugLog.mirrorLater(adb: adb, serial: device.serial)
        }
        let client = ROMProfilesClient(adb: adb, serial: device.serial)
        await ROMEngineUpdater.updateIfNeeded(adb: adb, serial: device.serial)
        ROMDebugLog.record(device.serial, "thao tác \(request.operation) bắt đầu · user=\(request.userId.map(String.init) ?? "-") proxy=\(request.proxy.map { "\($0.host):\($0.port) \($0.transport)" } ?? "-") · Phone Farm \(AppResources.version)")
        do {
            // Check the selected user still exists, and refuse sharing an upstream with another profile.
            let before = try await client.list()
            if let user = request.userId, !before.profiles.contains(where: { $0.userID == user }) { throw ROMError.wrongProfile }
            if request.operation == "profile.create", request.proxy == nil { throw ROMError.proxyRequired }
            if ["profile.activate", "profile.restore"].contains(request.operation) {
                guard let target = before.profiles.first(where: { $0.userID == request.userId }), !target.isDeleting, target.proxy?.enforced == true else { throw ROMError.notProtected }
                if before.profiles.contains(where: { $0.id != target.id && $0.proxy?.address?.lowercased() == target.proxy?.address?.lowercased() }) { throw ROMError.duplicateProxy }
            }
            if let proxy = request.proxy, before.profiles.contains(where: {
                $0.userID != request.userId && $0.proxy?.host?.lowercased() == proxy.host.lowercased() && $0.proxy?.port == proxy.port
            }) { throw ROMError.duplicateProxy }
            // A phone that works over the cable only has no network of its own to test a proxy with: a new profile
            // there, or a new proxy for a USB-only profile, is tested and saved through the cable and the bridge.
            var request = request
            if var proxy = request.proxy, proxy.transport == "device" {
                let target = before.profiles.first(where: { $0.userID == request.userId })
                let onCable = request.operation == "profile.create" ? before.profiles.contains(where: \.usesUSB) : target?.usesUSB == true
                if onCable {
                    proxy.transport = "adb-reverse"
                    request.proxy = proxy
                }
            }
            if let proxy = request.proxy {
                if proxy.transport == "adb-reverse" {
                    reportActivity(device, progress: DeviceProgress(message: "Đang dựng cầu USB trên máy tính"))
                    try await USBProxyBridge.ensure(adb: adb, serial: device.serial)
                }
                reportActivity(device, progress: DeviceProgress(message: "Đang gọi HTTPS qua proxy · chưa thay đổi profile"))
                _ = try await client.call(ROMRequest(operation: "proxy.test", proxy: proxy), timeout: 60)
            }
            var mutation = request
            var needsBridge = request.operation == "proxy.transport" && request.transport == "adb-reverse"
            if let target = before.profiles.first(where: { $0.userID == request.userId }) {
                if request.operation == "proxy.set", target.usesUSB {
                    // A new proxy for a USB-only profile keeps it USB-only.
                    mutation.proxy?.transport = "adb-reverse"
                    needsBridge = true
                }
                if ["profile.activate", "profile.restore"].contains(request.operation), target.usesUSB { needsBridge = true }
                if request.operation == "profile.delete" {
                    guard before.capabilities?.contains("profile.delete") == true, target.userID > 0,
                          target.userID != before.activeUser, !target.isDeleting, request.confirmDeletion == true,
                          request.expectedProfileId == target.id else { throw ROMError.wrongProfile }
                }
                if ["profile.activate", "profile.restore"].contains(request.operation) { mutation.expectedProfileId = target.id }
            }
            if needsBridge {
                reportActivity(device, progress: DeviceProgress(message: "Đang dựng cầu USB trên máy tính"))
                try await USBProxyBridge.ensure(adb: adb, serial: device.serial)
            }
            ROMDebugLog.record(device.serial, "thao tác \(request.operation): gửi cho engine (cầu USB=\(needsBridge))")
            _ = try await client.call(mutation, timeout: 600)
            romProfiles[device.id] = try await client.list()
            if request.operation == "profile.delete" {
                do { try await verifyROMNetwork(device, client: client) }
                catch {
                    ROMRuntime.shared.set(device.serial, managed: true, session: nil)
                    romVerified.remove(device.id)
                    tether[device.id] = .failed(error.localizedDescription)
                    let message = "Đã xoá profile đã chọn và giữ bản sao lưu. Mạng của profile đang dùng cần kiểm tra: " + error.localizedDescription
                    romErrors[device.id] = message
                    reportActivity(device, progress: DeviceProgress(message: message), hasIssue: true)
                    return
                }
                reportActivity(device, progress: DeviceProgress(message: "Đã xoá profile đã chọn · giữ các profile khác và bản sao lưu"))
                return
            }
            try await verifyROMNetwork(device, client: client)
            await refreshInstalledApps(device)
            reportActivity(device, progress: DeviceProgress(message: "Profile đã sẵn sàng · proxy và chặn mạng đã xác minh"))
            ROMDebugLog.record(device.serial, "thao tác \(request.operation) xong")
        } catch {
            ROMDebugLog.record(device.serial, "thao tác \(request.operation) LỖI · \(RunLog.caseName(error)) · \(error.localizedDescription)")
            if error as? ROMError == .resultUnknown || error as? ROMError == .invalidResponse { romNeedsReconcile.insert(device.id) }
            // Reading state is safe, including after a timeout; never repeat the mutation.
            romProfiles[device.id] = try? await client.list()
            romErrors[device.id] = error.localizedDescription
            tether[device.id] = .failed(error.localizedDescription)
            reportActivity(device, progress: DeviceProgress(message: error.localizedDescription), hasIssue: true)
        }
    }

    private func pollROMProfiles() {
        for device in devices where device.isReady && romDevices.contains(device.id) && !romBusy.contains(device.id) && !romChecking.contains(device.id) {
            guard Date().timeIntervalSince(romLastPoll[device.id] ?? .distantPast) >= 15, let adb = ToolPaths.adb() else { continue }
            romLastPoll[device.id] = Date()
            let generation = romGenerations[device.id, default: 0]
            Task {
                do {
                    let list = try await ROMProfilesClient(adb: adb, serial: device.serial).list()
                    guard !romBusy.contains(device.id), romGenerations[device.id, default: 0] == generation else { return }
                    romPollFailures[device.id] = 0
                    let previous = romProfiles[device.id]?.active
                    romProfiles[device.id] = list
                    if previous != list.active || list.networkGuard?.protects(list.activeUser) != true {
                        let guardState = list.networkGuard
                        ROMDebugLog.record(device.serial, "poll: dừng Threads · profile đổi=\(previous != list.active) active=user \(list.activeUser) guard mode=\(guardState?.mode ?? "-") protectedUser=\(guardState?.protectedUserId.map(String.init) ?? "-") engineRunning=\(guardState?.engineRunning.map(String.init(describing:)) ?? "-")")
                        ROMDebugLog.mirrorLater(adb: adb, serial: device.serial)
                        romVerified.remove(device.id)
                        ROMRuntime.shared.set(device.serial, managed: true, session: nil)
                        stopThreadsByID(device.id, reason: previous != list.active ? "Profile trên điện thoại đã đổi"
                                                                                   : "Chặn mạng của profile chưa bật")
                        romErrors[device.id] = ROMError.wrongProfile.localizedDescription
                    }
                } catch {
                    guard !romBusy.contains(device.id), romGenerations[device.id, default: 0] == generation else { return }
                    // A changed profile or a broken network guard above stops at once. A failed read only
                    // stops after three in a row (about a minute): the guard keeps blocking on the phone
                    // meanwhile, and every round checks it again before it starts.
                    romPollFailures[device.id, default: 0] += 1
                    guard romPollFailures[device.id, default: 0] >= Self.pollFailuresBeforeStop else { return }
                    romVerified.remove(device.id)
                    ROMRuntime.shared.set(device.serial, managed: true, session: nil)
                    stopThreadsByID(device.id, reason: "Không đọc được trạng thái profile 3 lần liền")
                    romErrors[device.id] = error.localizedDescription
                }
            }
        }
    }

    private func syncInstalledROMApps(_ device: AndroidDevice, adb: URL) async throws {
        guard romDevices.contains(device.id) else { return }
        let session = try ROMRuntime.shared.session(device.serial)
        try await ROMRuntime.checkForeground(session, adb: adb, serial: device.serial)
        _ = try await ROMProfilesClient(adb: adb, serial: device.serial).call(ROMRequest(operation: "apps.sync"), timeout: 90)
    }

    func romAccountLabel(_ device: AndroidDevice, profile: ROMProfile) -> String {
        romAccountLabel(serial: device.serial, profileID: profile.id)
    }
    func romAccountLabel(serial: String, profileID: String) -> String {
        ((try? storage?.setting("rom.account.\(serial).\(profileID)")) ?? nil) ?? ""
    }

    /// The Threads account last read from this profile, e.g. "@maitrangg.27 · Mai Trang". Kept apart from
    /// the label typed by hand (often the login e-mail), which it never overwrites.
    func romThreadsUsername(serial: String, profileID: String) -> String {
        ((try? storage?.setting("rom.username.\(serial).\(profileID)")) ?? nil) ?? ""
    }
    /// The hand-typed label and the read username together, without repeating one that equals the other.
    func romAccountSummary(serial: String, profileID: String) -> String {
        let label = romAccountLabel(serial: serial, profileID: profileID), username = romThreadsUsername(serial: serial, profileID: profileID)
        return [label, username == label ? "" : username].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Sends a new comment's link to the Telegram topic (CommentNotifier), with the account, phone and profile
    /// that posted it. Runs in the background; the task is returned so a terminal command can wait for it.
    @discardableResult
    func notifyComment(_ device: AndroidDevice, link: String, kind: String, text: String?, replyTo: String? = nil) -> Task<Void, Never>? {
        let session = (try? ROMRuntime.shared.session(device.serial)) ?? nil
        let profiles = romProfiles[device.id]
        let profile = session.flatMap { session in profiles?.profiles.first { $0.id == session.profileID } } ?? profiles?.active
        let account = session.flatMap { ThreadsAutomation.handle(fromLabel: romThreadsUsername(serial: device.serial, profileID: $0.profileID)) }
            ?? ThreadsAutomation.linkAccount(link)
        // Only the profile's name and user number: the hand-typed label is often the login e-mail.
        let comment = CommentNotifier.Comment(kind: kind, link: link, account: account, phone: displayName(device),
                                              profile: profile.map { "\($0.name) (\($0.userID))" }, replyTo: replyTo, text: text)
        return CommentNotifier.send(comment, serial: device.serial)
    }

    /// Replies to the post or reply a Threads link points to, from the profile on the phone now, and copies
    /// the new reply's link (see ThreadsComment.replyToLink).
    func replyToLink(_ device: AndroidDevice, link: String, text: String,
                     progress: @escaping @MainActor @Sendable (DeviceProgress) -> Void = { _ in }) async throws -> ThreadsComment.LinkReply {
        let adb = try await launchThreads(device)
        let session = (try? ROMRuntime.shared.session(device.serial)) ?? nil
        let username = session.flatMap { ThreadsAutomation.handle(fromLabel: romThreadsUsername(serial: device.serial, profileID: $0.profileID)) }
        let reply = try await ThreadsComment.replyToLink(adb: adb, serial: device.serial, link: link, reply: text,
                                                         ownUsername: username, progress: progress)
        if let posted = reply.link {
            await notifyComment(device, link: posted, kind: "Trả lời theo link", text: ThreadsComment.linkReplyText(text),
                                replyTo: reply.target.author)?.value
        }
        return reply
    }

    /// One round of the comment flow on the profile in use, the same steps a loop round takes (feed, AI pick,
    /// typing, the three photos for a promotion, Post), for testing from a terminal.
    func commentOnce(_ device: AndroidDevice, key: String, kind: ThreadsCommentKind,
                     progress: @escaping @MainActor @Sendable (DeviceProgress) -> Void) async throws -> ThreadsAutomation.Result {
        try await checkThreadsReady(device)
        let adb = try await launchThreads(device)
        try await ThreadsAttachments.cleanupSubmitted(adb: adb, serial: device.serial)
        let session = (try? ROMRuntime.shared.session(device.serial)) ?? nil
        var ownUsername = session.flatMap { ThreadsAutomation.handle(fromLabel: romThreadsUsername(serial: device.serial, profileID: $0.profileID)) }
        if ownUsername == nil, let session {
            // The rotating run reads each profile's account first; the link of the new comment is found by it.
            progress(DeviceProgress(message: "Đang đọc tài khoản Threads của profile"))
            if let account = try? await ThreadsAutomation.readAccount(adb: adb, serial: device.serial) {
                try? storage?.saveSetting("rom.username.\(device.serial).\(session.profileID)", value: account.label)
                ownUsername = ThreadsAutomation.handle(fromLabel: account.label)
            }
        }
        let result = try await ThreadsAutomation.run(adb: adb, serial: device.serial, key: key, prepareFeed: true, kind: kind,
                                                     deadline: nil, ownUsername: ownUsername, progress: progress)
        // A terminal command exits right after: wait for the Telegram message.
        if let link = result.link { await notifyComment(device, link: link, kind: kind.title, text: result.commentText)?.value }
        return result
    }

    /// Reads the Threads account signed in on the phone's current profile (Profile tab, then back Home)
    /// and keeps it for that profile.
    @discardableResult
    func readThreadsAccount(_ device: AndroidDevice, profile: ROMProfile?) async throws -> ThreadsAutomation.ThreadsAccount {
        let adb = try await launchThreads(device)
        let account = try await ThreadsAutomation.readAccount(adb: adb, serial: device.serial)
        if let profile {
            do {
                try storage?.saveSetting("rom.username.\(device.serial).\(profile.id)", value: account.label)
                objectWillChange.send()
            } catch { romErrors[device.id] = error.localizedDescription }
        }
        return account
    }
    func saveROMAccountLabel(_ device: AndroidDevice, profile: ROMProfile, label: String) {
        do {
            try storage?.saveSetting("rom.account.\(device.serial).\(profile.id)", value: String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100)))
            objectWillChange.send()
        } catch { romErrors[device.id] = error.localizedDescription }
    }
}

extension DeviceManager {
    /// `resetHealth`: starting from the app counts as turning the chosen profiles back on. The headless
    /// launcher keeps saved lockouts so a restart loop cannot keep retrying a broken profile.
    func runRotatingThreads(_ device: AndroidDevice, profileIDs: Set<String>, mode: ROMProfileRotation.Mode = .restWindows,
                            resetHealth: Bool = true, turns: ROMProfileRotation.TurnLength = .standard) {
        guard romCanMutate(device), romDevices.contains(device.id), !romNeedsReconcile.contains(device.id),
              let list = romProfiles[device.id] else { return }
        let selected = list.profiles.filter { profileIDs.contains($0.id) }
        do {
            let minimum = mode == .turns ? 1 : 2
            if selected.count < minimum { throw ROMProfileAlternation.SelectionError() }
            _ = try ROMProfileRotation.ordered(selected, startingAt: list.active?.id, minimum: minimum)
        }
        catch { actionError = ActionError(title: "Chưa chạy được luân phiên profile", details: error.localizedDescription); return }
        guard runningThreads.insert(device.id).inserted else { return }
        activities[device.id] = Activity(progress: DeviceProgress(message: "Đang chuẩn bị chạy luân phiên profile"), startedAt: Date())
        threadsTasks[device.id] = Task {
            let startedAt = Date()
            var resumeReason: String?
            defer {
                finishThreadsTask(device)
                if let reason = resumeReason {
                    resumeRotation(device, profileIDs: profileIDs, mode: mode, turns: turns, reason: reason,
                                   ranFor: Date().timeIntervalSince(startedAt))
                }
            }
            // Every wait of this run, between comments and between turns, is spent scrolling the feed.
            let browsing = BrowseSession()
            // Profiles whose Threads account this run has read (someone may have logged another account in).
            var accountsRead: Set<String> = []
            do {
                let prepare: @MainActor @Sendable (ROMProfile) async throws -> Void = { profile in
                    // An Android-user mutation must settle and reconcile even if Stop was pressed.
                    try await Task.detached { @MainActor in try await self.prepareRotationProfile(device, target: profile) }.value
                }
                let runWindow: @MainActor @Sendable (ROMProfile, ThreadsLoop.State) async throws -> Void = { profile, state in
                    let session = ROMSession(profileID: profile.id, userID: profile.userID)
                    self.threadsSessions[device.id] = session
                    try await ROMTaskContext.$session.withValue(session) {
                        // The first visit of every run reads which Threads account this profile holds: a saved name
                        // goes stale when another account is logged in, and the comment link is looked up by it.
                        if accountsRead.insert(profile.id).inserted {
                            do {
                                let account = try await self.readThreadsAccount(device, profile: profile)
                                RunLog.info("[account] user \(profile.userID) là \(account.label)")
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                RunLog.error("[account] user \(profile.userID): \(error.localizedDescription)")
                            }
                        }
                        try await self.runThreadsLoopBody(device, state: state, yieldAtCycleRest: true, browsing: browsing,
                                                          policy: .rotation)
                    }
                }
                let browseBetweenTurns: @MainActor (ROMProfile, Date) async throws -> Void = { profile, until in
                    let session = ROMSession(profileID: profile.id, userID: profile.userID)
                    self.threadsSessions[device.id] = session
                    self.nextThreadsRun[device.id] = until
                    let next = self.profileRotation[device.id]?.next.name
                    browsing.label = (next.map { "Chờ lượt \($0)" } ?? "Chờ lượt tiếp theo") + " · \(profile.name) lướt feed"
                    browsing.issue = nil
                    RunLog.info("[betweenTurns] user \(profile.userID) lướt feed đến \(ISO8601DateFormatter().string(from: until))")
                    self.updateThreadsActivity(device, progress: DeviceProgress(message: browsing.label))
                    try await ROMTaskContext.$session.withValue(session) {
                        try await ThreadsLoop.browseWait(until: until, pass: { seconds in
                            try await self.browseFeedPass(device, seconds: seconds, browsing: browsing)
                        }, failed: { reason, retryAt in
                            RunLog.error("[betweenTurns] user \(profile.userID) chưa lướt được feed: \(reason)")
                            let seconds = max(1, Int(retryAt.timeIntervalSinceNow.rounded()))
                            self.updateThreadsActivity(device, progress: DeviceProgress(
                                message: browsing.label + " · Chưa lướt được feed: \(reason) · thử lại sau \(seconds) giây"))
                        })
                    }
                }
                let stopSession: @MainActor @Sendable (ROMProfile) async -> Bool = { profile in
                    await self.forceStopThreads(device, expectedUser: profile.userID)
                }
                let event: @MainActor (ROMProfileRotation.Status) -> Void = { status in
                    self.profileRotation[device.id] = status
                    let times = ISO8601DateFormatter()
                    let who: (ROMProfile) -> String = { profile in
                        let account = self.romAccountSummary(serial: device.serial, profileID: profile.id)
                        return "user \(profile.userID)" + (account.isEmpty ? "" : " (\(account))")
                    }
                    RunLog.info("[rotation] \(status.profile.name) \(who(status.profile)) · tiếp theo \(status.next.name) \(who(status.next))"
                        + (status.wakeAt.map { " · chờ đến " + times.string(from: $0) } ?? "")
                        + (status.switchAt.map { " · đổi lúc " + times.string(from: $0) } ?? "")
                        + (status.wakeAt == nil && status.switchAt == nil ? " · đang chuẩn bị" : ""))
                    if let wake = status.wakeAt {
                        self.nextThreadsRun[device.id] = wake
                        self.updateThreadsActivity(device, progress: DeviceProgress(message: "Đang nghỉ · chuẩn bị tiếp \(status.next.name) khi đến lịch · giữ nguyên profile hiện tại"))
                    } else if status.switchAt == nil {
                        self.nextThreadsRun.removeValue(forKey: device.id)
                        self.updateThreadsActivity(device, progress: DeviceProgress(message: "Đang chuẩn bị \(status.profile.name) · sao lưu và kiểm tra proxy"))
                    }
                }
                let store = self.storage.map { ROMProfileSchedule.Store.sqlite($0, serial: device.serial) } ?? .memory
                if resetHealth {
                    for profile in selected {
                        guard var record = store.load(profile.id), record.health != ROMProfileSchedule.Health() else { continue }
                        record.health = ROMProfileSchedule.Health()
                        store.save(profile.id, record)
                    }
                }
                try await ROMProfileAlternation.run(profiles: selected, startingAt: list.active?.id,
                    prepare: prepare, runWindow: runWindow, stopSession: stopSession, event: event,
                    store: store, classify: Self.failureScope,
                    schedule: { entries in self.profileSchedules[device.id] = entries },
                    notice: { profile, message in
                        RunLog.error("[lock] user \(profile.userID): " + message)
                        DiagnosticLog.record("Tạm khóa profile", reason: message, raw: "User \(profile.userID) · \(profile.id)",
                                             serial: device.serial)
                        self.updateThreadsActivity(device, progress: DeviceProgress(message: message + " · chuyển sang profile khác"),
                                                   hasIssue: true)
                    },
                    info: { profile, message in
                        RunLog.info("[rotation] user \(profile.userID): " + message)
                        self.updateThreadsActivity(device, progress: DeviceProgress(message: message))
                    },
                    turns: mode == .turns ? turns : nil,
                    policy: .rotation, browse: browseBetweenTurns)
            } catch {
                let automatic = autoStopReasons.removeValue(forKey: device.id)
                let closed = await Task.detached { @MainActor in
                    await self.forceStopThreads(device, expectedUser: self.romProfiles[device.id]?.activeUser)
                }.value
                let notClosed = closed ? "" : " Chưa đóng được Threads."
                if let reason = automatic ?? (Task.isCancelled ? nil : Self.resumableFailure(error)) {
                    // Not the Stop button: rest, then start the rotation again (see resumeRotation).
                    resumeReason = reason
                    updateThreadsActivity(device, progress: DeviceProgress(message: reason + "." + notClosed), hasIssue: true)
                } else {
                    let message = Task.isCancelled ? "Đã dừng chạy luân phiên profile." : error.localizedDescription
                    updateThreadsActivity(device, progress: DeviceProgress(message: message + notClosed),
                                          hasIssue: !Task.isCancelled || !closed)
                }
            }
        }
    }

    /// The error of a stopped rotation as a reason to start it again, or nil when a restart cannot help
    /// (every profile locked, the selection no longer valid).
    static func resumableFailure(_ error: Error) -> String? {
        if error is CancellationError || error is ROMProfileAlternation.AllDisabled || error is ROMProfileAlternation.SelectionError
            || { if case .invalidSelection? = error as? ROMProfileRotation.RotationError { return true } else { return false } }() { return nil }
        return error.localizedDescription
    }

    /// Rest before restart number `attempt` in a row: 1, 2, 5, then 10 and at most 15 minutes.
    nonisolated static func resumeDelay(attempt: Int) -> TimeInterval {
        let delays: [TimeInterval] = [60, 120, 300, 600]
        return attempt >= 1 && attempt <= delays.count ? delays[attempt - 1] : 900
    }

    /// Starts a rotation again after the app stopped it (USB gone, profile changed…) or it failed. The card
    /// stays "running" meanwhile, so Stop cancels the wait. Profiles locked for errors stay locked.
    private func resumeRotation(_ device: AndroidDevice, profileIDs: Set<String>, mode: ROMProfileRotation.Mode,
                                turns: ROMProfileRotation.TurnLength, reason: String, ranFor: TimeInterval) {
        guard threadsTasks[device.id] == nil, !runningThreads.contains(device.id) else { return }
        // A run that lasted 30 minutes worked: count the rests from the start again.
        let attempt = ranFor >= 1_800 ? 1 : rotationResumeAttempts[device.id, default: 0] + 1
        rotationResumeAttempts[device.id] = attempt
        let delay = Self.resumeDelay(attempt: attempt)
        let wakeAt = Date().addingTimeInterval(delay)
        RunLog.info("[resume] \(device.serial): \(reason) · chạy lại luân phiên sau \(Int(delay)) giây (lần \(attempt))")
        ROMDebugLog.record(device.serial, "luân phiên dừng: \(reason) · nghỉ \(Int(delay / 60)) phút rồi chạy lại (lần \(attempt))")
        runningThreads.insert(device.id)
        waitingToResume.insert(device.id)
        nextThreadsRun[device.id] = wakeAt
        updateThreadsActivity(device, progress: DeviceProgress(message: "\(reason) · nghỉ \(Int(delay / 60)) phút rồi chạy lại luân phiên"),
                              hasIssue: true)
        threadsTasks[device.id] = Task {
            var restart: AndroidDevice?
            defer {
                waitingToResume.remove(device.id)
                finishThreadsTask(device)
                if let restart {
                    runRotatingThreads(restart, profileIDs: profileIDs, mode: mode, resetHealth: false, turns: turns)
                    if !runningThreads.contains(device.id) {
                        updateThreadsActivity(restart, progress: DeviceProgress(message: "Chưa chạy lại được luân phiên profile."), hasIssue: true)
                    }
                }
            }
            guard (try? await Task.sleep(for: .seconds(delay))) != nil else { return }
            // The phone must be back, its profiles read and nothing else running on it.
            while !Task.isCancelled {
                if let current = devices.first(where: { $0.id == device.id }), current.isReady, romDevices.contains(device.id),
                   !romNeedsReconcile.contains(device.id), romProfiles[device.id] != nil, !romBusy.contains(device.id),
                   !romChecking.contains(device.id), !stoppingThreads.contains(device.id), !installingAPK.contains(device.id),
                   !updatingProfile.contains(device.id), !manualDevices.contains(device.id) {
                    restart = current
                    return
                }
                updateThreadsActivity(device, progress: DeviceProgress(message: "\(reason) · chờ điện thoại sẵn sàng để chạy lại luân phiên"),
                                      hasIssue: true)
                guard (try? await Task.sleep(for: .seconds(15))) != nil else { return }
            }
        }
    }

    /// A profile that cannot run (its proxy, its apps, its keyboard) is locked alone; anything about the
    /// phone, the ROM engine or an unknown result stops every profile, as before.
    static func failureScope(_ error: Error) -> ROMProfileSchedule.FailureScope {
        if error is ProfileNotReady || error is ProfileProxyDown || error is ThreadsVerificationRequired { return .profile }
        switch error as? ROMError {
        case .invalidProxy, .proxyRequired, .proxyTestFailed, .duplicateProxy, .proxyAuthentication, .notProtected, .notProtectedBecause, .proxyUnreachable,
             .proxyPortClosed:
            return .profile
        default: return .device
        }
    }

    nonisolated static let pollFailuresBeforeStop = 3
    nonisolated static let networkVerifyAttempts = 3

    /// The active profile's proxy has no internet during a window; only this profile is locked.
    struct ProfileProxyDown: LocalizedError, ThreadsLoopStop {
        var errorDescription: String? { ROMError.proxyUnreachable.localizedDescription }
    }

    /// Two egress reads ten seconds apart, so one slow answer does not count as a dead proxy.
    func romProxyReachable(adb: URL, serial: String, user: Int) async -> Bool {
        let client = ROMProfilesClient(adb: adb, serial: serial)
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(10)) }
            if (try? await client.call(ROMRequest(operation: "proxy.egress", userId: user), timeout: 60))?.egressIP != nil { return true }
        }
        return false
    }

    /// Something only this profile lacks: an app, a signed-in keyboard setup.
    struct ProfileNotReady: LocalizedError {
        let errorDescription: String?
    }

    func scheduledHealth(_ device: AndroidDevice, profileID: String) -> ROMProfileSchedule.Health? {
        storage.flatMap { ROMProfileSchedule.Store.sqlite($0, serial: device.serial).load(profileID)?.health }
    }

    /// Lets the runner use a profile it turned off, from its next turn.
    func enableScheduledProfile(_ device: AndroidDevice, profileID: String) {
        guard let storage else { return }
        let store = ROMProfileSchedule.Store.sqlite(storage, serial: device.serial)
        var record = store.load(profileID) ?? ROMProfileSchedule.Record()
        record.health = ROMProfileSchedule.Health()
        store.save(profileID, record)
        if let index = profileSchedules[device.id]?.firstIndex(where: { $0.id == profileID }), let old = profileSchedules[device.id]?[index] {
            profileSchedules[device.id]?[index] = .init(id: old.id, name: old.name, userID: old.userID, phase: .ready, cycle: old.cycle,
                                                        counts: old.counts, commentsToday: old.commentsToday, health: record.health)
        }
    }

    private func prepareRotationProfile(_ device: AndroidDevice, target: ROMProfile) async throws {
        guard devices.contains(where: { $0.id == device.id && $0.isReady }), let adb = ToolPaths.adb(),
              !romNeedsReconcile.contains(device.id) else { throw ROMError.unavailable }
        romGenerations[device.id, default: 0] += 1
        romBusy.insert(device.id)
        defer { romBusy.remove(device.id) }
        await photoCleanupTasks[device.serial]?.value
        threadsSessions.removeValue(forKey: device.id)
        ROMRuntime.shared.set(device.serial, managed: true, session: nil)
        romVerified.remove(device.id)
        romProxyDown.remove(device.id)
        let client = ROMProfilesClient(adb: adb, serial: device.serial)
        do {
            let before = try await client.list()
            guard let current = before.profiles.first(where: { $0.id == target.id && $0.userID == target.userID }), current.canRotate else {
                throw ROMError.wrongProfile
            }
            guard !before.profiles.contains(where: { $0.id != current.id && $0.proxy?.address?.lowercased() == current.proxy?.address?.lowercased() }) else {
                throw ROMError.duplicateProxy
            }
            if current.usesUSB {
                updateThreadsActivity(device, progress: DeviceProgress(message: "Đang dựng cầu USB trên máy tính"))
                try await USBProxyBridge.ensure(adb: adb, serial: device.serial)
            }
            if before.active?.id != target.id {
                _ = try await client.call(ROMRequest(operation: "profile.activate", userId: target.userID, backupCurrent: false,
                                                    expectedProfileId: target.id), timeout: 600)
            }
            // The phone is now on another profile, so one that Threads asked to verify can be removed (before the
            // network check, which then covers the profile in use after the deletion).
            await deleteProfilesAwaitingVerification(device, client: client)
            try await verifyROMNetwork(device, client: client)
            guard romProfiles[device.id]?.active?.id == target.id else { throw ROMError.wrongProfile }
            do {
                try await GboardSetup.ensure(adb: adb, serial: device.serial) { message in
                    self.updateThreadsActivity(device, progress: DeviceProgress(message: message))
                }
            } catch let error as ROMError {
                throw error
            } catch {
                throw ProfileNotReady(errorDescription: "\(target.name): chưa cấu hình được Gboard. \(error.localizedDescription)")
            }
            // A new profile would otherwise ask for photo access in the middle of its first comment with photos.
            await MediaPermissions.grant(adb: adb, serial: device.serial, user: target.userID)
            await refreshInstalledApps(device)
            guard hasRequiredApps(device) else {
                let missing = missingApps[device.id]?.map(\.name).joined(separator: ", ") ?? "chưa kiểm tra được ứng dụng"
                throw ProfileNotReady(errorDescription: "\(target.name) chưa sẵn sàng: thiếu \(missing). Cài và đăng nhập Threads trong profile này trước.")
            }
        } catch {
            if error as? ROMError == .resultUnknown || error as? ROMError == .invalidResponse { romNeedsReconcile.insert(device.id) }
            romProfiles[device.id] = try? await client.list()
            if error is ROMError || !romVerified.contains(device.id) {
                romVerified.remove(device.id)
                ROMRuntime.shared.set(device.serial, managed: true, session: nil)
                tether[device.id] = .failed(error.localizedDescription)
            }
            romErrors[device.id] = error.localizedDescription
            throw error
        }
    }
}


extension DeviceManager {
    /// Folder holding the ROM Profiles project (installer, APKs and network core); override with PHONE_FARM_ROM_DIR.
    nonisolated static var romProjectDirectory: URL {
        if let path = ProcessInfo.processInfo.environment["PHONE_FARM_ROM_DIR"], !path.isEmpty { return URL(fileURLWithPath: path) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/rom")
    }

    var romInstallerAvailable: Bool {
        FileManager.default.fileExists(atPath: Self.romProjectDirectory.appendingPathComponent("tools/install_on_connected_device.py").path)
    }

    /// Runs the project's own installer for this phone. The installer checks the hardware, Android version and the
    /// root framework before it changes anything, so a phone that does not qualify is left untouched.
    func installROMEngine(_ device: AndroidDevice) async {
        guard device.isReady, romCanMutate(device), !romInstalling.contains(device.id), let adb = ToolPaths.adb() else { return }
        let script = Self.romProjectDirectory.appendingPathComponent("tools/install_on_connected_device.py")
        guard FileManager.default.fileExists(atPath: script.path) else {
            romErrors[device.id] = "Không thấy bộ cài ROM Profiles tại \(script.path). Đặt thư mục dự án ở Documents/rom hoặc đặt PHONE_FARM_ROM_DIR."
            return
        }
        let pythons = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
        guard let python = pythons.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            romErrors[device.id] = "Cần python3 để chạy bộ cài ROM Profiles."
            return
        }
        romInstalling.insert(device.id)
        romErrors.removeValue(forKey: device.id)
        defer { romInstalling.remove(device.id) }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = adb.deletingLastPathComponent().path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
        do {
            let command = try RunningCommand(URL(fileURLWithPath: python), arguments: [script.path, "--serial", device.serial], environment: environment)
            let result = await command.result(timeout: 900, outputLimit: 200_000)
            if result.status == 0 {
                romDevices.remove(device.id)
                await refreshROMProfiles(device)
            } else {
                let lines = result.output.split(whereSeparator: \.isNewline).suffix(6).joined(separator: "\n")
                DiagnosticLog.record("cài ROM Profiles lỗi", reason: "mã thoát \(result.status)", raw: lines, serial: device.serial)
                romErrors[device.id] = "Chưa cài được ROM Profiles (máy chưa bị thay đổi nếu lỗi ở bước kiểm tra). Cần máy Exynos 9810, Android 10 và đã cài Vector + Magisk.\n" + lines
            }
        } catch {
            romErrors[device.id] = "Không chạy được bộ cài ROM Profiles: \(error.localizedDescription)"
        }
    }
}

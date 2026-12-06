import Foundation

/// The Linux build has no window: it runs one `--run-profiles` request, the same runner the
/// Mac app starts from the CLI, and exits when it ends. SIGINT/SIGTERM stop the run cleanly.
@MainActor
enum HeadlessRunner {
    private static var signalSources: [DispatchSourceSignal] = []

    static let usage = """
        Phone Farm (headless) chỉ chạy một lượt tự động:
          echo "<mật khẩu mở app>" | PhoneFarm --run-profiles SERIAL USER_A USER_B [USER_C …]
          echo "<mật khẩu mở app>" | PhoneFarm --rotate-profiles 15-20 SERIAL USER_A USER_B [USER_C …]   (xoay theo lượt ngẫu nhiên 15–20 phút)
          PhoneFarm --encrypt-threads-key [file-ra]
          PhoneFarm --read-username SERIAL   (đọc username Threads của profile đang dùng; không cần mật khẩu)
          PhoneFarm --reply-url SERIAL LINK NỘI_DUNG…   (trả lời bài/comment theo link, tag @tên được; in link câu trả lời)
          PhoneFarm --rom-profiles SERIAL   (liệt kê profile ROM dạng JSON, chỉ đọc)
          PhoneFarm --rom-switch SERIAL USER   (chuyển sang profile/user Android USER)
          echo "host:port:user:pass" | PhoneFarm --rom-create SERIAL [TÊN] [NHÃN]   (tạo profile mới với proxy riêng)
          PhoneFarm --rom-delete SERIAL USER PROFILE_ID   (xoá vĩnh viễn profile; PROFILE_ID lấy từ --rom-profiles để xác nhận)
          echo "host:port:user:pass" | PhoneFarm --rom-set-proxy SERIAL USER   (gán proxy mới cho profile, gọi thử HTTPS trước khi lưu)
          PhoneFarm --install-apps SERIAL   (cài Gboard, Threads, Instagram vào profile đang dùng, đặt Gboard làm bàn phím)
          PhoneFarm --rom-usb SERIAL USER on|off   (on: profile chỉ ra mạng qua cáp USB và máy tính, rút cáp là mất mạng; off: điện thoại tự nối proxy)
          echo "<mật khẩu mở app>" | PhoneFarm --comment-once SERIAL promotion|ordinary   (một lượt bình luận thật trên profile đang dùng; promotion kèm 3 ảnh)
          echo "<mật khẩu mở app>" | PhoneFarm --update-profile SERIAL   (AI viết bio + ảnh đại diện ngẫu nhiên cho profile đang dùng)
        Trạng thái ghi tại: \(AutomaticLaunch.statusURL.path)

        """

    static func main() -> Never {
        guard let request = AutomaticLaunch.request else {
            FileHandle.standardError.write(Data(usage.utf8))
            exit(2)
        }
        // Logs go to stdout/stderr; if whatever reads them goes away, a write must fail quietly
        // instead of SIGPIPE ending the whole run (exit 141).
        signal(SIGPIPE, SIG_IGN)
        let manager = DeviceManager()
        let run = Task { @MainActor in
            await AutomaticLaunch.run(request, manager: manager)
            finish(manager)
        }
        for signalNumber in [SIGINT, SIGTERM] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    FileHandle.standardError.write(Data("Đang dừng Phone Farm...\n".utf8))
                    run.cancel()
                    finish(manager)
                }
            }
            source.resume()
            signalSources.append(source)
        }
        dispatchMain()
    }

    /// `--read-username SERIAL`: waits for the phone and its ROM profile like a run does, reads the Threads
    /// account signed in on the active profile from its Profile tab, saves it as that profile's label,
    /// prints it and exits. Needs no app password (no AI). Run it only while no automatic run is active.
    /// Waits for the phone and its ROM profile (verified proxy and network), like a run does.
    private static func readyPhone(_ manager: DeviceManager, serial: String) async throws -> AndroidDevice {
        try refuseDuringRun()
        for _ in 0..<60 {
            await manager.refresh()
            if let device = manager.devices.first(where: { $0.serial == serial && $0.isReady }), manager.romCanMutate(device) {
                await manager.refreshROMProfiles(device)
                if manager.romVerified.contains(device.id), manager.romErrors[device.id] == nil { return device }
            }
            try await Task.sleep(for: .seconds(2))
        }
        throw ThreadsAutomation.BrowseError(errorDescription: "Điện thoại \(serial) hoặc ROM Profiles chưa sẵn sàng (proxy/mạng chưa xác minh).")
    }

    /// Two Phone Farm processes must never drive the same phone.
    private static func refuseDuringRun() throws {
        if let data = try? Data(contentsOf: AutomaticLaunch.statusURL),
           let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           ["running", "preparing"].contains(status["phase"] as? String ?? ""),
           let pid = status["pid"] as? Int32 ?? (status["pid"] as? Int).map(Int32.init),
           pid != getpid(), kill(pid, 0) == 0 {
            throw ThreadsAutomation.BrowseError(errorDescription: "Luồng tự động đang chạy (pid \(pid)). Dừng nó trước rồi chạy lệnh này.")
        }
    }

    static func printJSON(_ object: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
           let line = String(data: data, encoding: .utf8) { print(line) }
    }

    /// `--rom-profiles SERIAL`: the phone's ROM profiles as one JSON line. Only reads (safe during a run);
    /// proxy passwords never leave the phone, only host:port.
    static func listROMProfiles(serial: String) -> Never {
        Task { @MainActor in
            var code: Int32 = 1
            do {
                guard let adb = ToolPaths.adb() else { throw ROMError.unavailable }
                let list = try await ROMProfilesClient(adb: adb, serial: serial).list()
                // Apps every phone needs before Threads can run; nil when the phone's package list cannot be read now.
                let installed = await AppBundles.installedPackages(adb: adb, serial: serial)
                let missing = installed.map { packages in AppBundles.apps.filter { !packages.contains($0.package) }.map(\.name) }
                printJSON([
                    "ok": true, "activeUser": list.activeUser, "maxProfiles": list.maxProfiles,
                    "guarded": list.networkGuard?.protects(list.activeUser) == true,
                    "missingApps": missing ?? [], "appsKnown": missing != nil,
                    "profiles": list.profiles.map { profile -> [String: Any] in
                        ["userId": profile.userId, "id": profile.id, "name": profile.name, "state": profile.state ?? "ready",
                         "proxy": profile.proxy?.address ?? "", "enforced": profile.proxy?.enforced == true, "usb": profile.usesUSB]
                    },
                ])
                code = 0
            } catch {
                printJSON(["ok": false, "error": error.localizedDescription])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(code) }
        }
        dispatchMain()
    }

    enum ROMChange {
        case switchTo(user: Int)
        case create(name: String?, label: String?)
        /// `profileID` must match the engine's id of that user, as the Mac sheet's typed confirmation.
        case delete(user: Int, profileID: String)
        /// The Mac sheet's "Thay proxy của profile đã chọn": a new proxy for an existing profile.
        case setProxy(user: Int)
        /// USB-only: the profile's proxy is reached through the cable and this computer (on), or by the phone itself (off).
        case usb(user: Int, enabled: Bool)
    }

    /// `--rom-switch SERIAL USER`, `--rom-create SERIAL [NAME] [LABEL]` or `--rom-set-proxy SERIAL USER` with the
    /// proxy line on stdin, or `--rom-delete SERIAL USER PROFILE_ID`: the Mac Profiles sheet's actions, with its checks (proxy tested
    /// over HTTPS and not shared with another profile, the current profile backed up, the network guard
    /// verified afterwards; delete only an inactive non-owner profile, after the engine's backup). Progress goes
    /// to stderr, the result to stdout as one JSON line. Refused while an automatic run drives the phone.
    static func changeROMProfile(serial: String, change: ROMChange) -> Never {
        var proxy: ROMProxyConfiguration?
        var needsProxy = false
        if case .create = change { needsProxy = true }
        if case .setProxy = change { needsProxy = true }
        if needsProxy {
            do { proxy = try ROMProxyConfiguration(line: readLine(strippingNewline: true) ?? "") }
            catch {
                printJSON(["ok": false, "error": error.localizedDescription])
                exit(2)
            }
        }
        let manager = DeviceManager()
        Task { @MainActor in
            var code: Int32 = 1
            let progress = echoProgress(manager, serial: serial)
            do {
                try refuseDuringRun()
                var phone: AndroidDevice?
                for _ in 0..<30 where phone == nil {
                    await manager.refresh()
                    if let device = manager.devices.first(where: { $0.serial == serial && $0.isReady }), manager.romCanMutate(device) {
                        phone = device
                    } else {
                        try await Task.sleep(for: .seconds(2))
                    }
                }
                guard let device = phone else {
                    throw ThreadsAutomation.BrowseError(errorDescription: "Điện thoại \(serial) chưa sẵn sàng qua ADB.")
                }
                // Reads the engine (and reconciles an unfinished change) first, as the sheet's Làm mới does.
                FileHandle.standardError.write(Data("Đang đọc ROM Profiles và kiểm tra mạng của profile đang dùng…\n".utf8))
                await manager.refreshROMProfiles(device)
                guard manager.romProfiles[device.id] != nil, !manager.romNeedsReconcile.contains(device.id) else {
                    throw ThreadsAutomation.BrowseError(errorDescription: manager.romErrors[device.id] ?? ROMError.unavailable.localizedDescription)
                }
                let request: ROMRequest
                switch change {
                case .switchTo(let user):
                    request = ROMRequest(operation: "profile.activate", userId: user, backupCurrent: false)
                case .create(let name, _):
                    request = ROMRequest(operation: "profile.create", proxy: proxy, name: name?.isEmpty == false ? name : nil)
                case .delete(let user, let profileID):
                    guard let target = manager.romProfiles[device.id]?.profiles.first(where: { $0.userID == user }), target.id == profileID else {
                        throw ThreadsAutomation.BrowseError(errorDescription: "Không thấy profile user \(user) với đúng mã đã xác nhận; chưa xoá gì.")
                    }
                    request = ROMRequest(operation: "profile.delete", userId: user, expectedProfileId: profileID, confirmDeletion: true)
                case .setProxy(let user):
                    guard manager.romProfiles[device.id]?.profiles.contains(where: { $0.userID == user && !$0.isDeleting }) == true else {
                        throw ThreadsAutomation.BrowseError(errorDescription: "Máy không có profile user \(user).")
                    }
                    request = ROMRequest(operation: "proxy.set", userId: user, proxy: proxy)
                case .usb(let user, let enabled):
                    guard let target = manager.romProfiles[device.id]?.profiles.first(where: { $0.userID == user && !$0.isDeleting }),
                          target.proxy?.type == "http" else {
                        throw ThreadsAutomation.BrowseError(errorDescription: "Profile user \(user) không có proxy HTTP để chuyển sang USB.")
                    }
                    guard manager.romProfiles[device.id]?.capabilities?.contains("network.usb") == true else {
                        throw ThreadsAutomation.BrowseError(errorDescription: "Engine trên điện thoại chưa hỗ trợ chế độ USB (cần 1.6.0 trở lên). Cài lại engine rồi thử lại.")
                    }
                    request = ROMRequest(operation: "proxy.transport", userId: user, transport: enabled ? "adb-reverse" : "device")
                }
                // Checked from this computer first: no switch to the profile and no dependence on the phone's network.
                if let proxy, request.proxy != nil { try await ProxyReachability.check(proxy) }
                await manager.performROM(device, request: request)
                var result = try outcome(of: change, manager: manager, device: device)
                if case .setProxy(let user) = change {
                    // Saved means the engine now lists exactly this host:port, enforced, for that user.
                    guard let proxy, let target = manager.romProfiles[device.id]?.profiles.first(where: { $0.userID == user }),
                          target.proxy?.host?.lowercased() == proxy.host.lowercased(), target.proxy?.port == proxy.port,
                          target.proxy?.enforced == true else {
                        throw ThreadsAutomation.BrowseError(errorDescription: manager.romErrors[device.id] ?? "Engine chưa lưu proxy mới cho user \(user).")
                    }
                    result["message"] = "Đã lưu proxy mới cho user \(user): \(target.proxy?.address ?? "")"
                }
                if case .usb(let user, let enabled) = change {
                    guard let target = manager.romProfiles[device.id]?.profiles.first(where: { $0.userID == user }), target.usesUSB == enabled else {
                        throw ThreadsAutomation.BrowseError(errorDescription: manager.romErrors[device.id] ?? "Engine chưa đổi đường mạng của user \(user).")
                    }
                    result["usb"] = enabled
                    result["message"] = enabled ? "User \(user) chỉ ra mạng qua cáp USB và máy tính." : "User \(user) tự nối proxy qua mạng của điện thoại."
                }
                printJSON(result)
                code = 0
            } catch {
                printJSON(["ok": false, "error": error.localizedDescription])
            }
            progress.cancel()
            manager.stopAll()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(code) }
        }
        dispatchMain()
    }

    /// What the engine shows after `change`, as the result line; throws when it did not happen.
    /// `--install-apps SERIAL`: the Mac card's "Cài Gboard, Threads & Instagram": downloads the APK bundles once,
    /// installs what the phone lacks into the profile in use, makes Gboard the keyboard. Same checks as the button
    /// (the profile's proxy verified first). Progress to stderr, the result to stdout as one JSON line.
    static func installApps(serial: String) -> Never {
        let manager = DeviceManager()
        Task { @MainActor in
            var code: Int32 = 1
            let progress = echoProgress(manager, serial: serial)
            do {
                try refuseDuringRun()
                var phone: AndroidDevice?
                for _ in 0..<30 where phone == nil {
                    await manager.refresh()
                    if let device = manager.devices.first(where: { $0.serial == serial && $0.isReady }), manager.romCanMutate(device) {
                        phone = device
                    } else {
                        try await Task.sleep(for: .seconds(2))
                    }
                }
                guard let device = phone else {
                    throw ThreadsAutomation.BrowseError(errorDescription: "Điện thoại \(serial) chưa sẵn sàng qua ADB.")
                }
                FileHandle.standardError.write(Data("Đang đọc ROM Profiles và kiểm tra mạng của profile đang dùng…\n".utf8))
                await manager.refreshROMProfiles(device)
                guard manager.romProfiles[device.id] != nil, !manager.romNeedsReconcile.contains(device.id) else {
                    throw ThreadsAutomation.BrowseError(errorDescription: manager.romErrors[device.id] ?? ROMError.unavailable.localizedDescription)
                }
                manager.actionError = nil
                await manager.installBundledApps(device)
                if let failure = manager.actionError {
                    throw ThreadsAutomation.BrowseError(errorDescription: failure.details)
                }
                let missing = manager.missingApps[device.id]?.map(\.name) ?? []
                guard missing.isEmpty else {
                    throw ThreadsAutomation.BrowseError(errorDescription: "Còn thiếu: " + missing.joined(separator: ", "))
                }
                printJSON(["ok": true, "message": manager.activities[serial]?.progress.message ?? "Đã cài Gboard, Threads và Instagram."])
                code = 0
            } catch {
                printJSON(["ok": false, "error": error.localizedDescription])
            }
            progress.cancel()
            manager.stopAll()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(code) }
        }
        dispatchMain()
    }

    private static func outcome(of change: ROMChange, manager: DeviceManager, device: AndroidDevice) throws -> [String: Any] {
        guard let list = manager.romProfiles[device.id] else { throw ROMError.invalidResponse }
        let error = manager.romErrors[device.id]
        if case .delete(let user, _) = change {
            // The check of the profile in use may still have to be redone after a deletion; whether the
            // deletion happened is read from the engine's list.
            if let left = list.profiles.first(where: { $0.userID == user }), !left.isDeleting {
                throw ThreadsAutomation.BrowseError(errorDescription: error ?? "Chưa xoá được profile user \(user).")
            }
            return ["ok": true, "activeUser": list.activeUser,
                    "message": "Đã xoá profile user \(user) (engine giữ bản sao lưu)" + (error.map { " · " + $0 } ?? "")]
        }
        if let error { throw ThreadsAutomation.BrowseError(errorDescription: error) }
        guard let active = list.active else { throw ROMError.invalidResponse }
        if case .switchTo(let user) = change, active.userID != user { throw ROMError.wrongProfile }
        if case .create(_, let label) = change, let label, !label.isEmpty { manager.saveROMAccountLabel(device, profile: active, label: label) }
        return ["ok": true, "activeUser": active.userID, "id": active.id, "name": active.name]
    }

    /// Prints this process's activity messages for the phone to stderr as they change (a caller shows them).
    private static func echoProgress(_ manager: DeviceManager, serial: String) -> Task<Void, Never> {
        Task { @MainActor in
            var shown = ""
            while !Task.isCancelled {
                let message = manager.activities[serial]?.progress.message ?? ""
                if !message.isEmpty, message != shown {
                    shown = message
                    FileHandle.standardError.write(Data((message + "\n").utf8))
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    /// `--update-profile SERIAL` (the app password already read from stdin): the Mac card's
    /// "Đổi ảnh đại diện & Bio" on the profile in use. AI writes a bio, a random avatar from the avatar
    /// folder is uploaded, both are saved in Threads' Edit profile and the bio is checked on the profile page.
    static func updateProfile(serial: String) -> Never {
        let manager = DeviceManager()
        Task { @MainActor in
            var code: Int32 = 1
            let progress = echoProgress(manager, serial: serial)
            do {
                let device = try await readyPhone(manager, serial: serial)
                await manager.autoUpdateProfile(device)
                if let error = manager.actionError { throw ThreadsAutomation.BrowseError(errorDescription: error.details) }
                let activity = manager.activities[serial]
                let message = activity?.progress.message ?? ""
                guard activity?.hasIssue != true, message.hasPrefix("Đã đổi") else {
                    throw ThreadsAutomation.BrowseError(errorDescription: message.isEmpty ? "Chưa đổi được hồ sơ." : message)
                }
                printJSON(["ok": true, "message": message])
                code = 0
            } catch {
                printJSON(["ok": false, "error": error.localizedDescription])
            }
            progress.cancel()
            manager.stopAll()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(code) }
        }
        dispatchMain()
    }

    /// `--comment-once SERIAL promotion|ordinary`: one real comment round on the profile in use (needs the app password).
    static func commentOnce(serial: String, kind: ThreadsCommentKind) -> Never {
        let manager = DeviceManager()
        Task { @MainActor in
            var code: Int32 = 1
            do {
                guard let key = ThreadsKey.load() else { throw ThreadsAutomation.BrowseError(errorDescription: "Chưa có khóa AI.") }
                let device = try await readyPhone(manager, serial: serial)
                let result = try await manager.commentOnce(device, key: key, kind: kind) { progress in
                    FileHandle.standardError.write(Data((progress.message + "\n").utf8))
                }
                printJSON(["ok": result.submitted, "message": result.message, "link": result.link ?? ""])
                code = result.submitted ? 0 : 1
            } catch {
                printJSON(["ok": false, "error": error.localizedDescription])
            }
            manager.stopAll()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(code) }
        }
        dispatchMain()
    }

    /// `--reply-url SERIAL LINK TEXT…`: replies to the post or reply the link points to from the profile on
    /// the phone, prints the result and the new reply's link, and exits. Needs no app password (no AI).
    static func replyToLink(serial: String, link: String, text: String) -> Never {
        let manager = DeviceManager()
        Task { @MainActor in
            var code: Int32 = 1
            do {
                let device = try await readyPhone(manager, serial: serial)
                let result = try await manager.replyToLink(device, link: link, text: text) { progress in
                    FileHandle.standardError.write(Data((progress.message + "\n").utf8))
                }
                print(result.message)
                if let link = result.link { print("link: \(link)") }
                code = result.status == "reply_submitted" ? 0 : 1
            } catch {
                FileHandle.standardError.write(Data("Chưa trả lời được: \(error.localizedDescription)\n".utf8))
            }
            manager.stopAll()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(code) }
        }
        dispatchMain()
    }

    static func readUsername(serial: String) -> Never {
        let manager = DeviceManager()
        Task { @MainActor in
            var code: Int32 = 1
            do {
                let device = try await readyPhone(manager, serial: serial)
                let profile = manager.romProfiles[device.id]?.active
                let account = try await manager.readThreadsAccount(device, profile: profile)
                print("user \(profile.map { String($0.userID) } ?? "?"): \(account.label)")
                code = 0
            } catch {
                FileHandle.standardError.write(Data("Chưa đọc được username: \(error.localizedDescription)\n".utf8))
            }
            manager.stopAll()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(code) }
        }
        dispatchMain()
    }

    /// Stops relays and adb sessions, then gives them a moment to exit before the process does.
    private static func finish(_ manager: DeviceManager) {
        manager.stopAll()
        let failed = (try? Data(contentsOf: AutomaticLaunch.statusURL))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .map { $0["phase"] as? String == "failed" } ?? false
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(failed ? 1 : 0) }
    }
}

import Foundation

/// Explicit, one-time CLI launch of the same runner as the rest-window button.
/// The app password is accepted only on stdin, never in arguments or saved preferences.
struct AutomaticLaunchRequest: Equatable {
    static let maxProfiles = 16
    let serial: String
    let users: [Int]
    /// nil: rest windows (a profile keeps the phone for its whole window). Otherwise turns: by how many
    /// profiles may run ("auto"), or of this many minutes or a random length within "15-20".
    var turns: ROMProfileRotation.TurnLength? = nil
    var minutes: Int? {
        if case .fixed(let range) = turns { return Int(range.lowerBound / 60) }
        return nil
    }
    var maxMinutes: Int? {
        if case .fixed(let range) = turns, range.upperBound != range.lowerBound { return Int(range.upperBound / 60) }
        return nil
    }
    struct Invalid: LocalizedError {
        var errorDescription: String? {
            "Dùng --run-profiles SERIAL USER_A USER_B [USER_C …] (theo ca nghỉ), --rotate-profiles auto|PHÚT SERIAL USER_A [USER_B …] (luân phiên theo lượt: auto = 3–4 bình luận mỗi lượt, khung các profile lệch nhau; hoặc PHÚT cố định, hoặc ngẫu nhiên trong khoảng như 15-20, 5–60) hoặc --run-two-profiles SERIAL USER_A USER_B; mật khẩu mở app gửi riêng qua stdin."
        }
    }
    static func parse(_ arguments: [String]) throws -> Self? {
        if arguments.first == "--rotate-profiles" {
            // Turns may run a single profile ("--rotate-profiles 15-20 SERIAL 18"); give the parser a second
            // user to check the shape, then drop it again.
            let single = arguments.count == 4
            guard arguments.count >= 2, let turns = turnLength(arguments[1]),
                  var request = try parse(["--run-profiles"] + arguments.dropFirst(2) + (single ? [String(Int(arguments[3]).map { $0 + 1 } ?? -1)] : []))
            else { throw Invalid() }
            if single { request = .init(serial: request.serial, users: [request.users[0]]) }
            request.turns = turns
            return request
        }
        guard let flag = arguments.first, flag == "--run-two-profiles" || flag == "--run-profiles" else { return nil }
        let users = arguments.dropFirst(2).compactMap { Int($0) }.filter { $0 >= 0 }
        guard arguments.count >= 4,
              flag == "--run-profiles" || arguments.count == 4,
              arguments[1].range(of: #"^[A-Za-z0-9_.:-]{1,128}$"#, options: .regularExpression) != nil,
              users.count == arguments.count - 2, users.count <= maxProfiles, Set(users).count == users.count else { throw Invalid() }
        return .init(serial: arguments[1], users: users)
    }

    /// "auto" (3–4 comments per visit, staggered windows), "15" or "15-20".
    static func turnLength(_ text: String) -> ROMProfileRotation.TurnLength? {
        if text == "auto" { return .standard }
        return turnMinutes(text).map { .fixed(TimeInterval($0.lowerBound * 60)...TimeInterval($0.upperBound * 60)) }
    }

    /// "15" or "15-20" (both ends within `ROMProfileRotation.minutesRange`).
    static func turnMinutes(_ text: String) -> ClosedRange<Int>? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
        guard (1...2).contains(parts.count), let low = parts.first ?? nil, let high = parts.last ?? nil, low <= high,
              ROMProfileRotation.minutesRange.contains(low), ROMProfileRotation.minutesRange.contains(high) else { return nil }
        return low...high
    }
}

@MainActor
enum AutomaticLaunch {
    static var request: AutomaticLaunchRequest?
    static var statusURL: URL {
        PhoneFarmStore.databaseURL.deletingLastPathComponent().appendingPathComponent("automatic-run-status.json")
    }
    private static func status(_ phase: String, request: AutomaticLaunchRequest, manager: DeviceManager) {
        let device = manager.devices.first { $0.serial == request.serial }
        let object: [String: Any] = [
            "phase": phase, "pid": ProcessInfo.processInfo.processIdentifier,
            "version": AppResources.version,
            "serial": request.serial, "users": request.users, "mode": request.turns == nil ? "restWindows" : "turns",
            "minutes": request.minutes ?? 0, "maxMinutes": request.maxMinutes ?? request.minutes ?? 0,
            "turnLabel": request.turns?.label ?? "",
            "turnEndsAt": device.flatMap { manager.profileRotation[$0.id]?.switchAt }.map { ISO8601DateFormatter().string(from: $0) } ?? "",
            "maxComments": ThreadsLoop.Policy.rotation.maxComments ?? 0,
            "maxBrowseSeconds": ThreadsLoop.Policy.rotation.maxBrowseSeconds ?? 0,
            "windowSeconds": ThreadsLoop.Policy.rotation.activeSeconds,
            "activeUser": device.flatMap { manager.romProfiles[$0.id]?.activeUser } ?? -1,
            "running": device.map { manager.runningThreads.contains($0.id) } ?? false,
            "progress": device.flatMap { manager.activities[$0.id]?.progress.message } ?? "",
            "profiles": device.flatMap { device in
                manager.profileSchedules[device.id].map { entries in
                    entries.map { entry -> [String: Any] in
                        var object = entry.json
                        let account = manager.romAccountSummary(serial: device.serial, profileID: entry.id)
                        if !account.isEmpty { object["account"] = account }
                        return object
                    }
                }
            } ?? [],
            "updatedAt": ISO8601DateFormatter().string(from: Date())
        ]
        do {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: statusURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: statusURL.path)
        } catch { /* A diagnostic write must not interrupt the account runner. */ }
    }
    static func run(_ request: AutomaticLaunchRequest, manager: DeviceManager) async {
        status("preparing", request: request, manager: manager)
        do {
            var started = false
            for _ in 0..<60 {
                try Task.checkCancellation()
                await manager.refresh()
                if let device = manager.devices.first(where: { $0.serial == request.serial && $0.isReady }),
                   manager.romCanMutate(device) {
                    await manager.refreshROMProfiles(device)
                    if let list = manager.romProfiles[device.id], manager.romVerified.contains(device.id),
                       manager.romErrors[device.id] == nil, !manager.romNeedsReconcile.contains(device.id) {
                        let targets = list.profiles.filter { request.users.contains($0.userID) }
                        // A profile deleted after Threads asked to verify it is skipped; the others still run.
                        let missing = request.users.filter { user in !targets.contains { $0.userID == user } }
                        if !missing.isEmpty {
                            RunLog.info("[launch] bỏ qua user không còn trên máy: " + missing.map(String.init).joined(separator: ", "))
                        }
                        guard !targets.isEmpty else { throw AutomaticLaunchRequest.Invalid() }
                        _ = try ROMProfileRotation.ordered(targets, startingAt: list.active?.id, minimum: request.turns == nil ? 2 : 1)
                        manager.runRotatingThreads(device, profileIDs: Set(targets.map(\.id)),
                                                  mode: request.turns == nil ? .restWindows : .turns, resetHealth: false,
                                                  turns: request.turns ?? .standard)
                        started = manager.runningThreads.contains(device.id)
                        break
                    }
                }
                status("preparing", request: request, manager: manager)
                try await Task.sleep(for: .seconds(2))
            }
            guard started else {
                RunLog.error("[launch] chưa bắt đầu được sau khi chờ điện thoại và ROM Profiles")
                status("failed", request: request, manager: manager); return
            }
            let turns = request.turns.map { "luân phiên, mỗi lượt \($0.label)" }
            RunLog.info("[launch] bắt đầu chạy \(turns ?? "theo ca nghỉ") · users \(request.users) · mỗi profile tối đa \(ThreadsLoop.Policy.rotation.maxComments ?? 0) bình luận và \(ThreadsLoop.Policy.duration(ThreadsLoop.Policy.rotation.maxBrowseSeconds ?? 0)) lướt trong \(ThreadsLoop.Policy.rotation.windowLabel), chạm thì nghỉ \(ThreadsLoop.Policy.rotation.restLabel)")
            // Remain observable and keep device polling alive even while the Mac's screen is locked.
            var beats = 0
            // Keyed by serial (the device id), not the device list: a USB drop briefly removes the phone from it,
            // and the run then rests and starts again by itself (DeviceManager.resumeRotation).
            while manager.runningThreads.contains(request.serial) {
                status("running", request: request, manager: manager)
                // A heartbeat every 5 minutes: descriptor count (a leak shows long before the limit) and the card.
                if beats % 60 == 0 {
                    RunLog.info("[heartbeat] fds \(RunLog.openFiles.map(String.init) ?? "?") · user \(manager.romProfiles[request.serial]?.activeUser ?? -1) · "
                                + (manager.activities[request.serial]?.progress.message ?? ""))
                }
                beats += 1
                try await Task.sleep(for: .seconds(5))
                await manager.refresh()
            }
            // The runner ended by itself: an error it reported (all profiles off, two profiles failing,
            // a device failure) is a failed run, so a service manager sees a non-zero exit.
            let failed = manager.activities[request.serial]?.hasIssue == true && !Task.isCancelled
            RunLog.error("[launch] luồng chạy kết thúc (\(failed ? "lỗi" : "dừng")): " + (manager.activities[request.serial]?.progress.message ?? ""))
            status(failed ? "failed" : "stopped", request: request, manager: manager)
        } catch {
            RunLog.error("[launch] dừng: \(Task.isCancelled ? "đã hủy" : error.localizedDescription)")
            status(Task.isCancelled ? "stopped" : "failed", request: request, manager: manager)
        }
    }
}

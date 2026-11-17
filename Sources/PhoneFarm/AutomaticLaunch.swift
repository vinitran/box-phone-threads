import Foundation

/// Explicit, one-time CLI launch of the same runner as the rest-window button.
/// The app password is accepted only on stdin, never in arguments or saved preferences.
struct AutomaticLaunchRequest: Equatable {
    static let maxProfiles = 16
    let serial: String
    let users: [Int]
    /// nil: rest windows (a profile keeps the phone for its 3-hour window). A number: turns of about this many minutes.
    var minutes: Int? = nil
    struct Invalid: LocalizedError {
        var errorDescription: String? {
            "Dùng --run-profiles SERIAL USER_A USER_B [USER_C …] (theo ca nghỉ), --rotate-profiles PHÚT SERIAL USER_A USER_B [USER_C …] (xoay theo lượt, mỗi lượt khoảng PHÚT phút, 5–60) hoặc --run-two-profiles SERIAL USER_A USER_B; mật khẩu mở app gửi riêng qua stdin."
        }
    }
    static func parse(_ arguments: [String]) throws -> Self? {
        if arguments.first == "--rotate-profiles" {
            guard arguments.count >= 2, let minutes = Int(arguments[1]), ROMProfileRotation.minutesRange.contains(minutes),
                  var request = try parse(["--run-profiles"] + arguments.dropFirst(2)) else { throw Invalid() }
            request.minutes = minutes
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
            "serial": request.serial, "users": request.users, "mode": request.minutes == nil ? "restWindows" : "turns",
            "minutes": request.minutes ?? 0,
            "activeUser": device.flatMap { manager.romProfiles[$0.id]?.activeUser } ?? -1,
            "running": device.map { manager.runningThreads.contains($0.id) } ?? false,
            "progress": device.flatMap { manager.activities[$0.id]?.progress.message } ?? "",
            "profiles": device.flatMap { manager.profileSchedules[$0.id] }.map { $0.map(\.json) } ?? [],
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
                        guard targets.count == request.users.count else { throw AutomaticLaunchRequest.Invalid() }
                        _ = try ROMProfileRotation.ordered(targets, startingAt: list.active?.id)
                        manager.runRotatingThreads(device, profileIDs: Set(targets.map(\.id)),
                                                  mode: request.minutes == nil ? .restWindows : .turns, resetHealth: false,
                                                  visitSeconds: TimeInterval((request.minutes ?? 15) * 60))
                        started = manager.runningThreads.contains(device.id)
                        break
                    }
                }
                status("preparing", request: request, manager: manager)
                try await Task.sleep(for: .seconds(2))
            }
            guard started else { status("failed", request: request, manager: manager); return }
            // Remain observable and keep device polling alive even while the Mac's screen is locked.
            while let device = manager.devices.first(where: { $0.serial == request.serial }), manager.runningThreads.contains(device.id) {
                status("running", request: request, manager: manager)
                try await Task.sleep(for: .seconds(5))
                await manager.refresh()
            }
            // The runner ended by itself: an error it reported (all profiles off, two profiles failing,
            // a device failure) is a failed run, so a service manager sees a non-zero exit.
            let failed = manager.activities[request.serial]?.hasIssue == true && !Task.isCancelled
            status(failed ? "failed" : "stopped", request: request, manager: manager)
        } catch {
            status(Task.isCancelled ? "stopped" : "failed", request: request, manager: manager)
        }
    }
}

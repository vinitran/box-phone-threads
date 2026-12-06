#if canImport(SwiftUI) && !PHONE_FARM_HEADLESS
import SwiftUI
#else
import Foundation
#endif

@main
@MainActor
enum PhoneFarmEntryPoint {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "--encrypt-threads-key" {
            exit(ThreadsKey.encryptFromTerminal(output: arguments.dropFirst().first))
        }
        #if !canImport(SwiftUI) || PHONE_FARM_HEADLESS
        if arguments.first == "--read-username" {
            guard arguments.count == 2 else {
                FileHandle.standardError.write(Data("Dùng: PhoneFarm --read-username SERIAL\n".utf8))
                exit(2)
            }
            HeadlessRunner.readUsername(serial: arguments[1])
        }
        if arguments.first == "--reply-url" {
            guard arguments.count >= 4 else {
                FileHandle.standardError.write(Data("Dùng: PhoneFarm --reply-url SERIAL LINK NỘI_DUNG…\n".utf8))
                exit(2)
            }
            HeadlessRunner.replyToLink(serial: arguments[1], link: arguments[2], text: arguments[3...].joined(separator: " "))
        }
        if arguments.first == "--update-profile" {
            guard arguments.count == 2 else {
                FileHandle.standardError.write(Data("Dùng: echo \"<mật khẩu mở app>\" | PhoneFarm --update-profile SERIAL\n".utf8))
                exit(2)
            }
            do { try ThreadsKey.unlockFromStandardInput() } catch {
                HeadlessRunner.printJSON(["ok": false, "error": "Sai mật khẩu mở app (không mở được khoá AI)."])
                exit(1)
            }
            HeadlessRunner.updateProfile(serial: arguments[1])
        }
        if arguments.first == "--comment-once" {
            guard arguments.count == 3, let kind = ThreadsCommentKind(rawValue: arguments[2]) else {
                FileHandle.standardError.write(Data("Dùng: echo \"<mật khẩu mở app>\" | PhoneFarm --comment-once SERIAL promotion|ordinary\n".utf8))
                exit(2)
            }
            do { try ThreadsKey.unlockFromStandardInput() } catch {
                HeadlessRunner.printJSON(["ok": false, "error": "Sai mật khẩu mở app (không mở được khoá AI)."])
                exit(1)
            }
            HeadlessRunner.commentOnce(serial: arguments[1], kind: kind)
        }
        if arguments.first == "--rom-profiles", arguments.count == 2 {
            HeadlessRunner.listROMProfiles(serial: arguments[1])
        }
        if arguments.first == "--rom-switch" {
            guard arguments.count == 3, let user = Int(arguments[2]), user >= 0 else {
                FileHandle.standardError.write(Data("Dùng: PhoneFarm --rom-switch SERIAL USER\n".utf8))
                exit(2)
            }
            HeadlessRunner.changeROMProfile(serial: arguments[1], change: .switchTo(user: user))
        }
        if arguments.first == "--rom-create" {
            guard (2...4).contains(arguments.count) else {
                FileHandle.standardError.write(Data("Dùng: echo \"host:port:user:pass\" | PhoneFarm --rom-create SERIAL [TÊN] [NHÃN]\n".utf8))
                exit(2)
            }
            HeadlessRunner.changeROMProfile(serial: arguments[1], change: .create(name: arguments.count > 2 ? arguments[2] : nil,
                                                                                 label: arguments.count > 3 ? arguments[3] : nil))
        }
        if arguments.first == "--rom-set-proxy" {
            guard arguments.count == 3, let user = Int(arguments[2]), user >= 0 else {
                FileHandle.standardError.write(Data("Dùng: echo \"host:port:user:pass\" | PhoneFarm --rom-set-proxy SERIAL USER\n".utf8))
                exit(2)
            }
            HeadlessRunner.changeROMProfile(serial: arguments[1], change: .setProxy(user: user))
        }
        if arguments.first == "--rom-usb" {
            guard arguments.count == 4, let user = Int(arguments[2]), user >= 0, ["on", "off"].contains(arguments[3]) else {
                FileHandle.standardError.write(Data("Dùng: PhoneFarm --rom-usb SERIAL USER on|off\n".utf8))
                exit(2)
            }
            HeadlessRunner.changeROMProfile(serial: arguments[1], change: .usb(user: user, enabled: arguments[3] == "on"))
        }
        if arguments.first == "--install-apps" {
            guard arguments.count == 2 else {
                FileHandle.standardError.write(Data("Dùng: PhoneFarm --install-apps SERIAL\n".utf8))
                exit(2)
            }
            HeadlessRunner.installApps(serial: arguments[1])
        }
        if arguments.first == "--rom-delete" {
            guard arguments.count == 4, let user = Int(arguments[2]), user > 0, !arguments[3].isEmpty else {
                FileHandle.standardError.write(Data("Dùng: PhoneFarm --rom-delete SERIAL USER PROFILE_ID\n".utf8))
                exit(2)
            }
            HeadlessRunner.changeROMProfile(serial: arguments[1], change: .delete(user: user, profileID: arguments[3]))
        }
        #endif
        do {
            if let request = try AutomaticLaunchRequest.parse(arguments) {
                try ThreadsKey.unlockFromStandardInput()
                AutomaticLaunch.request = request
            }
        } catch {
            FileHandle.standardError.write(Data("Không khởi chạy tự động: tham số hoặc mật khẩu mở app không hợp lệ.\n".utf8))
            exit(1)
        }
        #if canImport(SwiftUI) && !PHONE_FARM_HEADLESS
        PhoneFarmApp.main()
        #else
        HeadlessRunner.main()
        #endif
    }
}

#if canImport(SwiftUI) && !PHONE_FARM_HEADLESS

struct PhoneFarmApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Phone Farm", id: "devices") {
            RootView(manager: delegate.manager, updater: delegate.updater)
        }
        .defaultSize(width: 1080, height: 720)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let manager = DeviceManager()
    let updater = AppUpdater()
    private var automaticTask: Task<Void, Never>?
    private var awakeProcess: Process?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let request = AutomaticLaunch.request else { return }
        let awake = Process()
        awake.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        awake.arguments = ["-is", "-w", String(ProcessInfo.processInfo.processIdentifier)]
        awake.standardInput = FileHandle.nullDevice
        awake.standardOutput = FileHandle.nullDevice
        awake.standardError = FileHandle.nullDevice
        try? awake.run()
        awakeProcess = awake
        automaticTask = Task { await AutomaticLaunch.run(request, manager: manager) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        automaticTask?.cancel()
        if awakeProcess?.isRunning == true { awakeProcess?.terminate() }
        manager.stopAll()
    }
}
#endif

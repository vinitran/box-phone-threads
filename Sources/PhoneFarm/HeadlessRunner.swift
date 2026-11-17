import Foundation

/// The Linux build has no window: it runs one `--run-profiles` request, the same runner the
/// Mac app starts from the CLI, and exits when it ends. SIGINT/SIGTERM stop the run cleanly.
@MainActor
enum HeadlessRunner {
    private static var signalSources: [DispatchSourceSignal] = []

    static let usage = """
        Phone Farm (headless) chỉ chạy một lượt tự động:
          echo "<mật khẩu mở app>" | PhoneFarm --run-profiles SERIAL USER_A USER_B [USER_C …]
          echo "<mật khẩu mở app>" | PhoneFarm --rotate-profiles 15 SERIAL USER_A USER_B [USER_C …]   (xoay theo lượt ~15 phút)
          PhoneFarm --encrypt-threads-key [file-ra]
        Trạng thái ghi tại: \(AutomaticLaunch.statusURL.path)

        """

    static func main() -> Never {
        guard let request = AutomaticLaunch.request else {
            FileHandle.standardError.write(Data(usage.utf8))
            exit(2)
        }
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

    /// Stops relays and adb sessions, then gives them a moment to exit before the process does.
    private static func finish(_ manager: DeviceManager) {
        manager.stopAll()
        let failed = (try? Data(contentsOf: AutomaticLaunch.statusURL))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .map { $0["phase"] as? String == "failed" } ?? false
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(failed ? 1 : 0) }
    }
}

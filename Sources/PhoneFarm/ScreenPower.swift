import Foundation

/// Turns only the phone's display panel off or on (android/DisplayPower.java, the call scrcpy uses for its
/// "turn screen off"). Android stays awake, so a Threads run, injected input, accessibility reads and scrcpy keep
/// working while the panel draws no power. Android lights the panel again by itself (a profile switch, a scrcpy
/// session ending, the phone sleeping and waking, a reboot), so DeviceManager keeps applying the wanted state.
enum ScreenPower {
    /// Outside the `phone-farm-*` names that run cleanups delete.
    static let remotePath = "/data/local/tmp/pf-display.dex"

    struct ScreenError: LocalizedError {
        let errorDescription: String?
    }

    static func set(on: Bool, adb: URL, serial: String) async throws {
        do {
            try await run(on: on, adb: adb, serial: serial)
        } catch {
            // The helper may be missing (first use, a cleanup) or from an older app: copy it again and retry once.
            try await push(adb: adb, serial: serial)
            try await run(on: on, adb: adb, serial: serial)
        }
    }

    /// Off also keeps Android awake on USB power, so the phone itself never goes to sleep behind the dark panel.
    static func script(on: Bool) -> String {
        let helper = "CLASSPATH=\(remotePath) app_process / DisplayPower \(on ? "on" : "off")"
        return on ? helper + "; input keyevent KEYCODE_WAKEUP" : "settings put global stay_on_while_plugged_in 7; " + helper
    }

    static func succeeded(_ output: String, on: Bool) -> Bool {
        output.contains(#""display":"\#(on ? "on" : "off")""#) && !output.contains(#""panels":0"#)
    }

    private static func run(on: Bool, adb: URL, serial: String) async throws {
        let result = await (try RunningCommand(adb, arguments: ["-s", serial, "shell", script(on: on)])).result(timeout: 20)
        guard succeeded(result.output, on: on) else {
            let details = result.diagnostics.isEmpty ? "mã thoát \(result.status)" : result.diagnostics
            throw ScreenError(errorDescription: "Chưa \(on ? "bật" : "tắt") được màn hình: " + String(details.prefix(300)))
        }
    }

    private static func push(adb: URL, serial: String) async throws {
        guard let dex = AppResources.url("KeyboardReader", ext: "dex") else {
            throw ScreenError(errorDescription: "Thiếu KeyboardReader.dex trong app.")
        }
        let device = ["-s", serial]
        _ = await (try RunningCommand(adb, arguments: device + ["shell", "rm", "-f", remotePath])).result(timeout: 10)
        let pushed = await (try RunningCommand(adb, arguments: device + ["push", dex.path, remotePath])).result(timeout: 30)
        guard pushed.status == 0 else {
            throw ScreenError(errorDescription: "Không chép được trình trợ giúp lên điện thoại. " + pushed.diagnostics)
        }
        _ = await (try RunningCommand(adb, arguments: device + ["shell", "chmod", "444", remotePath])).result(timeout: 10)
    }
}

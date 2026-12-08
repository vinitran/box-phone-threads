import XCTest
@testable import PhoneFarm

/// "Tắt màn hình" turns only the panel off; the choice lives in the phone's identity file.
final class ScreenPowerTests: XCTestCase {
    func testOffKeepsThePhoneAwakeAndOnWakesIt() {
        XCTAssertEqual(ScreenPower.script(on: false),
                       "settings put global stay_on_while_plugged_in 7; CLASSPATH=/data/local/tmp/pf-display.dex app_process / DisplayPower off")
        XCTAssertEqual(ScreenPower.script(on: true),
                       "CLASSPATH=/data/local/tmp/pf-display.dex app_process / DisplayPower on; input keyevent KEYCODE_WAKEUP")
    }

    func testOnlyAPanelThatChangedCounts() {
        XCTAssertTrue(ScreenPower.succeeded(#"{"display":"off","panels":1}"#, on: false))
        XCTAssertFalse(ScreenPower.succeeded(#"{"display":"off","panels":0}"#, on: false))
        XCTAssertFalse(ScreenPower.succeeded(#"{"display":"on","panels":1}"#, on: false))
        XCTAssertFalse(ScreenPower.succeeded("java.lang.ClassNotFoundException: DisplayPower", on: true))
    }

    func testAnOlderIdentityFileStillReads() throws {
        let old = try JSONDecoder().decode(DeviceIdentity.self, from: Data(#"{"version":1,"name":"S9-02","number":2}"#.utf8))
        XCTAssertNil(old.screenOff)
        let saved = try JSONDecoder().decode(DeviceIdentity.self, from: Data(#"{"version":1,"screenOff":true}"#.utf8))
        XCTAssertEqual(saved.screenOff, true)
    }
}

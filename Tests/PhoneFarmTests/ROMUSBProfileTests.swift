import XCTest
@testable import PhoneFarm

/// Profiles that may only reach their proxy through the USB cable and a bridge on the computer.
@MainActor
final class ROMUSBProfileTests: XCTestCase {
    private func profileList(transport: String, mode: String? = nil) throws -> ROMProfileList {
        let id = UUID().uuidString
        let modeField = mode.map { ",\"mode\":\"\($0)\"" } ?? ""
        return try JSONDecoder().decode(ROMProfileList.self, from: Data("""
        {"activeUser":11,"maxProfiles":16,"capabilities":["profile.create","network.usb"],
         "networkGuard":{"required":true,"engineRunning":true,"ipv4Guard":true,"ipv6Guard":true,"tcpDnsRedirect":true,
                         "protectedUserId":11,"inactiveUserApps":"blocked"\(modeField)},
         "profiles":[{"id":"\(id)","userId":11,"name":"A","proxy":{"type":"http","host":"203.0.113.9","port":3464,
           "routing":"enforced","transport":"\(transport)","exclusions":[],"authenticated":true}}]}
        """.utf8))
    }

    func testAUSBProfileIsEnforcedAndUsable() throws {
        let usb = try XCTUnwrap(profileList(transport: "adb-reverse").active)
        XCTAssertTrue(usb.usesUSB)
        XCTAssertTrue(usb.proxy?.enforced == true)
        XCTAssertTrue(usb.canRotate)
        let device = try XCTUnwrap(profileList(transport: "device").active)
        XCTAssertFalse(device.usesUSB)
        XCTAssertTrue(device.proxy?.enforced == true)
        // Anything else is still not an enforced route.
        XCTAssertFalse(ROMProxyStatus(type: "http", host: "h", port: 1, routing: "http", transport: "adb-reverse", authenticated: false).enforced)
        XCTAssertFalse(ROMProxyStatus(type: "http", host: "h", port: 1, routing: "enforced", transport: "other", authenticated: false).enforced)
        XCTAssertFalse(ROMProxyStatus(type: "http", host: "h", port: 1, routing: "http", transport: "adb-reverse", authenticated: false).usesUSB)
    }

    func testTheGuardModeIsReadFromTheEngine() throws {
        XCTAssertEqual(try profileList(transport: "adb-reverse", mode: "usb").networkGuard?.mode, "usb")
        XCTAssertNil(try profileList(transport: "device").networkGuard?.mode, "an older engine reports no mode")
        XCTAssertTrue(try profileList(transport: "adb-reverse", mode: "usb").networkGuard?.protects(11) == true)
    }

    func testTransportRequestsAndAKeptTransport() throws {
        func object(_ request: ROMRequest) throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as! [String: Any]
        }
        let on = try object(ROMRequest(operation: "proxy.transport", userId: 11, transport: "adb-reverse"))
        XCTAssertEqual(on["operation"] as? String, "proxy.transport")
        XCTAssertEqual(on["userId"] as? Int, 11)
        XCTAssertEqual(on["transport"] as? String, "adb-reverse")
        XCTAssertNil(on["proxy"], "the credentials stay on the phone")
        XCTAssertNil(try object(ROMRequest(operation: "profile.list"))["transport"])
        var proxy = try ROMProxyConfiguration(host: "proxy.example", port: "8080", username: "u", password: "p", resolve: { _ in nil })
        XCTAssertEqual(proxy.transport, "device")
        proxy.transport = "adb-reverse"
        let set = try object(ROMRequest(operation: "proxy.set", userId: 11, proxy: proxy))
        XCTAssertEqual((set["proxy"] as? [String: Any])?["transport"] as? String, "adb-reverse")
        XCTAssertEqual((set["proxy"] as? [String: Any])?["routing"] as? String, "enforced")
    }

    func testSetTransportAsksForTheRightThing() async throws {
        let seen = Seen()
        let client = ROMProfilesClient { data, timeout in
            await seen.set(data, timeout)
            return CommandResult(status: 0, data: Data(#"{"apiVersion":1,"ok":true,"userId":11,"applied":true}"#.utf8))
        }
        try await client.setTransport(user: 11, usb: true)
        var (data, timeout) = await seen.value
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(data)) as? [String: Any])
        XCTAssertEqual(object["transport"] as? String, "adb-reverse")
        XCTAssertGreaterThanOrEqual(timeout, 120, "the engine tries the proxy through the cable before it changes anything")
        try await client.setTransport(user: 11, usb: false)
        (data, timeout) = await seen.value
        object = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(data)) as? [String: Any])
        XCTAssertEqual(object["transport"] as? String, "device")
    }

    func testBridgeCommandPortsAndReverseParsing() {
        let script = URL(fileURLWithPath: "/tmp/rom/usb_proxy_bridge.py")
        XCTAssertEqual(USBProxyBridge.arguments(script: script, serial: "S1", port: 19_201),
                       ["/tmp/rom/usb_proxy_bridge.py", "--serial", "S1", "--port", "19201", "--detach"])
        XCTAssertEqual(USBProxyBridge.choosePort(taken: [], isFree: { _ in true }), 19_200)
        XCTAssertEqual(USBProxyBridge.choosePort(taken: [19_200, 19_201], isFree: { _ in true }), 19_202)
        XCTAssertEqual(USBProxyBridge.choosePort(taken: [], isFree: { $0 != 19_200 }), 19_201, "a port something listens on is skipped")
        XCTAssertNil(USBProxyBridge.choosePort(taken: [], isFree: { _ in false }))
        XCTAssertTrue(USBProxyBridge.reverseIsSet("UsbFfs tcp:19081 tcp:19200\n", port: 19_200))
        XCTAssertFalse(USBProxyBridge.reverseIsSet("UsbFfs tcp:19081 tcp:19200\n", port: 19_201))
        XCTAssertFalse(USBProxyBridge.reverseIsSet("UsbFfs tcp:5000 tcp:19200\n", port: 19_200))
        XCTAssertFalse(USBProxyBridge.reverseIsSet("", port: 19_200))
        let directory = URL(fileURLWithPath: "/tmp/x")
        XCTAssertEqual(USBProxyBridge.stateFile(serial: "21b2/../x", directory: directory).lastPathComponent, "usb-bridge-21b2____x.json")
    }

    func testEnsureNeedsTheBridgeScript() async throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("usb-empty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        do {
            _ = try await USBProxyBridge.ensure(adb: URL(fileURLWithPath: "/usr/bin/true"), serial: "S", projectDirectory: empty, directory: empty)
            XCTFail("No script, no bridge")
        } catch { XCTAssertTrue(error.localizedDescription.contains("usb_proxy_bridge.py")) }
    }

    /// Starts a real (fake) bridge process and a fake adb, checks the port, the state file, the reuse and the reverse mapping.
    func testEnsureStartsOneBridgePerPhoneAndReusesIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("usb-bridge-test-\(UUID().uuidString)")
        let project = root.appendingPathComponent("rom"), support = root.appendingPathComponent("support"), bin = root.appendingPathComponent("bin")
        for directory in [project, support, bin] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        try """
        import socket,sys
        a=sys.argv; port=int(a[a.index('--port')+1])
        s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(('127.0.0.1',port)); s.listen(5)
        while True:
            c,_=s.accept(); c.close()
        """.write(to: project.appendingPathComponent("usb_proxy_bridge.py"), atomically: true, encoding: .utf8)
        let mapping = root.appendingPathComponent("reverse.txt")
        let adb = bin.appendingPathComponent("adb")
        try """
        #!/bin/sh
        # fake adb: -s SERIAL reverse --list | --remove tcp:N | tcp:N tcp:M
        shift 2
        [ "$1" = reverse ] || exit 0
        case "$2" in
          --list) cat "\(mapping.path)" 2>/dev/null;;
          --remove) rm -f "\(mapping.path)";;
          *) echo "UsbFfs $2 $3" > "\(mapping.path)";;
        esac
        """.write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adb.path)
        guard USBProxyBridge.python() != nil else { throw XCTSkip("python3 not found") }

        let first = try await USBProxyBridge.ensure(adb: adb, serial: "PHONE_A", projectDirectory: project, directory: support, firstPort: 39_200)
        let state = try XCTUnwrap(USBProxyBridge.readState(serial: "PHONE_A", directory: support))
        defer { kill(state.pid, SIGTERM) }
        XCTAssertGreaterThanOrEqual(first, 39_200)
        XCTAssertTrue(USBProxyBridge.isListening(port: first))
        XCTAssertEqual(state.port, first)
        let mapped = try String(contentsOf: mapping, encoding: .utf8)
        XCTAssertTrue(USBProxyBridge.reverseIsSet(mapped, port: first), "adb reverse points the phone at the bridge: \(mapped)")

        // Called again (the app was restarted, a periodic check): the same bridge, nothing new started.
        let again = try await USBProxyBridge.ensure(adb: adb, serial: "PHONE_A", projectDirectory: project, directory: support, firstPort: 39_200)
        XCTAssertEqual(again, first)
        XCTAssertEqual(USBProxyBridge.readState(serial: "PHONE_A", directory: support)?.pid, state.pid)

        // A second phone gets a bridge of its own on another port.
        let second = try await USBProxyBridge.ensure(adb: adb, serial: "PHONE_B", projectDirectory: project, directory: support, firstPort: 39_200)
        let secondState = try XCTUnwrap(USBProxyBridge.readState(serial: "PHONE_B", directory: support))
        defer { kill(secondState.pid, SIGTERM) }
        XCTAssertNotEqual(second, first)
        XCTAssertNotEqual(secondState.pid, state.pid)

        // A mapping left by an old port is replaced.
        try "UsbFfs tcp:19081 tcp:11111\n".write(to: mapping, atomically: true, encoding: .utf8)
        _ = try await USBProxyBridge.ensure(adb: adb, serial: "PHONE_B", projectDirectory: project, directory: support, firstPort: 39_200)
        XCTAssertTrue(USBProxyBridge.reverseIsSet(try String(contentsOf: mapping, encoding: .utf8), port: second))
    }

    private actor Seen {
        var value: (Data?, TimeInterval) = (nil, 0)
        func set(_ data: Data, _ timeout: TimeInterval) { value = (data, timeout) }
    }
}

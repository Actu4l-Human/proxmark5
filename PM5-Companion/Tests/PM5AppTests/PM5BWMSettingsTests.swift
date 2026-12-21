import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5BWMSettingsTests: XCTestCase {
    private func makeModel(_ ble: SettingsBLE) async -> (PM5ViewModel, SettingsWiFi) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let suite = "PM5BWMSettingsTests-" + UUID().uuidString
        addTeardownBlock { _ = UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let wifi = SettingsWiFi()
        let model = PM5ViewModel(ble: ble, wifi: wifi,
            vault: PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                   dumpLocation: { root.appendingPathComponent("dumps.json") }),
            defaults: UserDefaults(suiteName: suite)!)
        await model.waitForVaultOperations()
        return (model, wifi)
    }

    /// A connected Bluetooth session whose device reports a BWM module.
    private func connected() async throws -> (PM5ViewModel, SettingsBLE) {
        let ble = SettingsBLE()
        let (model, _) = await makeModel(ble)
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.isConnected)
        XCTAssertNil(model.errorText)
        return (model, ble)
    }

    func testPowerControlsReadBackAndResetOnDisconnect() async throws {
        let (model, ble) = try await connected()
        model.refreshBWMSettings()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.pm5PowerSave, true)
        XCTAssertEqual(model.bwmPowerSave, true)
        XCTAssertEqual(model.wifiSleep?.mode, .minimum)
        XCTAssertEqual(model.wifiSleep?.wifiOff, true)
        model.setPM5PowerSave(false)
        await model.waitForDeviceOperation()
        model.setBWMPowerSave(false)
        await model.waitForDeviceOperation()
        model.setWiFiSleep(.maximum)
        await model.waitForDeviceOperation()
        model.setBWMCharging(false)
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.pm5PowerSave, false)
        XCTAssertEqual(model.bwmPowerSave, false)
        XCTAssertEqual(model.wifiSleep?.mode, .maximum)
        XCTAssertEqual(ble.packets.suffix(2).map { PM5Wire.word16($0, at: 6) }, [0x017A, PM5Command.battery])
        XCTAssertEqual(Data(ble.packets.dropLast().last!.dropFirst(8).dropLast(2)), Data([0]))
        XCTAssertNil(model.errorText)
        model.refreshBWMInfo()
        await model.waitForDeviceOperation()
        let info = try XCTUnwrap(model.bwmInfo)
        XCTAssertTrue(model.logs.contains { $0.contains(info.summaryLines[0]) })
        ble.onDisconnect?(nil)
        XCTAssertNil(model.pm5PowerSave)
        XCTAssertNil(model.bwmPowerSave)
        XCTAssertNil(model.wifiSleep)
        XCTAssertNil(model.bwmInfo)
    }

    func testSettingsNeverSendMutatingEmptyPowerCommandOnLegacyOrUnknownOS() async throws {
        for label in ["build-g85287c5ae-suspect", "build-g123456789", "build-gc1dc5df9e-unclean"] {
            let ble = SettingsBLE()
            ble.osLabel = label
            let (model, _) = await makeModel(ble)
            ble.onReady?()
            await model.waitForDeviceOperation()
            model.refreshBWMSettings()
            await model.waitForDeviceOperation()
            XCTAssertFalse(ble.packets.contains { PM5Wire.word16($0, at: 6) == 0x0180 }, label)
            XCTAssertNil(model.pm5PowerSave)
            XCTAssertEqual(model.bwmPowerSave, true)
            XCTAssertEqual(model.wifiSleep?.mode, .minimum)
            XCTAssertNil(model.errorText)
        }
    }

    func testUnavailablePowerSettingDoesNotFailOtherReads() async throws {
        let (model, ble) = try await connected()
        ble.powerStatus = -6
        model.refreshBWMSettings()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.pm5PowerSave, true)
        XCTAssertNil(model.bwmPowerSave)
        XCTAssertEqual(model.wifiSleep?.mode, .minimum)
        XCTAssertNil(model.errorText)
    }

    func testStoppingWiFiOverBluetoothSendsStopThenReadsStatus() async throws {
        let (model, ble) = try await connected()
        ble.wifiReplies = [(0, Data()), (0, Data([0xFF, 0, 0, 0, 0]))]
        model.stopBWMWiFi()
        await model.waitForDeviceOperation()
        XCTAssertEqual(ble.wifiRequests, [Data([1]), Data([2])])
        XCTAssertEqual(model.wifiSettings?.stateDescription, "Disabled")
        XCTAssertNil(model.errorText)
    }

    func testStoppingWiFiOverTheWiFiLinkSendsNothing() async throws {
        let ble = SettingsBLE()
        let (model, wifi) = await makeModel(ble)
        model.selectTransport(.wifi)
        model.stopBWMWiFi()
        await model.waitForDeviceOperation()
        XCTAssertTrue(ble.packets.isEmpty)
        XCTAssertTrue(wifi.packets.isEmpty)
        XCTAssertEqual(model.errorText, "Connect over Bluetooth to turn BWM Wi-Fi off; stopping it over Wi-Fi closes this connection before the reply arrives.")
    }

    func testEnablingPairingSendsKeyThenPairingAndExplainsTheRestart() async throws {
        let (model, ble) = try await connected()
        XCTAssertFalse(model.enableBLEPairing(passkey: "123456"), "The factory passkey is never sent")
        XCTAssertTrue(ble.securityRequests.isEmpty)
        XCTAssertEqual(model.errorText, "Choose a passkey other than the factory default 123456.")
        model.isPresentingError = false
        XCTAssertTrue(model.enableBLEPairing(passkey: "482913"))
        await model.waitForDeviceOperation()
        XCTAssertEqual(ble.securityRequests, [Data([0x03, 0x34, 0x38, 0x32, 0x39, 0x31, 0x33]), Data([0x02, 1])])
        XCTAssertEqual(model.bleDetails?.bondingRequired, true)
        XCTAssertNil(model.errorText)
        // The module restarts Bluetooth for the change; the drop is expected, not a fault.
        ble.onDisconnect?(nil)
        XCTAssertFalse(model.isConnected)
        XCTAssertEqual(model.errorText, "The BWM restarted Bluetooth to apply the pairing change. Reconnect; iOS asks for the passkey when pairing is required.")
    }

    func testRejectedKeyNeverSendsPairing() async throws {
        let (model, ble) = try await connected()
        ble.securityStatus = -21
        XCTAssertTrue(model.enableBLEPairing(passkey: "482913"))
        await model.waitForDeviceOperation()
        XCTAssertEqual(ble.securityRequests, [Data([0x03, 0x34, 0x38, 0x32, 0x39, 0x31, 0x33])])
        XCTAssertTrue(model.errorText?.contains("-21") == true)
        XCTAssertNil(model.bleDetails)
        // An unrelated drop keeps the transport's own reason.
        ble.onDisconnect?("link lost")
        XCTAssertEqual(model.errorText, "link lost")
    }
}

/// Scripted PM5 answers: the connection handshake plus the BWM settings commands.
@MainActor
private final class SettingsBLE: PM5BLETransport {
    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)?
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    var packets: [Data] = []
    var wifiRequests: [Data] = []
    /// Replies to CMD_PM5_BWM_WIFI in order: status byte, payload.
    var wifiReplies: [(Int8, Data)] = []
    var securityRequests: [Data] = []
    var securityStatus: Int8 = 0
    var powerStatus: Int8 = 0
    var osLabel = "build-gc1dc5df9e-suspect"
    private var bonding: UInt8 = 0
    func scan() {}
    func stopScan() {}
    func connect(to id: UUID) {}
    func disconnect() { onDisconnect?(nil) }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        let command = PM5Wire.word16(data, at: 6)!
        let body = Data(data.dropFirst(8).dropLast(2))
        packets.append(data)
        var payload = Data()
        var status: Int8 = 0
        switch command {
        case PM5Wire.Command.ping: payload = body
        case PM5Wire.Command.version:
            let text = Data("OS.... \(osLabel)".utf8)
            payload = Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(UInt32(text.count))) + text
        case PM5Command.capabilities:
            payload = Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xff, 0xbf, 0x3c, 0xe0, 0x0f, 0, 0x20, 2])
        case PM5Command.battery: payload = Data(repeating: 0, count: 19)
        case 0x017B: payload = Data([1, 0x2C, 0x01, 0, 0, 0, 0, 0, 0, 1, 2, 0, 0, 1, 1])
        case 0x0180: payload = body.isEmpty ? Data([1]) : body
        case 0x0181:
            status = powerStatus
            payload = body.count == 2 ? Data([body[1]]) : Data([1])
        case 0x0182: payload = Data([body.count == 2 ? body[1] : 1, 0xFF])
        case 0x017A: payload = Data()
        case 0x018D: payload = Data(repeating: 0, count: 60)
        case PM5BWMNetwork.command:
            wifiRequests.append(body)
            if !wifiReplies.isEmpty { (status, payload) = wifiReplies.removeFirst() }
        case PM5Command.bleSecurity:
            securityRequests.append(body)
            status = securityStatus
            if body.first == 0x02, status == 0 { bonding = body[1] }
            payload = Self.bleStatus(bonding: bonding)
        default: break
        }
        let reply = Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
            + [UInt8(bitPattern: status), 0] + PM5Wire.le16(command)) + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC))
        completion(.success(()))
        onBytes?(reply)
    }
    /// bwm_ble_status_t: factory passkey, the given bonding flag, name NUL-padded to 16.
    private static func bleStatus(bonding: UInt8) -> Data {
        Data([1, 2, bonding] + Array("123456".utf8) + [9, 9, 2, 0, 0x11, 0x22, 0x33, 0x44]
             + Array("Proxmark5".utf8) + [UInt8](repeating: 0, count: 16 - 9 + 57))
    }
}

@MainActor
private final class SettingsWiFi: PM5WiFiTransporting {
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    var packets: [Data] = []
    func connect(to target: PM5NetworkTarget) {}
    func disconnect(notify: Bool) { if notify { onDisconnect?(nil) } }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        packets.append(data)
        completion(.failure(CocoaError(.featureUnsupported)))
    }
}

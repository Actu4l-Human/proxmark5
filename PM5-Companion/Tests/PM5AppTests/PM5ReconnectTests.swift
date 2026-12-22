import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5ReconnectTests: XCTestCase {
    private let device = PM5ViewModel.PM5KnownDevice(
        id: UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!, name: "Proxmark5 Study")

    private func makeModel(_ ble: ReconnectBLE, defaults: UserDefaults, appLock: PM5AppLock? = nil) async -> PM5ViewModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let model = PM5ViewModel(ble: ble, wifi: ReconnectWiFi(),
            vault: PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                   dumpLocation: { root.appendingPathComponent("dumps.json") }),
            defaults: defaults, reconnectDelay: .zero, appLock: appLock)
        await model.waitForVaultOperations()
        return model
    }

    func testDiagnosticsRetainTheLatestTwoThousandMessages() async throws {
        let suite = "PM5ReconnectTests-" + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let model = await makeModel(ReconnectBLE(), defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        for index in 0...2_000 { model.log("Test event \(index)") }
        XCTAssertEqual(model.logs.count, 2_000)
        XCTAssertTrue(model.logs.first?.hasSuffix("Test event 1") == true)
        XCTAssertTrue(model.logs.last?.hasSuffix("Test event 2000") == true)
    }

    func testValidatedBluetoothPM5IsRememberedAndReconnectedWithoutAScan() async throws {
        let suite = "PM5ReconnectTests-" + UUID().uuidString
        addTeardownBlock { _ = UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let defaults = UserDefaults(suiteName: suite)!
        let ble = ReconnectBLE()
        let model = await makeModel(ble, defaults: defaults)
        XCTAssertNil(model.lastBluetoothDevice)

        ble.onDevicesChange?([.init(id: device.id, name: device.name, rssi: -40)])
        model.connect(to: device.id)
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.isConnected)
        XCTAssertEqual(model.lastBluetoothDevice, device)
        XCTAssertEqual(defaults.string(forKey: "PM5LastBluetoothID"), device.id.uuidString)
        XCTAssertEqual(defaults.string(forKey: "PM5LastBluetoothName"), device.name)

        // A later session republishes the remembered PM5 and reconnects to its identifier alone.
        let later = ReconnectBLE()
        let fresh = await makeModel(later, defaults: defaults)
        XCTAssertEqual(fresh.lastBluetoothDevice, device)
        later.isKnown = false
        fresh.reconnectLast()
        XCTAssertEqual(later.knownRequests, [device.id])
        XCTAssertFalse(fresh.isConnecting)
        XCTAssertEqual(fresh.errorText, "That PM5 is not known to this iPhone's Bluetooth right now. Use Find PM5.")
        later.isKnown = true
        fresh.reconnectLast()
        XCTAssertEqual(later.knownRequests, [device.id, device.id])
        XCTAssertEqual(later.scans, 0)
        XCTAssertTrue(fresh.isConnecting)
        later.onReady?()
        await fresh.waitForDeviceOperation()
        XCTAssertTrue(fresh.isConnected)
        fresh.reconnectLast()
        XCTAssertEqual(later.knownRequests.count, 2, "A connected session ignores reconnect requests")

        fresh.forgetLastBluetoothDevice()
        XCTAssertNil(fresh.lastBluetoothDevice)
        XCTAssertNil(defaults.string(forKey: "PM5LastBluetoothID"))
        XCTAssertNil(defaults.string(forKey: "PM5LastBluetoothName"))
        later.onDisconnect?(nil)
    }

    func testAutomaticReconnectValidatesTheSameIdlePeerOnceWithoutScanning() async throws {
        let suite = "PM5ReconnectTests-" + UUID().uuidString
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let ble = ReconnectBLE()
        let model = await makeModel(ble, defaults: defaults)
        ble.onDevicesChange?([.init(id: device.id, name: device.name, rssi: -40)])
        model.connect(to: device.id)
        ble.onReady?()
        await model.waitForDeviceOperation()
        ble.onDisconnect?("Link lost")
        await model.waitForAutomaticReconnect()
        XCTAssertTrue(ble.knownRequests.isEmpty, "Never contact a peer without opt-in")
        model.autoReconnectEnabled = true
        model.connect(to: device.id)
        ble.onReady?()
        await model.waitForDeviceOperation()
        ble.onDisconnect?("Link lost")
        await model.waitForAutomaticReconnect()
        XCTAssertEqual(ble.knownRequests, [device.id])
        XCTAssertEqual(ble.scans, 0)
        XCTAssertFalse(model.canUseRF)
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        ble.onDisconnect?("Link lost again")
        await model.waitForAutomaticReconnect()
        XCTAssertEqual(ble.knownRequests, [device.id], "No automatic reconnect loop")
    }

    func testForegroundMakesOneReconnectAttemptOnlyWhenEnabled() async throws {
        for enabled in [true, false] {
            let suite = "PM5ReconnectTests-" + UUID().uuidString
            defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            let ble = ReconnectBLE()
            let model = await makeModel(ble, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            model.autoReconnectEnabled = enabled
            model.connect(to: device.id)
            ble.onReady?()
            await model.waitForDeviceOperation()
            XCTAssertTrue(model.canUseRF)
            model.appDidEnterBackground()
            await model.waitForBackgroundCleanup()
            XCTAssertFalse(model.isConnected)
            ble.isKnown = false
            model.appDidBecomeActive()
            await model.waitForAutomaticReconnect()
            model.appDidBecomeActive()
            await model.waitForAutomaticReconnect()
            XCTAssertEqual(ble.knownRequests.count, enabled ? 1 : 0)
            XCTAssertEqual(ble.scans, 0)
        }
    }

    func testForegroundWaitsForSuccessfulUnlockAndHonorsCancellation() async throws {
        for cancel in [false, true] {
            let suite = "PM5ReconnectTests-" + UUID().uuidString
            defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            var allow = true
            let lock = PM5AppLock(defaults: defaults) { _, _ in allow }
            await lock.setEnabled(true)
            let ble = ReconnectBLE()
            let model = await makeModel(ble, defaults: defaults, appLock: lock)
            model.autoReconnectEnabled = true
            model.connect(to: device.id)
            ble.onReady?()
            await model.waitForDeviceOperation()
            model.appDidEnterBackground()
            await model.waitForBackgroundCleanup()
            model.appDidBecomeActive()
            allow = false
            await lock.unlock()
            await model.waitForAutomaticReconnect()
            XCTAssertTrue(lock.isLocked)
            XCTAssertTrue(ble.knownRequests.isEmpty)
            if cancel { model.cancelAutomaticReconnect() }
            allow = true
            await lock.unlock()
            await model.waitForAutomaticReconnect()
            XCTAssertFalse(lock.isLocked)
            XCTAssertEqual(ble.knownRequests, cancel ? [] : [device.id])
            model.appDidBecomeActive()
            await model.waitForAutomaticReconnect()
            XCTAssertEqual(ble.knownRequests, cancel ? [] : [device.id], "No duplicate foreground attempt")
        }
    }

    func testBackgroundNeverRemembersUnvalidatedOrBusySession() async throws {
        for failure in ["protocol", "timeout", "busy"] {
            let suite = "PM5ReconnectTests-" + UUID().uuidString
            defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            let ble = ReconnectBLE()
            if failure == "protocol" { ble.capabilityVersion = 12 }
            if failure == "timeout" { ble.timeoutStatus = 1 }
            let model = await makeModel(ble, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            model.autoReconnectEnabled = true
            ble.onDevicesChange?([.init(id: device.id, name: device.name, rssi: -40)])
            model.connect(to: device.id)
            ble.onReady?()
            await model.waitForDeviceOperation()
            XCTAssertTrue(model.isConnected)
            if failure == "busy" {
                model.startHFSniff()
                await model.waitForDeviceOperation()
                XCTAssertTrue(model.isBusy)
            } else {
                XCTAssertFalse(model.canUseRF)
                XCTAssertNil(model.lastBluetoothDevice)
            }
            model.appDidEnterBackground()
            await model.waitForBackgroundCleanup()
            model.appDidBecomeActive()
            await model.waitForAutomaticReconnect()
            XCTAssertTrue(ble.knownRequests.isEmpty, failure)
        }
    }

    func testQuickForegroundWaitsForCleanupBeforeReconnecting() async throws {
        let suite = "PM5ReconnectTests-" + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let ble = ReconnectBLE()
        let model = await makeModel(ble, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        model.autoReconnectEnabled = true
        model.connect(to: device.id)
        ble.onReady?()
        await model.waitForDeviceOperation()
        model.appDidEnterBackground()
        model.appDidBecomeActive()
        XCTAssertFalse(model.isReconnectPending)
        await model.waitForBackgroundCleanup()
        await model.waitForAutomaticReconnect()
        XCTAssertEqual(ble.knownRequests, [device.id])
    }

    func testDisconnectDuringQuickForegroundCleanupCancelsTheSavedReconnect() async throws {
        let suite = "PM5ReconnectTests-" + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let ble = ReconnectBLE()
        let model = await makeModel(ble, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        model.autoReconnectEnabled = true
        model.connect(to: device.id)
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        model.appDidEnterBackground()
        model.appDidBecomeActive()
        XCTAssertTrue(model.isLifecycleTransitioning)
        model.disconnect()
        await model.waitForBackgroundCleanup()
        await model.waitForAutomaticReconnect()
        XCTAssertFalse(model.isConnected)
        XCTAssertFalse(model.isConnecting)
        XCTAssertTrue(ble.knownRequests.isEmpty)
    }

    func testBackgroundingDuringManualDisconnectDoesNotUndoIt() async throws {
        let suite = "PM5ReconnectTests-" + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let ble = ReconnectBLE()
        let model = await makeModel(ble, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        model.autoReconnectEnabled = true
        model.connect(to: device.id)
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        model.disconnect()
        model.appDidEnterBackground()
        await model.waitForBackgroundCleanup()
        model.appDidBecomeActive()
        await model.waitForAutomaticReconnect()
        XCTAssertTrue(ble.knownRequests.isEmpty)
        XCTAssertFalse(model.isConnecting)
    }

    func testManualCloseForgetSwitchAndBackgroundCancelAutomaticReconnect() async throws {
        for action in ["disconnect", "forget", "switch", "background", "disable", "cancel"] {
            let suite = "PM5ReconnectTests-" + UUID().uuidString
            addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            let ble = ReconnectBLE()
            let model = await makeModel(ble, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            model.autoReconnectEnabled = true
            ble.onDevicesChange?([.init(id: device.id, name: device.name, rssi: -40)])
            model.connect(to: device.id)
            ble.onReady?()
            await model.waitForDeviceOperation()
            if action == "disconnect" {
                model.disconnect()
                await model.waitForBackgroundCleanup()
            } else {
                ble.onDisconnect?("Link lost")
                XCTAssertTrue(model.isReconnectPending)
                switch action {
                case "forget": model.forgetLastBluetoothDevice()
                case "switch": model.selectTransport(.wifi)
                case "background": model.appDidEnterBackground(); model.appDidBecomeActive()
                case "disable": model.autoReconnectEnabled = false
                default: model.cancelAutomaticReconnect()
                }
            }
            await model.waitForAutomaticReconnect()
            XCTAssertFalse(model.isReconnectPending, action)
            XCTAssertTrue(ble.knownRequests.isEmpty, action)
        }
    }

    func testUnvalidatedConnectionIsNotRemembered() async throws {
        let suite = "PM5ReconnectTests-" + UUID().uuidString
        addTeardownBlock { _ = UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let ble = ReconnectBLE()
        let model = await makeModel(ble, defaults: UserDefaults(suiteName: suite)!)
        ble.onDevicesChange?([.init(id: device.id, name: device.name, rssi: -40)])
        model.connect(to: device.id)
        ble.onDisconnect?("link lost")
        XCTAssertNil(model.lastBluetoothDevice)
        XCTAssertNil(UserDefaults(suiteName: suite)?.string(forKey: "PM5LastBluetoothID"))
    }
}

/// Connects only through identifiers it is told it already knows; otherwise it
/// answers the connection handshake like a PM5 with a BWM module.
@MainActor
private final class ReconnectBLE: PM5BLETransport {
    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)?
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    var scans = 0
    var knownRequests: [UUID] = []
    var isKnown = true
    var capabilityVersion: UInt8 = 13
    var timeoutStatus: UInt8 = 0
    func scan() { scans += 1 }
    func stopScan() {}
    func connect(to id: UUID) {
        onStateChange?(.connecting)
    }
    func connectKnown(_ id: UUID) -> Bool {
        knownRequests.append(id)
        guard isKnown else { return false }
        connect(to: id)
        return true
    }
    func disconnect() { onDisconnect?(nil) }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        let command = PM5Wire.word16(data, at: 6)!
        let body = Data(data.dropFirst(8).dropLast(2))
        var payload = Data()
        switch command {
        case PM5Wire.Command.ping: payload = body
        case PM5Wire.Command.version:
            payload = Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(4)) + Data("test".utf8)
        case PM5Command.capabilities:
            payload = Data([capabilityVersion, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xff, 0xbf, 0x3c, 0xe0, 0x0f, 0, 0x20, 2])
        case PM5Command.hf14aSniff: completion(.success(())); return
        case PM5Command.battery: payload = Data(repeating: 0, count: 19)
        default: break
        }
        let reply = Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
            + [command == 0x011A ? timeoutStatus : 0, 0] + PM5Wire.le16(command)) + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC))
        completion(.success(()))
        onBytes?(reply)
    }
}

@MainActor
private final class ReconnectWiFi: PM5WiFiTransporting {
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func connect(to target: PM5NetworkTarget) {}
    func disconnect(notify: Bool) {}
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) { completion(.failure(CocoaError(.featureUnsupported))) }
}

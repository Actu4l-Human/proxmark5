import CoreBluetooth
import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5ConnectionAttributionTests: XCTestCase {
    func testCompetingConnectCannotClearAnotherDevicesRecoveryOrMisattributeRF() async throws {
        let f = try ConnectionFixture()
        defer { f.removeFiles() }
        _ = try await f.journal.load()
        let secondContext = f.context(f.second)
        _ = try await f.journal.requireRFRecovery(secondContext)
        let model = f.makeModel()
        await model.waitForVaultOperations()
        f.discover(model)
        model.connect(to: f.first.identifier)
        model.connect(to: f.second.identifier)
        f.ready(f.first)
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        XCTAssertEqual(model.pendingRFRecoveries.map(\.context), [secondContext],
                       "A's handshake must never clear B's recovery marker")
        model.startHFSniff()
        await model.waitForDeviceOperation()
        XCTAssertTrue(f.first.commands.contains(PM5Command.hf14aSniff))
        XCTAssertTrue(f.second.commands.isEmpty)
        XCTAssertEqual(Set(model.pendingRFRecoveries.map(\.context.endpoint)),
                       Set([f.first.identifier.uuidString, f.second.identifier.uuidString]))
        model.disconnect()
        await model.waitForBackgroundCleanup()
    }

    func testCancelledAttemptAllowsDifferentPeerAndIgnoresLateReady() async throws {
        let f = try ConnectionFixture()
        defer { f.removeFiles() }
        let model = f.makeModel()
        await model.waitForVaultOperations()
        f.discover(model)
        model.connect(to: f.first.identifier)
        model.disconnect()
        model.connect(to: f.second.identifier)
        f.ready(f.first) // CoreBluetooth may deliver late events for the retired peer.
        XCTAssertFalse(model.isConnected)
        f.ready(f.second)
        await model.waitForDeviceOperation()
        model.startHFSniff()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.pendingRFRecoveries.map(\.context), [f.context(f.second)])
        XCTAssertFalse(f.first.commands.contains(PM5Command.hf14aSniff))
        model.disconnect()
        await model.waitForBackgroundCleanup()
    }

    func testFailedAttemptAllowsRetryWithCorrectPeer() async throws {
        let f = try ConnectionFixture()
        defer { f.removeFiles() }
        let model = f.makeModel()
        await model.waitForVaultOperations()
        f.discover(model)
        model.connect(to: f.first.identifier)
        f.ble.centralManager(f.driver, didFailToConnect: f.first, error: nil)
        model.connect(to: f.second.identifier)
        f.ready(f.second)
        await model.waitForDeviceOperation()
        model.startHFSniff()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.pendingRFRecoveries.map(\.context), [f.context(f.second)])
        model.disconnect()
        await model.waitForBackgroundCleanup()
    }
}

@MainActor
private final class ConnectionFixture {
    let directory: URL
    let journal: PM5RecoveryJournal
    let driver = ConnectionDriver()
    let first = ConnectionPeripheral(name: "Proxmark A")
    let second = ConnectionPeripheral(name: "Proxmark B")
    lazy var ble = PM5BLECentral(driver: driver, schedule: { _, _ in })
    private let defaultsSuite = "PM5ConnectionAttributionTests-" + UUID().uuidString

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("recovery.json")
        journal = PM5RecoveryJournal(location: { path })
        driver.powerState = .poweredOn
    }
    func removeFiles() {
        try? FileManager.default.removeItem(at: directory)
        _ = UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite)
    }
    func context(_ peer: PM5BLEPeripheral) -> PM5DeviceContext {
        PM5DeviceContext(transport: "Bluetooth", endpoint: peer.identifier.uuidString)
    }
    func makeModel() -> PM5ViewModel {
        let root = directory
        // A validated Bluetooth PM5 is remembered in defaults; keep that out of the host app's.
        return PM5ViewModel(ble: ble, wifi: ConnectionWiFi(),
            vault: PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                   dumpLocation: { root.appendingPathComponent("dumps.json") }),
            recoveryJournal: journal,
            defaults: UserDefaults(suiteName: defaultsSuite)!)
    }
    func discover(_ model: PM5ViewModel) {
        model.scan()
        for peer in [first, second] {
            ble.centralManager(driver, didDiscover: peer, advertisementData: [:], rssi: -30)
        }
    }
    func ready(_ peer: ConnectionPeripheral) {
        let service = PM5BLEService()
        let characteristic = PM5BLECharacteristic(properties: [.notify, .writeWithoutResponse])
        service.characteristics = [characteristic]
        peer.services = [service]
        ble.centralManager(driver, didConnect: peer)
        ble.peripheral(peer, didDiscoverServices: nil)
        ble.peripheral(peer, didDiscoverCharacteristicsFor: service, error: nil)
        characteristic.isNotifying = true
        ble.peripheral(peer, didUpdateNotificationStateFor: characteristic, error: nil)
    }
}

private final class ConnectionDriver: PM5BLEDriver {
    override func connect(_ peer: PM5BLEPeripheral, options: [String: Any]?) {}
    override func cancelPeripheralConnection(_ peer: PM5BLEPeripheral) {}
}

private final class ConnectionPeripheral: PM5BLEPeripheral {
    var commands: [UInt16] = []
    override func writeValue(_ data: Data, for characteristic: PM5BLECharacteristic, type: CBCharacteristicWriteType) {
        let command = PM5Wire.word16(data, at: 6)!
        commands.append(command)
        var payload = Data()
        switch command {
        case PM5Wire.Command.ping: payload = Data(data.dropFirst(8).dropLast(2))
        case PM5Wire.Command.version:
            payload = Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(4)) + Data("test".utf8)
        case PM5Command.capabilities:
            payload = Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xff, 0xbf, 0x3c, 0xe0, 0x0f, 0, 0x20, 0])
        case PM5Command.breakLoop, PM5Command.hfDropField, PM5Command.hf14aSniff: return
        default: break
        }
        characteristic.value = Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
            + [0, 0] + PM5Wire.le16(command)) + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC))
        delegate?.peripheral(self, didUpdateValueFor: characteristic, error: nil)
    }
}

@MainActor
private final class ConnectionWiFi: PM5WiFiTransporting {
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func connect(to target: PM5NetworkTarget) {}
    func disconnect(notify: Bool) {}
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) { completion(.success(())) }
}

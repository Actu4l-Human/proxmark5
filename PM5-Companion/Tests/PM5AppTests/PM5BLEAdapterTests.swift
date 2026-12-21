import XCTest
import CoreBluetooth
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

final class PM5BLEAdapterTests: XCTestCase {
    func testInjectedAdapterScansAndFiltersUnrelatedDevices() {
        let driver = PM5BLEDriver()
        driver.powerState = .poweredOn
        let sut = PM5BLECentral(driver: driver)
        sut.scan()
        sut.centralManager(driver, didDiscover: PM5BLEPeripheral(name: "Other"), advertisementData: [:], rssi: -30)
        XCTAssertTrue(sut.devices.isEmpty)
        let pm5 = PM5BLEPeripheral(name: "Proxmark5")
        sut.centralManager(driver, didDiscover: pm5, advertisementData: [:], rssi: -40)
        XCTAssertEqual(sut.devices.map(\.id), [pm5.identifier])
    }
}

private final class RecordingBLEPeripheral: PM5BLEPeripheral {
    var writes: [Data] = []
    var modes: [CBCharacteristicWriteType] = []
    var blockAfterWrite = false
    var requestedServices: [CBUUID]?
    var requestedCharacteristics: [CBUUID]?
    override func discoverServices(_ uuids: [CBUUID]?) { requestedServices = uuids }
    override func discoverCharacteristics(_ uuids: [CBUUID]?, for service: PM5BLEService) { requestedCharacteristics = uuids }
    override func writeValue(_ data: Data, for characteristic: PM5BLECharacteristic, type: CBCharacteristicWriteType) {
        writes.append(data); modes.append(type)
        if blockAfterWrite { writable = false }
    }
}
private final class RecordingBLEDriver: PM5BLEDriver {
    var connections = 0
    var cancellations = 0
    override func connect(_ p: PM5BLEPeripheral, options: [String: Any]?) { connections += 1 }
    override func cancelPeripheralConnection(_ p: PM5BLEPeripheral) { cancellations += 1 }
}
private final class KnownBLEDriver: PM5BLEDriver {
    var connections = 0
    var known: PM5BLEPeripheral?
    override func retrievePeripheral(_ id: UUID) -> PM5BLEPeripheral? { known }
    override func connect(_ p: PM5BLEPeripheral, options: [String: Any]?) { connections += 1 }
}
private final class BLEFixture {
    let driver = RecordingBLEDriver()
    let peripheral = RecordingBLEPeripheral(name: "Proxmark5")
    let service = PM5BLEService()
    let characteristic: PM5BLECharacteristic
    var deadlines: [DispatchWorkItem] = []
    lazy var sut = PM5BLECentral(driver: driver, schedule: { [unowned self] _, work in self.deadlines.append(work) })
    init(properties: CBCharacteristicProperties = [.notify, .write]) {
        characteristic = PM5BLECharacteristic(properties: properties)
        driver.powerState = .poweredOn
        service.characteristics = [characteristic]; peripheral.services = [service]
    }
    func connect() {
        sut.scan()
        sut.centralManager(driver, didDiscover: peripheral, advertisementData: [:], rssi: -40)
        sut.connect(to: peripheral.identifier)
    }
    func discover() {
        sut.centralManager(driver, didConnect: peripheral)
        sut.peripheral(peripheral, didDiscoverServices: nil)
        sut.peripheral(peripheral, didDiscoverCharacteristicsFor: service, error: nil)
    }
    func ready() {
        connect(); discover(); characteristic.isNotifying = true
        sut.peripheral(peripheral, didUpdateNotificationStateFor: characteristic, error: nil)
    }
}
extension PM5BLEAdapterTests {
    func testRetirementCapacityRecoversWithoutLateCallbacksClosingNewConnection() {
        let driver = RecordingBLEDriver(); driver.powerState = .poweredOn
        let sut = PM5BLECentral(driver: driver, schedule: { _, _ in })
        var retired: [PM5BLEPeripheral] = []
        for _ in 0..<8 {
            let peripheral = PM5BLEPeripheral(name: "Proxmark5")
            retired.append(peripheral)
            sut.scan(); sut.centralManager(driver, didDiscover: peripheral, advertisementData: [:], rssi: -20)
            sut.connect(to: peripheral.identifier); sut.disconnect()
        }
        let replacement = PM5BLEPeripheral(name: "Proxmark5")
        sut.scan(); sut.centralManager(driver, didDiscover: replacement, advertisementData: [:], rssi: -20)
        sut.connect(to: replacement.identifier)
        XCTAssertEqual(driver.connections, 8)
        if case .bluetoothUnavailable = sut.state {} else { XCTFail("Expected retirement limit") }
        sut.centralManager(driver, didDisconnectPeripheral: retired[0], error: nil)
        sut.connect(to: replacement.identifier)
        XCTAssertEqual(driver.connections, 9)
        XCTAssertEqual(sut.state, .connecting)
        sut.centralManager(driver, didDisconnectPeripheral: retired[1], error: nil)
        sut.centralManager(driver, didDisconnectPeripheral: retired[0], error: nil)
        sut.centralManager(driver, didConnect: retired[0])
        XCTAssertEqual(sut.state, .connecting)
        sut.centralManager(driver, didConnect: replacement)
        XCTAssertEqual(sut.state, .discovering)
    }

    func testAE86AE88DiscoveryAndNotificationReadyOnce() {
        let f = BLEFixture(); var count = 0; f.sut.onReady = { count += 1 }
        f.ready()
        f.sut.peripheral(f.peripheral, didUpdateNotificationStateFor: f.characteristic, error: nil)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(f.peripheral.requestedServices, [CBUUID(string: "AE86")])
        XCTAssertEqual(f.peripheral.requestedCharacteristics, [CBUUID(string: "AE88")])
    }
    func testConnectionAndServiceDiscoveryDeadlinesDisconnect() {
        for discover in [false, true] {
            let f = BLEFixture(); f.connect(); if discover { f.discover() }
            f.deadlines.last?.perform()
            XCTAssertEqual(f.sut.state, .disconnected)
            XCTAssertEqual(f.driver.cancellations, 1)
        }
    }

    func testScanStopsAtItsDeadlineAndIgnoresLaterDiscoveries() {
        let f = BLEFixture()
        f.sut.scan()
        XCTAssertEqual(f.sut.state, .scanning)
        f.deadlines[0].perform()
        XCTAssertEqual(f.sut.state, .idle)
        f.sut.centralManager(f.driver, didDiscover: f.peripheral, advertisementData: [:], rssi: -40)
        XCTAssertTrue(f.sut.devices.isEmpty)
    }
    func testConnectKnownSkipsScanningAndRefusesWhileBusyOrUnknown() {
        let driver = KnownBLEDriver(); driver.powerState = .poweredOn
        let sut = PM5BLECentral(driver: driver, schedule: { _, _ in })
        let peripheral = PM5BLEPeripheral(name: "Proxmark5")
        XCTAssertFalse(sut.connectKnown(peripheral.identifier))
        XCTAssertEqual(sut.state, .idle)
        driver.known = peripheral
        XCTAssertTrue(sut.connectKnown(peripheral.identifier))
        XCTAssertEqual(driver.connections, 1)
        XCTAssertEqual(sut.state, .connecting)
        XCTAssertFalse(sut.connectKnown(peripheral.identifier), "A pending connection owns the central")
        XCTAssertEqual(driver.connections, 1)
        XCTAssertEqual(sut.state, .connecting)
    }
    func testAcknowledgedWritesUseNegotiatedSinglePacketLength() {
        let frame = Data((0..<544).map { UInt8(truncatingIfNeeded: $0) })
        for (length, expected) in [(509, [509, 35]), (20, Array(repeating: 20, count: 27) + [4])] {
            let f = BLEFixture(); f.ready(); f.peripheral.maximumLength = length
            var finished = false
            f.sut.send(frame) { result in
                if case .failure(let error) = result { XCTFail("\(error)") }
                finished = true
            }
            for index in expected.indices {
                XCTAssertFalse(finished)
                XCTAssertEqual(f.peripheral.writes.count, index + 1)
                f.sut.peripheral(f.peripheral, didWriteValueFor: f.characteristic, error: nil)
            }
            XCTAssertTrue(finished)
            XCTAssertEqual(f.peripheral.writes.map(\.count), expected)
            XCTAssertTrue(f.peripheral.modes.allSatisfy { $0 == .withResponse })
            XCTAssertEqual(Data(f.peripheral.writes.joined()), frame)
        }
    }

    func testDisconnectDuringPartialWriteCompletesOnceAndIgnoresLateAck() {
        let f = BLEFixture(); f.ready(); f.peripheral.maximumLength = 2
        var completions = 0
        f.sut.send(Data([1,2,3,4])) { result in
            completions += 1
            if case .success = result { XCTFail("Partial write must fail") }
        }
        XCTAssertEqual(f.peripheral.writes, [Data([1,2])])
        f.sut.disconnect()
        f.sut.peripheral(f.peripheral, didWriteValueFor: f.characteristic, error: nil)
        f.deadlines.last?.perform()
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(f.peripheral.writes.count, 1)
    }
    func testWithoutResponseRetainsBytesUntilBackpressureClears() {
        let f = BLEFixture(properties: [.notify, .writeWithoutResponse]); f.ready()
        f.peripheral.maximumLength = 2; f.peripheral.blockAfterWrite = true
        var completions = 0
        f.sut.send(Data([1,2,3,4])) { _ in completions += 1 }
        XCTAssertEqual(completions, 0); XCTAssertEqual(f.peripheral.writes.count, 1)
        f.peripheral.writable = true
        f.sut.peripheralIsReady(toSendWriteWithoutResponse: f.peripheral)
        XCTAssertEqual(f.peripheral.writes, [Data([1,2]), Data([3,4])])
        XCTAssertEqual(completions, 1)
        XCTAssertTrue(f.peripheral.modes.allSatisfy { $0 == .withoutResponse })
    }
    func testSamePeripheralWaitsForRetirementAndOldCharacteristicIsIgnored() {
        let f = BLEFixture(); f.ready(); f.sut.disconnect()
        XCTAssertTrue(f.peripheral.services?.first === f.service)
        f.sut.connect(to: f.peripheral.identifier)
        XCTAssertEqual(f.driver.connections, 1)
        f.sut.centralManager(f.driver, didDisconnectPeripheral: f.peripheral, error: nil)
        XCTAssertNil(f.peripheral.services)
        XCTAssertEqual(f.driver.connections, 2)
        let old = f.characteristic
        let replacement = PM5BLECharacteristic(); replacement.isNotifying = true
        f.service.characteristics = [replacement]; f.peripheral.services = [f.service]; f.discover()
        f.sut.peripheral(f.peripheral, didUpdateNotificationStateFor: old, error: nil)
        XCTAssertEqual(f.sut.state, .discovering)
        f.sut.peripheral(f.peripheral, didUpdateNotificationStateFor: replacement, error: nil)
        var bytes = 0; f.sut.onBytes = { _ in bytes += 1 }
        old.value = Data([9]); f.sut.peripheral(f.peripheral, didUpdateValueFor: old, error: nil)
        XCTAssertEqual(bytes, 0); XCTAssertEqual(f.sut.state, .ready)
    }
    func testPowerLossCancelsWriteAndClearsDiscovery() {
        let f = BLEFixture(); f.ready(); var completions = 0
        f.sut.send(Data([1])) { _ in completions += 1 }
        f.driver.powerState = .poweredOff
        f.sut.centralManagerDidUpdateState(f.driver)
        XCTAssertEqual(completions, 1); XCTAssertTrue(f.sut.devices.isEmpty)
        XCTAssertEqual(f.driver.cancellations, 0)
        if case .bluetoothUnavailable = f.sut.state {} else { XCTFail("Expected unavailable") }
    }
    func testWriteDeadlineClosesPartialStream() {
        let f = BLEFixture(); f.ready(); var completions = 0
        f.sut.send(Data([1])) { _ in completions += 1 }
        f.deadlines.last?.perform()
        XCTAssertEqual(completions, 1); XCTAssertEqual(f.sut.state, .disconnected)
        XCTAssertEqual(f.driver.cancellations, 1)
    }
}

import CoreBluetooth
import Foundation

/// Identity is owned by the active lifecycle (discovery list, connection, or GATT
/// graph), never by this index. Prune on every access so rejected advertisements
/// cannot accumulate either retained native objects or dead identity keys.
final class PM5BLEWeakIdentityCache<Value: AnyObject> {
    private final class Entry {
        weak var value: Value?
        init(_ value: Value) { self.value = value }
    }
    private var entries: [ObjectIdentifier: Entry] = [:]
    var count: Int { prune(); return entries.count }
    func prune() { entries = entries.filter { $0.value.value != nil } }
    func value(for native: AnyObject, create: () -> Value) -> Value {
        prune()
        let key = ObjectIdentifier(native)
        if let existing = entries[key]?.value { return existing }
        let value = create()
        entries[key] = Entry(value)
        return value
    }
}

/// Owned wrappers retain native identity; tests instantiate these without Apple objects.
class PM5BLECharacteristic {
    let uuid: CBUUID
    let properties: CBCharacteristicProperties
    var isNotifying = false
    var value: Data?
    let native: CBCharacteristic?
    init(uuid: CBUUID = CBUUID(string: "AE88"), properties: CBCharacteristicProperties = [.notify, .write], native: CBCharacteristic? = nil) {
        self.uuid = uuid; self.properties = properties; self.native = native
    }
    func refresh() { if let native { isNotifying = native.isNotifying; value = native.value } }
}
class PM5BLEService {
    let uuid: CBUUID
    var characteristics: [PM5BLECharacteristic]?
    let native: CBService?
    init(uuid: CBUUID = CBUUID(string: "AE86"), native: CBService? = nil) { self.uuid = uuid; self.native = native }
}
class PM5BLEPeripheral: NSObject, CBPeripheralDelegate {
    let identifier: UUID
    var name: String?
    var services: [PM5BLEService]?
    weak var delegate: PM5BLECentral?
    let native: CBPeripheral?
    var writable = true
    var maximumLength = 128
    var canSendWriteWithoutResponse: Bool { native?.canSendWriteWithoutResponse ?? writable }
    private let serviceCache = PM5BLEWeakIdentityCache<PM5BLEService>()
    private let characteristicCache = PM5BLEWeakIdentityCache<PM5BLECharacteristic>()
    init(identifier: UUID = UUID(), name: String? = nil, native: CBPeripheral? = nil) {
        self.identifier = native?.identifier ?? identifier; self.name = native?.name ?? name; self.native = native
        super.init(); native?.delegate = self
    }
    func service(_ value: CBService) -> PM5BLEService {
        serviceCache.value(for: value) { PM5BLEService(uuid: value.uuid, native: value) }
    }
    func characteristic(_ value: CBCharacteristic) -> PM5BLECharacteristic {
        let result = characteristicCache.value(for: value) {
            PM5BLECharacteristic(uuid: value.uuid, properties: value.properties, native: value)
        }
        result.refresh()
        return result
    }
    /// Call only after cancellation/disconnection is terminal. Pending callbacks
    /// retain their old wrapper identity while any live owner still holds it.
    func releaseGATT() {
        services = nil
        serviceCache.prune()
        characteristicCache.prune()
    }
    func discoverServices(_ uuids: [CBUUID]?) { native?.discoverServices(uuids) }
    func discoverCharacteristics(_ uuids: [CBUUID]?, for service: PM5BLEService) { if let s = service.native { native?.discoverCharacteristics(uuids, for: s) } }
    func setNotifyValue(_ enabled: Bool, for characteristic: PM5BLECharacteristic) { if let c = characteristic.native { native?.setNotifyValue(enabled, for: c) } }
    func maximumWriteValueLength(for type: CBCharacteristicWriteType) -> Int { native?.maximumWriteValueLength(for: type) ?? maximumLength }
    func writeValue(_ data: Data, for characteristic: PM5BLECharacteristic, type: CBCharacteristicWriteType) { if let c = characteristic.native { native?.writeValue(data, for: c, type: type) } }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        services = peripheral.services?.map(service); delegate?.peripheral(self, didDiscoverServices: error)
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let s = self.service(service); s.characteristics = service.characteristics?.map(characteristic)
        delegate?.peripheral(self, didDiscoverCharacteristicsFor: s, error: error)
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) { delegate?.peripheral(self, didUpdateNotificationStateFor: self.characteristic(characteristic), error: error) }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) { delegate?.peripheral(self, didUpdateValueFor: self.characteristic(characteristic), error: error) }
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) { delegate?.peripheral(self, didWriteValueFor: self.characteristic(characteristic), error: error) }
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) { delegate?.peripheralIsReady(toSendWriteWithoutResponse: self) }
    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        let invalidated = invalidatedServices.map(service)
        delegate?.peripheral(self, didModifyServices: invalidated)
        let keys = Set(invalidatedServices.map(ObjectIdentifier.init))
        services?.removeAll { $0.native.map { keys.contains(ObjectIdentifier($0)) } ?? false }
        // The invalidated graph must no longer keep old characteristics alive.
        invalidated.forEach { $0.characteristics = nil }
        serviceCache.prune()
        characteristicCache.prune()
    }
}
class PM5BLEDriver: NSObject, CBCentralManagerDelegate {
    weak var owner: PM5BLECentral?
    var powerState: CBManagerState = .unknown
    var state: CBManagerState { manager?.state ?? powerState }
    private let useNative: Bool
    private var manager: CBCentralManager?
    private let peripherals = PM5BLEWeakIdentityCache<PM5BLEPeripheral>()
    init(native: Bool = false) { useNative = native; super.init() }
    func start() { if useNative { manager = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: true]) } }
    func wrapped(_ p: CBPeripheral) -> PM5BLEPeripheral {
        peripherals.value(for: p) { PM5BLEPeripheral(native: p) }
    }
    func retrievePeripheral(_ id: UUID) -> PM5BLEPeripheral? {
        manager?.retrievePeripherals(withIdentifiers: [id]).first.map(wrapped)
    }
    func scanForPeripherals(withServices services: [CBUUID]?, options: [String: Any]?) { manager?.scanForPeripherals(withServices: services, options: options) }
    func stopScan() { manager?.stopScan() }
    func connect(_ p: PM5BLEPeripheral, options: [String: Any]?) { if let native = p.native { manager?.connect(native, options: options) } }
    func cancelPeripheralConnection(_ p: PM5BLEPeripheral) { if let native = p.native { manager?.cancelPeripheralConnection(native) } }
    func centralManagerDidUpdateState(_ central: CBCentralManager) { owner?.centralManagerDidUpdateState(self) }
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        // Filter before wrapping: unrelated advertisements must not allocate
        // or retain identity entries. PM5BLECentral keeps its own guard for
        // non-native drivers.
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        guard name?.localizedCaseInsensitiveContains("proxmark") == true ||
              services.contains(CBUUID(string: "AE86")) else { return }
        owner?.centralManager(self, didDiscover: wrapped(peripheral), advertisementData: advertisementData, rssi: RSSI) }
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) { owner?.centralManager(self, didConnect: wrapped(peripheral)) }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) { owner?.centralManager(self, didFailToConnect: wrapped(peripheral), error: error) }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) { owner?.centralManager(self, didDisconnectPeripheral: wrapped(peripheral), error: error) }
}

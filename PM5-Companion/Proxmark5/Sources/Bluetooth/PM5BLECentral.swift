import CoreBluetooth
import Foundation

/// The BWM is a BLE GATT byte-stream bridge, not a Bluetooth serial profile.
/// Calls to this object are made on the main queue (CBCentralManager queue: nil).
final class PM5BLECentral: NSObject {
    struct NearbyDevice: Identifiable, Equatable {
        var id: UUID
        var name: String
        var rssi: Int
    }

    enum ConnectionState: Equatable {
        case bluetoothUnavailable(String)
        case idle
        case scanning
        case connecting
        case discovering
        case ready
        case disconnected
    }

    private static let maximumDiscoveries = 128
    private static let maximumRetirements = 8
    /// Deadline for one acknowledged chunk; reset on every acknowledgment.
    private static let perChunkWriteTimeout: TimeInterval = 10
    /// Overall bound for one multi-chunk write regardless of chunk progress.
    private static let maximumWriteTimeout: TimeInterval = 120
    /// CoreBluetooth never reports a finished scan; bound it so the radio and the
    /// discovery list do not stay open until the user stops them.
    private static let scanTimeoutInterval: TimeInterval = 30
    private static let connectTimeout: TimeInterval = 20
    /// iOS shows the pairing passkey prompt while a notify subscription is pending.
    private static let subscriptionTimeout: TimeInterval = 60
    private static let serviceUUID = CBUUID(string: "AE86")
    private static let streamUUID = CBUUID(string: "AE88")

    private var central: PM5BLEDriver!
    private var foundPeripherals: [UUID: PM5BLEPeripheral] = [:]
    private var current: PM5BLEPeripheral?
    private var streamCharacteristic: PM5BLECharacteristic?
    private var wantsScan = false
    // CoreBluetooth does not attach an attempt ID to delegate callbacks. Do not
    // reconnect a peripheral until its prior cancellation has completed.
    private var retiringPeripherals: [UUID: PM5BLEPeripheral] = [:]
    private var pendingConnection: PM5BLEPeripheral?
    private var connectionAttempt: UUID?
    private var connectionTimeout: DispatchWorkItem?
    private var scanTimeout: DispatchWorkItem?
    private var writeTimeout: DispatchWorkItem?
    private var overallWriteTimeout: DispatchWorkItem?

    private let write = PM5TransportWrite()
    private var writeMode: CBCharacteristicWriteType = .withResponse

    private(set) var state: ConnectionState = .idle {
        didSet { onStateChange?(state) }
    }
    private(set) var devices: [NearbyDevice] = [] {
        didSet { onDevicesChange?(devices) }
    }

    var onStateChange: ((ConnectionState) -> Void)?
    var onDevicesChange: (([NearbyDevice]) -> Void)?
    var onBytes: ((Data) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?

    private let schedule: (TimeInterval, DispatchWorkItem) -> Void

    override convenience init() {
        self.init(driver: PM5BLEDriver(native: true))
    }

    init(driver: PM5BLEDriver, schedule: @escaping (TimeInterval, DispatchWorkItem) -> Void = {
        DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1)
    }) {
        self.central = driver
        self.schedule = schedule
        super.init()
        driver.owner = self
        driver.start()
    }

    func scan() {
        guard current == nil, pendingConnection == nil else { return }
        wantsScan = true
        devices = []
        foundPeripherals = [:]
        guard central.state == .poweredOn else {
            state = .bluetoothUnavailable("Enable Bluetooth and grant this app Bluetooth access.")
            return
        }
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        state = .scanning
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.wantsScan, self.state == .scanning else { return }
            self.stopScan()
        }
        scanTimeout?.cancel()
        scanTimeout = timeout
        schedule(Self.scanTimeoutInterval, timeout)
    }

    func stopScan() {
        wantsScan = false
        scanTimeout?.cancel()
        scanTimeout = nil
        central.stopScan()
        if state == .scanning { state = .idle }
    }

    func connect(to id: UUID) {
        guard central.state == .poweredOn,
              current == nil, pendingConnection == nil,
              let peripheral = foundPeripherals[id] else { return }
        // A missing terminal callback must not accumulate native objects forever.
        // Keep ambiguous identities isolated; do not evict and reconnect them on
        // a timer, since CoreBluetooth callbacks have no connection generation.
        guard retiringPeripherals.count < Self.maximumRetirements else {
            stopScan()
            let reason = "Bluetooth cancellation is stalled. Turn Bluetooth off and on in Settings before reconnecting."
            state = .bluetoothUnavailable(reason)
            onDisconnect?(reason)
            return
        }
        stopScan()
        let attempt = UUID()
        connectionAttempt = attempt
        pendingConnection = peripheral
        state = .connecting
        armConnectionDeadline(Self.connectTimeout, attempt: attempt,
                              reason: "PM5 BLE connection or service discovery timed out. Try connecting again.")
        startPendingConnection()
    }

    /// One deadline covers the link and service discovery; it is re-armed with a
    /// longer window before the notify subscription.
    private func armConnectionDeadline(_ seconds: TimeInterval, attempt: UUID, reason: String) {
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.connectionAttempt == attempt, self.state != .ready else { return }
            self.resetTransport(reason: reason)
        }
        connectionTimeout?.cancel()
        connectionTimeout = timeout
        schedule(seconds, timeout)
    }

    private func startPendingConnection() {
        guard let peripheral = pendingConnection,
              retiringPeripherals[peripheral.identifier] == nil,
              central.state == .poweredOn else { return }
        pendingConnection = nil
        current = peripheral
        peripheral.delegate = self
        streamCharacteristic = nil
        central.connect(peripheral, options: nil)
    }

    /// Reconnects to a peripheral iOS already knows, without waiting for a new advertisement.
    func connectKnown(_ id: UUID) -> Bool {
        guard central.state == .poweredOn, current == nil, pendingConnection == nil,
              let peripheral = central.retrievePeripheral(id) else { return false }
        foundPeripherals[id] = peripheral
        connect(to: id)
        return true
    }

    func disconnect() {
        stopScan()
        // Cancellation is asynchronous and pending GATT operations may never
        // receive callbacks. Release application state and completions now.
        resetTransport(reason: nil)
    }

    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        guard state == .ready, let peripheral = current,
              let characteristic = streamCharacteristic else {
            completion(.failure(PM5PreWriteFailure(BLEError.notReady)))
            return
        }
        guard write.id == nil else {
            completion(.failure(PM5PreWriteFailure(BLEError.busy)))
            return
        }
        if characteristic.properties.contains(.write) { writeMode = .withResponse }
        else if characteristic.properties.contains(.writeWithoutResponse) { writeMode = .withoutResponse }
        else {
            completion(.failure(PM5PreWriteFailure(BLEError.noWriteCharacteristic)))
            return
        }
        // ATT_MTU − 3 is the largest single write for either write type; .withResponse
        // reports 512 (queued long writes), which the BWM is not reviewed for.
        let maxWrite = max(1, peripheral.maximumWriteValueLength(for: .withoutResponse))
        guard let id = write.begin(data, maximumChunkLength: maxWrite,
                                   requiresAcknowledgment: writeMode == .withResponse,
                                   completion: completion) else {
            completion(.failure(PM5PreWriteFailure(BLEError.busy)))
            return
        }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.write.id == id else { return }
            // A partial frame may already be in the BWM stream. Close it rather
            // than appending another command to an unknown partial request.
            self.resetTransport(reason: BLEError.writeTimedOut.localizedDescription,
                                writeError: BLEError.writeTimedOut)
        }
        writeTimeout = timeout
        schedule(Self.perChunkWriteTimeout, timeout)
        // The overall cap bounds a long multi-chunk write even if every chunk
        // keeps resetting the per-chunk deadline.
        let overall = DispatchWorkItem { [weak self] in
            guard let self, self.write.id == id else { return }
            self.resetTransport(reason: BLEError.writeTimedOut.localizedDescription,
                                writeError: BLEError.writeTimedOut)
        }
        overallWriteTimeout = overall
        schedule(Self.maximumWriteTimeout, overall)
        writeNext()
    }

    private func writeNext() {
        guard state == .ready, let peripheral = current,
              let characteristic = streamCharacteristic, let id = write.id else { return }
        // Iteration avoids recursive stack growth for no-response writes. The
        // queue retains bytes while CoreBluetooth applies backpressure.
        while let chunk = write.nextChunk(for: id,
            canSend: writeMode == .withResponse || peripheral.canSendWriteWithoutResponse) {
            peripheral.writeValue(chunk, for: characteristic, type: writeMode)
            if writeMode == .withResponse { return }
        }
        if write.isComplete {
            cancelWriteTimeouts()
            write.finish(id, with: .success(()))
        }
    }

    private func cancelWriteTimeouts() {
        writeTimeout?.cancel()
        writeTimeout = nil
        overallWriteTimeout?.cancel()
        overallWriteTimeout = nil
    }

    /// Each acknowledged chunk resets the per-chunk deadline; the overall cap
    /// keeps bounding the whole write.
    private func resetChunkDeadline(id: UUID) {
        writeTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.write.id == id else { return }
            self.resetTransport(reason: BLEError.writeTimedOut.localizedDescription,
                                writeError: BLEError.writeTimedOut)
        }
        writeTimeout = timeout
        schedule(Self.perChunkWriteTimeout, timeout)
    }

    private func resetTransport(reason: String?, writeError: Error = BLEError.disconnected,
                                cancelPeripheral: Bool = true, finalState: ConnectionState? = nil) {
        guard current != nil || pendingConnection != nil || connectionAttempt != nil else { return }
        let oldPeripheral = current
        connectionAttempt = nil
        pendingConnection = nil
        connectionTimeout?.cancel()
        connectionTimeout = nil
        cancelWriteTimeouts()
        streamCharacteristic = nil
        current = nil
        oldPeripheral?.delegate = nil
        if cancelPeripheral, let oldPeripheral, central.state == .poweredOn {
            // An identifier already retiring keeps its original wrapper; never
            // drop a pending cancellation by overwriting the map entry.
            if retiringPeripherals[oldPeripheral.identifier] == nil {
                retiringPeripherals[oldPeripheral.identifier] = oldPeripheral
                central.cancelPeripheralConnection(oldPeripheral)
            } else {
                oldPeripheral.releaseGATT()
            }
        }
        if !cancelPeripheral || central.state != .poweredOn { oldPeripheral?.releaseGATT() }
        state = finalState ?? .disconnected
        write.cancel(with: writeError)
        onDisconnect?(reason)
    }

    private func finishRetiring(_ peripheral: PM5BLEPeripheral) -> Bool {
        guard retiringPeripherals[peripheral.identifier] === peripheral else { return false }
        retiringPeripherals.removeValue(forKey: peripheral.identifier)
        peripheral.releaseGATT()
        startPendingConnection()
        return true
    }

    func centralManagerDidUpdateState(_ central: PM5BLEDriver) {
        guard central.state == .poweredOn else {
            let unavailable: ConnectionState
            switch central.state {
            case .poweredOff: unavailable = .bluetoothUnavailable("Bluetooth is switched off.")
            case .unauthorized: unavailable = .bluetoothUnavailable("Bluetooth permission denied in Settings.")
            case .unsupported: unavailable = .bluetoothUnavailable("Bluetooth LE isn't supported by this device.")
            default: unavailable = .bluetoothUnavailable("Bluetooth isn't available yet.")
            }
            // Publish exactly one terminal state; routing through .disconnected
            // first would double-publish and briefly misreport the reason.
            resetTransport(reason: "Bluetooth became unavailable", cancelPeripheral: false, finalState: unavailable)
            retiringPeripherals.values.forEach { $0.releaseGATT() }
            retiringPeripherals.removeAll()
            foundPeripherals.removeAll()
            devices = []
            return
        }
        if current == nil, pendingConnection == nil {
            state = .idle
            if wantsScan { scan() }
        }
    }

    func centralManager(_ central: PM5BLEDriver, didDiscover peripheral: PM5BLEPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard wantsScan, state == .scanning else { return }
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name ?? "Unknown BLE peripheral"
        let advertisedUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        // Don't show unrelated nearby BLE devices.
        guard name.localizedCaseInsensitiveContains("proxmark") ||
              advertisedUUIDs.contains(Self.serviceUUID) else { return }
        foundPeripherals[peripheral.identifier] = peripheral
        let item = NearbyDevice(id: peripheral.identifier, name: name, rssi: RSSI.intValue)
        var updatedDevices = devices.filter { $0.id != item.id }
        updatedDevices.append(item)
        updatedDevices.sort { $0.rssi > $1.rssi }
        // Discovery ownership is bounded independently of the current/pending/
        // retiring connections, which retain their identities until safe release.
        if updatedDevices.count > Self.maximumDiscoveries {
            let removed = updatedDevices.removeLast()
            foundPeripherals.removeValue(forKey: removed.id)
        }
        devices = updatedDevices
    }

    func centralManager(_ central: PM5BLEDriver, didConnect peripheral: PM5BLEPeripheral) {
        guard current === peripheral else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        guard state == .connecting else { return }
        state = .discovering
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: PM5BLEDriver, didFailToConnect peripheral: PM5BLEPeripheral, error: Error?) {
        if finishRetiring(peripheral) { return }
        guard current === peripheral, state == .connecting else { return }
        resetTransport(reason: error?.localizedDescription ?? "BLE connection failed", cancelPeripheral: false)
    }

    func centralManager(_ central: PM5BLEDriver, didDisconnectPeripheral peripheral: PM5BLEPeripheral,
                        error: Error?) {
        if finishRetiring(peripheral) { return }
        guard current === peripheral else { return }
        resetTransport(reason: error?.localizedDescription, cancelPeripheral: false)
    }

    func peripheral(_ peripheral: PM5BLEPeripheral, didDiscoverServices error: Error?) {
        guard current === peripheral, state == .discovering else { return }
        guard error == nil,
              let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            resetTransport(reason: error?.localizedDescription ?? "PM5 service AE86 not found")
            return
        }
        peripheral.discoverCharacteristics([Self.streamUUID], for: service)
    }

    func peripheral(_ peripheral: PM5BLEPeripheral, didDiscoverCharacteristicsFor service: PM5BLEService, error: Error?) {
        guard current === peripheral, state == .discovering, service.uuid == Self.serviceUUID,
              streamCharacteristic == nil else { return }
        guard error == nil,
              let characteristic = service.characteristics?.first(where: { $0.uuid == Self.streamUUID }) else {
            resetTransport(reason: error?.localizedDescription ?? "PM5 stream AE88 not found")
            return
        }
        guard characteristic.properties.contains(.notify),
              characteristic.properties.contains(.write) || characteristic.properties.contains(.writeWithoutResponse) else {
            resetTransport(reason: "PM5 stream AE88 lacks the required notify/write properties")
            return
        }
        streamCharacteristic = characteristic
        // Subscribing is where iOS shows the passkey prompt for a pairing-protected
        // characteristic, so this step gets a window sized for that human interaction.
        if let attempt = connectionAttempt {
            armConnectionDeadline(Self.subscriptionTimeout, attempt: attempt,
                                  reason: "PM5 Bluetooth subscription timed out. If iOS asked for a pairing passkey, enter it and connect again.")
        }
        peripheral.setNotifyValue(true, for: characteristic)
    }

    func peripheral(_ peripheral: PM5BLEPeripheral, didUpdateNotificationStateFor characteristic: PM5BLECharacteristic,
                    error: Error?) {
        guard current === peripheral, characteristic === streamCharacteristic,
              state == .discovering || state == .ready else { return }
        guard error == nil, characteristic.isNotifying else {
            resetTransport(reason: error?.localizedDescription ?? "Could not subscribe to PM5 notifications")
            return
        }
        guard state != .ready else { return }
        connectionTimeout?.cancel()
        connectionTimeout = nil
        state = .ready
        onReady?()
    }

    func peripheral(_ peripheral: PM5BLEPeripheral, didUpdateValueFor characteristic: PM5BLECharacteristic,
                    error: Error?) {
        guard current === peripheral, characteristic === streamCharacteristic, state == .ready else { return }
        if let error { resetTransport(reason: "PM5 BLE notification failed: \(error.localizedDescription)"); return }
        guard let value = characteristic.value else { return }
        onBytes?(value)
    }

    func peripheral(_ peripheral: PM5BLEPeripheral, didWriteValueFor characteristic: PM5BLECharacteristic,
                    error: Error?) {
        guard current === peripheral, characteristic === streamCharacteristic,
              state == .ready, writeMode == .withResponse, let id = write.id else { return }
        if let error {
            resetTransport(reason: "PM5 BLE write failed: \(error.localizedDescription)", writeError: error)
        } else if write.acknowledge(for: id) { resetChunkDeadline(id: id); writeNext() }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: PM5BLEPeripheral) {
        guard current === peripheral, state == .ready else { return }
        if writeMode == .withoutResponse { writeNext() }
    }

    func peripheral(_ peripheral: PM5BLEPeripheral, didModifyServices invalidatedServices: [PM5BLEService]) {
        guard current === peripheral,
              invalidatedServices.contains(where: { $0.uuid == Self.serviceUUID }) else { return }
        resetTransport(reason: "The PM5 Bluetooth service changed. Reconnect to discover it again.")
    }

    enum BLEError: Error, LocalizedError {
        case notReady, busy, noWriteCharacteristic, disconnected, writeTimedOut
        var errorDescription: String? {
            switch self {
            case .notReady: return "Connect to the Proxmark5 first."
            case .busy: return "A BLE write is already in progress."
            case .noWriteCharacteristic: return "The PM5 does not expose a writable AE88 characteristic."
            case .disconnected: return "The Proxmark5 disconnected."
            case .writeTimedOut: return "The PM5 BLE write timed out. Reconnect before retrying."
            }
        }
    }
}

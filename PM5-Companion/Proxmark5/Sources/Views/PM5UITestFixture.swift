#if DEBUG
import Foundation

/// Opt-in UI automation uses real storage and view-model code in a unique sandbox.
/// Inert transports prevent fixture launches from touching nearby PM5 hardware.
@MainActor
enum PM5UITestFixture {
    static func makeViewModel() -> PM5ViewModel? {
        let process = ProcessInfo.processInfo
        guard process.arguments.contains("--pm5-ui-testing"),
              let fixture = process.environment["PM5_UI_FIXTURE"],
              ["damaged-vault", "damaged-journal", "session"].contains(fixture) else { return nil }
        let temporary = FileManager.default.temporaryDirectory
        // Previous runs can accumulate fixture sandboxes; clear them first.
        if let stale = try? FileManager.default.contentsOfDirectory(
            at: temporary, includingPropertiesForKeys: nil).filter({ $0.lastPathComponent.hasPrefix("PM5UITests-") }) {
            stale.forEach { try? FileManager.default.removeItem(at: $0) }
        }
        let directory = temporary.appendingPathComponent("PM5UITests-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if fixture != "session" {
                let damaged = directory.appendingPathComponent(fixture == "damaged-vault" ? "saved-tags.json" : "pm5-recovery.json")
                try Data("deliberately invalid JSON for UI recovery test".utf8).write(to: damaged)
            } else {
                let dumps = ["Morning", "Afternoon"].enumerated().map { index, name in
                    SavedDump(name: name, family: "Type 2", uid: "04112233445566",
                              bytes: Data((0..<160).map { UInt8($0 + index) }))
                }
                try JSONEncoder().encode(dumps).write(to: directory.appendingPathComponent("pm5-dumps.json"))
            }
        } catch { fatalError("Unable to seed isolated UI fixture: \(error)") }
        let vault = PM5VaultStorage(tagLocation: { directory.appendingPathComponent("saved-tags.json") },
                                   dumpLocation: { directory.appendingPathComponent("pm5-dumps.json") })
        let defaults = UserDefaults(suiteName: "PM5UITests-" + UUID().uuidString)!
        if process.environment["PM5_UI_LOCKED"] == "1" { defaults.set(true, forKey: "PM5AppLockEnabled") }
        let otherCard = PM5OtherCard.Family.allCases.first { $0.name == process.environment["PM5_UI_OTHER_CARD"] }
        return PM5ViewModel(ble: FixtureBLE(simulatesSession: fixture == "session",
                                           dropsOnStop: process.environment["PM5_UI_DROP_ON_STOP"] == "1",
                                           reportsBWM: process.environment["PM5_UI_BWM"] == "1", otherCard: otherCard),
                            wifi: FixtureWiFi(), vault: vault, defaults: defaults)
    }
}

@MainActor
private final class FixtureBLE: PM5BLETransport {
    private let simulatesSession: Bool
    private let dropsOnStop: Bool
    private let reportsBWM: Bool
    private let otherCard: PM5OtherCard.Family?
    private let deviceID = UUID(uuidString: "00000000-0000-0000-0000-000000000005")!
    private var connected = false
    private var emulatorCleared = false
    init(simulatesSession: Bool, dropsOnStop: Bool, reportsBWM: Bool, otherCard: PM5OtherCard.Family?) {
        self.simulatesSession = simulatesSession
        self.dropsOnStop = dropsOnStop
        self.reportsBWM = reportsBWM
        self.otherCard = otherCard
    }
    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)?
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func scan() {
        guard simulatesSession else { return }
        onStateChange?(.scanning)
        onDevicesChange?([.init(id: deviceID, name: "UI Test PM5", rssi: -30)])
    }
    func stopScan() { onStateChange?(.idle) }
    func connect(to id: UUID) {
        guard simulatesSession, id == deviceID else { return }
        onStateChange?(.connecting)
        connected = true
        onStateChange?(.ready)
        onReady?()
    }
    func disconnect() {
        connected = false
        onStateChange?(.idle)
        onDisconnect?(nil)
    }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        guard simulatesSession, connected, let command = PM5Wire.word16(data, at: 6) else {
            completion(.failure(CocoaError(.featureUnsupported)))
            return
        }
        completion(.success(()))
        if dropsOnStop && command == PM5Command.breakLoop { disconnect(); return }
        let payload: Data
        var status: UInt8 = 0
        switch command {
        case PM5Wire.Command.ping: payload = Data(data.dropFirst(8).dropLast(2))
        case PM5Wire.Command.version:
            let text = Data("Bootrom.... test-gc1dc5df9e\nOS......... test-gc1dc5df9e-suspect\n  Usercode... 0x0000817E\n".utf8)
            payload = Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(UInt32(text.count))) + text
        case PM5Command.capabilities:
            payload = Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xff, 0xbf, 0x3c, 0xe0, 0x0f, 0, 0x20, reportsBWM ? 2 : 0])
        case PM5Command.battery:
            payload = Data([1, 1, 87, 0, 0xD0, 0x0F, 0x9C, 0xFF, 0x90, 1, 0xD0, 1, 0xF4, 1, 0xFA, 0, 0, 0, 94])
        case PM5BWMFirmware.command: payload = Data("V10\0".utf8)
        case PM5AntennaSweep.command:
            let fields: [UInt32] = [23_270, 22_850, 22_850, 39_660, 22_570, 97, 95]
            let curve = (0..<256).map { UInt8(max(0, 44 - abs($0 - 97))) }
            payload = Data(fields.flatMap(PM5Wire.le32) + curve)
        case 0x0401, 0x0402:
            payload = data[8] == 2 ? Data(PM5Wire.le32(12_560)) : Data()
        case PM5EmulatorImage.memset:
            emulatorCleared = data[12] == 1 && data.dropFirst(13).dropLast(2).allSatisfy { $0 == 0 }
            payload = Data()
        case PM5EmulatorImage.memget:
            payload = Data(repeating: emulatorCleared ? 0 : 1, count: Int(data[10]) * Int(data[11]))
        case PM5TypeA.reader:
            if otherCard != nil { payload = Data(count: 4); break }
            var card = [UInt8](repeating: 0, count: 271)
            card[0...6] = [0x04, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66]
            card[10] = 7
            card[11] = 0x44
            payload = Data(PM5Wire.le16(271) + [2, 0] + card)
        case PM5Command.hf15Command:
            if otherCard != nil || data[12] == 0x2B { status = 0xFC; payload = Data() }
            else { payload = Data([0, 1, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0xE0, 0xEE, 0x28]) }
        case PM5BWMAutoOff.command: payload = Data([1, 0x2C, 0x01, 0, 0, 0, 0, 0, 0, 1, 2, 0, 0, 1, 1])
        case PM5PowerSave.command, PM5BWMPowerSave.command: payload = Data([1])
        case PM5BWMWiFiSleep.command: payload = Data([1, 0xFF])
        case PM5BWMCharge.command: payload = Data()
        case PM5Command.bleSecurity:
            // bwm_ble_status_t: factory passkey, bonding off, name NUL-padded to 16.
            let name = Array("Proxmark5".utf8)
            payload = Data([1, 2, 0] + Array("123456".utf8) + [9, 9, 2, 0, 0x11, 0x22, 0x33, 0x44]
                           + name + [UInt8](repeating: 0, count: 16 - name.count + 57))
        case PM5Command.lfEM410xWatch, PM5LFFormat.hid.command, PM5LFFormat.awid.command, PM5LFFormat.ioProx.command,
             PM5Command.hf14aSniff, PM5Command.hf14aSimulate,
             PM5Command.breakLoop, PM5Command.hfDropField: return
        case PM5OtherCard.Family.typeB.command, PM5OtherCard.Family.felica.command, PM5OtherCard.Family.iclass.command:
            if let otherCard, otherCard.command == command, otherCard.payload.elementsEqual(data.dropFirst(8).dropLast(2)) {
                payload = otherCardPayload(otherCard)
            } else {
                status = 0xFC
                payload = Data()
            }
        default: payload = Data()
        }
        onBytes?(Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
            + [status, 0] + PM5Wire.le16(command)) + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC)))
    }

    private func otherCardPayload(_ family: PM5OtherCard.Family) -> Data {
        switch family {
        case .typeB: return Data([1, 2, 3, 4]) + Data(count: 6) + [4] + Data(count: 9)
        case .srx: return Data([8, 7, 6, 5, 4, 3, 2, 0xD0]) + Data(count: 2) + [8] + Data(count: 9)
        case .felica: return Data([1, 0x2E, 3, 4, 5, 6, 7, 8]) + Data(count: 26)
        case .iclass: return Data([1, 9, 8, 7, 6, 0xF9, 0xFF, 0x12, 0xE0]) + Data(count: 40)
        }
    }
}

@MainActor
private final class FixtureWiFi: PM5WiFiTransporting {
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func connect(to target: PM5NetworkTarget) {}
    func disconnect(notify: Bool) {}
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        completion(.failure(CocoaError(.featureUnsupported)))
    }
}
#endif

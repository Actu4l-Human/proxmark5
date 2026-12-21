import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5DeviceDashboardTests: XCTestCase {
    private let wifiDevice = PM5DeviceContext(transport: "Wi-Fi", endpoint: "192.168.42.71:18888")
    private let bleDevice = PM5DeviceContext(transport: "Bluetooth", endpoint: "37A304C5-7719-4CE1-8E0A-D5992175D119")

    func testHistorySurvivesRelaunchWithoutLeakingOrMergingEndpoints() async throws {
        let (defaults, suite) = try isolatedDefaults()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let dashboard = PM5DeviceDashboard(defaults: defaults, now: { now })
        dashboard.recordBattery(try battery(charge: 70), device: wifiDevice)
        dashboard.recordBattery(try battery(charge: 23), device: bleDevice)
        dashboard.recordUpdate("BWM", version: "V10", outcome: "Reported version matches", device: wifiDevice)
        dashboard.recordUpdate("PM5 OS", version: "build-gc1dc5df9e", outcome: "Interrupted", device: bleDevice)
        // An outcome-specific network error must not become a saved receipt.
        dashboard.recordUpdate("BWM", version: "V9", outcome: "Timeout at \(wifiDevice.endpoint)", device: wifiDevice)
        // A rejected label is omitted without losing a genuine outcome.
        dashboard.recordUpdate("BWM", version: wifiDevice.endpoint, outcome: "Interrupted", device: wifiDevice)

        let relaunched = PM5DeviceDashboard(defaults: defaults, now: { now })
        XCTAssertEqual(relaunched.batteryHistory(for: wifiDevice).map(\.chargePercent), [70])
        XCTAssertEqual(relaunched.batteryHistory(for: bleDevice).map(\.chargePercent), [23])
        let receipts = relaunched.updateHistory(for: wifiDevice)
        XCTAssertEqual(receipts.map(\.outcome), ["Interrupted", "Reported version matches"])
        XCTAssertEqual(receipts.map(\.version), [nil, "V10"])
        XCTAssertEqual(relaunched.updateHistory(for: bleDevice).map(\.outcome), ["Interrupted"])
        let domain = defaults.persistentDomain(forName: suite) ?? [:]
        let contents = try PropertyListSerialization.data(fromPropertyList: domain, format: .binary, options: 0)
        XCTAssertNil(contents.range(of: Data(wifiDevice.endpoint.utf8)))
        XCTAssertNil(contents.range(of: Data(bleDevice.endpoint.utf8)))
    }

    func testRepeatedVersionMismatchesDoNotBuryOtherUpdateReceipts() async throws {
        let (defaults, _) = try isolatedDefaults()
        let dashboard = PM5DeviceDashboard(defaults: defaults)
        dashboard.recordUpdate("BWM", version: "V10", outcome: "Acknowledged", device: wifiDevice)
        dashboard.recordUpdate("BWM", version: "V10", outcome: "Reported version differs", device: wifiDevice)
        dashboard.recordUpdate("PM5 OS", version: "build-gc1dc5df9e", outcome: "Interrupted", device: wifiDevice)
        dashboard.recordUpdate("BWM", version: "V10", outcome: "Reported version differs", device: wifiDevice)
        dashboard.recordUpdate("BWM", version: "V10", outcome: "Reported version matches", device: wifiDevice)
        XCTAssertEqual(dashboard.updateHistory(for: wifiDevice).map(\.outcome),
                       ["Reported version matches", "Interrupted", "Reported version differs", "Acknowledged"])
    }

    func testClearingConnectionHistoryLeavesOtherConnectionsIntact() async throws {
        let (defaults, _) = try isolatedDefaults()
        let dashboard = PM5DeviceDashboard(defaults: defaults)
        dashboard.recordBattery(try battery(charge: 70), device: wifiDevice)
        dashboard.recordBattery(try battery(charge: 40), device: bleDevice)
        dashboard.recordUpdate("BWM", version: "V10", outcome: "Acknowledged", device: wifiDevice)
        dashboard.clearHistory(for: wifiDevice)
        let relaunched = PM5DeviceDashboard(defaults: defaults)
        XCTAssertTrue(relaunched.batteryHistory(for: wifiDevice).isEmpty)
        XCTAssertTrue(relaunched.updateHistory(for: wifiDevice).isEmpty)
        XCTAssertEqual(relaunched.batteryHistory(for: bleDevice).map(\.chargePercent), [40])
    }

    func testRepeatedReadsAreThrottledAndBadGaugeNeverEntersChart() async throws {
        let (defaults, _) = try isolatedDefaults()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let dashboard = PM5DeviceDashboard(defaults: defaults, now: { now })
        dashboard.recordBattery(try battery(charge: 70), device: wifiDevice)
        now += 15
        dashboard.recordBattery(try battery(charge: 69), device: wifiDevice)
        now += 300
        dashboard.recordBattery(try battery(gaugeOK: false, charge: 0), device: wifiDevice)
        dashboard.recordBattery(try battery(charge: 110), device: wifiDevice)
        dashboard.recordBattery(try battery(charge: 66), device: wifiDevice)
        XCTAssertEqual(dashboard.batteryHistory(for: wifiDevice).map(\.chargePercent), [70, 66])
    }

    func testBoundedHistoryKeepsRecentSamplesAndReceipts() async throws {
        let (defaults, _) = try isolatedDefaults()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let dashboard = PM5DeviceDashboard(defaults: defaults, now: { now })
        for index in 0...100 {
            dashboard.recordBattery(try battery(charge: UInt16(index)), device: wifiDevice)
            dashboard.recordUpdate("BWM", version: "V\(index)", outcome: "Acknowledged", device: wifiDevice)
            now += 300
        }
        let relaunched = PM5DeviceDashboard(defaults: defaults, now: { now })
        XCTAssertEqual(relaunched.batteryHistory(for: wifiDevice).map(\.chargePercent), Array(5...100))
        let receipts = relaunched.updateHistory(for: wifiDevice)
        XCTAssertEqual(receipts.count, 32)
        XCTAssertEqual(receipts.first?.version, "V100")
        XCTAssertEqual(receipts.last?.version, "V69")
        now += 31 * 86_400
        XCTAssertTrue(relaunched.batteryHistory(for: wifiDevice).isEmpty)
        XCTAssertTrue(relaunched.updateHistory(for: wifiDevice).isEmpty)
    }

    func testNewEndpointsEvictLeastRecentHistory() async throws {
        let (defaults, _) = try isolatedDefaults()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let dashboard = PM5DeviceDashboard(defaults: defaults, now: { now })
        let endpoints = (1...9).map { PM5DeviceContext(transport: "Wi-Fi", endpoint: "192.168.42.\($0):18888") }
        for device in endpoints {
            dashboard.recordBattery(try battery(), device: device)
            now += 1
        }
        let relaunched = PM5DeviceDashboard(defaults: defaults, now: { now })
        XCTAssertTrue(relaunched.batteryHistory(for: endpoints[0]).isEmpty)
        XCTAssertEqual(relaunched.batteryHistory(for: endpoints[1]).map(\.chargePercent), [70])
        XCTAssertEqual(relaunched.batteryHistory(for: endpoints[8]).map(\.chargePercent), [70])
    }

    func testHealthHistoryRetainsSignedCurrentAndOmitsInconsistentCapacity() async throws {
        let (defaults, _) = try isolatedDefaults()
        var now = Date()
        let dashboard = PM5DeviceDashboard(defaults: defaults, now: { now })
        dashboard.recordBattery(try battery(), device: wifiDevice)
        now += 301
        dashboard.recordBattery(try battery(current: 30, full: 800, charging: 1), device: wifiDevice)
        let readings = PM5DeviceDashboard(defaults: defaults, now: { now }).batteryHistory(for: wifiDevice)
        XCTAssertEqual(readings.map(\.currentMilliamps), [-200, 30])
        XCTAssertEqual(readings.map(\.temperatureCelsius), [24, 24])
        XCTAssertEqual(readings.map(\.healthPercent), [90, nil])
    }

    func testCapacityHealthRequiresConsistentGaugeData() async throws {
        XCTAssertEqual(PM5BatteryAnalytics.capacityHealthPercent(try battery()), 90)
        XCTAssertNil(PM5BatteryAnalytics.capacityHealthPercent(try battery(gaugeOK: false)))
        XCTAssertNil(PM5BatteryAnalytics.capacityHealthPercent(try battery(full: 800)))
        XCTAssertNil(PM5BatteryAnalytics.capacityHealthPercent(try battery(full: 0)))
    }

    func testRuntimeUsesDischargeCurrentAndRejectsUnreliableInputs() async throws {
        XCTAssertEqual(PM5BatteryAnalytics.remainingMinutes(try battery()), 150)
        XCTAssertNil(PM5BatteryAnalytics.remainingMinutes(try battery(present: false)))
        XCTAssertNil(PM5BatteryAnalytics.remainingMinutes(try battery(gaugeOK: false)))
        XCTAssertNil(PM5BatteryAnalytics.remainingMinutes(try battery(charge: 0)))
        XCTAssertNil(PM5BatteryAnalytics.remainingMinutes(try battery(current: 150)))
        XCTAssertNil(PM5BatteryAnalytics.remainingMinutes(try battery(current: 0)))
        XCTAssertNil(PM5BatteryAnalytics.remainingMinutes(try battery(current: -1)))
        XCTAssertNil(PM5BatteryAnalytics.remainingMinutes(try battery(remaining: 901)))
        XCTAssertNil(PM5BatteryAnalytics.remainingMinutes(try battery(remaining: 0)))
        XCTAssertNil(PM5BatteryAnalytics.remainingMinutes(try battery(chargerFault: 2)))
        for state: UInt8 in [1, 2, 3, 255] {
            XCTAssertNil(PM5BatteryAnalytics.remainingMinutes(try battery(charging: state)))
        }
    }

    func testFirmwareReportsCompareOnlyExactReviewedValues() async {
        let text = """
         [ ARM ]
          Bootrom.... build-gc1dc5df9e-suspect
          OS......... build-g85287c5ae-suspect
         [ \u{001B}[33mFPGA\u{001B}[0m ]
          Usercode... 0x0000817E
        """
        let firmware = PM5DeviceFirmware(versionText: text, bwmVersion: "V10")
        XCTAssertEqual(firmware.osVersion, "build-g85287c5ae-suspect")
        XCTAssertEqual(firmware.bootrom, "build-gc1dc5df9e-suspect")
        XCTAssertEqual(firmware.fpgaUsercode, 0x0000817E)
        XCTAssertEqual(firmware.fpgaComparison, .matches)
        XCTAssertEqual(firmware.bwmComparison, .matches)
        XCTAssertEqual(firmware.osReview, .listed)
        XCTAssertEqual(firmware.bootromReview, .listed)
        let older = PM5DeviceFirmware(versionText: "OS.... build-gc1dc5df9e-unclean\nUsercode... 0x0000817D",
                                      bwmVersion: "V100")
        XCTAssertEqual(older.osReview, .notListed)
        XCTAssertEqual(older.bootromReview, .unreported)
        XCTAssertEqual(older.fpgaComparison, .differs)
        XCTAssertEqual(older.bwmComparison, .differs)
    }

    func testAmbiguousOrMalformedFPGALineIsNotAReportedVersion() async {
        for text in ["Usercode... unknown", "Usercode... 0x817E", "Usercode... 0x0000817Ezzz",
                     "Usercode... 0x0000817E\nUsercode... 0x0000817E"] {
            let firmware = PM5DeviceFirmware(versionText: text, bwmVersion: nil)
            XCTAssertNil(firmware.fpgaUsercode, text)
            XCTAssertEqual(firmware.fpgaComparison, .unreported)
            XCTAssertEqual(firmware.bwmComparison, .unreported)
        }
    }

    func testRefreshUsesOnlyReadCommandsAndKeepsAnObservedBatteryHistory() async throws {
        let (model, wifi) = try await connect()
        let start = wifi.commands.count
        model.refreshDeviceHealth()
        await model.waitForDeviceOperation()
        let report = try XCTUnwrap(model.dashboard.health)
        XCTAssertEqual(report.capabilitiesCheck, .matches(version: 13))
        XCTAssertTrue(report.completed)
        XCTAssertGreaterThanOrEqual(report.roundTripMilliseconds, 0)
        XCTAssertEqual(model.firmwareUpdate.runningVersion, "V10")
        XCTAssertEqual(wifi.commands.dropFirst(start).map(\.command),
                       [PM5Wire.Command.ping, PM5Command.capabilities, PM5Wire.Command.version,
                        PM5Command.battery, PM5BWMFirmware.command])
        XCTAssertEqual(wifi.commands.last?.payload, Data([PM5BWMFirmware.version]))
        XCTAssertFalse(model.dashboard.requiresReconnect)
        wifi.disconnect(notify: true)
        XCTAssertNil(model.dashboard.health)
        XCTAssertEqual(model.dashboard.batteryHistory(for: wifiDevice).map(\.chargePercent), [70])
    }

    func testCapabilityDriftDoesNotRewriteActiveCapabilitiesOrProbeFurther() async throws {
        let (model, wifi) = try await connect()
        let original = try XCTUnwrap(model.capabilities)
        XCTAssertTrue(model.canUseRF)
        wifi.capabilityPayload[17] = 0 // BWM bit changed without a new validated session.
        let start = wifi.commands.count
        model.refreshDeviceHealth()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.dashboard.health?.capabilitiesCheck, .changed)
        XCTAssertTrue(model.dashboard.requiresReconnect)
        XCTAssertFalse(model.canUseRF)
        XCTAssertEqual(model.antennaRGBBlocker, PM5DeviceHealth.reconnectMessage)
        XCTAssertEqual(model.capabilities, original)
        XCTAssertEqual(wifi.commands.dropFirst(start).map(\.command), [PM5Wire.Command.ping, PM5Command.capabilities])
        wifi.disconnect(notify: true)
        XCTAssertFalse(model.dashboard.requiresReconnect)
        XCTAssertNil(model.dashboard.health)
    }

    func testMalformedCapabilitiesRequireReconnect() async throws {
        let (model, wifi) = try await connect()
        wifi.capabilityPayload.removeLast()
        model.refreshDeviceHealth()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.dashboard.health?.capabilitiesCheck, .unavailable)
        XCTAssertTrue(model.dashboard.requiresReconnect)
        XCTAssertFalse(model.canUseRF)
    }

    func testRejectedBWMReadLeavesPartialReportWithoutALiveComparison() async throws {
        let (model, wifi) = try await connect()
        model.refreshDeviceHealth()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.deviceFirmware.bwmComparison, .matches)
        wifi.bwmStatus = -6
        model.refreshDeviceHealth()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.dashboard.health?.capabilitiesCheck, .matches(version: 13))
        XCTAssertEqual(model.dashboard.health?.completed, false)
        XCTAssertEqual(model.deviceFirmware.bwmComparison, .unreported)
        XCTAssertFalse(model.dashboard.requiresReconnect)
    }

    func testBWMCommandsAreSkippedWhenNotAdvertised() async throws {
        let (model, wifi) = try await connect(hasBWM: false)
        let start = wifi.commands.count
        model.refreshDeviceHealth()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.dashboard.health?.capabilitiesCheck, .matches(version: 13))
        XCTAssertEqual(wifi.commands.dropFirst(start).map(\.command),
                       [PM5Wire.Command.ping, PM5Command.capabilities, PM5Wire.Command.version])
    }

    private func connect(hasBWM: Bool = true) async throws -> (PM5ViewModel, DashboardWiFi) {
        let (defaults, _) = try isolatedDefaults()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let wifi = DashboardWiFi()
        if !hasBWM { wifi.capabilityPayload[17] = 0 }
        let model = PM5ViewModel(ble: DashboardBLE(), wifi: wifi,
            vault: PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                   dumpLocation: { root.appendingPathComponent("dumps.json") }),
            defaults: defaults)
        await model.waitForVaultOperations()
        model.selectTransport(.wifi)
        model.connectWiFi(host: "192.168.42.71", port: "18888")
        await model.waitForDeviceOperation()
        XCTAssertNil(model.errorText)
        return (model, wifi)
    }

    private func isolatedDefaults() throws -> (UserDefaults, String) {
        let suite = "PM5DeviceDashboardTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return (defaults, suite)
    }

    private func battery(present: Bool = true, gaugeOK: Bool = true, charge: UInt16 = 70,
                         current: Int16 = -200, remaining: UInt16 = 500, full: UInt16 = 900,
                         chargerFault: UInt8 = 0, charging: UInt8 = 0) throws -> PM5Battery {
        try PM5Battery(reply: PM5Reply(command: PM5Command.battery, status: 0, reason: 0,
               payload: dashboardBatteryPayload(present: present, gaugeOK: gaugeOK, charge: charge,
                                                current: current, remaining: remaining, full: full,
                                                chargerFault: chargerFault, charging: charging)))
    }
}

private func dashboardBatteryPayload(present: Bool = true, gaugeOK: Bool = true, charge: UInt16 = 70,
                                     current: Int16 = -200, remaining: UInt16 = 500, full: UInt16 = 900,
                                     chargerFault: UInt8 = 0, charging: UInt8 = 0) -> Data {
    let words: [UInt16] = [charge, 4000, UInt16(bitPattern: current), remaining, full, 1000, 240]
    let flags: [UInt8] = [present ? 1 : 0, gaugeOK ? 1 : 0]
    return Data(flags + words.flatMap(PM5Wire.le16) + [chargerFault, charging, 90])
}

@MainActor
private final class DashboardWiFi: PM5WiFiTransporting {
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    var commands: [(command: UInt16, payload: Data)] = []
    var bwmStatus: Int8 = 0
    var capabilityPayload = Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xff, 0xbf, 0x3c, 0xe0, 0x0f, 0, 0x20, 2])

    func connect(to target: PM5NetworkTarget) { onReady?() }
    func disconnect(notify: Bool) { if notify { onDisconnect?(nil) } }

    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        guard let command = PM5Wire.word16(data, at: 6) else {
            completion(.failure(CocoaError(.featureUnsupported)))
            return
        }
        let body = Data(data.dropFirst(8).dropLast(2))
        commands.append((command, body))
        let payload: Data
        var status: Int8 = 0
        switch command {
        case PM5Wire.Command.ping: payload = body
        case PM5Command.capabilities: payload = capabilityPayload
        case PM5Wire.Command.version:
            let text = Data("""
                Bootrom.... build-gc1dc5df9e-suspect
                OS.... build-gc1dc5df9e-suspect
                Usercode... 0x0000817E
                """.utf8)
            payload = Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(UInt32(text.count))) + text
        case PM5Command.battery: payload = dashboardBatteryPayload()
        case PM5BWMFirmware.command where body == Data([PM5BWMFirmware.version]):
            status = bwmStatus
            payload = status == 0 ? Data("V10\0".utf8) : Data()
        case 0x011A: payload = Data()
        default:
            completion(.failure(CocoaError(.featureUnsupported)))
            return
        }
        let reply = Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
                         + [UInt8(bitPattern: status), 0] + PM5Wire.le16(command))
            + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC))
        completion(.success(()))
        onBytes?(reply)
    }
}

@MainActor
private final class DashboardBLE: PM5BLETransport {
    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)?
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func scan() {}
    func stopScan() {}
    func connect(to id: UUID) {}
    func disconnect() {}
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        completion(.failure(CocoaError(.featureUnsupported)))
    }
}

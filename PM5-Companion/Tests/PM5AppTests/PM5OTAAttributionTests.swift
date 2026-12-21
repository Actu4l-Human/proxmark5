import Foundation
import CryptoKit
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5OTAAttributionTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    func testSessionStatusExplainsFirmwareUploadWithoutOfferingRFStop() async throws {
        let path = directory.appendingPathComponent("pm5-recovery.json")
        let journal = PM5RecoveryJournal(location: { path })
        _ = try await journal.load()
        _ = try await journal.requireRFRecovery(.init(transport: "Bluetooth", endpoint: UUID().uuidString))
        let (model, wifi) = await makeModel()
        _ = try await select("A", model: model)
        let observed = expectation(description: "Firmware upload status observed")
        wifi.onCommand = { command, body in
            guard command == PM5BWMFirmware.command, body.first == PM5BWMFirmware.begin else { return }
            XCTAssertEqual(model.sessionStatus.connection, "Wi-Fi · Connected")
            XCTAssertEqual(model.sessionStatus.title, "Updating BWM firmware")
            XCTAssertEqual(model.sessionStatus.stop, .hidden)
            XCTAssertNotNil(model.sessionStatus.warning)
            observed.fulfill()
        }
        model.updateBWMFirmware()
        await model.waitForDeviceOperation()
        await fulfillment(of: [observed], timeout: 2)
        wifi.onCommand = nil
        XCTAssertEqual(model.sessionStatus.connection, "Wi-Fi · Disconnected")
    }

    func testSelectingAnotherImageCannotChangeTheUploadedImageBeingVerified() async throws {
        let (model, wifi) = await makeModel()
        let bytes = try await select("A", model: model)
        let transfer = observeTransfer(on: wifi)
        model.updateBWMFirmware()
        await model.waitForDeviceOperation()
        XCTAssertEqual(transfer(), ["begin", "write", "end", "reset"])
        XCTAssertEqual(model.firmwareUpdate.uploadPhase, .acknowledged)
        XCTAssertFalse(model.isConnected)
        let record = try XCTUnwrap(model.firmwareUpdate.verificationRecord)
        XCTAssertEqual(record.filename, "A.bin")
        XCTAssertEqual(record.imageVersion, "A")
        XCTAssertEqual(record.imageSHA256, SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(record.device.transport.lowercased(), "wi-fi")
        XCTAssertTrue(record.device.endpoint.contains("192.168.1.20"))
        await connect(model)
        _ = try await select("B", model: model)
        wifi.version = "A"
        model.readBWMVersion()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.firmwareUpdate.verificationRecord?.filename, "A.bin")
        XCTAssertEqual(model.firmwareUpdate.verificationRecord?.imageSHA256, record.imageSHA256)
        XCTAssertEqual(model.firmwareUpdate.verificationStatus, .reportedVersionMatches)
        XCTAssertFalse(model.firmwareUpdate.awaitingVerification)
        XCTAssertTrue(model.firmwareUpdate.message.contains("A"))
        XCTAssertFalse(model.firmwareUpdate.message.contains("B.bin"))
    }

    func testSameVersionOnAnotherEndpointDoesNotVerifyTheUpload() async throws {
        let (model, wifi) = await makeModel()
        _ = try await select("A", model: model)
        model.updateBWMFirmware()
        await model.waitForDeviceOperation()
        await connect(model, host: "192.168.1.21")
        wifi.version = "A"
        model.readBWMVersion()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.firmwareUpdate.verificationStatus, .differentDevice)
        XCTAssertTrue(model.firmwareUpdate.awaitingVerification)
        XCTAssertEqual(model.firmwareUpdate.verificationRecord?.filename, "A.bin")
    }

    func testDifferentVersionOnOriginalEndpointPreservesUploadRecord() async throws {
        let (model, wifi) = await makeModel()
        _ = try await select("A", model: model)
        model.updateBWMFirmware()
        await model.waitForDeviceOperation()
        await connect(model)
        wifi.version = "old"
        model.readBWMVersion()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.firmwareUpdate.verificationStatus, .versionMismatch)
        XCTAssertTrue(model.firmwareUpdate.awaitingVerification)
        XCTAssertEqual(model.firmwareUpdate.verificationRecord?.imageVersion, "A")
    }

    func testAutomaticReconnectReadsVersionButNeverRetriesAnUpload() async throws {
        let (model, wifi) = await makeModel()
        model.autoReconnectEnabled = true
        _ = try await select("A", model: model)
        let transfer = observeTransfer(on: wifi)
        wifi.version = "A"
        model.updateBWMFirmware()
        await model.waitForDeviceOperation()
        await model.waitForAutomaticReconnect()
        await model.waitForDeviceOperation()
        XCTAssertEqual(transfer(), ["begin", "write", "end", "reset"])
        XCTAssertTrue(model.isConnected)
        XCTAssertEqual(model.firmwareUpdate.verificationStatus, .reportedVersionMatches)
        XCTAssertFalse(model.firmwareUpdate.awaitingVerification)
        let device = try XCTUnwrap(model.connectedDeviceContext)
        XCTAssertEqual(model.dashboard.updateHistory(for: device).map(\.result), [.versionMatches, .acknowledged])
    }

    func testHealthRefreshAfterAnotherUpdateDoesNotReopenConfirmedUpload() async throws {
        let (model, wifi) = await makeModel()
        try await select("A", model: model)
        model.updateBWMFirmware()
        await model.waitForDeviceOperation()
        await connect(model)
        wifi.version = "A"
        model.readBWMVersion()
        await model.waitForDeviceOperation()
        let device = try XCTUnwrap(model.connectedDeviceContext)
        XCTAssertFalse(model.firmwareUpdate.awaitingVerification)

        wifi.version = "B"
        model.refreshDeviceHealth()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.firmwareUpdate.runningVersion, "B")
        XCTAssertEqual(model.firmwareUpdate.verificationStatus, .reportedVersionMatches)
        XCTAssertEqual(model.dashboard.updateHistory(for: device).map(\.result), [.versionMatches, .acknowledged])
        let (restored, _) = await makeModel()
        XCTAssertEqual(restored.firmwareUpdate.verificationRecord?.imageVersion, "A")
        XCTAssertFalse(restored.firmwareUpdate.awaitingVerification)
    }

    func testLostFinalAcknowledgementKeepsOriginalUploadPending() async throws {
        let (model, wifi) = await makeModel()
        _ = try await select("A", model: model)
        wifi.endBehavior = .disconnect
        model.autoReconnectEnabled = true
        let transfer = observeTransfer(on: wifi)
        model.updateBWMFirmware()
        await model.waitForDeviceOperation()
        await model.waitForAutomaticReconnect()
        XCTAssertFalse(model.isConnected, "An unconfirmed END requires manual restart and inspection")
        XCTAssertEqual(transfer(), ["begin", "write", "end"])
        XCTAssertEqual(model.firmwareUpdate.uploadPhase, .finalizing)
        XCTAssertEqual(model.firmwareUpdate.verificationStatus, .awaitingVersion)
        XCTAssertEqual(model.firmwareUpdate.verificationRecord?.filename, "A.bin")
        XCTAssertTrue(model.firmwareUpdate.awaitingVerification)
        wifi.version = "A"
        await connect(model)
        model.refreshDeviceHealth()
        await model.waitForDeviceOperation()
        let device = try XCTUnwrap(model.connectedDeviceContext)
        XCTAssertEqual(model.firmwareUpdate.runningVersion, "A")
        XCTAssertTrue(model.firmwareUpdate.awaitingVerification)
        XCTAssertEqual(model.dashboard.updateHistory(for: device).map(\.result), [.finalizationUnconfirmed])
    }

    func testConfirmationRechecksTheCurrentlyConnectedFirmwareBeforeBeginning() async throws {
        let (model, wifi) = await makeModel()
        try await select("A", model: model)
        wifi.disconnect(notify: true)
        wifi.osLabel = "unreviewed"
        await connect(model)
        let transfer = observeTransfer(on: wifi)
        model.updateBWMFirmware()
        await model.waitForDeviceOperation()
        XCTAssertTrue(transfer().isEmpty)
        XCTAssertNil(model.firmwareUpdate.verificationRecord)
        XCTAssertTrue(model.errorText?.contains("reviewed") == true)
    }

    func testExplicitFinalRejectionDoesNotCreatePendingUpload() async throws {
        let (model, wifi) = await makeModel()
        _ = try await select("A", model: model)
        wifi.endBehavior = .reject
        model.updateBWMFirmware()
        await model.waitForDeviceOperation()
        XCTAssertNil(model.firmwareUpdate.verificationRecord)
        XCTAssertEqual(model.firmwareUpdate.verificationStatus, .none)
        XCTAssertFalse(model.firmwareUpdate.awaitingVerification)
    }

    func testRejectedReplacementUploadRestoresEarlierPendingRecord() async throws {
        let (model, wifi) = await makeModel()
        _ = try await select("A", model: model)
        model.updateBWMFirmware()
        await model.waitForDeviceOperation()
        await connect(model)
        _ = try await select("B", model: model)
        wifi.endBehavior = .reject
        model.updateBWMFirmware()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.firmwareUpdate.verificationRecord?.filename, "A.bin")
        XCTAssertEqual(model.firmwareUpdate.verificationRecord?.imageVersion, "A")
        XCTAssertTrue(model.firmwareUpdate.awaitingVerification)
    }

    private func observeTransfer(on wifi: AttributionWiFi) -> () -> [String] {
        var events: [String] = []
        wifi.onCommand = { command, body in
            switch (command, body.first) {
            case (PM5BWMFirmware.command, PM5BWMFirmware.begin): events.append("begin")
            case (PM5BWMFirmware.command, PM5BWMFirmware.write): events.append("write")
            case (PM5BWMFirmware.command, PM5BWMFirmware.end): events.append("end")
            case (PM5BWMFirmware.command, PM5BWMFirmware.abort): events.append("abort")
            case (0x0004, _): events.append("reset")
            default: break
            }
        }
        return { events }
    }

    private func makeModel() async -> (PM5ViewModel, AttributionWiFi) {
        let wifi = AttributionWiFi()
        let tags = directory.appendingPathComponent("tags.json")
        let dumps = directory.appendingPathComponent("dumps.json")
        let vault = PM5VaultStorage(tagLocation: { tags }, dumpLocation: { dumps })
        let suite = "PM5OTATests-" + UUID().uuidString
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let model = PM5ViewModel(ble: AttributionBLE(), wifi: wifi, vault: vault,
                                 defaults: UserDefaults(suiteName: suite)!, reconnectDelay: .zero)
        await model.waitForVaultOperations()
        await connect(model)
        return (model, wifi)
    }
    private func connect(_ model: PM5ViewModel, host: String = "192.168.1.20") async {
        model.selectTransport(.wifi)
        model.connectWiFi(host: host, port: "18888")
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.isConnected)
    }
    @discardableResult
    private func select(_ version: String, model: PM5ViewModel) async throws -> Data {
        var bytes = Data(repeating: 0, count: 701)
        bytes[0] = 0xE9; bytes[1] = 1; bytes[12] = 0x0C
        bytes.replaceSubrange(32..<36, with: [0x32, 0x54, 0xCD, 0xAB])
        bytes.replaceSubrange(48..<(48 + version.utf8.count), with: version.utf8)
        let url = directory.appendingPathComponent("\(version).bin")
        try bytes.write(to: url)
        model.importFirmware(from: url)
        await model.waitForVaultOperations()
        XCTAssertEqual(model.firmwareUpdate.image?.version, version)
        XCTAssertTrue(model.canUpdateFirmware)
        return bytes
    }
}

@MainActor
private final class AttributionWiFi: PM5WiFiTransporting {
    enum EndBehavior { case acknowledge, reject, disconnect }
    var endBehavior = EndBehavior.acknowledge
    var version = "old"
    var osLabel = "Iceman/master/v4-test-g85287c5ae"
    var onCommand: ((UInt16, Data) -> Void)?
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func connect(to target: PM5NetworkTarget) { onReady?() }
    func disconnect(notify: Bool) { if notify { onDisconnect?(nil) } }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        let command = PM5Wire.word16(data, at: 6)!
        let body = Data(data.dropFirst(8).dropLast(2))
        onCommand?(command, body)
        var payload = Data()
        var status: UInt8 = 0
        switch command {
        case PM5Wire.Command.ping: payload = body
        case PM5Wire.Command.version:
            // Synthetic label for the current reviewed OS, not a device capture.
            let text = Data("OS......... \(osLabel)\n".utf8)
            payload = Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(UInt32(text.count))) + text
        case PM5Command.capabilities:
            payload = Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xff, 0xbf, 0x3c, 0xe0, 0x0f, 0, 0x20, 6])
        case PM5Command.battery: payload = Data(repeating: 0, count: 19)
        case PM5BWMFirmware.command:
            if body.first == PM5BWMFirmware.version { payload = Data((version + "\0").utf8) }
            if body.first == 2 {
                if endBehavior == .disconnect {
                    completion(.success(()))
                    onDisconnect?(nil)
                    return
                }
                if endBehavior == .reject { status = 0xff }
            }
        default: break
        }
        let response = Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
            + [status, 0] + PM5Wire.le16(command)) + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC))
        completion(.success(()))
        if command != 0x0004 { onBytes?(response) }
    }
}

@MainActor
private final class AttributionBLE: PM5BLETransport {
    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)?
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func scan() {}
    func stopScan() {}
    func connect(to id: UUID) {}
    func disconnect() { onDisconnect?(nil) }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) { completion(.success(())) }
}

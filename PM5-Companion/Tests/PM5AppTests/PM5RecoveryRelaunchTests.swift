import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5RecoveryRelaunchTests: XCTestCase {
    private var directory: URL!
    private var path: URL { directory.appendingPathComponent("recovery.json") }
    private let context = PM5DeviceContext(transport: "Wi-Fi", endpoint: "192.168.1.20:18888")
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }
    private func journal() -> PM5RecoveryJournal { let url = path; return PM5RecoveryJournal(location: { url }) }
    private func model(journal: PM5RecoveryJournal? = nil) -> (PM5ViewModel, RelaunchWiFi) {
        let wifi = RelaunchWiFi()
        let tags = directory.appendingPathComponent(UUID().uuidString + "tags.json")
        let dumps = directory.appendingPathComponent(UUID().uuidString + "dumps.json")
        return (PM5ViewModel(ble: RelaunchBLE(), wifi: wifi,
            vault: PM5VaultStorage(tagLocation: { tags }, dumpLocation: { dumps }),
            recoveryJournal: journal ?? self.journal()), wifi)
    }
    private func connect(_ model: PM5ViewModel, host: String = "192.168.1.20") async {
        model.selectTransport(.wifi); model.connectWiFi(host: host, port: "18888")
        await model.waitForDeviceOperation()
    }
    private func record() -> PM5FirmwareUploadRecord {
        PM5FirmwareUploadRecord(id: UUID(), filename: "original.bin", imageVersion: "A",
            imageSHA256: String(repeating: "a", count: 64), device: context, startedAt: Date())
    }
    func testCapacityFailureLeavesJournalUsableForOrphanRecovery() async throws {
        let j = journal(); _ = try await j.load()
        for index in 1...16 {
            _ = try await j.requireRFRecovery(.init(transport: "Wi-Fi", endpoint: "192.168.1.\(index):18888"))
        }
        let (fresh, wifi) = model(journal: j); await fresh.waitForVaultOperations()
        await connect(fresh, host: "192.168.1.50")
        wifi.commands.removeAll()
        fresh.scanISO14443A(); await fresh.waitForDeviceOperation()
        XCTAssertTrue(fresh.isRecoveryReady)
        XCTAssertTrue(fresh.isConnected)
        XCTAssertTrue(wifi.commands.isEmpty)
        fresh.startHFSniff(); await fresh.waitForDeviceOperation()
        XCTAssertTrue(fresh.isRecoveryReady)
        XCTAssertTrue(fresh.isConnected)
        XCTAssertFalse(fresh.isBusy)
        XCTAssertEqual(fresh.radioMode, .none)
        XCTAssertFalse(wifi.commands.contains(PM5Command.hf14aSniff))
        let selected = try XCTUnwrap(fresh.pendingRFRecoveries.first)
        let refused = await fresh.resolveOrphanedRFRecord(id: selected.id, physicalStopConfirmed: false)
        XCTAssertFalse(refused)
        XCTAssertEqual(fresh.pendingRFRecoveries.count, 16)
        let resolved = await fresh.resolveOrphanedRFRecord(id: selected.id, physicalStopConfirmed: true)
        XCTAssertTrue(resolved)
        XCTAssertFalse(fresh.isConnected)
        XCTAssertEqual(fresh.pendingRFRecoveries.count, 15)
        XCTAssertTrue(fresh.requiresRecoveryValidation)
        XCTAssertFalse(fresh.canUseRF)
        let (relaunch, _) = model(); await relaunch.waitForVaultOperations()
        XCTAssertTrue(relaunch.requiresRecoveryValidation)
        await connect(fresh, host: "192.168.1.50")
        XCTAssertFalse(fresh.requiresRecoveryValidation)
        fresh.startHFSniff(); await fresh.waitForDeviceOperation()
        XCTAssertTrue(wifi.commands.contains(PM5Command.hf14aSniff))
    }

    func testDamagedJournalResetRequiresAcknowledgementAndFreshHandshake() async throws {
        try Data("damaged".utf8).write(to: path)
        let (first, wifi) = model(); await first.waitForVaultOperations()
        await first.prepareDamagedRecovery()
        let refused = await first.recoverDamagedJournal(physicalStopConfirmed: false)
        XCTAssertFalse(refused)
        XCTAssertEqual(try Data(contentsOf: path), Data("damaged".utf8))
        let recovered = await first.recoverDamagedJournal(physicalStopConfirmed: true)
        XCTAssertTrue(recovered)
        XCTAssertTrue(first.requiresRecoveryValidation)
        XCTAssertFalse(first.canUseRF)
        XCTAssertTrue(wifi.commands.isEmpty)
        first.ping(); await first.waitForDeviceOperation()
        XCTAssertTrue(wifi.commands.isEmpty)
        let (fresh, transport) = model(); await fresh.waitForVaultOperations()
        XCTAssertTrue(fresh.requiresRecoveryValidation)
        await connect(fresh)
        XCTAssertEqual(Array(transport.commands.prefix(3)), [PM5Command.breakLoop, PM5Command.hfDropField, PM5Wire.Command.ping])
        XCTAssertFalse(fresh.requiresRecoveryValidation)
        XCTAssertTrue(fresh.canUseRF)
        let disk = try await journal().load()
        XCTAssertFalse(disk.document.requiresFreshValidation)
    }

    func testFailedTimeoutValidationRetainsResetAcrossRelaunch() async throws {
        try Data("damaged".utf8).write(to: path)
        let (first, wifi) = model(); await first.waitForVaultOperations()
        await first.prepareDamagedRecovery()
        let recovered = await first.recoverDamagedJournal(physicalStopConfirmed: true)
        XCTAssertTrue(recovered)
        wifi.rejectTimeout = true
        await connect(first)
        XCTAssertTrue(first.requiresRecoveryValidation)
        XCTAssertFalse(first.canUseRF)
        let disk = try await journal().load()
        XCTAssertTrue(disk.document.requiresFreshValidation)
    }

    func testFinalizingAndAcknowledgedReceiptRestoreAcrossFreshModels() async throws {
        for acknowledged in [false, true] {
            let j = journal(); _ = try await j.load(); let receipt = record()
            _ = try await j.startUpload(receipt); _ = try await j.markFinalizing(id: receipt.id)
            if acknowledged { _ = try await j.acknowledgeUpload(id: receipt.id) }
            _ = try await j.setVerification(id: receipt.id, status: .versionMismatch)
            let (fresh, wifi) = model(); await fresh.waitForVaultOperations()
            XCTAssertTrue(fresh.isRecoveryReady)
            XCTAssertEqual(fresh.firmwareUpdate.verificationRecord, receipt)
            XCTAssertEqual(fresh.firmwareUpdate.verificationStatus, .versionMismatch)
            XCTAssertTrue(wifi.commands.isEmpty)
        }
    }
    func testInterruptedUploadIsVisibleWithoutAutomaticBegin() async throws {
        let j = journal(); _ = try await j.load(); let receipt = record()
        _ = try await j.startUpload(receipt)
        let (fresh, wifi) = model(); await fresh.waitForVaultOperations(); await connect(fresh)
        XCTAssertEqual(fresh.firmwareUpdate.verificationRecord, receipt)
        XCTAssertEqual(fresh.firmwareUpdate.verificationStatus, .uploadInterrupted)
        XCTAssertFalse(wifi.subcommands.contains(0))
    }
    func testColdRFRecoveryRunsStopDropFreshPingBeforeHandshakeAndClearsDisk() async throws {
        let j = journal(); _ = try await j.load(); _ = try await j.requireRFRecovery(context)
        let (fresh, wifi) = model(); await fresh.waitForVaultOperations()
        XCTAssertTrue(fresh.rfShutdownUnconfirmed); XCTAssertFalse(fresh.canUseRF)
        await connect(fresh)
        XCTAssertEqual(Array(wifi.commands.prefix(3)), [PM5Command.breakLoop, PM5Command.hfDropField, PM5Wire.Command.ping])
        let disk = try await journal().load(); XCTAssertTrue(disk.document.rfContexts.isEmpty)
        let (next, _) = model(); await next.waitForVaultOperations()
        XCTAssertFalse(next.rfShutdownUnconfirmed)
    }
    func testDifferentEndpointCannotClearColdRFMarker() async throws {
        let j = journal(); _ = try await j.load(); _ = try await j.requireRFRecovery(context)
        let (fresh, _) = model(); await fresh.waitForVaultOperations(); await connect(fresh, host: "192.168.1.21")
        let disk = try await journal().load()
        XCTAssertEqual(disk.document.rfContexts, [context]); XCTAssertTrue(fresh.rfShutdownUnconfirmed)
    }
    func testStopClearsPersistedMarkerAndFreshModelHasNoWarning() async throws {
        let (first, wifi) = model(); await first.waitForVaultOperations(); await connect(first)
        XCTAssertTrue(first.canUseRF)
        first.startHFSniff(); await first.waitForDeviceOperation()
        let active = try await journal().load(); XCTAssertEqual(active.document.rfContexts, [context])
        wifi.commands.removeAll(); first.stopLongOperation(); await first.waitForDeviceOperation()
        XCTAssertEqual(Array(wifi.commands.prefix(3)), [PM5Command.breakLoop, PM5Command.hfDropField, PM5Wire.Command.ping])
        let disk = try await journal().load(); XCTAssertTrue(disk.document.rfContexts.isEmpty)
        let (fresh, _) = model(); await fresh.waitForVaultOperations(); XCTAssertFalse(fresh.rfShutdownUnconfirmed)
    }
    func testFailedRFIntentPreventsHardwareStartAndBlocksFurtherCommands() async throws {
        let url = path
        let failing = PM5RecoveryJournal(location: { url }, writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        let (first, wifi) = model(journal: failing); await first.waitForVaultOperations(); await connect(first)
        XCTAssertTrue(first.canUseRF); wifi.commands.removeAll()
        first.startHFSniff(); await first.waitForDeviceOperation()
        XCTAssertFalse(wifi.commands.contains(PM5Command.hf14aSniff))
        XCTAssertFalse(first.isRecoveryReady); XCTAssertNotNil(first.recoveryError)
        first.readBWMVersion(); await first.waitForDeviceOperation(); XCTAssertTrue(wifi.commands.isEmpty)
    }
    func testFailedOTAIntentPreventsBegin() async throws {
        let url = path
        let failing = PM5RecoveryJournal(location: { url }, writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        let (first, wifi) = model(journal: failing); await first.waitForVaultOperations(); await connect(first)
        var image = Data(repeating: 0, count: 701)
        image[0] = 0xE9; image[1] = 1; image[12] = 0x0C
        image.replaceSubrange(32..<36, with: [0x32, 0x54, 0xCD, 0xAB]); image[48] = 65
        let binary = directory.appendingPathComponent("A.bin"); try image.write(to: binary)
        first.importFirmware(from: binary); await first.waitForVaultOperations()
        XCTAssertTrue(first.canUpdateFirmware); wifi.commands.removeAll(); wifi.subcommands.removeAll()
        first.updateBWMFirmware(); await first.waitForDeviceOperation()
        XCTAssertFalse(wifi.subcommands.contains(0)); XCTAssertFalse(first.isRecoveryReady)
    }
    func testCorruptStartupPreservesBytesAndRetryRestoresRepairedState() async throws {
        let broken = Data("not JSON".utf8); try broken.write(to: path)
        let (fresh, wifi) = model(); await fresh.waitForVaultOperations(); await connect(fresh)
        XCTAssertFalse(fresh.isRecoveryReady); XCTAssertNotNil(fresh.recoveryError)
        XCTAssertTrue(wifi.commands.isEmpty); XCTAssertEqual(try Data(contentsOf: path), broken)
        var repaired = PM5RecoveryJournal.Document()
        let receipt = record()
        repaired.ota = .init(record: receipt, phase: .finalizing, status: .awaitingVersion)
        try JSONEncoder().encode(repaired).write(to: path)
        fresh.retryRecoveryLoad(); await fresh.waitForVaultOperations(); await fresh.waitForDeviceOperation()
        XCTAssertTrue(fresh.isRecoveryReady); XCTAssertNil(fresh.recoveryError)
        XCTAssertEqual(fresh.firmwareUpdate.verificationRecord, receipt)
    }
    func testPausedJournalLoadLeavesMainActorResponsiveAndSendsNoHandshakeFrames() async throws {
        let entered = expectation(description: "journal read entered")
        let released = DispatchSemaphore(value: 0); let url = path
        let paused = PM5RecoveryJournal(location: {
            entered.fulfill()
            guard released.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileReadUnknown) }
            return url
        })
        let (fresh, wifi) = model(journal: paused)
        defer { released.signal() }
        await fulfillment(of: [entered], timeout: 2)
        fresh.selectTransport(.wifi); fresh.connectWiFi(host: "192.168.1.20", port: "18888")
        let responsive = expectation(description: "main actor remains responsive")
        Task { @MainActor in responsive.fulfill() }
        await fulfillment(of: [responsive], timeout: 2)
        XCTAssertFalse(fresh.isRecoveryReady); XCTAssertTrue(wifi.commands.isEmpty)
        released.signal(); await fresh.waitForVaultOperations(); await fresh.waitForDeviceOperation()
        XCTAssertTrue(fresh.isRecoveryReady); XCTAssertTrue(wifi.commands.contains(PM5Wire.Command.ping))
    }
    func testDisconnectDuringChunksShowsSameInterruptedReceiptBeforeAndAfterRelaunch() async throws {
        let (first, wifi) = model(); await first.waitForVaultOperations(); await connect(first)
        try await selectImage(first)
        wifi.disconnectDuringChunk = true
        first.updateBWMFirmware(); await first.waitForDeviceOperation()
        XCTAssertEqual(first.firmwareUpdate.verificationStatus, .uploadInterrupted)
        XCTAssertEqual(first.firmwareUpdate.verificationRecord?.filename, "A.bin")
        let (fresh, _) = model(); await fresh.waitForVaultOperations()
        XCTAssertEqual(fresh.firmwareUpdate.verificationRecord, first.firmwareUpdate.verificationRecord)
        XCTAssertEqual(fresh.firmwareUpdate.verificationStatus, first.firmwareUpdate.verificationStatus)
    }
    func testBackgroundDuringOTASetupPreservesCommittedReceipt() async throws {
        try await checkCancelledSetup(background: true)
    }
    func testDisconnectDuringOTASetupPreservesCommittedReceipt() async throws {
        try await checkCancelledSetup(background: false)
    }
    private func checkCancelledSetup(background: Bool) async throws {
        let entered = expectation(description: "OTA intent persistence paused")
        let finished = expectation(description: "Original setup completed")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let url = path
        let paused = PM5RecoveryJournal(location: { url }, writer: { bytes, destination in
            let doc = try JSONDecoder().decode(PM5RecoveryJournal.Document.self, from: bytes)
            if doc.ota?.phase == .uploading, doc.ota?.status == .awaitingVersion {
                entered.fulfill()
                guard gate.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileWriteUnknown) }
            }
            try PM5SecureStorage.save(bytes, to: destination)
        })
        let (first, wifi) = model(journal: paused)
        await first.waitForVaultOperations(); await connect(first); try await selectImage(first)
        first.updateBWMFirmware()
        Task { await first.waitForDeviceOperation(); finished.fulfill() }
        await fulfillment(of: [entered], timeout: 2)
        if background { first.appDidEnterBackground() } else { wifi.onDisconnect?(nil) }
        gate.signal()
        await fulfillment(of: [finished], timeout: 2)
        if background { await first.waitForBackgroundCleanup(); first.appDidBecomeActive() }
        let (fresh, _) = model(); await fresh.waitForVaultOperations()
        XCTAssertNotNil(first.firmwareUpdate.verificationRecord)
        XCTAssertEqual(first.firmwareUpdate.verificationRecord, fresh.firmwareUpdate.verificationRecord)
        XCTAssertEqual(first.firmwareUpdate.uploadPhase, fresh.firmwareUpdate.uploadPhase)
        XCTAssertEqual(first.firmwareUpdate.verificationStatus, fresh.firmwareUpdate.verificationStatus)
        XCTAssertFalse(wifi.subcommands.contains(PM5BWMFirmware.begin))
        await connect(first); wifi.version = "A"
        first.readBWMVersion(); await first.waitForDeviceOperation()
        XCTAssertEqual(first.firmwareUpdate.verificationStatus, .reportedVersionMatches)
        XCTAssertTrue(first.firmwareUpdate.awaitingVerification)
    }

    func testCancelledOTASetupCannotReplaceNewerUploadReceipt() async throws {
        let entered = expectation(description: "First attempt journal write paused")
        let finished = expectation(description: "First setup finished")
        let gate = DispatchSemaphore(value: 0); defer { gate.signal() }
        let url = path
        let paused = PM5RecoveryJournal(location: { url }, writer: { bytes, destination in
            let doc = try JSONDecoder().decode(PM5RecoveryJournal.Document.self, from: bytes)
            if doc.ota?.record.filename == "A.bin", doc.ota?.phase == .uploading {
                entered.fulfill()
                guard gate.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileWriteUnknown) }
            }
            try PM5SecureStorage.save(bytes, to: destination)
        })
        let (first, wifi) = model(journal: paused)
        await first.waitForVaultOperations(); await connect(first); try await selectImage(first)
        first.updateBWMFirmware()
        Task { await first.waitForDeviceOperation(); finished.fulfill() }
        await fulfillment(of: [entered], timeout: 2)
        wifi.onDisconnect?(nil)
        await connect(first)
        let replacement = directory.appendingPathComponent("B.bin")
        try Data(contentsOf: directory.appendingPathComponent("A.bin")).write(to: replacement)
        first.importFirmware(from: replacement); await first.waitForVaultOperations()
        first.updateBWMFirmware()
        gate.signal()
        await first.waitForDeviceOperation()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(first.firmwareUpdate.verificationRecord?.filename, "B.bin")
        XCTAssertEqual(first.firmwareUpdate.uploadPhase, .acknowledged)
        let (fresh, _) = model(); await fresh.waitForVaultOperations()
        XCTAssertEqual(first.firmwareUpdate.verificationRecord, fresh.firmwareUpdate.verificationRecord)
        XCTAssertEqual(wifi.subcommands.filter { $0 == PM5BWMFirmware.begin }.count, 1)
    }

    private func selectImage(_ model: PM5ViewModel) async throws {
        var bytes = Data(repeating: 0, count: 701)
        bytes[0] = 0xE9; bytes[1] = 1; bytes[12] = 0x0C
        bytes.replaceSubrange(32..<36, with: [0x32, 0x54, 0xCD, 0xAB]); bytes[48] = 65
        let image = directory.appendingPathComponent("A.bin")
        try bytes.write(to: image)
        model.importFirmware(from: image)
        await model.waitForVaultOperations()
    }
    func testFailedFinalizationIntentPreventsENDAndRetainsInterruptedAttempt() async throws {
        let url = path
        let failing = PM5RecoveryJournal(location: { url }, writer: { bytes, destination in
            let document = try JSONDecoder().decode(PM5RecoveryJournal.Document.self, from: bytes)
            if document.ota?.phase == .finalizing { throw CocoaError(.fileWriteOutOfSpace) }
            try PM5SecureStorage.save(bytes, to: destination)
        })
        let (first, wifi) = model(journal: failing)
        await first.waitForVaultOperations(); await connect(first); try await selectImage(first)
        first.updateBWMFirmware(); await first.waitForDeviceOperation()
        XCTAssertTrue(wifi.subcommands.contains(PM5BWMFirmware.begin))
        XCTAssertFalse(wifi.subcommands.contains(PM5BWMFirmware.end))
        XCTAssertFalse(first.isRecoveryReady)
        let (fresh, nextWiFi) = model(); await fresh.waitForVaultOperations()
        XCTAssertEqual(fresh.firmwareUpdate.verificationStatus, .uploadInterrupted)
        XCTAssertEqual(fresh.firmwareUpdate.verificationRecord?.filename, "A.bin")
        XCTAssertTrue(nextWiFi.subcommands.isEmpty)
    }
    func testFailedAcknowledgementJournalWriteDoesNotEraseAcceptedUploadOrAbortIt() async throws {
        let url = path
        let failing = PM5RecoveryJournal(location: { url }, writer: { bytes, destination in
            let document = try JSONDecoder().decode(PM5RecoveryJournal.Document.self, from: bytes)
            if document.ota?.phase == .acknowledged { throw CocoaError(.fileWriteOutOfSpace) }
            try PM5SecureStorage.save(bytes, to: destination)
        })
        let (first, wifi) = model(journal: failing)
        await first.waitForVaultOperations(); await connect(first); try await selectImage(first)
        first.updateBWMFirmware(); await first.waitForDeviceOperation()
        XCTAssertTrue(wifi.subcommands.contains(PM5BWMFirmware.end))
        XCTAssertFalse(wifi.subcommands.contains(PM5BWMFirmware.abort))
        XCTAssertEqual(first.firmwareUpdate.verificationRecord?.filename, "A.bin")
        XCTAssertTrue(first.firmwareUpdate.awaitingVerification)
        let restored = try await journal().load()
        XCTAssertEqual(restored.document.ota?.phase, .finalizing)
        XCTAssertEqual(restored.document.ota?.record.filename, "A.bin")
    }
    func testReportedVersionMatchAndOriginalReceiptSurviveRelaunch() async throws {
        let (first, wifi) = model(); await first.waitForVaultOperations(); await connect(first)
        try await selectImage(first)
        first.updateBWMFirmware(); await first.waitForDeviceOperation()
        await connect(first); wifi.version = "A"
        first.readBWMVersion(); await first.waitForDeviceOperation()
        XCTAssertEqual(first.firmwareUpdate.verificationStatus, .reportedVersionMatches)
        let original = first.firmwareUpdate.verificationRecord
        let (fresh, _) = model(); await fresh.waitForVaultOperations()
        XCTAssertEqual(fresh.firmwareUpdate.verificationRecord, original)
        XCTAssertEqual(fresh.firmwareUpdate.verificationStatus, .reportedVersionMatches)
        XCTAssertFalse(fresh.firmwareUpdate.awaitingVerification)
    }
    func testUnlockRetryRestoresBothJournalAndVaultFailuresTogether() async throws {
        let tags = directory.appendingPathComponent("locked-tags.json")
        let dumps = directory.appendingPathComponent("locked-dumps.json")
        try Data("bad journal".utf8).write(to: path)
        try Data("bad tags".utf8).write(to: tags)
        let first = PM5ViewModel(ble: RelaunchBLE(), wifi: RelaunchWiFi(),
            vault: PM5VaultStorage(tagLocation: { tags }, dumpLocation: { dumps }), recoveryJournal: journal())
        await first.waitForVaultOperations()
        XCTAssertFalse(first.isRecoveryReady); XCTAssertTrue(first.vaultNeedsRecovery)
        try JSONEncoder().encode(PM5RecoveryJournal.Document()).write(to: path)
        try Data("[]".utf8).write(to: tags)
        first.retryLocalStorage(); await first.waitForVaultOperations()
        XCTAssertTrue(first.isRecoveryReady); XCTAssertFalse(first.vaultNeedsRecovery)
        XCTAssertNil(first.recoveryError)
    }

}
@MainActor
private final class RelaunchWiFi: PM5WiFiTransporting {
    enum EndBehavior { case acknowledge, reject, disconnect }
    var commands: [UInt16] = []
    var subcommands: [UInt8] = []
    var endBehavior = EndBehavior.acknowledge
    var version = "old"
    var disconnectDuringChunk = false
    var rejectTimeout = false
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func connect(to target: PM5NetworkTarget) { onReady?() }
    func disconnect(notify: Bool) { if notify { onDisconnect?(nil) } }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        let command = PM5Wire.word16(data, at: 6)!
        commands.append(command)
        let body = Data(data.dropFirst(8).dropLast(2))
        if command == PM5BWMFirmware.command, let first = body.first { subcommands.append(first) }
        var payload = Data()
        var status: UInt8 = 0
        switch command {
        case PM5Wire.Command.ping: payload = body
        case PM5Wire.Command.version:
            let text = Data("OS........ gc1dc5df9e\n".utf8)
            payload = Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(UInt32(text.count))) + text
        case 0x011A: if rejectTimeout { status = 0xff }
        case PM5Command.capabilities:
            payload = Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xff, 0xbf, 0x3c, 0xe0, 0x0f, 0, 0x20, 6])
        case PM5BWMFirmware.command:
            if body.first == PM5BWMFirmware.write, disconnectDuringChunk {
                completion(.success(())); onDisconnect?(nil); return
            }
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
        if ![UInt16(0x0004), PM5Command.hf14aSniff, PM5Command.breakLoop, PM5Command.hfDropField].contains(command) { onBytes?(response) }
    }
}

@MainActor
private final class RelaunchBLE: PM5BLETransport {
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

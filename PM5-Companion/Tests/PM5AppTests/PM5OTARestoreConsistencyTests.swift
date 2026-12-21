import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5OTARestoreConsistencyTests: XCTestCase {
    private let context = PM5DeviceContext(transport: "Wi-Fi", endpoint: "192.168.1.20:18888")
    private func record() -> PM5FirmwareUploadRecord {
        .init(id: UUID(), filename: "A.bin", imageVersion: "A", imageSHA256: String(repeating: "a", count: 64), device: context, startedAt: Date())
    }
    func testMatchingReportedVersionDoesNotResolveInterruptedUpload() {
        let state = PM5FirmwareUpdateState()
        state.verificationRecord = record()
        state.verificationStatus = .uploadInterrupted
        state.evaluateRunningVersion("A", device: context)
        XCTAssertEqual(state.verificationStatus, .reportedVersionMatches)
        XCTAssertTrue(state.awaitingVerification)
    }
    func testInterruptedVersionObservationsSurviveJournalReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("recovery.json")
        for status: PM5FirmwareUpdateState.VerificationStatus in [.reportedVersionMatches, .versionMismatch, .differentDevice, .versionUnavailable] {
            let journal = PM5RecoveryJournal(location: { path })
            _ = try await journal.load()
            let receipt = record()
            _ = try await journal.startUpload(receipt)
            _ = try await journal.setVerification(id: receipt.id, status: status)
            let freshJournal = PM5RecoveryJournal(location: { path })
            let snapshot = try await freshJournal.load()
            let state = PM5FirmwareUpdateState()
            state.restoreVerification(snapshot.document.ota)
            XCTAssertEqual(state.verificationRecord, receipt)
            XCTAssertEqual(state.uploadPhase, .uploading)
            XCTAssertEqual(state.verificationStatus, status)
            XCTAssertTrue(state.awaitingVerification)
            XCTAssertTrue(state.message.contains("END acknowledgement was not recorded"))
            XCTAssertFalse(state.message.contains("No version comparison"))
        }
    }
    func testUncheckedUploadRestoresAsInterruptedAndAcknowledgedMatchResolves() {
        let state = PM5FirmwareUpdateState()
        for status: PM5FirmwareUpdateState.VerificationStatus in [.none, .awaitingVersion] {
            state.restoreVerification(.init(record: record(), phase: .uploading, status: status))
            XCTAssertEqual(state.verificationStatus, .uploadInterrupted)
            XCTAssertTrue(state.awaitingVerification)
        }
        // An interrupted END has an unknown outcome: even a reported version
        // match cannot resolve a .finalizing attempt.
        state.restoreVerification(.init(record: record(), phase: .finalizing, status: .reportedVersionMatches))
        XCTAssertTrue(state.awaitingVerification)
        XCTAssertTrue(state.message.contains("END acknowledgement was not recorded"))
        state.restoreVerification(.init(record: record(), phase: .acknowledged, status: .reportedVersionMatches))
        XCTAssertFalse(state.awaitingVerification)
        XCTAssertFalse(state.message.contains("No version comparison"))
        state.restoreVerification(nil)
        XCTAssertNil(state.verificationRecord)
        XCTAssertNil(state.uploadPhase)
        XCTAssertEqual(state.verificationStatus, .none)
        XCTAssertFalse(state.awaitingVerification)
    }
    func testFreshVersionCheckPreservesInterruptedPhaseForEveryOutcome() {
        for (version, device, expected) in [
            ("A", Optional(context), PM5FirmwareUpdateState.VerificationStatus.reportedVersionMatches),
            ("B", Optional(context), .versionMismatch),
            ("A", nil, .differentDevice)
        ] {
            let state = PM5FirmwareUpdateState()
            state.restoreVerification(.init(record: record(), phase: .uploading, status: .awaitingVersion))
            state.evaluateRunningVersion(version, device: device)
            XCTAssertEqual(state.uploadPhase, .uploading)
            XCTAssertEqual(state.verificationStatus, expected)
            XCTAssertTrue(state.awaitingVerification)
            XCTAssertTrue(state.message.contains("END acknowledgement was not recorded"))
        }
    }

    func testViewModelRelaunchPreservesInterruptedVersionResults() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("recovery.json")
        let tags = directory.appendingPathComponent("tags.json")
        let dumps = directory.appendingPathComponent("dumps.json")
        for status: PM5FirmwareUpdateState.VerificationStatus in [.reportedVersionMatches, .versionMismatch, .differentDevice, .versionUnavailable] {
            let journal = PM5RecoveryJournal(location: { path })
            _ = try await journal.load()
            let receipt = record()
            _ = try await journal.startUpload(receipt)
            _ = try await journal.setVerification(id: receipt.id, status: status)
            let wifi = OTARestoreWiFi()
            let fresh = PM5ViewModel(ble: OTARestoreBLE(), wifi: wifi,
                vault: PM5VaultStorage(tagLocation: { tags }, dumpLocation: { dumps }),
                recoveryJournal: PM5RecoveryJournal(location: { path }))
            await fresh.waitForVaultOperations()
            XCTAssertTrue(fresh.isRecoveryReady)
            XCTAssertEqual(fresh.firmwareUpdate.verificationRecord, receipt)
            XCTAssertEqual(fresh.firmwareUpdate.verificationStatus, status)
            XCTAssertEqual(fresh.firmwareUpdate.uploadPhase, .uploading)
            XCTAssertTrue(fresh.firmwareUpdate.awaitingVerification)
            XCTAssertTrue(wifi.commands.isEmpty)
            XCTAssertFalse(fresh.firmwareUpdate.message.contains("No version comparison"))
        }
    }
    func testMissingImageVersionPreservesInterruptedPhase() {
        let original = record()
        let missing = PM5FirmwareUploadRecord(id: original.id, filename: original.filename,
            imageVersion: "", imageSHA256: original.imageSHA256, device: context, startedAt: original.startedAt)
        let state = PM5FirmwareUpdateState()
        state.restoreVerification(.init(record: missing, phase: .uploading, status: .awaitingVersion))
        state.evaluateRunningVersion("A", device: context)
        XCTAssertEqual(state.verificationStatus, .versionUnavailable)
        XCTAssertEqual(state.uploadPhase, .uploading)
        XCTAssertTrue(state.awaitingVerification)
        XCTAssertTrue(state.message.contains("END acknowledgement was not recorded"))
    }

}

@MainActor
private final class OTARestoreWiFi: PM5WiFiTransporting {
    var commands: [Data] = []
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func connect(to target: PM5NetworkTarget) { onReady?() }
    func disconnect(notify: Bool) { if notify { onDisconnect?(nil) } }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        commands.append(data)
        completion(.success(()))
    }
}

@MainActor
private final class OTARestoreBLE: PM5BLETransport {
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

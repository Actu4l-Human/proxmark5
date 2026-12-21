import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

final class PM5RecoveryJournalTests: XCTestCase {
    private func location() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("recovery.json")
    }
    private func record(_ endpoint: String = "192.168.1.20:18888") -> PM5FirmwareUploadRecord {
        PM5FirmwareUploadRecord(id: UUID(), filename: "A.bin", imageVersion: "A",
            imageSHA256: String(repeating: "a", count: 64),
            device: PM5DeviceContext(transport: "Wi-Fi", endpoint: endpoint), startedAt: Date())
    }
    func testLegacySchemaAndOSFlashPhasesSurviveRelaunch() async throws {
        let path = try location()
        let legacy = Data(#"{"schemaVersion":1,"rfMarkers":[]}"#.utf8)
        try legacy.write(to: path)
        let journal = PM5RecoveryJournal(location: { path })
        let loaded = try await journal.load()
        XCTAssertNil(loaded.document.osFlash)
        let upload = record()
        func entry(hash: String) -> PM5RecoveryJournal.OSFlashEntry {
            .init(id: upload.id, filename: "fullimage.elf", imageLabel: "v4-gc1dc5df9e", imageSHA256: hash,
                  expectedOSLine: "v4-gc1dc5df9e-suspect time sha", device: upload.device, startedAt: upload.startedAt, phase: .entering)
        }
        for hash in [String(repeating: "a", count: 63), String(repeating: "A", count: 64)] {
            do {
                _ = try await journal.startOSFlash(entry(hash: hash))
                XCTFail("Accepted invalid SHA-256")
            } catch PM5RecoveryJournal.JournalError.invalidMetadata {}
            XCTAssertEqual(try Data(contentsOf: path), legacy)
        }
        let initial = entry(hash: upload.imageSHA256)
        _ = try await journal.startOSFlash(initial)
        let stale = try await journal.setOSFlashPhase(id: UUID(), phase: .verified)
        XCTAssertEqual(stale.document.osFlash, initial)
        _ = try await journal.setOSFlashPhase(id: upload.id, phase: .writing)
        _ = try await journal.clearOSFlash(id: UUID())
        let newJournal = PM5RecoveryJournal(location: { path })
        let restored = try await newJournal.load()
        XCTAssertEqual(restored.document.osFlash?.phase, .writing)
        XCTAssertEqual(restored.document.osFlash?.device, upload.device)
        let cleared = try await newJournal.clearOSFlash(id: upload.id)
        XCTAssertNil(cleared.document.osFlash)
    }

    func testRelaunchRestoresUploadPhaseAndRFContext() async throws {
        let path = try location()
        let journal = PM5RecoveryJournal(location: { path })
        _ = try await journal.load()
        let upload = record()
        _ = try await journal.requireRFRecovery(upload.device)
        _ = try await journal.startUpload(upload)
        _ = try await journal.markFinalizing(id: upload.id)
        let restored = try await PM5RecoveryJournal(location: { path }).load()
        XCTAssertEqual(restored.document.ota?.record, upload)
        XCTAssertEqual(restored.document.ota?.phase, .finalizing)
        XCTAssertEqual(restored.document.rfContexts, [upload.device])
    }
    func testConfirmingAnotherEndpointDoesNotClearOriginalMarker() async throws {
        let path = try location()
        let journal = PM5RecoveryJournal(location: { path })
        let first = record().device
        let second = record("192.168.1.21:18888").device
        _ = try await journal.load()
        _ = try await journal.requireRFRecovery(first)
        let wrong = try await journal.confirmRFShutdown(second)
        XCTAssertEqual(wrong.document.rfContexts, [first])
        _ = try await journal.confirmRFShutdown(first)
        let restored = try await PM5RecoveryJournal(location: { path }).load()
        XCTAssertTrue(restored.document.rfContexts.isEmpty)
    }
    func testCorruptAndUnknownSchemaFilesArePreservedAndBlockMutation() async throws {
        for bytes in [Data("broken".utf8), Data("{\"schemaVersion\":99,\"rfContexts\":[]}".utf8)] {
            let path = try location()
            try bytes.write(to: path)
            let journal = PM5RecoveryJournal(location: { path })
            do { _ = try await journal.load(); XCTFail("Expected load failure") } catch {}
            do { _ = try await journal.requireRFRecovery(record().device); XCTFail("Expected blocked mutation") } catch {}
            XCTAssertEqual(try Data(contentsOf: path), bytes)
        }
    }
    func testFailedCommitPreservesPreviousFileAndRequiresReload() async throws {
        let path = try location()
        let initial = PM5RecoveryJournal(location: { path })
        let upload = record()
        _ = try await initial.load()
        _ = try await initial.startUpload(upload)
        let bytes = try Data(contentsOf: path)
        let failing = PM5RecoveryJournal(location: { path }, writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        _ = try await failing.load()
        do { _ = try await failing.requireRFRecovery(upload.device); XCTFail("Expected write failure") } catch {}
        do { _ = try await failing.markFinalizing(id: upload.id); XCTFail("Expected reload required") } catch {}
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }
    func testRejectedReplacementRestoresPreviousReceiptAndStaleIDCannotMutateIt() async throws {
        let path = try location()
        let journal = PM5RecoveryJournal(location: { path })
        let first = record(), second = record()
        _ = try await journal.load()
        _ = try await journal.startUpload(first)
        _ = try await journal.markFinalizing(id: first.id)
        _ = try await journal.acknowledgeUpload(id: first.id)
        _ = try await journal.startUpload(second)
        _ = try await journal.rejectUpload(id: second.id)
        _ = try await journal.setVerification(id: second.id, status: .reportedVersionMatches)
        let snapshot = try await PM5RecoveryJournal(location: { path }).load()
        XCTAssertEqual(snapshot.document.ota?.record, first)
        XCTAssertEqual(snapshot.document.ota?.status, .awaitingVersion)
    }
    func testOldConfirmationTokenCannotClearANewerRFIntent() async throws {
        let path = try location()
        let journal = PM5RecoveryJournal(location: { path })
        let context = record().device
        _ = try await journal.load()
        let first = try await journal.requireRFRecovery(context)
        let oldToken = try XCTUnwrap(first.document.rfToken(for: context))
        let second = try await journal.requireRFRecovery(context)
        let newToken = try XCTUnwrap(second.document.rfToken(for: context))
        XCTAssertNotEqual(oldToken, newToken)
        let confirmed = try await journal.confirmRFShutdown(context, token: oldToken)
        XCTAssertEqual(confirmed.document.rfToken(for: context), newToken)
    }
    func testExternalChangesAreDetectedEvenForNoOpMutations() async throws {
        let path = try location()
        let journal = PM5RecoveryJournal(location: { path })
        _ = try await journal.load()
        _ = try await journal.requireRFRecovery(record().device)
        let corrupt = Data("externally changed".utf8)
        try corrupt.write(to: path)
        do {
            _ = try await journal.confirmRFShutdown(record("192.168.1.21:18888").device)
            XCTFail("Expected changed file to be rejected")
        } catch { XCTAssertEqual(error as? PM5StorageError, .changedOnDisk) }
        XCTAssertEqual(try Data(contentsOf: path), corrupt)
    }

    func testValidButUnknownSchemaAndOversizedJournalsFailClosed() async throws {
        var future = PM5RecoveryJournal.Document(); future.schemaVersion = 99
        let futureBytes = try JSONEncoder().encode(future)
        for bytes in [futureBytes, Data(repeating: 32, count: PM5RecoveryJournal.maximumBytes + 1)] {
            let path = try location(); try bytes.write(to: path)
            let journal = PM5RecoveryJournal(location: { path })
            do { _ = try await journal.load(); XCTFail("Expected unsupported/oversized journal rejection") }
            catch { XCTAssertFalse(error is CancellationError) }
            XCTAssertEqual(try Data(contentsOf: path), bytes)
        }
    }


    func testAcknowledgingNewUploadRetainsSupersededUnresolvedReceipt() async throws {
        let path = try location()
        let journal = PM5RecoveryJournal(location: { path })
        _ = try await journal.load()
        let first = record()
        _ = try await journal.startUpload(first)
        _ = try await journal.markFinalizing(id: first.id)
        // A new attempt supersedes the unresolved one mid-finalization.
        let second = record()
        _ = try await journal.startUpload(second)
        _ = try await journal.acknowledgeUpload(id: second.id)
        let snapshot = try await PM5RecoveryJournal(location: { path }).load()
        XCTAssertEqual(snapshot.document.ota?.record, second)
        XCTAssertEqual(snapshot.document.ota?.phase, .acknowledged)
        // The unresolved first attempt must not be erased by the acknowledgement.
        XCTAssertEqual(snapshot.document.previousOTA?.record, first)
        XCTAssertEqual(snapshot.document.previousOTA?.phase, .finalizing)
    }
}

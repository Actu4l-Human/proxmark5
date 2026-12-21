import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

final class PM5DamagedJournalRecoveryTests: XCTestCase {
    private func file() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("recovery.json")
    }
    private func blocked(_ path: URL) async -> PM5RecoveryJournal {
        let journal = PM5RecoveryJournal(location: { path })
        do { _ = try await journal.load(); XCTFail("Expected invalid journal") } catch {}
        return journal
    }
    func testRecoveryNeedsPhysicalStopAcknowledgementAndPreservesEvidence() async throws {
        let path = try file(), original = Data("damaged bytes".utf8)
        try original.write(to: path)
        let journal = await blocked(path)
        let inspection = try await journal.inspectDamagedJournal()
        do {
            _ = try await journal.recoverDamagedJournal(inspectionID: inspection.id, physicalStopConfirmed: false)
            XCTFail("Expected explicit acknowledgement")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: path), original)
        let exported = try await journal.exportRecoveryEvidence()
        XCTAssertEqual(exported, original)
        let result = try await journal.recoverDamagedJournal(inspectionID: inspection.id, physicalStopConfirmed: true)
        XCTAssertTrue(result.snapshot.document.requiresFreshValidation)
        XCTAssertNotEqual(try Data(contentsOf: path), original)
        let preserved = try await journal.exportRecoveryEvidence()
        XCTAssertEqual(preserved, original)
        let fresh = PM5RecoveryJournal(location: { path })
        let loaded = try await fresh.load()
        XCTAssertTrue(loaded.document.requiresFreshValidation)
        _ = try await fresh.confirmFreshValidation(resetID: try XCTUnwrap(loaded.document.resetID))
        let confirmed = try await PM5RecoveryJournal(location: { path }).load()
        XCTAssertFalse(confirmed.document.requiresFreshValidation)
    }
    func testChangedFileCannotBeQuarantinedUnderOldAcknowledgement() async throws {
        let path = try file()
        try Data("broken A".utf8).write(to: path)
        let journal = await blocked(path)
        let inspection = try await journal.inspectDamagedJournal()
        let replacement = Data("broken B".utf8); try replacement.write(to: path)
        do {
            _ = try await journal.recoverDamagedJournal(inspectionID: inspection.id, physicalStopConfirmed: true)
            XCTFail("Expected inspection mismatch")
        } catch { XCTAssertEqual(error as? PM5StorageError, .changedOnDisk) }
        XCTAssertEqual(try Data(contentsOf: path), replacement)
    }
    func testReplacementFailureKeepsQuarantineAndRelaunchRequiresValidation() async throws {
        let path = try file(), original = Data("original evidence".utf8)
        try original.write(to: path)
        let journal = PM5RecoveryJournal(location: { path }, writer: { data, destination in
            if destination == path { throw CocoaError(.fileWriteOutOfSpace) }
            try PM5SecureStorage.save(data, to: destination)
        })
        do { _ = try await journal.load(); XCTFail("Expected invalid journal") } catch {}
        let inspection = try await journal.inspectDamagedJournal()
        do {
            _ = try await journal.recoverDamagedJournal(inspectionID: inspection.id, physicalStopConfirmed: true)
            XCTFail("Expected replacement failure")
        } catch {}
        let evidence = try await journal.exportRecoveryEvidence()
        XCTAssertEqual(evidence, original)
        let fresh = try await PM5RecoveryJournal(location: { path }).load()
        XCTAssertTrue(fresh.document.requiresFreshValidation)
    }
    func testExportKeepsOriginalAfterReplacementCommitThenFailure() async throws {
        try await checkFailedReplacementExport(partial: false)
    }
    func testExportKeepsOriginalAcrossRelaunchAfterPartialReplacement() async throws {
        try await checkFailedReplacementExport(partial: true)
    }
    private func checkFailedReplacementExport(partial: Bool) async throws {
        let path = try file(), original = Data("original damaged evidence".utf8)
        try original.write(to: path)
        let journal = PM5RecoveryJournal(location: { path }, writer: { data, destination in
            try PM5SecureStorage.save(destination == path && partial ? Data("partial replacement".utf8) : data, to: destination)
            if destination == path { throw CocoaError(.fileReadNoPermission) }
        })
        do { _ = try await journal.load(); XCTFail("Expected invalid journal") } catch {}
        let inspection = try await journal.inspectDamagedJournal()
        do {
            _ = try await journal.recoverDamagedJournal(inspectionID: inspection.id, physicalStopConfirmed: true)
            XCTFail("Expected failure after replacement")
        } catch {}
        let exported = try await journal.exportRecoveryEvidence()
        XCTAssertEqual(exported, original)
        let fresh = PM5RecoveryJournal(location: { path })
        do { _ = try await fresh.load() } catch {}
        let relaunchedExport = try await fresh.exportRecoveryEvidence()
        XCTAssertEqual(relaunchedExport, original)
        if partial {
            _ = try await fresh.inspectDamagedJournal()
            let newlyInspected = try await fresh.exportRecoveryEvidence()
            XCTAssertEqual(newlyInspected, Data("partial replacement".utf8))
        }
    }

    func testStaleValidationIDCannotClearNewRecoveryRequirement() async throws {
        let path = try file(); try Data("broken".utf8).write(to: path)
        let journal = await blocked(path)
        let inspection = try await journal.inspectDamagedJournal()
        let result = try await journal.recoverDamagedJournal(inspectionID: inspection.id, physicalStopConfirmed: true)
        let wrong = try await journal.confirmFreshValidation(resetID: UUID())
        XCTAssertEqual(wrong.document.resetID, result.snapshot.document.resetID)
        XCTAssertTrue(wrong.document.requiresFreshValidation)
    }

    func testDeletedCreatedJournalIsDamageNotFirstRun() async throws {
        let path = try file()
        let journal = PM5RecoveryJournal(location: { path })
        _ = try await journal.load()
        _ = try await journal.requireRFRecovery(PM5DeviceContext(transport: "Wi-Fi", endpoint: "192.168.1.20:18888"))
        let marker = path.appendingPathExtension("created")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        try FileManager.default.removeItem(at: path)
        let relaunched = PM5RecoveryJournal(location: { path })
        do {
            _ = try await relaunched.load()
            XCTFail("Expected missing created journal to read as damaged")
        } catch { XCTAssertEqual(error as? PM5RecoveryJournal.JournalError, .damaged) }
    }

    func testMissingCreatedJournalCanBeReplacedWithoutQuarantine() async throws {
        let path = try file()
        let journal = PM5RecoveryJournal(location: { path })
        _ = try await journal.load()
        _ = try await journal.requireRFRecovery(PM5DeviceContext(transport: "Wi-Fi", endpoint: "192.168.1.20:18888"))
        try FileManager.default.removeItem(at: path)
        let relaunched = await blocked(path)
        let inspection = try await relaunched.inspectDamagedJournal()
        XCTAssertTrue(inspection.sourceMissing)
        XCTAssertEqual(inspection.byteCount, 0)
        let result = try await relaunched.recoverDamagedJournal(inspectionID: inspection.id, physicalStopConfirmed: true)
        XCTAssertNil(result.quarantineFilename)
        XCTAssertTrue(result.snapshot.document.requiresFreshValidation)
        let fresh = try await PM5RecoveryJournal(location: { path }).load()
        XCTAssertTrue(fresh.document.requiresFreshValidation)
    }

    func testMissingJournalAfterFailedReplacementKeepsEarlierQuarantineReachable() async throws {
        let path = try file(), damaged = Data("damaged evidence".utf8)
        let created = PM5RecoveryJournal(location: { path })
        _ = try await created.load()
        _ = try await created.requireRFRecovery(PM5DeviceContext(transport: "Wi-Fi", endpoint: "192.168.1.20:18888"))
        try damaged.write(to: path)
        let failing = PM5RecoveryJournal(location: { path }, writer: { data, destination in
            if destination == path { throw CocoaError(.fileWriteOutOfSpace) }
            try PM5SecureStorage.save(data, to: destination)
        })
        do { _ = try await failing.load(); XCTFail("Expected invalid journal") } catch {}
        let inspection = try await failing.inspectDamagedJournal()
        XCTAssertFalse(inspection.sourceMissing)
        do {
            _ = try await failing.recoverDamagedJournal(inspectionID: inspection.id, physicalStopConfirmed: true)
            XCTFail("Expected replacement failure")
        } catch {}
        // The damaged original reached quarantine before the replacement failed;
        // only the journal file is missing now.
        let fresh = await blocked(path)
        let missing = try await fresh.inspectDamagedJournal()
        XCTAssertTrue(missing.sourceMissing)
        let result = try await fresh.recoverDamagedJournal(inspectionID: missing.id, physicalStopConfirmed: true)
        XCTAssertNil(result.quarantineFilename)
        XCTAssertTrue(result.snapshot.document.requiresFreshValidation)
        let reloaded = try await PM5RecoveryJournal(location: { path }).load()
        XCTAssertTrue(reloaded.document.requiresFreshValidation)
        let evidence = try await fresh.exportRecoveryEvidence()
        XCTAssertEqual(evidence, damaged)
    }

    func testAbsentJournalAndAbsentSentinelLoadAsCleanFirstRun() async throws {
        let path = try file()
        let snapshot = try await PM5RecoveryJournal(location: { path }).load()
        XCTAssertTrue(snapshot.document.rfContexts.isEmpty)
        XCTAssertNil(snapshot.document.ota)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.appendingPathExtension("created").path))
    }
}

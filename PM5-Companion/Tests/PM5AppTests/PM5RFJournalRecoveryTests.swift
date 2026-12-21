import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

final class PM5RFJournalRecoveryTests: XCTestCase {
    private func location() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("recovery.json")
    }
    private func context(_ index: Int) -> PM5DeviceContext {
        PM5DeviceContext(transport: "Wi-Fi", endpoint: "192.168.1.\(index):18888")
    }
    private func upload(_ index: Int) -> PM5FirmwareUploadRecord {
        PM5FirmwareUploadRecord(id: UUID(), filename: "firmware.bin", imageVersion: "test",
            imageSHA256: String(repeating: "a", count: 64), device: context(index), startedAt: Date())
    }
    func testCapacityFailurePreservesReadinessAndCanFreeSlot() async throws {
        let path = try location(), journal = PM5RecoveryJournal(location: { path })
        _ = try await journal.load()
        for index in 1...16 { _ = try await journal.requireRFRecovery(context(index)) }
        let bytes = try Data(contentsOf: path)
        do {
            _ = try await journal.requireRFRecovery(context(17))
            XCTFail("Expected capacity error")
        } catch PM5RecoveryJournal.JournalError.rfCapacityReached {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        // Both replacement and resolution must work without reloading after capacity failure.
        let replaced = try await journal.requireRFRecovery(context(1))
        let token = try XCTUnwrap(replaced.document.rfToken(for: context(1)))
        _ = try await journal.resolveOrphanedRFMarker(id: token, physicalStopConfirmed: true)
        let added = try await journal.requireRFRecovery(context(17))
        XCTAssertEqual(added.document.rfMarkers.count, 16)
        XCTAssertNotNil(added.document.rfToken(for: context(17)))
    }
    func testMissingAcknowledgementAndStaleTokenPreserveNewActivation() async throws {
        let path = try location(), journal = PM5RecoveryJournal(location: { path })
        _ = try await journal.load()
        let first = try await journal.requireRFRecovery(context(1))
        let old = try XCTUnwrap(first.document.rfToken(for: context(1)))
        let second = try await journal.requireRFRecovery(context(1))
        let current = try XCTUnwrap(second.document.rfToken(for: context(1)))
        let bytes = try Data(contentsOf: path)
        do {
            _ = try await journal.resolveOrphanedRFMarker(id: current, physicalStopConfirmed: false)
            XCTFail("Expected acknowledgement requirement")
        } catch PM5RecoveryJournal.JournalError.physicalStopRequired {} catch { XCTFail("Unexpected error: \(error)") }
        do {
            _ = try await journal.resolveOrphanedRFMarker(id: old, physicalStopConfirmed: true)
            XCTFail("Expected stale record error")
        } catch PM5RecoveryJournal.JournalError.staleRFRecord {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        let resolved = try await journal.resolveOrphanedRFMarker(id: current, physicalStopConfirmed: true)
        XCTAssertTrue(resolved.document.rfMarkers.isEmpty)
        XCTAssertTrue(resolved.document.requiresFreshValidation)
    }
    func testOnlySelectedMarkerRemovedAndOTAPreservedWithDurableValidationGate() async throws {
        let path = try location(), journal = PM5RecoveryJournal(location: { path })
        _ = try await journal.load()
        _ = try await journal.startUpload(upload(1))
        _ = try await journal.startUpload(upload(2))
        _ = try await journal.requireRFRecovery(context(1))
        let before = try await journal.requireRFRecovery(context(2))
        let token = try XCTUnwrap(before.document.rfToken(for: context(1)))
        let resolved = try await journal.resolveOrphanedRFMarker(id: token, physicalStopConfirmed: true)
        XCTAssertEqual(resolved.document.rfMarkers, before.document.rfMarkers.filter { $0.id != token })
        XCTAssertEqual(resolved.document.ota, before.document.ota)
        XCTAssertEqual(resolved.document.previousOTA, before.document.previousOTA)
        let reset = try XCTUnwrap(resolved.document.resetID)
        let restored = PM5RecoveryJournal(location: { path })
        let loaded = try await restored.load()
        XCTAssertEqual(loaded.document.resetID, reset)
        let staleValidation = try await restored.confirmFreshValidation(resetID: UUID())
        XCTAssertEqual(staleValidation.document.resetID, reset)
        let second = try XCTUnwrap(loaded.document.rfToken(for: context(2)))
        let again = try await restored.resolveOrphanedRFMarker(id: second, physicalStopConfirmed: true)
        XCTAssertEqual(again.document.resetID, reset)
        let fresh = try await restored.confirmFreshValidation(resetID: reset)
        XCTAssertFalse(fresh.document.requiresFreshValidation)
        let relaunched = try await PM5RecoveryJournal(location: { path }).load()
        XCTAssertFalse(relaunched.document.requiresFreshValidation)
    }
    func testExistingCorruptionResetSidecarRetainsSameValidationToken() async throws {
        let path = try location(), initial = PM5RecoveryJournal(location: { path })
        _ = try await initial.load()
        let before = try await initial.requireRFRecovery(context(1))
        let token = try XCTUnwrap(before.document.rfToken(for: context(1)))
        let reset = UUID()
        try Data(reset.uuidString.utf8).write(to: path.appendingPathExtension("revalidation-required"))
        let journal = PM5RecoveryJournal(location: { path })
        _ = try await journal.load()
        let resolved = try await journal.resolveOrphanedRFMarker(id: token, physicalStopConfirmed: true)
        XCTAssertEqual(resolved.document.resetID, reset)
        let restored = PM5RecoveryJournal(location: { path })
        let loaded = try await restored.load()
        XCTAssertEqual(loaded.document.resetID, reset)
        let validated = try await restored.confirmFreshValidation(resetID: reset)
        XCTAssertFalse(validated.document.requiresFreshValidation)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.appendingPathExtension("revalidation-required").path))
    }
    func testFailedResolutionWritePreservesSourceAndRequiresReload() async throws {
        let path = try location(), initial = PM5RecoveryJournal(location: { path })
        _ = try await initial.load()
        let before = try await initial.requireRFRecovery(context(1))
        let token = try XCTUnwrap(before.document.rfToken(for: context(1)))
        let bytes = try Data(contentsOf: path)
        let failing = PM5RecoveryJournal(location: { path }, writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        _ = try await failing.load()
        do { _ = try await failing.resolveOrphanedRFMarker(id: token, physicalStopConfirmed: true); XCTFail("Expected write failure") }
        catch { XCTAssertEqual((error as NSError).code, CocoaError.fileWriteOutOfSpace.rawValue) }
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        do { _ = try await failing.confirmRFShutdown(context(1)); XCTFail("Expected reload requirement") }
        catch PM5RecoveryJournal.JournalError.needsReload {} catch { XCTFail("Unexpected error: \(error)") }
        let loaded = try await failing.load()
        XCTAssertEqual(loaded.document, before.document)
    }
}

import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

final class PM5VaultRecoveryTests: XCTestCase {
    private func fixture(writer: @escaping @Sendable (Data, URL) throws -> Void = { try PM5SecureStorage.save($0, to: $1) }) throws -> (URL, PM5VaultStorage) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return (root, PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") }, dumpLocation: { root.appendingPathComponent("dumps.json") }, writer: writer))
    }
    func testConfirmationAndFingerprintRequired() async throws {
        let (root, storage) = try fixture()
        let path = root.appendingPathComponent("tags.json")
        try Data("broken".utf8).write(to: path)
        _ = await storage.load()
        let initialEvidence = try await storage.exportVaultEvidence(.tags)
        XCTAssertEqual(initialEvidence, Data("broken".utf8))
        let inspection = try await storage.inspectDamagedVault(.tags)
        do { _ = try await storage.recoverDamagedVault(.tags, inspectionID: inspection.id, acknowledgeLoss: false); XCTFail() } catch {}
        XCTAssertEqual(try Data(contentsOf: path), Data("broken".utf8))
        try Data("changed".utf8).write(to: path)
        do { _ = try await storage.recoverDamagedVault(.tags, inspectionID: inspection.id, acknowledgeLoss: true); XCTFail() } catch {}
        XCTAssertEqual(try Data(contentsOf: path), Data("changed".utf8))
    }
    func testHealthyAndMissingRefused() async throws {
        let (root, storage) = try fixture()
        try Data("[]".utf8).write(to: root.appendingPathComponent("tags.json"))
        _ = await storage.load()
        for kind in PM5VaultStorage.VaultKind.allCases {
            do { _ = try await storage.inspectDamagedVault(kind); XCTFail() } catch {}
        }
    }
    func testRecoveryPreservesOtherVaultAndResumesWrites() async throws {
        let (root, storage) = try fixture()
        let dump = SavedDump(name: "keep", family: "Test", uid: "1", bytes: Data([1]))
        let healthy = try JSONEncoder().encode([dump])
        try healthy.write(to: root.appendingPathComponent("dumps.json"))
        try Data("broken".utf8).write(to: root.appendingPathComponent("tags.json"))
        _ = await storage.load()
        let inspection = try await storage.inspectDamagedVault(.tags)
        let result = try await storage.recoverDamagedVault(.tags, inspectionID: inspection.id, acknowledgeLoss: true)
        XCTAssertNil(result.tagError)
        XCTAssertEqual(result.dumps, [dump])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("dumps.json")), healthy)
        _ = try await storage.addTag(SavedTag(uid: "new", label: "new"))
        let evidence = try await storage.exportVaultEvidence(.tags)
        XCTAssertEqual(evidence, Data("broken".utf8))
    }
    func testFailureAfterReplacementExportsOriginalAcrossRelaunch() async throws {
        let (root, storage) = try fixture(writer: { bytes, path in
            try PM5SecureStorage.save(bytes, to: path)
            throw CocoaError(.fileWriteUnknown)
        })
        try Data("broken".utf8).write(to: root.appendingPathComponent("tags.json"))
        _ = await storage.load()
        let inspection = try await storage.inspectDamagedVault(.tags)
        do { _ = try await storage.recoverDamagedVault(.tags, inspectionID: inspection.id, acknowledgeLoss: true); XCTFail() } catch {}
        let evidence = try await storage.exportVaultEvidence(.tags)
        XCTAssertEqual(evidence, Data("broken".utf8))
        let relaunched = PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") }, dumpLocation: { root.appendingPathComponent("dumps.json") })
        _ = await relaunched.load()
        let preserved = try await relaunched.exportVaultEvidence(.tags)
        XCTAssertEqual(preserved, evidence)
    }
    func testNonRegularUnrecoverableWhileOversizedVaultQuarantinesWhole() async throws {
        let (root, storage) = try fixture()
        let path = root.appendingPathComponent("tags.json")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        do { _ = try await storage.inspectDamagedVault(.tags); XCTFail() } catch {}
        try FileManager.default.removeItem(at: path)
        let oversized = 16 * 1024 * 1024 + 1
        try Data(repeating: 0, count: oversized).write(to: path)
        // Oversized vaults cannot load or export, but quarantine preserves them whole.
        let inspection = try await storage.inspectDamagedVault(.tags)
        XCTAssertEqual(inspection.byteCount, UInt64(oversized))
        do { _ = try await storage.exportVaultEvidence(.tags); XCTFail("Export must stay bounded") } catch {}
        let snapshot = try await storage.recoverDamagedVault(.tags, inspectionID: inspection.id, acknowledgeLoss: true)
        XCTAssertNil(snapshot.tagError)
        XCTAssertEqual(try String(decoding: Data(contentsOf: path), as: UTF8.self), "[]")
        let archives = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("tags.json.damaged-") }
        XCTAssertEqual(archives.count, 1)
        XCTAssertEqual(try PM5BoundedFile.digestAndSize(of: archives[0]).size, UInt64(oversized))
        _ = try await storage.addTag(SavedTag(uid: "after", label: "recovered"))
    }

    func testRecoveryReusesIdenticalExistingArchive() async throws {
        let (root, storage) = try fixture()
        let path = root.appendingPathComponent("dumps.json")
        let damaged = Data("identical corruption".utf8)
        try damaged.write(to: path)
        // An archive with identical bytes left by an earlier failed attempt.
        let existing = root.appendingPathComponent("dumps.json.damaged-prior.json")
        try damaged.write(to: existing)
        _ = await storage.load()
        let inspection = try await storage.inspectDamagedVault(.dumps)
        _ = try await storage.recoverDamagedVault(.dumps, inspectionID: inspection.id, acknowledgeLoss: true)
        let archives = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("dumps.json.damaged-") }
        XCTAssertEqual(archives.map(\.lastPathComponent), [existing.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: path), Data("[]".utf8))
        let evidence = try await storage.exportVaultEvidence(.dumps)
        XCTAssertEqual(evidence, damaged)
    }

    func testArchiveCapacityNeverDeletesOriginals() async throws {
        let (root, storage) = try fixture()
        let path = root.appendingPathComponent("dumps.json")
        for index in 0..<8 {
            try Data("original \(index)".utf8).write(to: path)
            _ = await storage.load()
            let inspection = try await storage.inspectDamagedVault(.dumps)
            _ = try await storage.recoverDamagedVault(.dumps, inspectionID: inspection.id, acknowledgeLoss: true)
        }
        try Data("ninth".utf8).write(to: path)
        let inspection = try await storage.inspectDamagedVault(.dumps)
        do { _ = try await storage.recoverDamagedVault(.dumps, inspectionID: inspection.id, acknowledgeLoss: true); XCTFail() } catch {}
        XCTAssertEqual(try Data(contentsOf: path), Data("ninth".utf8))
        let archives = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("dumps.json.damaged-") }
        XCTAssertEqual(archives.count, 8)
        XCTAssertEqual(Set(try archives.map { try Data(contentsOf: $0) }), Set((0..<8).map { Data("original \($0)".utf8) }))
    }

    func testFailureBeforeReplacementPreservesOriginalInQuarantine() async throws {
        let (root, storage) = try fixture(writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        let path = root.appendingPathComponent("dumps.json")
        try Data("broken".utf8).write(to: path)
        _ = await storage.load()
        let inspection = try await storage.inspectDamagedVault(.dumps)
        do { _ = try await storage.recoverDamagedVault(.dumps, inspectionID: inspection.id, acknowledgeLoss: true); XCTFail() } catch {}
        // The move preserved the original before the empty replacement failed.
        let archives = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("dumps.json.damaged-") }
        XCTAssertEqual(archives.count, 1)
        XCTAssertEqual(try Data(contentsOf: archives[0]), Data("broken".utf8))
        let evidence = try await storage.exportVaultEvidence(.dumps)
        XCTAssertEqual(evidence, Data("broken".utf8))
    }

    func testNewInspectionExportsNewCorruptionInsteadOfPreviousArchive() async throws {
        let (root, storage) = try fixture()
        let path = root.appendingPathComponent("tags.json")
        try Data("first corruption".utf8).write(to: path)
        _ = await storage.load()
        let first = try await storage.inspectDamagedVault(.tags)
        _ = try await storage.recoverDamagedVault(.tags, inspectionID: first.id, acknowledgeLoss: true)
        let second = Data("new corruption".utf8)
        try second.write(to: path)
        _ = await storage.load()
        _ = try await storage.inspectDamagedVault(.tags)
        let evidence = try await storage.exportVaultEvidence(.tags)
        XCTAssertEqual(evidence, second)
        try Data("changed after inspection".utf8).write(to: path)
        do { _ = try await storage.exportVaultEvidence(.tags); XCTFail("Changed inspection must not export stale evidence") } catch {}
    }

}

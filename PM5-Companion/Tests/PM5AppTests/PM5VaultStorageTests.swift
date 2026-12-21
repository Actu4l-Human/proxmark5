import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

final class PM5VaultStorageTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    @MainActor
    func testIOLeavesMainActorAndDoesNotBlockUIWhileCommitIsPaused() async throws {
        let root = try directory()
        let entered = expectation(description: "Storage writer reached")
        let gate = DispatchSemaphore(value: 0)
        let storage = PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
            dumpLocation: { root.appendingPathComponent("dumps.json") }, writer: { bytes, url in
                XCTAssertFalse(Thread.isMainThread)
                entered.fulfill()
                guard gate.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileWriteUnknown) }
                try PM5SecureStorage.save(bytes, to: url)
            })
        _ = await storage.load()
        let dump = SavedDump(name: "backup", family: "Test", uid: "Test", bytes: Data([1]))
        let commit = Task { try await storage.addDump(dump) }
        await fulfillment(of: [entered], timeout: 2)
        // This continuation runs on MainActor while the storage executor is blocked.
        XCTAssertTrue(Thread.isMainThread)
        gate.signal()
        let snapshot = try await commit.value
        XCTAssertEqual(snapshot.dumps, [dump])
    }

    func testConcurrentAddsUseCanonicalActorStateWithoutLostUpdates() async throws {
        let root = try directory()
        let storage = PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                      dumpLocation: { root.appendingPathComponent("dumps.json") })
        _ = await storage.load()
        let first = SavedDump(name: "one", family: "Test", uid: "Test", bytes: Data([1]))
        let second = SavedDump(name: "two", family: "Test", uid: "Test", bytes: Data([2]))
        async let a = storage.addDump(first)
        async let b = storage.addDump(second)
        let snapshots = try await [a, b]
        let newest = try XCTUnwrap(snapshots.max { $0.version < $1.version })
        XCTAssertEqual(Set(newest.dumps.map(\.id)), Set([first.id, second.id]))
        let disk = try JSONDecoder().decode([SavedDump].self, from: Data(contentsOf: root.appendingPathComponent("dumps.json")))
        XCTAssertEqual(disk, newest.dumps)
    }

    func testFailedCommitPreservesPriorSnapshotAndFile() async throws {
        let root = try directory()
        let path = root.appendingPathComponent("dumps.json")
        let original = SavedDump(name: "original", family: "Test", uid: "Test", bytes: Data([1]))
        let bytes = try JSONEncoder().encode([original])
        try bytes.write(to: path)
        let storage = PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
            dumpLocation: { path }, writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        _ = await storage.load()
        do {
            _ = try await storage.addDump(SavedDump(name: "new", family: "Test", uid: "Test", bytes: Data([2])))
            XCTFail("Expected commit failure")
        } catch let failure as PM5VaultStorage.Failure {
            XCTAssertEqual(failure.snapshot.dumps, [original])
        }
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }

    func testImportIsBoundedAndCannotOverwriteUnreadableVault() async throws {
        let root = try directory()
        let path = root.appendingPathComponent("dumps.json")
        let corrupt = Data("broken".utf8)
        try corrupt.write(to: path)
        let storage = PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") }, dumpLocation: { path })
        _ = await storage.load()
        let input = root.appendingPathComponent("input.bin")
        try Data([1, 2]).write(to: input)
        do { _ = try await storage.importDump(from: input); XCTFail("Expected blocked vault") }
        catch { XCTAssertTrue(error is PM5VaultStorage.Failure) }
        XCTAssertEqual(try Data(contentsOf: path), corrupt)
        try Data("[]".utf8).write(to: path)
        _ = await storage.load(onlyFailed: true)
        let imported = try await storage.importDump(from: input)
        XCTAssertEqual(imported.dump.bytes, Data([1, 2]))
        for (filename, count) in [("oversized.bin", 1024 * 1024 + 1),
                                  ("oversized.json", PM5ArchiveStore.maximumImportBytes + 1)] {
            let oversized = root.appendingPathComponent(filename)
            try Data(repeating: 1, count: count).write(to: oversized)
            do { _ = try await storage.importDump(from: oversized); XCTFail("Expected size rejection") }
            catch { XCTAssertTrue(error is PM5VaultStorage.Failure) }
        }
        let disk = try JSONDecoder().decode([SavedDump].self, from: Data(contentsOf: path))
        XCTAssertEqual(disk, [imported.dump])
    }

    func testDeleteUsesIDsAfterOtherMutationsRatherThanOldOffsets() async throws {
        let root = try directory()
        let storage = PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                      dumpLocation: { root.appendingPathComponent("dumps.json") })
        _ = await storage.load()
        let first = SavedTag(uid: "one", label: "First")
        let second = SavedTag(uid: "two", label: "Second")
        _ = try await storage.addTag(first)
        _ = try await storage.addTag(second)
        let snapshot = try await storage.deleteTags(ids: [first.id])
        XCTAssertEqual(snapshot.tags, [second])
    }
    func testCancelledCommitDoesNotWriteOrBlockHealthyVault() async throws {
        let root = try directory()
        let storage = PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                      dumpLocation: { root.appendingPathComponent("dumps.json") })
        _ = await storage.load()
        let dump = SavedDump(name: "cancelled", family: "Test", uid: "Test", bytes: Data([1]))
        let operation = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await storage.addDump(dump)
        }
        do { _ = try await operation.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("dumps.json").path))
        let snapshot = try await storage.addDump(dump)
        XCTAssertNil(snapshot.dumpError)
        XCTAssertEqual(snapshot.dumps, [dump])
    }

    func testJSONExportAndImportRoundTripPreservesBytesAndMetadata() async throws {
        let root = try directory()
        let storage = PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                      dumpLocation: { root.appendingPathComponent("dumps.json") })
        _ = await storage.load()
        let original = try JSONDecoder().decode(SavedDump.self, from: Data("""
            {"id":"00000000-0000-0000-0000-000000000001","name":"capture","family":"Test","uid":"Test","bytes":"AAH/","createdAt":123456789,"notes":"retained"}
            """.utf8))
        let bytes = try await storage.exportDump(original, json: true)
        let input = root.appendingPathComponent("input.json")
        try bytes.write(to: input)
        let result = try await storage.importDump(from: input)
        XCTAssertEqual(result.dump.name, original.name)
        XCTAssertEqual(result.dump.family, original.family)
        XCTAssertEqual(result.dump.uid, original.uid)
        XCTAssertEqual(result.dump.bytes, original.bytes)
        XCTAssertEqual(result.dump.notes, original.notes)
        XCTAssertEqual(result.dump.createdAt, Date(timeIntervalSinceReferenceDate: 123_456_789))
        XCTAssertNotEqual(result.dump.id, original.id)
        let binary = try await storage.exportDump(result.dump, json: false)
        XCTAssertEqual(binary, original.bytes)
    }

    func testMaximumDumpJSONExportCanBeImported() async throws {
        let root = try directory()
        let storage = PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                      dumpLocation: { root.appendingPathComponent("dumps.json") })
        _ = await storage.load()
        let original = SavedDump(name: "erased flash", family: "Raw", uid: "Unknown",
                                 bytes: Data(repeating: 0xff, count: 1024 * 1024))
        _ = try await storage.addDump(original)
        let exported = try await storage.exportDump(original, json: true)
        let input = root.appendingPathComponent("erased.json")
        try exported.write(to: input)
        let imported = try await storage.importDump(from: input)
        XCTAssertEqual(imported.dump.bytes, original.bytes)
        XCTAssertEqual(imported.dump.name, "erased flash")
        XCTAssertNotEqual(imported.dump.id, original.id)
    }

    func testLegacyEscapedMaximumDumpJSONCanBeImported() async throws {
        let root = try directory()
        let storage = PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                      dumpLocation: { root.appendingPathComponent("dumps.json") })
        _ = await storage.load()
        // A 1 MiB all-FF payload has 1,398,101 base64 slashes followed by w==.
        // Older default JSONEncoder exports escape every slash as \\/.
        let legacy = """
            {"id":"00000000-0000-0000-0000-000000000002","name":"legacy","family":"Raw","uid":"Unknown","bytes":"\(String(repeating: "\\/", count: 1_398_101))w==","createdAt":123456789,"notes":""}
            """
        let input = root.appendingPathComponent("legacy.json")
        try Data(legacy.utf8).write(to: input)
        let imported = try await storage.importDump(from: input)
        XCTAssertEqual(imported.dump.bytes, Data(repeating: 0xff, count: 1024 * 1024))
        XCTAssertEqual(imported.dump.name, "legacy")
    }

    func testMaximumValidMetadataAndPayloadJSONExportCanBeImported() async throws {
        let root = try directory()
        let storage = PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                      dumpLocation: { root.appendingPathComponent("dumps.json") })
        _ = await storage.load()
        // Combining marks keep notes at 2,048 graphemes while filling the
        // entire 1 MiB metadata budget. The other 2,375 graphemes are NULs,
        // each of which expands from one UTF-8 byte to six JSON bytes.
        let original = SavedDump(name: String(repeating: "\u{0000}", count: 120),
                                 family: String(repeating: "\u{0000}", count: 80),
                                 uid: String(repeating: "\u{0000}", count: 128),
                                 bytes: Data(repeating: 0xff, count: 1024 * 1024),
                                 notes: "x" + String(repeating: "\u{0301}", count: 523_100)
                                     + String(repeating: "\u{0000}", count: 2047))
        _ = try await storage.addDump(original)
        let exported = try await storage.exportDump(original, json: true)
        // Free the collection metadata budget before restoring the export.
        _ = try await storage.deleteDumps(ids: [original.id])
        let input = root.appendingPathComponent("metadata.json")
        try exported.write(to: input)
        let imported = try await storage.importDump(from: input)
        XCTAssertEqual(imported.dump.bytes, original.bytes)
        XCTAssertEqual(imported.dump.name, original.name)
        XCTAssertEqual(imported.dump.family, original.family)
        XCTAssertEqual(imported.dump.uid, original.uid)
        XCTAssertEqual(imported.dump.notes, original.notes)
    }

    func testDumpCapacityRejectionAllowsImmediateDeleteAndReplacement() async throws {
        // Record count, aggregate payload, and per-record metadata each reject
        // the candidate without making the already loaded vault unavailable.
        let fixtures: [[SavedDump]] = [
            (0..<512).map { SavedDump(name: "dump \($0)", family: "Test", uid: "Test", bytes: Data([1])) },
            (0..<8).map { SavedDump(name: "dump \($0)", family: "Test", uid: "Test", bytes: Data(repeating: 1, count: 1024 * 1024)) },
            [SavedDump(name: "original", family: "Test", uid: "Test", bytes: Data([1]))]
        ]
        for (index, originals) in fixtures.enumerated() {
            let root = try directory()
            let path = root.appendingPathComponent("dumps.json")
            let bytes = try JSONEncoder().encode(originals)
            try bytes.write(to: path)
            let storage = PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") }, dumpLocation: { path })
            _ = await storage.load()
            let candidate = SavedDump(name: "candidate", family: "Test", uid: "Test", bytes: Data([2]),
                                      notes: index == 2 ? String(repeating: "x", count: 2049) : "")
            do { _ = try await storage.addDump(candidate); XCTFail("Expected validation rejection") }
            catch let failure as PM5VaultStorage.Failure {
                XCTAssertNil(failure.snapshot.dumpError)
                XCTAssertEqual(failure.snapshot.dumps, originals)
            }
            XCTAssertEqual(try Data(contentsOf: path), bytes)
            let deleted = try await storage.deleteDumps(ids: [originals[0].id])
            XCTAssertNil(deleted.dumpError)
            XCTAssertEqual(deleted.dumps, Array(originals.dropFirst()))
            let replacement = SavedDump(name: "replacement", family: "Test", uid: "Test", bytes: Data([3]))
            let added = try await storage.addDump(replacement)
            XCTAssertEqual(added.dumps, [replacement] + Array(originals.dropFirst()))
            XCTAssertEqual(try JSONDecoder().decode([SavedDump].self, from: Data(contentsOf: path)), added.dumps)
        }
    }

    func testTagCapacityRejectionAllowsImmediateDeleteAndReplacement() async throws {
        let root = try directory()
        let path = root.appendingPathComponent("tags.json")
        let originals = (0..<2048).map { SavedTag(uid: "\($0)", label: "Tag") }
        let bytes = try JSONEncoder().encode(originals)
        try bytes.write(to: path)
        let storage = PM5VaultStorage(tagLocation: { path }, dumpLocation: { root.appendingPathComponent("dumps.json") })
        _ = await storage.load()
        do { _ = try await storage.addTag(SavedTag(uid: "overflow", label: "Tag")); XCTFail("Expected capacity rejection") }
        catch let failure as PM5VaultStorage.Failure {
            XCTAssertNil(failure.snapshot.tagError)
            XCTAssertEqual(failure.snapshot.tags, originals)
        }
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        let deleted = try await storage.deleteTags(ids: [originals[0].id])
        XCTAssertNil(deleted.tagError)
        let replacement = SavedTag(uid: "replacement", label: "Tag")
        let added = try await storage.addTag(replacement)
        XCTAssertEqual(added.tags, [replacement] + Array(originals.dropFirst()))
        XCTAssertEqual(try JSONDecoder().decode([SavedTag].self, from: Data(contentsOf: path)), added.tags)
    }

    func testFailedIORequiresReloadBeforeDeletion() async throws {
        let root = try directory()
        let path = root.appendingPathComponent("tags.json")
        let original = SavedTag(uid: "original", label: "Tag")
        let bytes = try JSONEncoder().encode([original])
        try bytes.write(to: path)
        let storage = PM5VaultStorage(tagLocation: { path }, dumpLocation: { root.appendingPathComponent("dumps.json") },
                                      writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        _ = await storage.load()
        do { _ = try await storage.addTag(SavedTag(uid: "new", label: "Tag")); XCTFail("Expected IO failure") }
        catch let failure as PM5VaultStorage.Failure { XCTAssertNotNil(failure.snapshot.tagError) }
        do { _ = try await storage.deleteTags(ids: [original.id]); XCTFail("Expected reload requirement") }
        catch let failure as PM5VaultStorage.Failure {
            XCTAssertNotNil(failure.snapshot.tagError)
            XCTAssertEqual(failure.snapshot.tags, [original])
        }
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }

    func testEncodedFileSizeRejectionAllowsImmediateDeleteAndReplacement() async throws {
        let root = try directory()
        let path = root.appendingPathComponent("dumps.json")
        // JSON escapes the control characters to six bytes each. The loaded
        // collection is below 16 MiB; adding 1 MiB crosses that encoded limit
        // while staying within the 8 MiB payload and 1 MiB metadata limits.
        let originals = (0..<500).map {
            SavedDump(name: "dump \($0)", family: "Test", uid: "Test",
                      bytes: Data(repeating: 1, count: 14_680), notes: String(repeating: "\u{0000}", count: 2000))
        }
        let bytes = try JSONEncoder().encode(originals)
        try bytes.write(to: path)
        let storage = PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") }, dumpLocation: { path })
        let loaded = await storage.load()
        XCTAssertNil(loaded.dumpError)
        let candidate = SavedDump(name: "candidate", family: "Test", uid: "Test", bytes: Data(repeating: 2, count: 1024 * 1024))
        do { _ = try await storage.addDump(candidate); XCTFail("Expected encoded size rejection") }
        catch let failure as PM5VaultStorage.Failure {
            XCTAssertEqual(failure.message, PM5StorageError.fileTooLarge(maximumBytes: 16 * 1024 * 1024).localizedDescription)
            XCTAssertNil(failure.snapshot.dumpError)
            XCTAssertEqual(failure.snapshot.dumps, originals)
        }
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        _ = try await storage.deleteDumps(ids: Set(originals.prefix(100).map(\.id)))
        let added = try await storage.addDump(candidate)
        XCTAssertNil(added.dumpError)
        XCTAssertEqual(added.dumps, [candidate] + Array(originals.dropFirst(100)))
        XCTAssertEqual(try JSONDecoder().decode([SavedDump].self, from: Data(contentsOf: path)), added.dumps)
    }

}

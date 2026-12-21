import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

final class PM5VaultBackupTests: XCTestCase {
    private let passphrase = "vault-test passphrase"

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func vault(in root: URL, writer: @escaping @Sendable (Data, URL) throws -> Void = {
        try PM5SecureStorage.save($0, to: $1)
    }) -> PM5VaultStorage {
        PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                        dumpLocation: { root.appendingPathComponent("dumps.json") }, writer: writer)
    }

    private func jpeg(width: Int = 2) throws -> Data {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: width, height: 3, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: 0.4, green: 0.2, blue: 0.7, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: 3))
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithData(bytes as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, try XCTUnwrap(canvas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return bytes as Data
    }

    private func writeBackup(_ bytes: Data, in root: URL) throws -> URL {
        let file = root.appendingPathComponent("backup.pm5vault")
        try bytes.write(to: file)
        return file
    }

    func testRepeatedTagSavePreservesOriginalIDAndAnnotations() async throws {
        let root = try directory()
        let storage = vault(in: root)
        _ = await storage.load()
        let original = SavedTag(uid: "04A1B2C3", label: "ISO 15693")
        _ = try await storage.addTag(original)
        var edited = original
        edited.label = " Travel "
        edited.collection = "  Workshop  "
        edited.notes = "\nSpare key\n"
        edited.photoJPEG = try jpeg()
        _ = try await storage.updateTag(edited)
        let otherFamily = SavedTag(uid: original.uid, label: "EM410x LF")
        _ = try await storage.addTag(otherFamily)
        let afterSave = try await storage.addTag(SavedTag(uid: original.uid, label: original.label))
        let record = try XCTUnwrap(afterSave.tags.first)
        XCTAssertEqual(afterSave.tags.count, 2)
        XCTAssertEqual(record.id, original.id)
        XCTAssertEqual(record.label, "Travel")
        XCTAssertEqual(record.collection, "Workshop")
        XCTAssertEqual(record.notes, "Spare key")
        XCTAssertEqual(record.photoJPEG, edited.photoJPEG)
        let reloaded = await vault(in: root).load()
        XCTAssertEqual(reloaded.tags, [record, otherFamily])
    }

    func testLegacyTagIdentityAndFamilySurviveRenameAndReload() async throws {
        let root = try directory()
        let legacy = """
        [{"id":"00000000-0000-0000-0000-000000000001","uid":"AABBCCDD","atqa":"","sak":"","ats":"",
          "timestamp":123456789,"label":"EM410x LF"}]
        """
        try Data(legacy.utf8).write(to: root.appendingPathComponent("tags.json"))
        let storage = vault(in: root)
        let loaded = await storage.load()
        var tag = try XCTUnwrap(loaded.tags.first)
        XCTAssertEqual(tag.scanFamily, .em410x)
        XCTAssertNil(tag.collection)
        XCTAssertNil(tag.notes)
        XCTAssertNil(tag.photoJPEG)
        tag.label = "Lobby"
        _ = try await storage.updateTag(tag)
        let reopened = vault(in: root)
        _ = await reopened.load()
        let rescanned = try await reopened.addTag(SavedTag(uid: "AABBCCDD", label: "EM410x LF"))
        XCTAssertEqual(rescanned.tags.map(\.id), [tag.id])
        XCTAssertEqual(rescanned.tags.first?.label, "Lobby")
    }

    func testMetadataRejectsNonJPEGAndOversizedDimensionsWithoutChangingDump() async throws {
        let root = try directory()
        let storage = vault(in: root)
        _ = await storage.load()
        let dump = SavedDump(name: "Original", family: "Raw", uid: "01", bytes: Data([1, 2, 3]))
        _ = try await storage.addDump(dump)
        let path = root.appendingPathComponent("dumps.json")
        let originalFile = try Data(contentsOf: path)
        let oversized = try jpeg(width: 1025)
        for invalidPhoto in [Data("this is not a JPEG".utf8), oversized] {
            var edited = dump
            edited.name = "Edited"
            edited.photoJPEG = invalidPhoto
            do {
                _ = try await storage.updateDump(edited)
                XCTFail("Expected invalid photo to be rejected")
            } catch let failure as PM5VaultStorage.Failure {
                XCTAssertEqual(failure.snapshot.dumps, [dump])
                XCTAssertNil(failure.snapshot.dumpError)
            }
        }
        XCTAssertEqual(try Data(contentsOf: path), originalFile)
    }

    func testOverlongUTF8AnnotationsLeaveOriginalTagUnchanged() async throws {
        let root = try directory()
        let storage = vault(in: root)
        _ = await storage.load()
        let tag = SavedTag(uid: "01", label: "Original")
        _ = try await storage.addTag(tag)
        let oversized = [(String(repeating: "é", count: 41), ""), ("", String(repeating: "é", count: 1025))]
        for (collection, notes) in oversized {
            var edited = tag
            edited.collection = collection
            edited.notes = notes
            do {
                _ = try await storage.updateTag(edited)
                XCTFail("Expected annotation byte limit to reject the edit")
            } catch let failure as PM5VaultStorage.Failure {
                XCTAssertEqual(failure.snapshot.tags, [tag])
                XCTAssertNil(failure.snapshot.tagError)
            }
        }
        let reloaded = await vault(in: root).load()
        XCTAssertEqual(reloaded.tags, [tag])
    }

    func testDumpMetadataEditPreservesOriginalContentAndIdentity() async throws {
        let root = try directory()
        let storage = vault(in: root)
        _ = await storage.load()
        let dump = SavedDump(name: "Original", family: "Backup type A", uid: "01", bytes: Data([1, 2, 3]))
        _ = try await storage.addDump(dump)
        var edited = dump
        edited.name = " Renamed "
        edited.notes = "\nPinned\n"
        edited.collection = "  Work "
        edited.photoJPEG = try jpeg()
        let saved = try await storage.updateDump(edited)
        let record = try XCTUnwrap(saved.dumps.first)
        XCTAssertEqual(record.id, dump.id)
        XCTAssertEqual(record.name, "Renamed")
        XCTAssertEqual(record.notes, "Pinned")
        XCTAssertEqual(record.collection, "Work")
        XCTAssertEqual(record.photoJPEG, edited.photoJPEG)
        XCTAssertEqual(record.family, dump.family)
        XCTAssertEqual(record.bytes, dump.bytes)
        XCTAssertEqual(record.uid, dump.uid)
        XCTAssertEqual(record.createdAt, dump.createdAt)
    }

    func testInventoryImportSkipsExistingAndBatchDuplicatesWithoutReplacingAnnotations() async throws {
        let root = try directory()
        let storage = vault(in: root)
        _ = await storage.load()
        var original = SavedTag(uid: "04:A1:B2:C3", label: "My tag")
        original.notes = "Keep"
        _ = try await storage.addTag(original)
        let duplicate = SavedTag(uid: "04a1b2c3", label: "Inventory", scanFamily: .typeA)
        let fresh = SavedTag(uid: "AABBCCDD", label: "Inventory", scanFamily: .typeV)
        let anotherFamily = SavedTag(uid: fresh.uid, label: "Inventory", scanFamily: .em410x)
        let newBatch = [duplicate, fresh, anotherFamily, SavedTag(uid: fresh.uid, label: "Duplicate", scanFamily: .typeV)]
        let batch = try await storage.addInventoryTags(newBatch)
        XCTAssertEqual(batch.tags, [fresh, anotherFamily, original])
    }

    func testBackupRoundTripPreservesLocalEditsAndSkipsConflictsIdempotently() async throws {
        let sourceRoot = try directory()
        let source = vault(in: sourceRoot)
        _ = await source.load()
        var tag = SavedTag(uid: "04A1B2C3", label: "Travel")
        tag.collection = "Workshop"
        tag.notes = "Unique plaintext test annotation"
        tag.photoJPEG = try jpeg()
        _ = try await source.addTag(tag)
        var dump = SavedDump(name: "Memory", family: "Raw", uid: "01", bytes: Data([1, 2, 3]), notes: "Spare")
        dump.collection = "Memory collection"
        dump.photoJPEG = tag.photoJPEG
        _ = try await source.addDump(dump)
        let sealed = try await source.exportVaultBackup(password: passphrase)
        let next = try await source.exportVaultBackup(password: passphrase)
        XCTAssertNotEqual(sealed, next)
        XCTAssertNil(sealed.range(of: Data("Unique plaintext test annotation".utf8)))
        let file = try writeBackup(sealed, in: sourceRoot)

        let root = try directory()
        let destination = vault(in: root)
        var existingTag = tag
        existingTag.notes = "Local edit"
        _ = await destination.load()
        _ = try await destination.addTag(existingTag)
        let restored = try await destination.restoreVaultBackup(from: file, password: passphrase)
        XCTAssertEqual(restored.snapshot.tags, [existingTag])
        XCTAssertEqual(restored.snapshot.dumps, [dump])
        XCTAssertEqual(restored.summary.tagsAdded, 0)
        XCTAssertEqual(restored.summary.dumpsAdded, 1)
        XCTAssertEqual(restored.summary.conflicts, 1)
        let repeated = try await destination.restoreVaultBackup(from: file, password: passphrase)
        XCTAssertEqual(repeated.snapshot.tags, [existingTag])
        XCTAssertEqual(repeated.snapshot.dumps, [dump])
        XCTAssertEqual(repeated.summary.alreadyPresent, 1)
        let reopened = await vault(in: root).load()
        XCTAssertEqual(reopened.tags, [existingTag])
        let emptyVault = vault(in: try directory())
        _ = await emptyVault.load()
        let fullRestore = try await emptyVault.restoreVaultBackup(from: file, password: passphrase)
        XCTAssertEqual(fullRestore.snapshot.tags, [tag])
        XCTAssertEqual(fullRestore.snapshot.dumps, [dump])
        XCTAssertEqual(reopened.dumps, [dump])
    }

    func testWrongPasswordOrTamperedBackupNeverWritesToEitherStore() async throws {
        let sourceRoot = try directory()
        let source = vault(in: sourceRoot)
        _ = await source.load()
        _ = try await source.addTag(SavedTag(uid: "01", label: "Do not import"))
        let sealed = try await source.exportVaultBackup(password: passphrase)
        var altered = sealed
        altered[altered.count - 1] ^= 1
        let destinationRoot = try directory()
        let destination = vault(in: destinationRoot)
        _ = await destination.load()
        for (bytes, password) in [(sealed, "wrong password"), (altered, passphrase), (Data([0]), passphrase)] {
            let file = try writeBackup(bytes, in: sourceRoot)
            do {
                _ = try await destination.restoreVaultBackup(from: file, password: password)
                XCTFail("Expected restore to reject the file")
            } catch let failure as PM5VaultStorage.Failure {
                XCTAssertTrue(failure.snapshot.tags.isEmpty)
                XCTAssertTrue(failure.snapshot.dumps.isEmpty)
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destinationRoot.path), [])
    }

    func testAuthenticatedMalformedRecordsNeverPartiallyRestore() async throws {
        let root = try directory()
        let storage = vault(in: root)
        _ = await storage.load()
        var malformed = SavedDump(name: "Invalid photo", family: "Raw", uid: "01", bytes: Data([1]))
        malformed.photoJPEG = Data([0xff, 0xd8, 0xff, 0xd9])
        let sealed = try PM5VaultBackup.seal(
            .init(tags: [SavedTag(uid: "01", label: "Do not partially import")], dumps: [malformed]),
            password: passphrase
        )
        let file = try writeBackup(sealed, in: try directory())
        do {
            _ = try await storage.restoreVaultBackup(from: file, password: passphrase)
            XCTFail("Expected authenticated but invalid records to be rejected")
        } catch let failure as PM5VaultStorage.Failure {
            XCTAssertTrue(failure.snapshot.tags.isEmpty)
            XCTAssertTrue(failure.snapshot.dumps.isEmpty)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testRestorePreflightsBothVaultsBeforeWritingEither() async throws {
        let sourceRoot = try directory()
        let source = vault(in: sourceRoot)
        _ = await source.load()
        _ = try await source.addTag(SavedTag(uid: "01", label: "Do not partially import"))
        _ = try await source.addDump(SavedDump(name: "Extra", family: "Raw", uid: "01", bytes: Data([1])))
        let file = try writeBackup(try await source.exportVaultBackup(password: passphrase), in: sourceRoot)
        let root = try directory()
        let dumpsPath = root.appendingPathComponent("dumps.json")
        let originals = (0..<512).map { SavedDump(name: "Dump \($0)", family: "Raw", uid: "01", bytes: Data([2])) }
        let originalFile = try JSONEncoder().encode(originals)
        try originalFile.write(to: dumpsPath)
        let destination = vault(in: root)
        _ = await destination.load()
        do {
            _ = try await destination.restoreVaultBackup(from: file, password: passphrase)
            XCTFail("Expected restore to reject an over-capacity merge")
        } catch let failure as PM5VaultStorage.Failure {
            XCTAssertTrue(failure.snapshot.tags.isEmpty)
            XCTAssertEqual(failure.snapshot.dumps, originals)
            XCTAssertNil(failure.snapshot.dumpError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("tags.json").path))
        XCTAssertEqual(try Data(contentsOf: dumpsPath), originalFile)
    }

    func testSecondStoreWriteFailurePreservesExistingAndCanRetryWithoutDuplicates() async throws {
        let sourceRoot = try directory()
        let source = vault(in: sourceRoot)
        _ = await source.load()
        let imported = SavedTag(uid: "01", label: "Add")
        _ = try await source.addTag(imported)
        let dump = SavedDump(name: "Extra", family: "Raw", uid: "01", bytes: Data([1]))
        _ = try await source.addDump(dump)
        let file = try writeBackup(try await source.exportVaultBackup(password: passphrase), in: sourceRoot)
        let root = try directory()
        let destination = vault(in: root, writer: { data, url in
            if url.lastPathComponent == "dumps.json" { throw CocoaError(.fileWriteOutOfSpace) }
            try PM5SecureStorage.save(data, to: url)
        })
        _ = await destination.load()
        let existing = SavedTag(uid: "02", label: "Keep")
        _ = try await destination.addTag(existing)
        do {
            _ = try await destination.restoreVaultBackup(from: file, password: passphrase)
            XCTFail("Expected the second write to fail")
        } catch let failure as PM5VaultStorage.Failure {
            XCTAssertEqual(failure.snapshot.tags, [imported, existing])
            XCTAssertNotNil(failure.snapshot.dumpError)
        }
        let reloaded = vault(in: root)
        _ = await reloaded.load()
        let retried = try await reloaded.restoreVaultBackup(from: file, password: passphrase)
        XCTAssertEqual(retried.snapshot.tags, [imported, existing])
        XCTAssertEqual(retried.snapshot.dumps, [dump])
        XCTAssertEqual(retried.summary.alreadyPresent, 1)
    }
}

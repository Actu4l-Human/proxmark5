import ImageIO
import PM5Wire
import UniformTypeIdentifiers
import XCTest
@testable import PM5DesktopCore

final class TagLibraryTests: XCTestCase {
    private let dumpJSON = """
        {"id":"DE8842D0-265D-42CB-A04C-C5CFDBAA47D5","name":"Example tag","family":"NFC Type 2",
         "uid":"04112233445566","bytes":"AAECAwQ=","createdAt":12345,"notes":"Bench sample"}
        """

    func testCompanionDumpJSONRoundTripsWithAndWithoutAnnotations() throws {
        let (library, root) = try scratch()
        var fields = try object(Data(dumpJSON.utf8))
        let first = try imported(fields, into: library, at: root)
        XCTAssertEqual(try object(first.json()).keys.sorted(), fields.keys.sorted())
        XCTAssertNil(first.memory?.photoJPEG)
        XCTAssertNil(first.collection)

        let photo = try sampleJPEG()
        fields["photoJPEG"] = photo.base64EncodedString()
        fields["collection"] = "Bench tags"
        fields["bytes"] = "BAUG"
        fields["unreadSectors"] = [1, 39]
        let annotated = try imported(fields, into: library, at: root)
        let reloaded = try XCTUnwrap(library.list().compactMap(\.entry).first { $0.id == annotated.id })
        XCTAssertEqual(reloaded.memory?.photoJPEG, photo)
        XCTAssertEqual(reloaded.collection, "Bench tags")
        XCTAssertEqual(reloaded.memory?.bytes, Data([4, 5, 6]))
        XCTAssertNotEqual(first.id, reloaded.id, "Reusing the import UUID must not overwrite the first file")
        let exported = try object(reloaded.json())
        XCTAssertEqual(exported["photoJPEG"] as? String, photo.base64EncodedString())
        XCTAssertEqual(exported["collection"] as? String, "Bench tags")
        XCTAssertEqual(exported["unreadSectors"] as? [Int], [1, 39])
        XCTAssertEqual(exported["createdAt"] as? Double, 12345)
    }

    func testFobIdentityKeepsItsFormatAndExactDecodedDetailsAfterRename() throws {
        let (library, _) = try scratch()
        let identity = TagLibrary.Identity(uid: "02004E2C8A6", family: "HID Prox LF", lfFormat: .hid,
                                           detail: "26 bit · FC 113 · Card 25939")
        guard case .added(let entry) = try library.save(identity) else { return XCTFail("Couldn’t save fob") }
        _ = try library.edit(entry.id, name: "Renamed", notes: "Test fixture", collection: "Fobs")
        let record = try XCTUnwrap(library.list().first?.entry)
        XCTAssertNil(record.memory)
        XCTAssertEqual(record.identity?.uid, "02004E2C8A6")
        XCTAssertEqual(record.identity?.lfFormat, .hid)
        XCTAssertEqual(record.identity?.detail, "26 bit · FC 113 · Card 25939")
        XCTAssertEqual(record.name, "Renamed")
        XCTAssertEqual(record.collection, "Fobs")
        XCTAssertEqual(record.notes, "Test fixture")
        let (second, root) = try scratch()
        let restored = try imported(object(record.json()), into: second, at: root)
        XCTAssertEqual(restored.identity, record.identity)
        XCTAssertEqual(restored.collection, "Fobs")
    }

    func testSaveAndAtomicEditKeepOwnerOnlyPermissions() throws {
        let (library, root) = try scratch()
        let original = try imported(object(Data(dumpJSON.utf8)), into: library, at: root)
        let url = try XCTUnwrap(library.list().first?.url)
        XCTAssertEqual(try permissions(library.folder), 0o700)
        XCTAssertEqual(try permissions(url), 0o600)
        _ = try library.edit(original.id, name: " ../Renamed ", notes: " Updated notes ", collection: " Demo ")
        let records = try library.list()
        XCTAssertEqual(records.map(\.url), [url])
        let updated = try XCTUnwrap(records.first?.entry)
        XCTAssertEqual(updated.name, "../Renamed")
        XCTAssertEqual(updated.notes, "Updated notes")
        XCTAssertEqual(updated.collection, "Demo")
        XCTAssertEqual(updated.memory?.bytes, Data([0, 1, 2, 3, 4]))
        XCTAssertEqual(try permissions(url), 0o600)
        XCTAssertThrowsError(try library.edit(original.id, name: " ", notes: "", collection: ""))
        XCTAssertEqual(try library.list().first?.entry?.name, "../Renamed")
    }

    func testDuplicatesDoNotReplaceMetadataAndDistinctMemoryStaysSeparate() throws {
        let (library, root) = try scratch()
        var fields = try object(Data(dumpJSON.utf8))
        let first = try imported(fields, into: library, at: root)
        fields["name"] = "New name"
        fields["notes"] = "Other notes"
        fields["id"] = UUID().uuidString
        guard case .duplicate(let existing) = try library.importFile(write(fields, at: root)) else {
            return XCTFail("Duplicate was imported")
        }
        XCTAssertEqual(existing.id, first.id)
        XCTAssertEqual(existing.name, "Example tag")
        fields["bytes"] = "BAUG"
        _ = try imported(fields, into: library, at: root)

        _ = try library.save(.init(uid: "2004E2C8A6", family: "HID Prox LF", lfFormat: .hid))
        guard case .duplicate = try library.save(.init(uid: "2004e2c8a6", family: "HID Prox LF", lfFormat: .hid)) else {
            return XCTFail("Duplicate ID was saved")
        }
        _ = try library.save(.init(uid: "2004E2C8A6", family: "EM410x LF", lfFormat: .em410x))
        XCTAssertEqual(try library.list().compactMap(\.entry).count, 4)
    }

    func testCorruptRecordStaysVisibleAlongsideGoodFilesAndDeleteUsesTrash() throws {
        let (library, root) = try scratch()
        let first = try imported(object(Data(dumpJSON.utf8)), into: library, at: root)
        let original = try XCTUnwrap(library.list().first?.url)
        let corrupt = library.folder.appendingPathComponent("corrupt.json")
        try Data("broken".utf8).write(to: corrupt)
        let records = try library.list()
        XCTAssertEqual(records.compactMap(\.entry).map(\.id), [first.id])
        XCTAssertEqual(records.filter { $0.entry == nil }.map(\.url.lastPathComponent), [corrupt.lastPathComponent])
        let trashed = try library.trash(try XCTUnwrap(records.first { $0.url == original }))
        defer { try? FileManager.default.removeItem(at: trashed) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(try MemoryFile.open(trashed).bytes, Data([0, 1, 2, 3, 4]))
        XCTAssertEqual(try Data(contentsOf: corrupt), Data("broken".utf8))
    }

    func testImportRejectsUnsupportedFilesAndOversizedAndInvalidInputs() throws {
        let (library, root) = try scratch()
        let bin = root.appendingPathComponent("capture.bin")
        try Data(repeating: 0, count: 1_048_577).write(to: bin)
        XCTAssertThrowsError(try library.importFile(bin))
        try Data().write(to: bin)
        XCTAssertThrowsError(try library.importFile(bin))
        try Data([0, 1, 2]).write(to: bin)
        guard case .added(let binary) = try library.importFile(bin) else { return XCTFail("BIN was not imported") }
        XCTAssertEqual(binary.memory?.bytes, Data([0, 1, 2]))

        let disguised = root.appendingPathComponent("capture.txt")
        try Data([1]).write(to: disguised)
        XCTAssertThrowsError(try library.importFile(disguised))
        var fields = try object(Data(dumpJSON.utf8))
        fields["collection"] = String(repeating: "é", count: 41)
        XCTAssertThrowsError(try library.importFile(write(fields, at: root)))
        fields.removeValue(forKey: "collection")
        fields["photoJPEG"] = Data(repeating: 0, count: 262_145).base64EncodedString()
        XCTAssertThrowsError(try library.importFile(write(fields, at: root)))
        fields["photoJPEG"] = Data([0xFF, 0xD8, 0xFF, 0xD9]).base64EncodedString()
        XCTAssertThrowsError(try library.importFile(write(fields, at: root)))
        fields.removeValue(forKey: "photoJPEG")
        fields["unreadSectors"] = [40]
        XCTAssertThrowsError(try library.importFile(write(fields, at: root)))
        XCTAssertEqual(try library.list().compactMap(\.entry).count, 1)
    }

    func testClassicArchiveOmitsTrailerKeyFieldsButKeepsDataAndAccessConditions() throws {
        let (library, root) = try scratch()
        var fields = try object(Data(dumpJSON.utf8))
        var bytes = Data(repeating: 0x21, count: 320)
        bytes[54..<58] = Data([0x11, 0x22, 0x33, 0x44])
        fields["family"] = "MIFARE Classic"
        fields["bytes"] = bytes.base64EncodedString()
        let record = try imported(fields, into: library, at: root)
        let saved = try XCTUnwrap(record.memory?.bytes)
        XCTAssertEqual(saved.prefix(48), bytes.prefix(48))
        XCTAssertEqual(saved[48..<54], Data(repeating: 0, count: 6))
        XCTAssertEqual(saved[54..<58], bytes[54..<58])
        XCTAssertEqual(saved[58..<64], Data(repeating: 0, count: 6))
    }

    func testMultipleImportsKeepGoodFilesAndReportRejectedFilesAndDuplicates() throws {
        let (library, root) = try scratch()
        let good = try write(object(Data(dumpJSON.utf8)), at: root)
        let bad = root.appendingPathComponent("bad.json")
        try Data("not JSON".utf8).write(to: bad)
        let second = root.appendingPathComponent("binary.bin")
        try Data([0x01, 0x23]).write(to: second)
        let summary = try library.importFiles([good, bad, good, second])
        XCTAssertEqual(summary.added, 2)
        XCTAssertEqual(summary.duplicates, 1)
        XCTAssertEqual(summary.failed, 1)
        XCTAssertEqual(Set(try library.list().compactMap { $0.entry?.memory?.bytes }), [Data([0, 1, 2, 3, 4]), Data([0x01, 0x23])])
    }

    func testBackupsAreNewestFirstAndKeepingOneDoesNotMoveIt() throws {
        let (library, root) = try scratch()
        XCTAssertTrue(try library.backups().isEmpty)
        let backups = root.appendingPathComponent("Backups", isDirectory: true)
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: false)
        let first = backups.appendingPathComponent("A.json")
        let later = backups.appendingPathComponent("Z.json")
        let memory = try MemoryFile.decode(Data(dumpJSON.utf8))
        try memory.encoded().write(to: first)
        try memory.encoded().write(to: later)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: first.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2)], ofItemAtPath: later.path)
        let target = root.appendingPathComponent("outside.json")
        try memory.encoded().write(to: target)
        try FileManager.default.createSymbolicLink(at: backups.appendingPathComponent("symlink.json"), withDestinationURL: target)
        XCTAssertEqual(try library.backups().map(\.url.lastPathComponent), ["Z.json", "A.json"])
        let backup = try XCTUnwrap(library.backups().first)
        guard case .added(let kept) = try library.keep(backup) else { return XCTFail("Backup wasn’t copied") }
        XCTAssertEqual(kept.memory?.bytes, Data([0, 1, 2, 3, 4]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: later.path))
        let trashed = try library.trash(backup)
        defer { try? FileManager.default.removeItem(at: trashed) }
        XCTAssertEqual(try library.backups().map(\.url.lastPathComponent), ["A.json"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(try library.list().first?.entry?.id, kept.id)
    }

    private func scratch() throws -> (TagLibrary, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return (TagLibrary(folder: root.appendingPathComponent("Library", isDirectory: true),
                           backupFolder: root.appendingPathComponent("Backups", isDirectory: true)), root)
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func write(_ fields: [String: Any], at root: URL) throws -> URL {
        let url = root.appendingPathComponent("import.json")
        try JSONSerialization.data(withJSONObject: fields).write(to: url)
        return url
    }

    private func imported(_ fields: [String: Any], into library: TagLibrary, at root: URL) throws -> TagLibrary.Entry {
        guard case .added(let entry) = try library.importFile(write(fields, at: root)) else {
            throw CocoaError(.fileWriteFileExists)
        }
        return entry
    }

    private func permissions(_ url: URL) throws -> Int {
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
        return mode & 0o777
    }

    private func sampleJPEG() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}

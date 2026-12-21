import CryptoKit
import Foundation
import XCTest
@testable import PM5DesktopCore

final class LocalFilesTests: XCTestCase {
    func testMemoryComparisonCountsChangedSharedBytesAndTrailingData() throws {
        let left = try DesktopFixtures.memory("memory-a")
        let right = try DesktopFixtures.memory("memory-b")
        let diff = left.compare(to: right)
        XCTAssertEqual(diff.differentBytes, 4)
        XCTAssertEqual(diff.ranges, [1..<3, 4..<6])
        XCTAssertFalse(diff.isIdentical)
        XCTAssertTrue(left.compare(to: left).isIdentical)
    }

    func testMemoryImportRejectsMalformedAndEmptyArchivePayloads() throws {
        let json = String(decoding: try DesktopFixtures.data("memory-a", "json"), as: UTF8.self)
        for broken in [json.replacingOccurrences(of: "AAECAwQ=", with: "???"),
                       json.replacingOccurrences(of: "AAECAwQ=", with: ""),
                       #"{"bytes":"AA=="}"#] {
            XCTAssertThrowsError(try MemoryFile.decode(Data(broken.utf8)))
        }
        XCTAssertThrowsError(try MemoryFile.decode(Data(repeating: 32, count: MemoryFile.maximumFileBytes + 1)))
    }

    func testAnnotatedCompanionExportsCompareOnlyMemoryAndEnforceCollectionLimit() throws {
        var archive = try XCTUnwrap(JSONSerialization.jsonObject(with: DesktopFixtures.data("memory-a", "json"))
            as? [String: Any])
        archive["collection"] = "Bench maintenance"
        archive["photoJPEG"] = Data(repeating: 255, count: 256 * 1024).base64EncodedString()
        archive["bytes"] = Data(repeating: 255, count: 1024 * 1024).base64EncodedString()
        let file = try MemoryFile.decode(JSONSerialization.data(withJSONObject: archive))
        XCTAssertEqual(file.collection, "Bench maintenance")
        XCTAssertEqual(file.bytes.count, 1024 * 1024)
        archive.removeValue(forKey: "photoJPEG")
        archive["collection"] = "Other collection"
        let comparison = try MemoryFile.decode(JSONSerialization.data(withJSONObject: archive))
        XCTAssertTrue(file.compare(to: comparison).isIdentical)
        archive["collection"] = String(repeating: "é", count: 41)
        XCTAssertThrowsError(try MemoryFile.decode(JSONSerialization.data(withJSONObject: archive)))
    }

    func testBoundedReadRefusesSymlinksAndOversizedData() throws {
        let directory = try scratch()
        let file = directory.appendingPathComponent("file.json")
        try Data([1, 2, 3]).write(to: file)
        XCTAssertThrowsError(try BoundedFile.read(file, limit: 2))
        let link = directory.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try BoundedFile.read(link, limit: 3))
    }

    func testCheckoutRejectsScriptSymlinkAndNoticesChangesAfterApproval() throws {
        let directory = try scratch()
        let updater = directory.appendingPathComponent("PM5-Updates", isDirectory: true)
        try FileManager.default.createDirectory(at: updater, withIntermediateDirectories: false)
        let script = updater.appendingPathComponent("update.py")
        try Data("# updater fixture".utf8).write(to: script)
        try Data("# USB fixture".utf8).write(to: updater.appendingPathComponent("pm5usb.py"))
        try Data("{}".utf8).write(to: updater.appendingPathComponent("upstream.json"))
        let checkout = try UpdaterCheckout.validate(directory)
        try Data("# changed".utf8).write(to: script)
        XCTAssertThrowsError(try checkout.assertUnchanged())
        try FileManager.default.removeItem(at: script)
        try FileManager.default.createSymbolicLink(at: script, withDestinationURL: updater.appendingPathComponent("pm5usb.py"))
        XCTAssertThrowsError(try UpdaterCheckout.validate(directory))
    }

    func testWirelessExportRejectsTamperedBodyAndWrongBuild() throws {
        let elf = Data([0x7F, 0x45, 0x4C, 0x46, 1, 1, 1, 0])
        let digest = SHA256.hash(data: elf)
        let expected = digest.map { String(format: "%02x", $0) }.joined()
        let export = elf + Data("PM5-BWM-OS-v1\0".utf8) + Data(digest)
        XCTAssertTrue(TransferArtifacts.validWirelessExport(export, expectedSHA256: expected))
        var tampered = export
        tampered[7] = 9
        XCTAssertFalse(TransferArtifacts.validWirelessExport(tampered, expectedSHA256: expected))
        XCTAssertFalse(TransferArtifacts.validWirelessExport(export, expectedSHA256: String(repeating: "0", count: 64)))
    }

    private func scratch() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }
}

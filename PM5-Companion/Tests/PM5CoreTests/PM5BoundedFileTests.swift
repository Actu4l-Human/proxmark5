import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import PM5Wire

final class PM5BoundedFileTests: XCTestCase {
    private func withDirectory(_ work: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try work(directory)
    }

    func testReadExactLimitAndChunkBoundary() throws {
        try withDirectory { directory in
            let file = directory.appendingPathComponent("input.bin")
            let bytes = Data(repeating: 0xA5, count: 65537)
            try bytes.write(to: file)
            XCTAssertEqual(try PM5BoundedFile.read(from: file, maximumBytes: bytes.count), bytes)
            XCTAssertThrowsError(try PM5BoundedFile.read(from: file, maximumBytes: bytes.count - 1)) {
                XCTAssertEqual($0 as? PM5StorageError, .fileTooLarge(maximumBytes: bytes.count - 1))
            }
        }
    }

    func testEmptyMissingAndNegativeLimitAreDistinct() throws {
        try withDirectory { directory in
            let file = directory.appendingPathComponent("empty.bin")
            XCTAssertNil(try PM5BoundedFile.readIfPresent(from: file, maximumBytes: 1))
            try Data().write(to: file)
            XCTAssertEqual(try PM5BoundedFile.read(from: file, maximumBytes: 0), Data())
            XCTAssertThrowsError(try PM5BoundedFile.read(from: file, maximumBytes: -1)) {
                XCTAssertEqual($0 as? PM5StorageError, .invalidLimit)
            }
            XCTAssertThrowsError(try PM5BoundedFile.read(from: directory, maximumBytes: 1024))
        }
    }

    func testNamedPipeIsRejectedWithoutWaitingForAWriter() throws {
        try withDirectory { directory in
            let file = directory.appendingPathComponent("pipe")
            XCTAssertEqual(mkfifo(file.path, 0o600), 0)
            XCTAssertThrowsError(try PM5BoundedFile.read(from: file, maximumBytes: 1024)) {
                XCTAssertEqual($0 as? PM5StorageError, .notRegularFile)
            }
        }
    }

    func testLargeSparseFileRejectedWithoutReadingItsContents() throws {
        try withDirectory { directory in
            let file = directory.appendingPathComponent("large.bin")
            XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: nil))
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 512 * 1024 * 1024)
            try handle.close()
            XCTAssertThrowsError(try PM5BoundedFile.read(from: file, maximumBytes: 1024)) {
                XCTAssertEqual($0 as? PM5StorageError, .fileTooLarge(maximumBytes: 1024))
            }
        }
    }

    private func store(at file: URL, maximumBytes: Int = 1024, maximumRecords: Int = 10,
                       validate: @escaping ([String]) throws -> Void = { _ in },
                       writer: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }) -> PM5BoundedJSONStore<String> {
        PM5BoundedJSONStore(location: { file }, maximumBytes: maximumBytes, maximumRecords: maximumRecords,
                           validate: validate, write: writer)
    }

    func testMissingFileCanBeCreatedAndLoaded() throws {
        try withDirectory { directory in
            let file = directory.appendingPathComponent("records.json")
            let storage = store(at: file)
            XCTAssertEqual(try storage.load(), [])
            try storage.save(["first"])
            XCTAssertEqual(try store(at: file).load(), ["first"])
        }
    }

    func testCorruptLoadCannotBeOverwrittenEvenAfterSecondSaveAttempt() throws {
        try withDirectory { directory in
            let file = directory.appendingPathComponent("records.json")
            let corrupt = Data("not JSON".utf8)
            try corrupt.write(to: file)
            let storage = store(at: file)
            XCTAssertThrowsError(try storage.save(["replacement"]))
            XCTAssertThrowsError(try storage.save(["replacement"])) {
                XCTAssertEqual($0 as? PM5StorageError, .loadRequired)
            }
            XCTAssertEqual(try Data(contentsOf: file), corrupt)
        }
    }

    func testOversizedLoadBlocksWritesAndPreservesBytes() throws {
        try withDirectory { directory in
            let file = directory.appendingPathComponent("records.json")
            let original = try JSONEncoder().encode([String(repeating: "x", count: 100)])
            try original.write(to: file)
            let storage = store(at: file, maximumBytes: 32)
            XCTAssertThrowsError(try storage.load())
            XCTAssertThrowsError(try storage.save([]))
            XCTAssertEqual(try Data(contentsOf: file), original)
        }
    }

    func testRecordLimitCheckedBeforeDecodingAnyOversizedCollectionElement() throws {
        try withDirectory { directory in
            let file = directory.appendingPathComponent("records.json")
            // An element type error would occur if decoding started first.
            let original = Data("[{}, {}, {}]".utf8)
            try original.write(to: file)
            let storage = store(at: file, maximumRecords: 2)
            XCTAssertThrowsError(try storage.load()) {
                XCTAssertEqual($0 as? PM5StorageError, .invalidRecords)
            }
            XCTAssertThrowsError(try storage.save([]))
            XCTAssertEqual(try Data(contentsOf: file), original)
        }
    }

    func testInvalidDecodedRecordsArePreserved() throws {
        try withDirectory { directory in
            let file = directory.appendingPathComponent("records.json")
            let original = try JSONEncoder().encode(["too long"])
            try original.write(to: file)
            let storage = store(at: file, validate: { records in
                guard records.allSatisfy({ $0.count <= 3 }) else { throw PM5StorageError.invalidRecords }
            })
            XCTAssertThrowsError(try storage.load())
            XCTAssertThrowsError(try storage.save([]))
            XCTAssertEqual(try Data(contentsOf: file), original)
        }
    }

    func testIdenticalSaveDoesNotRewriteCollection() throws {
        try withDirectory { directory in
            let file = directory.appendingPathComponent("records.json")
            var writes = 0
            let storage = store(at: file, writer: { data, url in
                writes += 1
                try data.write(to: url, options: .atomic)
            })
            try storage.save(["first"])
            try storage.save(["first"])
            XCTAssertEqual(writes, 1)
            try storage.save(["second"])
            XCTAssertEqual(writes, 2)
        }
    }

    func testFailedWriteDoesNotCommitSnapshotAndCanBeRetried() throws {
        try withDirectory { directory in
            let file = directory.appendingPathComponent("records.json")
            let original = try JSONEncoder().encode(["first"])
            try original.write(to: file)
            var fail = true
            let storage = store(at: file, writer: { data, url in
                if fail { throw CocoaError(.fileWriteNoPermission) }
                try data.write(to: url, options: .atomic)
            })
            XCTAssertEqual(try storage.load(), ["first"])
            XCTAssertThrowsError(try storage.save(["second"]))
            XCTAssertEqual(try Data(contentsOf: file), original)
            fail = false
            try storage.save(["second"])
            XCTAssertEqual(try store(at: file).load(), ["second"])
        }
    }

    func testChangedFileRequiresExplicitReload() throws {
        try withDirectory { directory in
            let file = directory.appendingPathComponent("records.json")
            let storage = store(at: file)
            try storage.save(["first"])
            let replacement = try JSONEncoder().encode(["external replacement"])
            try replacement.write(to: file, options: .atomic)
            XCTAssertThrowsError(try storage.save(["second"])) {
                XCTAssertEqual($0 as? PM5StorageError, .changedOnDisk)
            }
            XCTAssertEqual(try Data(contentsOf: file), replacement)
            XCTAssertEqual(try storage.load(), ["external replacement"])
            try storage.save(["second"])
            XCTAssertEqual(try store(at: file).load(), ["second"])
        }
    }

    func testOversizedEncodedSavePreservesExistingCollection() throws {
        try withDirectory { directory in
            let file = directory.appendingPathComponent("records.json")
            let storage = store(at: file, maximumBytes: 16)
            try storage.save(["first"])
            let original = try Data(contentsOf: file)
            XCTAssertThrowsError(try storage.save([String(repeating: "x", count: 32)]))
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertThrowsError(try storage.save(Array(repeating: "x", count: 11)))
            XCTAssertEqual(try Data(contentsOf: file), original)
        }
    }

    func testReadFailureRequiresReloadBeforeSave() throws {
        try withDirectory { directory in
            var available = false
            let file = directory.appendingPathComponent("records.json")
            let storage = PM5BoundedJSONStore<String>(location: {
                guard available else { throw CocoaError(.fileReadNoPermission) }
                return file
            }, maximumBytes: 1024, maximumRecords: 10, validate: { _ in }, write: {
                try $0.write(to: $1, options: .atomic)
            })
            XCTAssertThrowsError(try storage.load())
            available = true
            XCTAssertThrowsError(try storage.save(["first"])) {
                XCTAssertEqual($0 as? PM5StorageError, .loadRequired)
            }
            XCTAssertEqual(try storage.load(), [])
            try storage.save(["first"])
        }
    }
}

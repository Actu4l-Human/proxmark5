import Foundation
import CryptoKit
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum PM5StorageError: Error, LocalizedError, Equatable {
    case invalidLimit
    case fileTooLarge(maximumBytes: Int)
    case notRegularFile
    case invalidRecords
    case loadRequired
    case changedOnDisk

    public var errorDescription: String? {
        switch self {
        case .invalidLimit: return "The file size limit is invalid."
        case .fileTooLarge(let maximum): return "The file exceeds the local size limit of \(maximum) bytes."
        case .notRegularFile: return "Choose a regular file."
        case .invalidRecords: return "The saved data exceeds the local record or memory limits."
        case .loadRequired: return "Existing saved data could not be loaded. It has been preserved; reload it before saving."
        case .changedOnDisk: return "The saved file changed since it was loaded. Reload it before saving."
        }
    }
}

/// Reads in small chunks and enforces the limit during the read, including if a
/// file grows after its size was checked. No memory mapping or unbounded read.
public enum PM5BoundedFile {
    public static func read(from url: URL, maximumBytes: Int) throws -> Data {
        guard maximumBytes >= 0 else { throw PM5StorageError.invalidLimit }
        guard url.isFileURL else { throw PM5StorageError.notRegularFile }
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            // A FIFO or device selected as a file must not block the app while
            // opening, before fstat can reject it as non-regular.
            return open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(handle.fileDescriptor, &metadata) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw PM5StorageError.notRegularFile
        }
        guard metadata.st_size >= 0, metadata.st_size <= maximumBytes else {
            throw PM5StorageError.fileTooLarge(maximumBytes: maximumBytes)
        }
        var data = Data()
        data.reserveCapacity(Int(metadata.st_size))
        while true {
            let remaining = maximumBytes - data.count
            // The one-byte probe detects growth beyond an exact-limit read.
            let chunkSize = remaining == 0 ? 1 : min(64 * 1024, remaining)
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { return data }
            guard chunk.count <= remaining else {
                throw PM5StorageError.fileTooLarge(maximumBytes: maximumBytes)
            }
            data.append(chunk)
        }
    }

    public static func readIfPresent(from url: URL, maximumBytes: Int) throws -> Data? {
        do { return try read(from: url, maximumBytes: maximumBytes) }
        catch {
            let failure = error as NSError
            if (failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoSuchFileError) ||
                (failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT)) {
                return nil
            }
            throw error
        }
    }

    /// Streams a file through SHA-256 in bounded memory so arbitrarily large
    /// quarantine candidates can be fingerprinted. A file that grows while
    /// being hashed is reported as changed, never silently misread.
    public static func digestAndSize(of url: URL) throws -> (size: UInt64, digest: Data) {
        guard url.isFileURL else { throw PM5StorageError.notRegularFile }
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw PM5StorageError.notRegularFile }
        var hasher = SHA256()
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: MemoryLayout<UInt8>.alignment)
        defer { buffer.deallocate() }
        while true {
            let readBytes = Darwin.read(descriptor, buffer.baseAddress, buffer.count)
            if readBytes < 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            if readBytes == 0 { break }
            hasher.update(data: UnsafeRawBufferPointer(rebasing: buffer.prefix(readBytes)))
        }
        var after = stat()
        guard fstat(descriptor, &after) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard after.st_size == metadata.st_size else { throw PM5StorageError.changedOnDisk }
        return (UInt64(metadata.st_size), Data(hasher.finalize()))
    }

    /// Verifies an existing file can be opened and read without blocking,
    /// reading at most one byte. Replaces blocking FileHandle probes before
    /// writes when file metadata may be visible but data unavailable.
    public static func probeReadable(from url: URL) throws {
        guard url.isFileURL else { throw PM5StorageError.notRegularFile }
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw PM5StorageError.notRegularFile }
        var byte: UInt8 = 0
        guard Darwin.read(descriptor, &byte, 1) >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
}

private let pm5MaximumRecordCount = CodingUserInfoKey(rawValue: "PM5.maximumRecordCount")!

private struct PM5BoundedRecords<Record: Decodable>: Decodable {
    let records: [Record]
    init(from decoder: Decoder) throws {
        let maximum = decoder.userInfo[pm5MaximumRecordCount] as? Int ?? 0
        var container = try decoder.unkeyedContainer()
        guard maximum >= 0, (container.count ?? 0) <= maximum else { throw PM5StorageError.invalidRecords }
        var result: [Record] = []
        result.reserveCapacity(min(container.count ?? 0, maximum))
        while !container.isAtEnd {
            guard result.count < maximum else { throw PM5StorageError.invalidRecords }
            result.append(try container.decode(Record.self))
        }
        records = result
    }
}

/// Small JSON collections remain compatible with existing exports. A failed
/// load blocks writes, and a failed write never commits the in-memory snapshot.
/// The supplied writer must replace files atomically and apply platform privacy
/// attributes before replacement. All calls must be serialized by the caller.
public final class PM5BoundedJSONStore<Record: Codable & Equatable> {
    private struct Revision: Equatable {
        let size: UInt64
        let modified: Date?
        let inode: UInt64?
    }
    private let location: () throws -> URL
    private let maximumBytes: Int
    private let maximumRecords: Int
    private let validate: ([Record]) throws -> Void
    private let write: (Data, URL) throws -> Void
    private var lastRecords: [Record]?
    private var lastRevision: Revision?
    private var loadedURL: URL?
    private var blocked = false

    public init(location: @escaping () throws -> URL, maximumBytes: Int, maximumRecords: Int,
                validate: @escaping ([Record]) throws -> Void,
                write: @escaping (Data, URL) throws -> Void) {
        self.location = location
        self.maximumBytes = maximumBytes
        self.maximumRecords = maximumRecords
        self.validate = validate
        self.write = write
    }

    public func load() throws -> [Record] {
        blocked = true
        let url = try location()
        let before = try revision(at: url)
        let records: [Record]
        if let data = try PM5BoundedFile.readIfPresent(from: url, maximumBytes: maximumBytes) {
            let decoder = JSONDecoder()
            decoder.userInfo[pm5MaximumRecordCount] = maximumRecords
            records = try decoder.decode(PM5BoundedRecords<Record>.self, from: data).records
            try validate(records)
        } else { records = [] }
        let after = try revision(at: url)
        guard before == after else { throw PM5StorageError.changedOnDisk }
        lastRecords = records
        loadedURL = url
        lastRevision = after
        blocked = false
        return records
    }

    public func save(_ records: [Record]) throws {
        guard !blocked else { throw PM5StorageError.loadRequired }
        if lastRecords == nil { _ = try load() }
        guard records.count <= maximumRecords else { throw PM5StorageError.invalidRecords }
        try validate(records)
        let url = try location()
        guard loadedURL == url, try revision(at: url) == lastRevision else {
            blocked = true
            throw PM5StorageError.changedOnDisk
        }
        // Opening and reading an existing file must succeed even if file
        // metadata remains visible while iOS protected data is unavailable.
        if lastRevision != nil {
            try PM5BoundedFile.probeReadable(from: url)
        }
        guard records != lastRecords else { return }
        let data = try JSONEncoder().encode(records)
        guard data.count <= maximumBytes else {
            throw PM5StorageError.fileTooLarge(maximumBytes: maximumBytes)
        }
        try write(data, url)
        // If post-write inspection fails, force an explicit reload rather than
        // allowing another save against an unknown file state.
        blocked = true
        guard let committedRevision = try revision(at: url) else {
            throw PM5StorageError.changedOnDisk
        }
        lastRevision = committedRevision
        lastRecords = records
        blocked = false
    }

    private func revision(at url: URL) throws -> Revision? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw PM5StorageError.notRegularFile
            }
            return Revision(size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0,
                            modified: attributes[.modificationDate] as? Date,
                            inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value)
        } catch {
            let failure = error as NSError
            if (failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoSuchFileError) ||
                (failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT)) { return nil }
            throw error
        }
    }
}

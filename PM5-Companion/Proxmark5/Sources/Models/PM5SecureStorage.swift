import Foundation
import OSLog
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Local scan artifacts stay outside Documents, use complete iOS file
/// protection, and are excluded from device/iCloud backups. Explicit exports
/// and backups made by older releases are outside this store's control.
enum PM5SecureStorage {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PM5Companion", category: "SecureStorage")
    private static let rootLock = NSLock()
    private static var cachedRoot: URL?
    private static var protectedNames: Set<String> = []

    /// One-time directory setup per process: create, protect, and remember the
    /// root so repeated location lookups do not repeat filesystem work.
    private static func preparedRoot() throws -> URL {
        rootLock.lock()
        defer { rootLock.unlock() }
        if let cachedRoot { return cachedRoot }
        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileWriteUnknown)
        }
        let root = support.appendingPathComponent("PM5Companion", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try protect(root)
        cachedRoot = root
        return root
    }

    static func fileURL(named name: String) throws -> URL {
        let root = try preparedRoot()
        let fm = FileManager.default
        let current = root.appendingPathComponent(name)
        if try !exists(current) {
            // Never fall back to writing into the old, potentially backed-up
            // location. If migration is unavailable the original stays intact.
            if let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
                let legacy = documents.appendingPathComponent(name)
                if try exists(legacy) {
                    try protect(legacy)
                    try fm.moveItem(at: legacy, to: current)
                }
            }
        }
        rootLock.lock()
        let alreadyProtected = protectedNames.contains(name)
        rootLock.unlock()
        if try exists(current), !alreadyProtected {
            try protect(current)
            rootLock.lock()
            protectedNames.insert(name)
            rootLock.unlock()
        }
        return current
    }

    static func save(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".pm5-\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: temporary) }
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        try data.write(to: temporary, options: [.withoutOverwriting, .completeFileProtection])
        #else
        try data.write(to: temporary, options: [.withoutOverwriting])
        #endif
        // Apply privacy attributes before the atomic replacement. A failure
        // here leaves the previous archive untouched.
        try protect(temporary)
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        let result = temporary.withUnsafeFileSystemRepresentation { source in
            url.withUnsafeFileSystemRepresentation { destination in
                rename(source!, destination!)
            }
        }
        guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        syncParentDirectory(of: url)
    }

    /// A renamed file is not durable until the containing directory entry is
    /// flushed. Failure to fsync the directory is logged, never fatal.
    private static func syncParentDirectory(of url: URL) {
        #if canImport(Darwin)
        let directory = url.deletingLastPathComponent()
        let descriptor = directory.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY) } ?? -1
        }
        guard descriptor >= 0 else {
            logger.notice("Directory fsync skipped for \(url.lastPathComponent, privacy: .public)")
            return
        }
        defer { close(descriptor) }
        if fsync(descriptor) != 0 {
            logger.error("Directory fsync failed for \(url.lastPathComponent, privacy: .public): \(String(cString: strerror(errno)), privacy: .public)")
        }
        #endif
    }

    static func protect(_ url: URL) throws {
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        #endif
        var location = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try location.setResourceValues(values)
    }

    private static func exists(_ url: URL) throws -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
            return true
        } catch {
            let failure = error as NSError
            if (failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoSuchFileError) ||
                (failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT)) { return false }
            throw error
        }
    }
}

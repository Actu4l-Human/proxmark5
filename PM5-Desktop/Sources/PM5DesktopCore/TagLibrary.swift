import Darwin
import Foundation
import ImageIO
import PM5Wire
import UniformTypeIdentifiers

/// Local, owner-only storage. Each saved item is independently readable and recoverable.
public struct TagLibrary: Sendable {
    public struct Identity: Equatable, Sendable {
        public let uid: String
        public let family: String
        public let lfFormat: PM5LFFormat?
        public let detail: String?

        public init(uid: String, family: String, lfFormat: PM5LFFormat? = nil, detail: String? = nil) {
            self.uid = uid
            self.family = family
            self.lfFormat = lfFormat
            self.detail = detail
        }
    }

    public struct Entry: Equatable, Identifiable, Sendable {
        fileprivate enum Content: Equatable, Sendable {
            case memory(MemoryFile), identity(IdentityFile)
        }

        fileprivate let content: Content
        public var memory: MemoryFile? { if case .memory(let file) = content { return file }; return nil }
        public var identity: Identity? { identityFile?.identity }
        public var id: UUID { value(\.id, \.id) }
        public var name: String { value(\.name, \.name) }
        public var notes: String { value(\.notes, \.notes) }
        public var collection: String? { value(\.collection, \.collection) }
        public var createdAt: Date { value(\.createdAt, \.createdAt) }
        public var family: String { value(\.family, \.family) }
        public var uid: String { value(\.uid, \.uid) }

        private var identityFile: IdentityFile? {
            if case .identity(let file) = content { return file }
            return nil
        }

        private func value<T>(_ memory: KeyPath<MemoryFile, T>, _ identity: KeyPath<IdentityFile, T>) -> T {
            switch content {
            case .memory(let file): return file[keyPath: memory]
            case .identity(let file): return file[keyPath: identity]
            }
        }

        /// Memory is portable to Companion; an identity is a desktop record, not a memory dump.
        public func json() throws -> Data {
            switch content {
            case .memory(let file): return try file.encoded()
            case .identity(let file): return try JSONEncoder().encode(file)
            }
        }

        fileprivate init(_ memory: MemoryFile) { content = .memory(memory) }
        fileprivate init(_ identity: IdentityFile) { content = .identity(identity) }

        fileprivate func replacing(id: UUID, name: String, notes: String, collection: String?) -> Self {
            switch content {
            case .memory(let file): return Self(file.withMetadata(id: id, name: name, notes: notes, collection: collection))
            case .identity(var file):
                file.id = id
                file.name = name
                file.notes = notes
                file.collection = collection
                return Self(file)
            }
        }

        fileprivate func containsSameContent(as other: Self) -> Bool {
            guard family == other.family, uid.caseInsensitiveCompare(other.uid) == .orderedSame else { return false }
            switch (content, other.content) {
            case (.memory(let first), .memory(let second)): return first.bytes == second.bytes && first.unread == second.unread
            case (.identity(let first), .identity(let second)): return first.format == second.format
            default: return false
            }
        }
    }

    public struct Record: Identifiable, Sendable {
        public var id: URL { url }
        public let url: URL
        /// Nil if the file is unreadable. The original is left in place.
        public let entry: Entry?
        public let modifiedAt: Date
    }

    public enum SaveResult: Sendable {
        case added(Entry), duplicate(Entry)
    }

    public struct ImportSummary: Sendable {
        public fileprivate(set) var added = 0
        public fileprivate(set) var duplicates = 0
        public fileprivate(set) var failed = 0
    }

    public enum Failure: LocalizedError {
        case unsupportedFile, invalidEntry, invalidLocation, missingItem

        public var errorDescription: String? {
            switch self {
            case .unsupportedFile: return "Choose a PM5 JSON file or raw memory file ending in .bin."
            case .invalidEntry: return "This item is unreadable or exceeds the memory or detail limits."
            case .invalidLocation: return "The library folder isn’t available."
            case .missingItem: return "This item is no longer available."
            }
        }
    }

    fileprivate struct IdentityFile: Codable, Equatable, Sendable {
        let kind: String
        var id: UUID
        let uid: String
        let family: String
        let format: String?
        let detail: String?
        let createdAt: Date
        var name: String
        var notes: String
        var collection: String?

        var identity: Identity { Identity(uid: uid, family: family, lfFormat: format.flatMap(PM5LFFormat.init), detail: detail) }

        func validate() throws {
            guard kind == "identity", !uid.isEmpty, uid.utf8.count <= 128,
                  uid.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                  !family.isEmpty, family.utf8.count <= 80, (detail?.utf8.count ?? 0) <= 2_048,
                  format == nil || identity.lfFormat?.label == family,
                  createdAt.timeIntervalSinceReferenceDate.isFinite else { throw Failure.invalidEntry }
        }
    }

    public let folder: URL
    private let backupFolder: URL

    public init(folder: URL, backupFolder: URL) {
        self.folder = folder.standardizedFileURL
        self.backupFolder = backupFolder.standardizedFileURL
    }

    public func list() throws -> [Record] { try records(in: folder, isBackup: false) }

    public func backups() throws -> [Record] {
        try records(in: backupFolder, isBackup: true).sorted {
            if $0.modifiedAt == $1.modifiedAt { return $0.url.lastPathComponent > $1.url.lastPathComponent }
            return $0.modifiedAt > $1.modifiedAt
        }
    }

    public func save(_ memory: MemoryFile) throws -> SaveResult {
        try save(Entry(memory), among: list().compactMap(\.entry))
    }

    public func save(_ identity: Identity, at date: Date = Date()) throws -> SaveResult {
        let file = IdentityFile(kind: "identity", id: UUID(), uid: identity.uid, family: identity.family,
                                format: identity.lfFormat?.rawValue, detail: identity.detail, createdAt: date,
                                name: identity.family, notes: "", collection: nil)
        let entry = Entry(file)
        return try save(entry, among: list().compactMap(\.entry))
    }

    public func importFile(_ url: URL) throws -> SaveResult {
        try save(Self.readImport(url), among: list().compactMap(\.entry))
    }

    public func importFiles(_ urls: [URL]) throws -> ImportSummary {
        var entries = try list().compactMap(\.entry)
        var counts = ImportSummary()
        for url in urls {
            do {
                switch try save(Self.readImport(url), among: entries) {
                case .added(let entry): counts.added += 1; entries.append(entry)
                case .duplicate: counts.duplicates += 1
                }
            } catch { counts.failed += 1 }
        }
        return counts
    }

    public func edit(_ id: UUID, name: String, notes: String, collection: String?) throws -> Entry {
        let url = entryURL(id)
        guard try directoryExists(folder), let original = try? Self.openEntry(url), original.id == id else {
            throw Failure.missingItem
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw Failure.invalidEntry }
        let entry = original.replacing(id: id, name: name, notes: notes.trimmingCharacters(in: .whitespacesAndNewlines),
                                       collection: Self.cleanCollection(collection))
        try Self.validate(entry)
        try write(entry, replacing: true)
        return entry
    }

    public func keep(_ record: Record) throws -> SaveResult {
        guard try owns(record.url, in: backupFolder) else { throw Failure.missingItem }
        return try save(MemoryFile.open(record.url))
    }

    @discardableResult
    public func trash(_ record: Record) throws -> URL {
        guard try owns(record.url, in: folder) || owns(record.url, in: backupFolder) else { throw Failure.missingItem }
        var result: NSURL?
        try FileManager.default.trashItem(at: record.url, resultingItemURL: &result)
        guard let result else { throw Failure.missingItem }
        return result as URL
    }

    private func save(_ original: Entry, among entries: [Entry]) throws -> SaveResult {
        let entry = original.replacing(id: UUID(), name: original.name, notes: original.notes,
                                       collection: Self.cleanCollection(original.collection))
        let safe = try Self.validated(entry)
        if let duplicate = entries.first(where: { $0.containsSameContent(as: safe) }) { return .duplicate(duplicate) }
        try write(safe, replacing: false)
        return .added(safe)
    }

    private func entryURL(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }

    private func records(in directory: URL, isBackup: Bool) throws -> [Record] {
        guard try directoryExists(directory) else { return [] }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                                                options: .skipsHiddenFiles)
        return urls.compactMap { url in
            guard url.pathExtension.lowercased() == "json" else { return nil }
            let info = try? url.resourceValues(forKeys: keys)
            if isBackup && info?.isSymbolicLink == true { return nil }
            if info?.isRegularFile == false, info?.isSymbolicLink == false { return nil }
            let item: Entry?
            if isBackup {
                item = (try? MemoryFile.open(url)).map { Entry($0.withoutClassicKeys()) }
            } else if let opened = try? Self.openEntry(url), entryURL(opened.id).lastPathComponent == url.lastPathComponent {
                item = opened
            } else {
                item = nil
            }
            return Record(url: url, entry: item, modifiedAt: info?.contentModificationDate ?? .distantPast)
        }
    }

    private func directoryExists(_ url: URL) throws -> Bool {
        do {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else { throw Failure.invalidLocation }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }

    private func owns(_ url: URL, in directory: URL) throws -> Bool {
        guard url.pathExtension.lowercased() == "json", try directoryExists(directory),
              url.deletingLastPathComponent().resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path else {
            return false
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values.isRegularFile == true && values.isSymbolicLink == false
    }

    private func write(_ entry: Entry, replacing: Bool) throws {
        let manager = FileManager.default
        if try !directoryExists(folder) {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        guard try directoryExists(folder) else { throw Failure.invalidLocation }
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let destination = entryURL(entry.id)
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
        let descriptor = temporary.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        }
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? manager.removeItem(at: temporary) }
        guard fchmod(descriptor, 0o600) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        try handle.write(contentsOf: entry.json())
        try handle.close()
        let renamed = temporary.withUnsafeFileSystemRepresentation { source in
            destination.withUnsafeFileSystemRepresentation { target -> Int32 in
                guard let source, let target else { return EINVAL }
                let result = replacing ? rename(source, target) : renamex_np(source, target, UInt32(RENAME_EXCL))
                return result == 0 ? 0 : errno
            }
        }
        guard renamed == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(renamed)) }
    }

    private static func readImport(_ url: URL) throws -> Entry {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        switch url.pathExtension.lowercased() {
        case "json": return try decodeEntry(at: url)
        case "bin":
            let bytes = try BoundedFile.read(url, limit: MemoryFile.maximumMemoryBytes)
            return Entry(MemoryFile(binary: bytes, filename: url.lastPathComponent))
        default: throw Failure.unsupportedFile
        }
    }

    private static func openEntry(_ url: URL) throws -> Entry { try validated(decodeEntry(at: url)) }

    private static func decodeEntry(at url: URL) throws -> Entry {
        let data = try BoundedFile.read(url, limit: MemoryFile.maximumFileBytes)
        if let memory = try? MemoryFile.decode(data) { return Entry(memory) }
        guard data.count <= 128 * 1024, let identity = try? JSONDecoder().decode(IdentityFile.self, from: data) else {
            throw Failure.invalidEntry
        }
        return Entry(identity)
    }

    private static func cleanCollection(_ value: String?) -> String? {
        let text = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text == "" ? nil : text
    }

    private static func validated(_ entry: Entry) throws -> Entry {
        try validate(entry)
        return entry.memory.map { Entry($0.withoutClassicKeys()) } ?? entry
    }

    private static func validate(_ entry: Entry) throws {
        guard entry.name.count <= 120, entry.notes.count <= 2_048, (entry.collection?.utf8.count ?? 0) <= 80 else {
            throw Failure.invalidEntry
        }
        switch entry.content {
        case .memory(let memory):
            try memory.validate()
            if let jpeg = memory.photoJPEG, !validVaultJPEG(jpeg) { throw Failure.invalidEntry }
        case .identity(let identity): try identity.validate()
        }
    }
}

/// Match Companion’s portable photo rules, including the exclusion of personal image metadata.
private func validVaultJPEG(_ jpeg: Data) -> Bool {
    let noCache = [kCGImageSourceShouldCache as String: false] as CFDictionary
    guard jpeg.starts(with: [0xFF, 0xD8]), jpeg.suffix(2).elementsEqual([0xFF, 0xD9]),
          let source = CGImageSourceCreateWithData(jpeg as CFData, noCache),
          CGImageSourceGetType(source) as String? == UTType.jpeg.identifier, CGImageSourceGetCount(source) == 1,
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
          let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
          let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
          (1...1024).contains(width), (1...1024).contains(height) else { return false }
    let privateGroups = [kCGImagePropertyExifAuxDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary,
                         kCGImagePropertyTIFFDictionary, kCGImagePropertyMakerAppleDictionary]
    guard privateGroups.allSatisfy({ properties[$0 as String] == nil }) else { return false }
    let dimensions = [kCGImagePropertyExifPixelXDimension as String: width, kCGImagePropertyExifPixelYDimension as String: height]
    if let raw = properties[kCGImagePropertyExifDictionary as String] {
        guard let fields = raw as? [String: Int], fields.allSatisfy({ dimensions[$0.key] == $0.value }) else { return false }
    }
    if let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil), let rawTags = CGImageMetadataCopyTags(metadata) {
        guard let tags = rawTags as? [CGImageMetadataTag], tags.allSatisfy({ tag in
            guard let namespace = CGImageMetadataTagCopyNamespace(tag),
                  namespace as String == kCGImageMetadataNamespaceExif as String,
                  let name = CGImageMetadataTagCopyName(tag), let expected = dimensions[name as String],
                  CGImageMetadataTagCopyQualifiers(tag) == nil else { return false }
            return CGImageMetadataTagCopyValue(tag) as? String == String(expected)
        }) else { return false }
    }
    let decode = [kCGImageSourceShouldCacheImmediately as String: true] as CFDictionary
    guard let image = CGImageSourceCreateImageAtIndex(source, 0, decode) else { return false }
    return CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete && image.width == width && image.height == height
}

import Foundation

/// Portable, offline artifact. Data is encoded as base64 by JSONEncoder.
/// A binary export uses the exact unmodified bytes of this record.
struct SavedDump: Sendable, Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    let family: String
    let uid: String
    let bytes: Data
    let createdAt: Date
    var notes: String
    var collection: String? = nil
    var photoJPEG: Data? = nil
    /// MIFARE Classic sectors the key did not open; their bytes are zero, not card data.
    var unreadSectors: [Int]? = nil

    init(name: String, family: String, uid: String, bytes: Data, notes: String = "", createdAt: Date = Date()) {
        id = UUID()
        self.name = name
        self.family = family
        self.uid = uid
        self.bytes = bytes
        self.createdAt = createdAt
        self.notes = notes
    }

    init(_ capture: PM5TagIO.Capture) {
        self.init(name: capture.name, family: capture.family, uid: capture.uid, bytes: capture.bytes, notes: capture.notes)
        unreadSectors = capture.unreadSectors
    }
}

/// Documents are created only inside the local iPhone application sandbox.
/// No background sync, analytics, or network access is involved.
final class PM5ArchiveStore {
    static let maximumDumpBytes = 1024 * 1024
    // Base64 uses four bytes per three payload bytes, and older JSON exports
    // may escape every slash. Metadata can expand to six JSON bytes per UTF-8
    // byte; reserve another KiB for field names, UUID, date and punctuation.
    static let maximumImportBytes = ((maximumDumpBytes + 2) / 3 + (PM5VaultMetadata.maximumPhotoBytes + 2) / 3) * 8
        + maximumMetadataBytes * 6 + 1024
    static let maximumCollectionBytes = 8 * 1024 * 1024
    static let maximumRecords = 512
    static let maximumEncodedBytes = 16 * 1024 * 1024
    private static let maximumMetadataBytes = 1024 * 1024
    private let store: PM5BoundedJSONStore<SavedDump>

    init(location: @escaping () throws -> URL = { try PM5SecureStorage.fileURL(named: "pm5-dumps.json") },
         writer: @escaping (Data, URL) throws -> Void = PM5SecureStorage.save) {
        store = PM5BoundedJSONStore(
            location: location,
            maximumBytes: Self.maximumEncodedBytes,
            maximumRecords: Self.maximumRecords,
            validate: Self.validate,
            write: writer
        )
    }

    func load() throws -> [SavedDump] { try store.load() }

    func save(_ items: [SavedDump]) throws { try store.save(items) }

    func importFile(_ file: Data, filename: String) throws -> SavedDump {
        guard !file.isEmpty else { throw PM5FeatureError.invalidLength }
        if filename.lowercased().hasSuffix(".json") {
            guard file.count <= Self.maximumImportBytes else { throw PM5FeatureError.invalidLength }
            let item = try JSONDecoder().decode(SavedDump.self, from: file)
            var imported = SavedDump(name: item.name, family: item.family, uid: item.uid,
                                     bytes: item.bytes, notes: item.notes, createdAt: item.createdAt)
            imported.collection = PM5VaultMetadata.trimmed(item.collection)
            imported.photoJPEG = item.photoJPEG
            imported.unreadSectors = item.unreadSectors
            try Self.validate([imported])
            return imported
        }
        guard file.count <= Self.maximumDumpBytes else { throw PM5FeatureError.invalidLength }
        return SavedDump(name: String(filename.prefix(120)), family: "Imported binary", uid: "Unknown", bytes: file)
    }

    static func preflight(_ items: [SavedDump]) throws {
        try validate(items)
        try PM5VaultMetadata.validateEncodedSize(items, maximumBytes: maximumEncodedBytes)
    }

    static func validate(_ items: [SavedDump]) throws {
        guard items.count <= maximumRecords else { throw PM5StorageError.invalidRecords }
        var totalBytes = 0
        var metadataBytes = 0
        var photoBytes = 0
        var checkedPhotos = Set<Data>()
        var identifiers = Set<UUID>()
        for item in items {
            guard !item.bytes.isEmpty, item.bytes.count <= maximumDumpBytes,
                  item.name.count <= 120, item.family.count <= 80,
                  item.uid.count <= 128, item.notes.count <= 2048,
                  (item.unreadSectors ?? []).count <= 40, (item.unreadSectors ?? []).allSatisfy((0..<40).contains),
                  PM5VaultMetadata.isValid(item.collection, maximumBytes: PM5VaultMetadata.maximumCollectionBytes),
                  identifiers.insert(item.id).inserted else { throw PM5StorageError.invalidRecords }
            totalBytes += item.bytes.count
            metadataBytes += item.name.utf8.count + item.family.utf8.count + item.uid.utf8.count
                + item.notes.utf8.count + (item.collection?.utf8.count ?? 0)
            guard totalBytes <= maximumCollectionBytes, metadataBytes <= maximumMetadataBytes else {
                throw PM5StorageError.invalidRecords
            }
            try PM5VaultMetadata.validatePhoto(item.photoJPEG, totalBytes: &photoBytes, checked: &checkedPhotos)
        }
    }
}

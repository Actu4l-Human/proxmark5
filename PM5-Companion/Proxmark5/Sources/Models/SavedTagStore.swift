import Foundation

struct SavedTag: Sendable, Codable, Identifiable, Equatable {
    enum ScanFamily: String, Sendable, Codable {
        case typeA = "ISO 14443-A"
        case typeV = "ISO 15693"
        case em410x = "EM410x LF"
        case hid = "HID Prox LF"
        case awid = "AWID LF"
        case ioProx = "IO Prox LF"
    }

    private enum CodingKeys: String, CodingKey {
        case id, uid, atqa, sak, ats, timestamp, label, collection, photoJPEG, notes
        case recordedScanFamily = "scanFamily"
    }

    let id: UUID
    let uid: String
    let atqa: String
    let sak: String
    let ats: String
    let timestamp: Date
    var label: String
    var collection: String? = nil
    var photoJPEG: Data? = nil
    var notes: String? = nil
    private var recordedScanFamily: ScanFamily?

    var scanFamily: ScanFamily? {
        if let recordedScanFamily { return recordedScanFamily }
        if !atqa.isEmpty || !sak.isEmpty || !ats.isEmpty { return .typeA }
        return ScanFamily(rawValue: label)
    }

    init(uid: String, label: String, atqa: String = "", sak: String = "", ats: String = "",
         scanFamily: ScanFamily? = nil, timestamp: Date = Date()) {
        id = UUID()
        self.uid = uid
        self.label = label
        self.atqa = atqa
        self.sak = sak
        self.ats = ats
        self.timestamp = timestamp
        recordedScanFamily = scanFamily ?? ScanFamily(rawValue: label)
    }

    init(tag: ISO14443ATag) {
        id = UUID()
        uid = tag.uid
        atqa = tag.atqa
        sak = tag.sak
        ats = tag.ats
        timestamp = Date()
        label = ScanFamily.typeA.rawValue
        recordedScanFamily = .typeA
    }

    mutating func replaceLabel(_ label: String) {
        recordedScanFamily = scanFamily
        self.label = label.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Local-only by default. Never writes test UIDs to analytics or the cloud.
final class SavedTagStore {
    static let maximumRecords = 2048
    static let maximumEncodedBytes = 4 * 1024 * 1024
    private static let maximumTextBytes = 512 * 1024
    private let store: PM5BoundedJSONStore<SavedTag>

    init(location: @escaping () throws -> URL = { try PM5SecureStorage.fileURL(named: "saved-tags.json") },
         writer: @escaping (Data, URL) throws -> Void = PM5SecureStorage.save) {
        store = PM5BoundedJSONStore(
            location: location,
            maximumBytes: Self.maximumEncodedBytes,
            maximumRecords: Self.maximumRecords,
            validate: Self.validate,
            write: writer
        )
    }

    func load() throws -> [SavedTag] { try store.load() }

    func save(_ tags: [SavedTag]) throws { try store.save(tags) }

    static func preflight(_ tags: [SavedTag]) throws {
        try validate(tags)
        try PM5VaultMetadata.validateEncodedSize(tags, maximumBytes: maximumEncodedBytes)
    }

    static func validate(_ tags: [SavedTag]) throws {
        guard tags.count <= maximumRecords else { throw PM5StorageError.invalidRecords }
        var totalBytes = 0
        var annotationBytes = 0
        var photoBytes = 0
        var checkedPhotos = Set<Data>()
        var identifiers = Set<UUID>()
        for tag in tags {
            guard tag.uid.utf8.count <= 128, tag.atqa.utf8.count <= 32,
                  tag.sak.utf8.count <= 32, tag.ats.utf8.count <= 1024,
                  tag.label.count <= 120, identifiers.insert(tag.id).inserted,
                  PM5VaultMetadata.isValid(tag.collection, maximumBytes: PM5VaultMetadata.maximumCollectionBytes),
                  PM5VaultMetadata.isValid(tag.notes, maximumBytes: PM5VaultMetadata.maximumTagNotesBytes) else {
                throw PM5StorageError.invalidRecords
            }
            totalBytes += tag.uid.utf8.count + tag.atqa.utf8.count + tag.sak.utf8.count
                + tag.ats.utf8.count + tag.label.utf8.count
            annotationBytes += (tag.collection?.utf8.count ?? 0) + (tag.notes?.utf8.count ?? 0)
            guard totalBytes <= maximumTextBytes, annotationBytes <= maximumTextBytes else {
                throw PM5StorageError.invalidRecords
            }
            try PM5VaultMetadata.validatePhoto(tag.photoJPEG, totalBytes: &photoBytes, checked: &checkedPhotos)
        }
    }
}

import Foundation

public struct MemoryFile: Decodable, Sendable {
    private static let maximumMemoryBytes = 1024 * 1024
    private static let maximumPhotoBytes = 256 * 1024
    // Allow Companion's escaped base64 for both fields, but never load the photo into the model.
    public static let maximumFileBytes = ((maximumMemoryBytes + 2) / 3 + (maximumPhotoBytes + 2) / 3) * 8
        + maximumMemoryBytes * 6 + 1_024

    public let id: UUID
    public let name: String
    public let family: String
    public let uid: String
    public let bytes: Data
    public let createdAt: Date
    public let notes: String
    public let collection: String?

    public static func open(_ url: URL) throws -> Self {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return try decode(BoundedFile.read(url, limit: maximumFileBytes))
    }

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumFileBytes,
              let memory = try? JSONDecoder().decode(Self.self, from: data),
              (1...maximumMemoryBytes).contains(memory.bytes.count), memory.name.count <= 120,
              memory.family.count <= 80, memory.uid.count <= 128, memory.notes.count <= 2_048,
              (memory.collection?.utf8.count ?? 0) <= 80, memory.metadataBytes <= maximumMemoryBytes,
              memory.createdAt.timeIntervalSinceReferenceDate.isFinite else { throw DesktopError.invalidMemory }
        return memory
    }

    private var metadataBytes: Int {
        name.utf8.count + family.utf8.count + uid.utf8.count + notes.utf8.count + (collection?.utf8.count ?? 0)
    }

    public struct Difference: Sendable {
        public let differentBytes: Int
        public let rangeCount: Int
        public let ranges: [Range<Int>]
        public var isIdentical: Bool { differentBytes == 0 }
    }

    public func compare(to other: Self) -> Difference {
        let shared = min(bytes.count, other.bytes.count)
        let length = max(bytes.count, other.bytes.count)
        var count = 0
        var rangeCount = 0
        var ranges: [Range<Int>] = []
        var start: Int?

        func finish(_ end: Int) {
            guard let begin = start else { return }
            rangeCount += 1
            count += end - begin
            if ranges.count < 24 { ranges.append(begin..<end) }
            start = nil
        }
        for index in 0..<shared {
            if bytes[index] != other.bytes[index] {
                if start == nil { start = index }
            } else {
                finish(index)
            }
        }
        if start == nil && shared < length { start = shared }
        finish(length)
        return Difference(differentBytes: count, rangeCount: rangeCount, ranges: ranges)
    }
}

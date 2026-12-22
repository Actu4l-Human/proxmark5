import Foundation
import PM5Wire

/// A PM5 Companion JSON memory export. Captures made on the Mac are saved in the same format.
public struct MemoryFile: Codable, Equatable, Sendable {
    static let maximumMemoryBytes = 1024 * 1024
    private static let maximumPhotoBytes = 256 * 1024
    // Allow Companion's escaped base64 for both fields.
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
    public let photoJPEG: Data?
    private let unreadSectors: [Int]?

    public init(_ capture: PM5TagIO.Capture, createdAt: Date = Date()) {
        self.init(name: capture.name, family: capture.family, uid: capture.uid, bytes: capture.bytes,
                  createdAt: createdAt, notes: capture.notes, unreadSectors: capture.unreadSectors)
    }

    init(binary bytes: Data, filename: String) {
        self.init(name: String(filename.prefix(120)), family: "Imported binary", uid: "Unknown", bytes: bytes,
                  createdAt: Date(), notes: "")
    }

    private init(id: UUID = UUID(), name: String, family: String, uid: String, bytes: Data, createdAt: Date,
                 notes: String, collection: String? = nil, photoJPEG: Data? = nil, unreadSectors: [Int]? = nil) {
        self.id = id
        self.name = name
        self.family = family
        self.uid = uid
        self.bytes = bytes
        self.createdAt = createdAt
        self.notes = notes
        self.collection = collection
        self.photoJPEG = photoJPEG
        self.unreadSectors = unreadSectors
    }

    func withMetadata(id: UUID, name: String, notes: String, collection: String?) -> Self {
        Self(id: id, name: name, family: family, uid: uid, bytes: bytes, createdAt: createdAt, notes: notes,
             collection: collection, photoJPEG: photoJPEG, unreadSectors: unreadSectors)
    }

    func withoutClassicKeys() -> Self {
        guard let classicSize else { return self }
        var safeBytes = bytes
        for sector in 0..<classicSize.sectorCount {
            let end = classicSize.byteRange(sector: sector).upperBound
            for index in (end - 16)..<(end - 10) where safeBytes[index] != 0 { safeBytes[index] = 0 }
            for index in (end - 6)..<end where safeBytes[index] != 0 { safeBytes[index] = 0 }
        }
        if safeBytes == bytes { return self }
        return Self(id: id, name: name, family: family, uid: uid, bytes: safeBytes, createdAt: createdAt, notes: notes,
                    collection: collection, photoJPEG: photoJPEG, unreadSectors: unreadSectors)
    }

    public static func open(_ url: URL) throws -> Self {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return try decode(BoundedFile.read(url, limit: maximumFileBytes))
    }

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumFileBytes,
              let memory = try? JSONDecoder().decode(Self.self, from: data) else { throw DesktopError.invalidMemory }
        try memory.validate()
        return memory
    }

    func validate() throws {
        guard (1...Self.maximumMemoryBytes).contains(bytes.count), name.count <= 120,
              family.count <= 80, uid.count <= 128, notes.count <= 2_048,
              (collection?.utf8.count ?? 0) <= 80, metadataBytes <= Self.maximumMemoryBytes,
              (photoJPEG?.count ?? 0) <= Self.maximumPhotoBytes,
              (unreadSectors?.count ?? 0) <= 40, unreadSectors?.allSatisfy((0..<40).contains) != false,
              createdAt.timeIntervalSinceReferenceDate.isFinite else { throw DesktopError.invalidMemory }
    }

    /// The JSON the iPhone app imports.
    public func encoded() throws -> Data { try JSONEncoder().encode(self) }

    /// Saves the file for its owner only and returns where it went.
    public func save(in folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let url = folder.appendingPathComponent("\(name) \(stamp.string(from: createdAt)) \(id.uuidString.prefix(4)).json")
        try encoded().write(to: url, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    private var metadataBytes: Int {
        name.utf8.count + family.utf8.count + uid.utf8.count + notes.utf8.count + (collection?.utf8.count ?? 0)
    }

    // MARK: - Tag layout

    private var isType2: Bool {
        guard ["NFC Type 2", "Type 2 pre-write backup"].contains(family),
              let geometry = try? PM5Type2Memory(first16: bytes.prefix(16)) else { return false }
        return bytes.count == 16 + geometry.userBytes
    }

    private var classicSize: PM5MifareClassic.Size? {
        family == "MIFARE Classic" ? PM5MifareClassic.Size(byteCount: bytes.count) : nil
    }

    /// Links and text on a complete NFC Type 2 capture. Nil when this is not one or it cannot be decoded.
    public var records: [PM5NDEFRecord]? {
        isType2 ? try? PM5NDEF.parseType2(Data(bytes.dropFirst(16))) : nil
    }

    /// Sectors stored as zeros because the key did not open them.
    var unread: [Int] {
        guard let classicSize else { return [] }
        // Companion 1.3.0 and earlier listed them only in the notes.
        let listed = unreadSectors ?? notes.firstMatch(of: #/unread sectors: (\d+(?:, \d+)*)/#)
            .map { $0.1.split(separator: ", ").compactMap { Int($0) } } ?? []
        return listed.filter { (0..<classicSize.sectorCount).contains($0) }
    }

    /// The tag pages or sectors a byte range belongs to, when the layout is known.
    public func location(of range: Range<Int>) -> String? {
        guard !range.isEmpty, range.upperBound <= bytes.count else { return nil }
        if isType2 {
            let first = range.lowerBound / 4, last = (range.upperBound - 1) / 4
            let pages = first == last ? "Page \(first)" : "Pages \(first)–\(last)"
            return pages + (last < 3 ? " · UID and lock bytes" : first == 3 && last == 3 ? " · capability container" : "")
        }
        if let classicSize {
            func sector(_ offset: Int) -> Int { (0..<classicSize.sectorCount).first { classicSize.byteRange(sector: $0).contains(offset) } ?? 0 }
            let first = sector(range.lowerBound), last = sector(range.upperBound - 1)
            let firstBlock = range.lowerBound / 16, lastBlock = (range.upperBound - 1) / 16
            return (first == last ? "Sector \(first)" : "Sectors \(first)–\(last)")
                + (firstBlock == lastBlock ? " · block \(firstBlock)" : " · blocks \(firstBlock)–\(lastBlock)")
        }
        return nil
    }

    // MARK: - Comparison

    /// Names a changed range by the larger file's layout, because the smaller one may not reach that far.
    public func location(of range: Range<Int>, comparedTo other: Self) -> String? {
        (bytes.count >= other.bytes.count ? self : other).location(of: range)
    }

    public struct Difference: Sendable {
        public let differentBytes: Int
        public let ranges: [Range<Int>]
        /// Sectors at least one file could not read, so their bytes say nothing about the card.
        public let uncomparedSectors: [Int]
        public var isIdentical: Bool { differentBytes == 0 && uncomparedSectors.isEmpty }
    }

    public func compare(to other: Self) -> Difference {
        let shared = min(bytes.count, other.bytes.count)
        let length = max(bytes.count, other.bytes.count)
        let uncompared = Set(unread + other.unread).sorted()
        var ignored = IndexSet()
        if let size = classicSize ?? other.classicSize {
            for sector in uncompared { ignored.insert(integersIn: size.byteRange(sector: sector)) }
        }
        var count = 0
        var ranges: [Range<Int>] = []
        var start: Int?

        func finish(_ end: Int) {
            guard let begin = start else { return }
            count += end - begin
            ranges.append(begin..<end)
            start = nil
        }
        for index in 0..<shared {
            if bytes[index] != other.bytes[index], ignored.isEmpty || !ignored.contains(index) {
                if start == nil { start = index }
            } else {
                finish(index)
            }
        }
        if start == nil && shared < length { start = shared }
        finish(length)
        return Difference(differentBytes: count, ranges: ranges, uncomparedSectors: uncompared)
    }

    public func hex(in range: Range<Int>, limit: Int) -> String {
        let start = range.lowerBound
        let end = min(range.upperBound, bytes.count)
        guard start < end else { return "(absent)" }
        let count = min(end - start, max(0, limit))
        var text = bytes[start..<(start + count)].map { String(format: "%02X", $0) }.joined(separator: " ")
        if start + count < end { text += "…" }
        if end < range.upperBound { text += " (absent)" }
        return text
    }

    public func comparisonReport(against other: Self) -> String {
        func oneLine(_ text: String) -> String { text.displayText.split(whereSeparator: \.isNewline).joined(separator: " ") }
        func description(_ file: Self) -> String {
            "\(oneLine(file.name)) · UID \(oneLine(file.uid)) · \(file.bytes.count) bytes"
        }
        func contents(_ file: Self) -> String? {
            file.records.map { $0.isEmpty ? "(empty)" : $0.map { oneLine($0.value) }.joined(separator: " | ") }
        }
        let difference = compare(to: other)
        var report = "Reference: \(description(self))\nCandidate: \(description(other))\n"
        if let mine = contents(self) { report += "Reference contents: \(mine)\n" }
        if let theirs = contents(other) { report += "Candidate contents: \(theirs)\n" }
        if !difference.uncomparedSectors.isEmpty {
            report += "Not compared, because a file could not read them: sectors "
                + difference.uncomparedSectors.map(String.init).joined(separator: ", ") + "\n"
        }
        report += "\(difference.differentBytes) differing bytes in \(difference.ranges.count) ranges\n"
        for range in difference.ranges {
            report += String(format: "0x%08X-0x%08X", UInt32(range.lowerBound), UInt32(range.upperBound - 1))
            if let location = location(of: range, comparedTo: other) { report += "  \(location)" }
            report += "  reference: \(hex(in: range, limit: 32))  candidate: \(other.hex(in: range, limit: 32))\n"
        }
        return report
    }
}

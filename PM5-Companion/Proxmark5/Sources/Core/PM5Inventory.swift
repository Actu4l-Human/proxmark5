import Foundation

enum PM5InventoryFamily: String, CaseIterable, Codable, Hashable, Sendable {
    case hfA = "HF-A"
    case nfcV = "NFC-V"
}

struct PM5InventoryKey: Hashable, Codable, Sendable {
    let family: PM5InventoryFamily
    let uid: String

    init?(family: PM5InventoryFamily, uid: String) {
        guard uid.utf8.count <= 64, let bytes = try? PM5Hex.decode(uid) else { return nil }
        switch family {
        case .hfA: guard [4, 7, 10].contains(bytes.count) else { return nil }
        case .nfcV: guard bytes.count == 8 else { return nil }
        }
        self.family = family
        self.uid = PM5Hex.encode(bytes)
    }
}

struct PM5InventorySample: Equatable, Codable, Sendable {
    let key: PM5InventoryKey
    let atqa: String
    let sak: String
    let dsfid: UInt8?

    var protocolHint: PM5TagRecognition.ProtocolHint { PM5TagRecognition.protocolHint(for: self) }
    var manufacturerHint: String? { PM5TagRecognition.manufacturerHint(for: key) }

    init(key: PM5InventoryKey, atqa: String = "", sak: String = "", dsfid: UInt8? = nil) {
        self.key = key
        self.atqa = atqa
        self.sak = sak
        self.dsfid = dsfid
    }

    init?(tag: ISO14443ATag) {
        guard let key = PM5InventoryKey(family: .hfA, uid: tag.uid) else { return nil }
        self.init(key: key, atqa: tag.atqa, sak: tag.sak)
    }

    init?(tag: PM5TypeVTag) {
        guard let key = PM5InventoryKey(family: .nfcV, uid: tag.uid) else { return nil }
        self.init(key: key, dsfid: tag.dsfid)
    }
}

struct PM5InventoryObservation: Identifiable, Equatable, Codable, Sendable {
    var id: PM5InventoryKey { sample.key }
    let sample: PM5InventorySample
    let firstSeen: Date
    var lastSeen: Date
    var readCount = 1
    var presentationCount = 1
}

struct PM5InventorySession: Identifiable, Equatable, Codable, Sendable {
    enum End: String, Codable, Sendable { case stopped, timeLimit, capacity, targetFound, interrupted }

    static let maximumObservations = 128
    let id: UUID
    let startedAt: Date
    let families: [PM5InventoryFamily]
    let target: PM5InventoryKey?
    var probedFamilies: Set<PM5InventoryFamily> = []
    var observations: [PM5InventoryObservation] = []
    var endedAt: Date?
    var end: End?
    var foundTarget: Bool { target.map { key in observations.contains { $0.id == key } } ?? false }

    // Export only typed protocol/UID/timestamp/count fields, not labels, raw
    // selection data, or endpoints. A hex prefix preserves leading zeros and
    // prevents spreadsheet formula interpretation of the UID cell.
    private static let csvHeader = "family,uid_hex,first_seen_utc,last_seen_utc,reads,presentations\r\n"

    func csv() -> Data {
        var csv = Self.csvHeader
        appendRows(to: &csv, prefix: "", formatter: ISO8601DateFormatter())
        return Data(csv.utf8)
    }

    static func csv(sessions: [PM5InventorySession]) -> Data {
        let formatter = ISO8601DateFormatter()
        var csv = "session_started_utc," + csvHeader
        for session in sessions {
            let startedAt = formatter.string(from: session.startedAt)
            if session.observations.isEmpty {
                csv += "\(startedAt),,,,,0,0\r\n"
            } else {
                session.appendRows(to: &csv, prefix: startedAt + ",", formatter: formatter)
            }
        }
        return Data(csv.utf8)
    }

    private func appendRows(to csv: inout String, prefix: String, formatter: ISO8601DateFormatter) {
        for row in observations {
            let first = formatter.string(from: row.firstSeen)
            let last = formatter.string(from: row.lastSeen)
            csv += "\(prefix)\(row.id.family.rawValue),0x\(row.id.uid),\(first),\(last),"
                + "\(row.readCount),\(row.presentationCount)\r\n"
        }
    }
}

struct PM5InventoryAccumulator {
    enum Event: Equatable { case firstSeen, returned, targetFound }

    private(set) var session: PM5InventorySession
    private var indices: [PM5InventoryKey: Int] = [:]
    private var present: Set<PM5InventoryKey> = []
    private var consecutiveMisses: [PM5InventoryFamily: Int] = [:]

    init(families: [PM5InventoryFamily], target: PM5InventoryKey?, startedAt: Date) {
        session = PM5InventorySession(id: UUID(), startedAt: startedAt, families: families, target: target)
    }

    /// These are single-tag probes; a different UID is not proof that a
    /// previously read tag left. Count a new presentation only after two
    /// consecutive empty probes in the same protocol, not the other protocol.
    mutating func record(_ family: PM5InventoryFamily, _ sample: PM5InventorySample?, at now: Date) -> Event? {
        guard session.end == nil, session.families.contains(family) else { return nil }
        session.probedFamilies.insert(family)
        guard let sample else {
            let misses = consecutiveMisses[family, default: 0]
            if misses < 2 {
                consecutiveMisses[family] = misses + 1
                if misses == 1 { present = present.filter { $0.family != family } }
            }
            return nil
        }
        let key = sample.key
        guard key.family == family else { return nil }
        consecutiveMisses[family] = 0
        if let index = indices[key] {
            let returned = present.insert(key).inserted
            session.observations[index].readCount += 1
            session.observations[index].presentationCount += returned ? 1 : 0
            session.observations[index].lastSeen = max(session.observations[index].lastSeen, now)
            return returned ? .returned : nil
        }
        guard session.observations.count < PM5InventorySession.maximumObservations else { return nil }
        let observedAt = max(now, session.startedAt)
        indices[key] = session.observations.count
        present.insert(key)
        session.observations.append(.init(sample: sample, firstSeen: observedAt, lastSeen: observedAt))
        return key == session.target ? .targetFound : .firstSeen
    }

    mutating func finish(_ end: PM5InventorySession.End, at now: Date) {
        session.end = end
        session.endedAt = session.observations.reduce(max(now, session.startedAt)) { max($0, $1.lastSeen) }
    }
}

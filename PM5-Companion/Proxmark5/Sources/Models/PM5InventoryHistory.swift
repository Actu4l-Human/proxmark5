import Foundation

actor PM5InventoryHistory {
    static let maximumSessions = 100
    private let store: PM5BoundedJSONStore<PM5InventorySession>
    private var sessions: [PM5InventorySession]?

    init(location: @escaping @Sendable () throws -> URL) {
        store = PM5BoundedJSONStore(location: location, maximumBytes: 4 * 1024 * 1024,
                                   maximumRecords: Self.maximumSessions, validate: Self.validate,
                                   write: PM5SecureStorage.save)
    }

    func load() throws -> [PM5InventorySession] {
        sessions = nil
        let loaded = try store.load()
        sessions = loaded
        return loaded
    }

    func append(_ session: PM5InventorySession) throws -> [PM5InventorySession] {
        let current = try sessions ?? load()
        var candidate = [session]
        candidate.append(contentsOf: current.lazy.filter { $0.id != session.id }.prefix(Self.maximumSessions - 1))
        return try commit(candidate)
    }

    func delete(id: UUID) throws -> [PM5InventorySession] {
        let current = try sessions ?? load()
        return try commit(current.filter { $0.id != id })
    }

    private func commit(_ candidate: [PM5InventorySession]) throws -> [PM5InventorySession] {
        do { try store.save(candidate) } catch {
            sessions = nil
            throw error
        }
        sessions = candidate
        return candidate
    }

    private static func validate(_ sessions: [PM5InventorySession]) throws {
        var identifiers = Set<UUID>()
        for session in sessions {
            let families = Set(session.families)
            guard identifiers.insert(session.id).inserted, !families.isEmpty, families.count == session.families.count,
                  session.probedFamilies.isSubset(of: families), let ended = session.endedAt,
                  let end = session.end, valid(session.startedAt), valid(ended), ended >= session.startedAt,
                  !session.probedFamilies.isEmpty, session.observations.count <= PM5InventorySession.maximumObservations,
                  (end == .targetFound) == session.foundTarget else { throw PM5StorageError.invalidRecords }
            if let target = session.target {
                guard valid(target), families.count == 1, families.contains(target.family) else {
                    throw PM5StorageError.invalidRecords
                }
            }
            var keys = Set<PM5InventoryKey>()
            for item in session.observations {
                let sample = item.sample
                guard session.probedFamilies.contains(item.id.family), valid(item.id), keys.insert(item.id).inserted,
                      valid(item.firstSeen), valid(item.lastSeen), item.firstSeen >= session.startedAt,
                      item.lastSeen >= item.firstSeen, item.lastSeen <= ended,
                      item.readCount > 0, (1...item.readCount).contains(item.presentationCount)
                else { throw PM5StorageError.invalidRecords }
                switch item.id.family {
                case .hfA:
                    guard hex(sample.atqa, maximum: 4), sample.atqa.count == 4,
                          hex(sample.sak, maximum: 2), sample.sak.count == 2, sample.dsfid == nil else {
                        throw PM5StorageError.invalidRecords
                    }
                case .nfcV:
                    guard sample.atqa.isEmpty, sample.sak.isEmpty, sample.dsfid != nil else {
                        throw PM5StorageError.invalidRecords
                    }
                }
            }
        }
    }

    private static func valid(_ key: PM5InventoryKey) -> Bool {
        PM5InventoryKey(family: key.family, uid: key.uid) == key
    }

    private static func valid(_ date: Date) -> Bool {
        (Date.distantPast...Date.distantFuture).contains(date)
    }

    private static func hex(_ value: String, maximum: Int) -> Bool {
        value.utf8.count <= maximum && value.utf8.count.isMultiple(of: 2) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0)
        }
    }
}

extension PM5InventoryKey {
    init?(savedTag: SavedTag) {
        switch savedTag.scanFamily {
        case .typeA: self.init(family: .hfA, uid: savedTag.uid)
        case .typeV: self.init(family: .nfcV, uid: savedTag.uid)
        case .em410x, .hid, .awid, .ioProx, nil: return nil
        }
    }
}

extension PM5InventoryObservation {
    var savedTag: SavedTag {
        let family: SavedTag.ScanFamily = id.family == .hfA ? .typeA : .typeV
        return SavedTag(uid: id.uid, label: family.rawValue,
                        atqa: sample.atqa, sak: sample.sak,
                        scanFamily: family, timestamp: firstSeen)
    }
}

struct PM5InventoryComparison {
    let missing: [SavedTag]
    let newKeys: Set<PM5InventoryKey>

    init(session: PM5InventorySession, tags: [SavedTag]) {
        let seen = Set(session.observations.map(\.id))
        var saved = Set<PM5InventoryKey>()
        missing = tags.filter { tag in
            guard let key = PM5InventoryKey(savedTag: tag), saved.insert(key).inserted else { return false }
            return session.probedFamilies.contains(key.family) && !seen.contains(key)
        }
        newKeys = seen.subtracting(saved)
    }
}

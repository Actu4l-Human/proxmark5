import Foundation

struct PM5TuningBaseline: Codable, Equatable {
    let device: PM5DeviceContext
    var sweep: PM5AntennaSweep?
    var live: [PM5AntennaTuning.Mode: UInt32]
    var savedAt: Date
}

final class PM5TuningBaselineStore {
    static let maximumRecords = 8
    private let store: PM5BoundedJSONStore<PM5TuningBaseline>

    init(location: @escaping () throws -> URL,
         writer: @escaping (Data, URL) throws -> Void = PM5SecureStorage.save) {
        store = PM5BoundedJSONStore(location: location, maximumBytes: 256 * 1024,
                                    maximumRecords: Self.maximumRecords, validate: { records in
            guard records.allSatisfy({ ($0.sweep?.samples.count ?? 0) <= 512 }) else {
                throw PM5StorageError.invalidRecords
            }
        }, write: writer)
    }

    func load() throws -> [PM5TuningBaseline] { try store.load() }
    func save(_ records: [PM5TuningBaseline]) throws { try store.save(records) }
}

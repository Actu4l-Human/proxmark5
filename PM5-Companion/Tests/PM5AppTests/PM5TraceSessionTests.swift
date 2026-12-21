import Foundation
import Combine
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5TraceSessionTests: XCTestCase {
    func testOldTracePersistenceCannotClearReplacementDownloadBuffer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let entered = expectation(description: "Old trace is persisting")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); gate.signal() }
        let counter = TraceWriteCounter()
        let vault = PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
            dumpLocation: { root.appendingPathComponent("dumps.json") }, writer: { data, url in
                if counter.next() == 1 {
                    entered.fulfill()
                    guard gate.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileWriteUnknown) }
                }
                try PM5SecureStorage.save(data, to: url)
            })
        let ble = TraceRaceBLE()
        let model = PM5ViewModel(ble: ble, wifi: TraceRaceWiFi(), vault: vault)
        await model.waitForVaultOperations()
        ble.onReady?()
        await model.waitForDeviceOperation()
        model.readStatus()
        await model.waitForDeviceOperation()
        model.downloadTrace()
        await fulfillment(of: [entered], timeout: 2)
        ble.onDisconnect?(nil)
        XCTAssertFalse(model.rfShutdownUnconfirmed, "Reading stored trace bytes does not activate RF")
        ble.onReady?()
        await model.waitForDeviceOperation()
        model.readStatus()
        await model.waitForDeviceOperation()
        let requested = expectation(description: "Replacement download requested")
        ble.didRequestReplacement = { requested.fulfill() }
        model.downloadTrace()
        await fulfillment(of: [requested], timeout: 2)
        let oldApplied = expectation(description: "Old persisted snapshot applied before cleanup")
        let observation = model.$savedDumps.dropFirst().sink { records in
            if records.count == 1 { oldApplied.fulfill() }
        }
        defer { observation.cancel() }
        gate.signal()
        await fulfillment(of: [oldApplied], timeout: 2)
        ble.finishDownload()
        await model.waitForDeviceOperation()
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.traceRecords.count, 1)
        XCTAssertEqual(model.traceBytes, raceCapture)
        XCTAssertEqual(model.savedDumps.count, 2)
    }
    func testManyChunkDownloadPreservesEveryByteAndRecord() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ble = TraceRaceBLE()
        ble.capture = Data(Array(repeating: Array(raceCapture), count: 10_000).joined())
        let model = PM5ViewModel(ble: ble, wifi: TraceRaceWiFi(),
            vault: PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                   dumpLocation: { root.appendingPathComponent("dumps.json") }))
        await model.waitForVaultOperations()
        ble.onReady?()
        await model.waitForDeviceOperation()
        model.readStatus()
        await model.waitForDeviceOperation()
        model.downloadTrace()
        await model.waitForDeviceOperation()
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.traceBytes, ble.capture)
        XCTAssertEqual(model.traceRecords.count, 10_000)
        XCTAssertEqual(model.savedDumps.first?.bytes, ble.capture)
    }

    func testCancelledDownloadWorkerCannotPublishLateFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let entered = expectation(description: "Downloaded bytes are processing")
        let worker = PausedDownloadProcessor(started: { entered.fulfill() })
        let ble = TraceRaceBLE()
        let model = PM5ViewModel(ble: ble, wifi: TraceRaceWiFi(),
            vault: PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                   dumpLocation: { root.appendingPathComponent("dumps.json") }),
            traceProcessor: worker)
        await model.waitForVaultOperations()
        ble.onReady?()
        await model.waitForDeviceOperation()
        model.readStatus()
        await model.waitForDeviceOperation()
        model.downloadTrace()
        await fulfillment(of: [entered], timeout: 2)
        model.cancelTraceProcessing()
        await worker.fail()
        await model.waitForDeviceOperation()
        XCTAssertNil(model.errorText)
        XCTAssertTrue(model.traceRecords.isEmpty)
        XCTAssertTrue(model.savedDumps.isEmpty)
        XCTAssertFalse(model.isTraceProcessing)
    }

    func testVaultAtAggregateCapRetainsDownloadedTraceWithVaultError() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Fill the vault to its 8 MiB aggregate dump budget.
        let full = (0..<8).map { SavedDump(name: "cap \($0)", family: "Test", uid: "cap", bytes: Data(repeating: 1, count: PM5ArchiveStore.maximumDumpBytes)) }
        try JSONEncoder().encode(full).write(to: root.appendingPathComponent("dumps.json"))
        let ble = TraceRaceBLE()
        let model = PM5ViewModel(ble: ble, wifi: TraceRaceWiFi(),
            vault: PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                   dumpLocation: { root.appendingPathComponent("dumps.json") }))
        await model.waitForVaultOperations()
        ble.onReady?()
        await model.waitForDeviceOperation()
        model.readStatus()
        await model.waitForDeviceOperation()
        model.downloadTrace()
        await model.waitForDeviceOperation()
        // The capture stays in memory even though the vault refused to persist it.
        XCTAssertNotNil(model.errorText)
        XCTAssertTrue(model.errorText?.contains("exceeds") == true || model.errorText?.contains("limits") == true, model.errorText ?? "")
        XCTAssertEqual(model.traceBytes, raceCapture)
        XCTAssertEqual(model.traceRecords.count, 1)
        XCTAssertEqual(model.savedDumps.count, 8, "The full vault must be unchanged")
    }

}

private final class TraceWriteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

private let raceCapture = Data([1, 0, 0, 0, 1, 0, 1, 0, 0x26, 0])
private func raceResponse(_ command: UInt16, _ payload: Data = Data()) -> Data {
    Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000) + [0, 0] + PM5Wire.le16(command))
        + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC))
}
@MainActor
private final class TraceRaceBLE: PM5BLETransport {
    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)?
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    var downloads = 0
    var capture = raceCapture
    var didRequestReplacement: (() -> Void)?
    func scan() {}
    func stopScan() {}
    func connect(to id: UUID) {}
    func disconnect() { onDisconnect?(nil) }
    func finishDownload() {
        for offset in stride(from: 0, to: capture.count, by: 512) {
            let bytes = Data(capture[offset..<min(offset + 512, capture.count)])
            onBytes?(raceResponse(PM5Command.downloadedBigBuf, Data(PM5Wire.le32(UInt32(offset))) + bytes))
        }
        onBytes?(raceResponse(PM5Command.downloadBigBuf, Data(PM5Wire.le32(UInt32(capture.count)) + PM5Wire.le32(UInt32(capture.count)))))
    }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        let command = PM5Wire.word16(data, at: 6)!
        let body = Data(data.dropFirst(8).dropLast(2))
        if command == PM5Command.downloadBigBuf {
            downloads += 1
            completion(.success(()))
            if downloads == 1 { Task { self.finishDownload() } }
            else { didRequestReplacement?() }
            return
        }
        var payload = Data()
        switch command {
        case PM5Wire.Command.ping: payload = body
        case PM5Wire.Command.version:
            payload = Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(4)) + Data("test".utf8)
        case PM5Command.capabilities:
            payload = Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xff, 0xbf, 0x3c, 0xe0, 0x0f, 0, 0x20, 0])
        default: break
        }
        let packet = raceResponse(command, payload)
        Task {
            completion(.success(()))
            if command == PM5Wire.Command.status {
                self.onBytes?(raceResponse(PM5Wire.Command.debugPrintString, Data([0, 0]) + Data("traceLen=\(self.capture.count)".utf8)))
            }
            self.onBytes?(packet)
        }
    }
}
@MainActor
private final class TraceRaceWiFi: PM5WiFiTransporting {
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func connect(to target: PM5NetworkTarget) {}
    func disconnect(notify: Bool) {}
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) { completion(.success(())) }
}

private actor PausedDownloadProcessor: PM5TraceProcessing {
    let started: @Sendable () -> Void
    private var pending: CheckedContinuation<PM5ProcessedTrace, Error>?
    init(started: @escaping @Sendable () -> Void) { self.started = started }
    func process(_ bytes: Data, asHFA: Bool) async throws -> PM5ProcessedTrace {
        try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            started()
        }
    }
    func fail() {
        pending?.resume(throwing: PM5FeatureError.invalidLength)
        pending = nil
    }
}

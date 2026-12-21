import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5TraceProcessingViewModelTests: XCTestCase {
    private func model(processor: any PM5TraceProcessing) throws -> (PM5ViewModel, ProcessingBLE) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let ble = ProcessingBLE()
        return (PM5ViewModel(ble: ble, wifi: ProcessingWiFi(),
            vault: PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                   dumpLocation: { root.appendingPathComponent("dumps.json") }),
            traceProcessor: processor), ble)
    }
    private func item(_ marker: UInt8) -> SavedDump {
        SavedDump(name: "trace", family: "RF trace", uid: "N/A",
                  bytes: Data([1, 0, 0, 0, 1, 0, 1, 0, marker, 0]))
    }

    func testNewerAnalysisWinsAndOldFailureCannotReplaceIt() async throws {
        let firstStarted = expectation(description: "First trace accepted")
        let secondStarted = expectation(description: "Second trace accepted")
        let worker = ControlledTraceProcessor(started: { marker in
            if marker == 0x26 { firstStarted.fulfill() } else { secondStarted.fulfill() }
        })
        let (model, _) = try model(processor: worker)
        await model.waitForVaultOperations()
        let first = try XCTUnwrap(model.analyzeTraceAsHFA(item(0x26)))
        await fulfillment(of: [firstStarted], timeout: 2)
        let second = try XCTUnwrap(model.analyzeTraceAsHFA(item(0x52)))
        await fulfillment(of: [secondStarted], timeout: 2)
        await worker.finish(0x52)
        await second.value
        XCTAssertEqual(model.traceRecords.first?.frame, Data([0x52]))
        await worker.finish(0x26, fail: true)
        await first.value
        XCTAssertEqual(model.traceRecords.first?.frame, Data([0x52]))
        XCTAssertNil(model.errorText)
        XCTAssertFalse(model.isTraceProcessing)
    }

    func testCancellationDiscardsEvenAnUncooperativeWorkerResult() async throws {
        let started = expectation(description: "Worker accepted trace")
        let worker = ControlledTraceProcessor(started: { _ in started.fulfill() })
        let (model, _) = try model(processor: worker)
        await model.waitForVaultOperations()
        let task = try XCTUnwrap(model.analyzeTraceAsHFA(item(0x26)))
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(model.isTraceProcessing)
        model.cancelTraceProcessing()
        XCTAssertFalse(model.isTraceProcessing)
        await worker.finish(0x26)
        await task.value
        XCTAssertTrue(model.traceRecords.isEmpty)
        XCTAssertNil(model.errorText)
    }

    func testDisconnectInvalidatesOutstandingAnalysis() async throws {
        let started = expectation(description: "Worker accepted trace")
        let worker = ControlledTraceProcessor(started: { _ in started.fulfill() })
        let (model, ble) = try model(processor: worker)
        await model.waitForVaultOperations()
        ble.onReady?()
        await model.waitForDeviceOperation()
        let task = try XCTUnwrap(model.analyzeTraceAsHFA(item(0x26)))
        await fulfillment(of: [started], timeout: 2)
        ble.onDisconnect?(nil)
        await worker.finish(0x26)
        await task.value
        XCTAssertTrue(model.traceRecords.isEmpty)
        XCTAssertFalse(model.isTraceProcessing)
    }

    func testMalformedNewAnalysisPreservesPreviousSuccessfulTrace() async throws {
        let (model, _) = try model(processor: PM5TraceProcessor())
        await model.waitForVaultOperations()
        let good = try XCTUnwrap(model.analyzeTraceAsHFA(item(0x26)))
        await good.value
        let previous = model.traceRecords
        let bad = SavedDump(name: "bad", family: "Imported binary", uid: "N/A", bytes: Data([1]))
        let failed = try XCTUnwrap(model.analyzeTraceAsHFA(bad))
        await failed.value
        XCTAssertEqual(model.traceRecords, previous)
        XCTAssertNotNil(model.errorText)
        XCTAssertFalse(model.isTraceProcessing)
    }
}

private actor ControlledTraceProcessor: PM5TraceProcessing {
    private let started: @Sendable (UInt8) -> Void
    private var pending: [UInt8: (Data, Bool, CheckedContinuation<PM5ProcessedTrace, Error>)] = [:]
    init(started: @escaping @Sendable (UInt8) -> Void) { self.started = started }
    func process(_ bytes: Data, asHFA: Bool) async throws -> PM5ProcessedTrace {
        try await withCheckedThrowingContinuation { continuation in
            pending[bytes[8]] = (bytes, asHFA, continuation)
            started(bytes[8])
        }
    }
    func finish(_ marker: UInt8, fail: Bool = false) {
        guard let (bytes, asHFA, continuation) = pending.removeValue(forKey: marker) else { return }
        if fail { continuation.resume(throwing: PM5FeatureError.invalidLength); return }
        do {
            let records = try PM5Trace.decode(bytes)
            continuation.resume(returning: PM5ProcessedTrace(records: records,
                analysis: asHFA ? PM5TraceAnalysis.hf14a(records) : [], isHFA: asHFA))
        } catch { continuation.resume(throwing: error) }
    }
}

@MainActor
private final class ProcessingBLE: PM5BLETransport {
    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)?
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func scan() {}
    func stopScan() {}
    func connect(to id: UUID) {}
    func disconnect() { onDisconnect?(nil) }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        let command = PM5Wire.word16(data, at: 6)!
        var payload = Data()
        switch command {
        case PM5Wire.Command.ping: payload = Data(data.dropFirst(8).dropLast(2))
        case PM5Wire.Command.version:
            payload = Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(4)) + Data("test".utf8)
        case PM5Command.capabilities:
            payload = Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xff, 0xbf, 0x3c, 0xe0, 0x0f, 0, 0x20, 0])
        default: break
        }
        completion(.success(()))
        onBytes?(Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
            + [0, 0] + PM5Wire.le16(command)) + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC)))
    }
}
@MainActor
private final class ProcessingWiFi: PM5WiFiTransporting {
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func connect(to target: PM5NetworkTarget) {}
    func disconnect(notify: Bool) {}
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) { completion(.success(())) }
}

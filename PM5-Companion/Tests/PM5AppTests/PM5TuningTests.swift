import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5TuningTests: XCTestCase {
    func testStopBeforeTheAcceptedOperationRunsDoesNotEnergizeTheField() async throws {
        let (model, ble) = try await connected()
        model.startLiveTuning(.lf125)
        XCTAssertTrue(model.tuning.isRunning)
        model.stopTuning()
        await model.waitForDeviceOperation()
        XCTAssertTrue(ble.tuningWrites.isEmpty)
        XCTAssertFalse(model.tuning.isRunning)
    }

    func testStopWaitsForInFlightSampleAndOffBeforeReleasingLane() async throws {
        let (model, ble) = try await connected()
        let reading = expectation(description: "sample in flight")
        let ending = expectation(description: "OFF in flight")
        ble.onSample = { reading.fulfill() }
        ble.onOff = { ending.fulfill() }
        model.startLiveTuning(.lf134)
        await fulfillment(of: [reading], timeout: 2)
        XCTAssertTrue(model.tuning.isRunning)
        model.stopTuning()
        XCTAssertEqual(model.sessionStatus.stop, .stopping)
        XCTAssertEqual(ble.tuningWrites, [Data([1, 88]), Data([2, 88])])
        ble.reply(0x0402, payload: Data([0x40, 0x9C, 0, 0]))
        await fulfillment(of: [ending], timeout: 2)
        XCTAssertTrue(model.isBusy)
        XCTAssertTrue(model.tuning.isRunning)
        XCTAssertEqual(ble.tuningWrites, [Data([1, 88]), Data([2, 88]), Data([3, 88])])
        XCTAssertFalse(ble.commands.contains(PM5Command.hfDropField))
        ble.reply(0x0402)
        await model.waitForDeviceOperation()
        XCTAssertFalse(model.tuning.isRunning)
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(ble.commands.last, PM5Command.hfDropField)
        XCTAssertNil(model.errorText)
    }

    func testLiveBaselineUsesLatestVoltageFromTheSameBand() async throws {
        let (model, ble) = try await connected()
        let nextReading = expectation(description: "second HF sample in flight")
        ble.onSample = {
            ble.onSample = { nextReading.fulfill() }
            ble.reply(0x0401, payload: Data([0x40, 0x9C, 0, 0]))
        }
        ble.onOff = { ble.reply(0x0401) }
        model.startLiveTuning(.hf)
        await fulfillment(of: [nextReading], timeout: 2)
        model.tuning.captureLiveBaseline(for: .hf)
        XCTAssertEqual(model.tuning.liveBaseline(for: .hf), 40_000)
        model.tuning.captureLiveBaseline(for: .lf125)
        XCTAssertNil(model.tuning.liveBaseline(for: .lf125))
        model.stopTuning()
        ble.reply(0x0401, payload: Data([0xC8, 0x9D, 0, 0]))
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.tuning.liveSamples.map(\.millivolts), [40_000])
    }

    func testButtonAbortDoesNotAcceptStaleSampleAsOffAcknowledgement() async throws {
        let (model, ble) = try await connected()
        let ending = expectation(description: "OFF sent after abort")
        ble.onSample = { ble.reply(0x0401, status: -5) }
        ble.onOff = { ending.fulfill() }
        model.startLiveTuning(.hf)
        await fulfillment(of: [ending], timeout: 2)
        ble.reply(0x0401, payload: Data([0x40, 0x9C, 0, 0]))
        XCTAssertTrue(model.tuning.isRunning)
        ble.reply(0x0401)
        await model.waitForDeviceOperation()
        XCTAssertEqual(ble.tuningWrites, [Data([1]), Data([2]), Data([3])])
        XCTAssertEqual(ble.commands.filter { $0 == PM5Command.hfDropField }, [PM5Command.hfDropField])
        XCTAssertTrue(model.tuning.liveSamples.isEmpty)
        XCTAssertNil(model.errorText)
    }

    func testRejectedOffDoesNotReleaseLaneUntilGenericShutdownIsConfirmed() async throws {
        let (model, ble) = try await connected()
        ble.onSample = { ble.reply(0x0401, payload: Data([1, 2, 3])) }
        ble.onOff = { ble.reply(0x0401, status: -2) }
        let waitingForPong = expectation(description: "fallback field-off waiting for pong")
        ble.onPing = { waitingForPong.fulfill() }
        model.startLiveTuning(.hf)
        await fulfillment(of: [waitingForPong], timeout: 2)
        XCTAssertTrue(model.isBusy)
        XCTAssertEqual(Array(ble.commands.suffix(2)), [PM5Command.hfDropField, PM5Wire.Command.ping])
        ble.reply(PM5Wire.Command.ping, payload: try XCTUnwrap(ble.pingChallenge))
        await model.waitForDeviceOperation()
        XCTAssertFalse(model.tuning.isRunning)
        XCTAssertNotNil(model.errorText)
        XCTAssertEqual(ble.tuningWrites, [Data([1]), Data([2]), Data([3])])
    }

    func testSampleTimeoutClosesUncertainStreamWithoutSendingMoreFrames() async throws {
        let (model, ble) = try await connected()
        model.startLiveTuning(.hf)
        // No sample reply: no ID exists to safely re-use the stream after timeout.
        await model.waitForDeviceOperation()
        XCTAssertEqual(ble.commands, [0x0401, 0x0401])
        XCTAssertFalse(model.isConnected)
        XCTAssertFalse(model.tuning.isRunning)
        XCTAssertTrue(model.rfShutdownUnconfirmed)
    }

    func testUnconfirmedFallbackClosesTheSession() async throws {
        let (model, ble) = try await connected()
        ble.onSample = { ble.reply(0x0401, payload: Data([0x80, 0, 0])) }
        ble.onOff = { ble.reply(0x0401, status: -2) }
        ble.onPing = { ble.reply(PM5Wire.Command.ping, status: -2) }
        model.startLiveTuning(.hf)
        await model.waitForDeviceOperation()
        XCTAssertFalse(model.isConnected)
        XCTAssertTrue(model.rfShutdownUnconfirmed)
        XCTAssertFalse(model.tuning.isRunning)
        XCTAssertEqual(Array(ble.commands.suffix(2)), [PM5Command.hfDropField, PM5Wire.Command.ping])
    }

    func testDisconnectCleanupAwaitsDedicatedOff() async throws {
        let (model, ble) = try await connected()
        let reading = expectation(description: "HF sample in flight")
        ble.onSample = { reading.fulfill() }
        ble.onOff = { ble.reply(0x0401) }
        model.startLiveTuning(.hf)
        await fulfillment(of: [reading], timeout: 2)
        model.disconnect()
        XCTAssertEqual(ble.commands, [0x0401, 0x0401])
        ble.reply(0x0401, payload: Data([1, 0, 0, 0]))
        await model.waitForBackgroundCleanup()
        XCTAssertEqual(ble.tuningWrites, [Data([1]), Data([2]), Data([3])])
        let off = try XCTUnwrap(ble.commands.lastIndex(of: 0x0401))
        let stop = try XCTUnwrap(ble.commands.firstIndex(of: PM5Command.breakLoop))
        XCTAssertLessThan(off, stop)
        XCTAssertFalse(model.isConnected)
        XCTAssertFalse(model.tuning.isRunning)
        XCTAssertTrue(model.tuning.liveSamples.isEmpty)
    }

    func testLateSampleCannotSendOffIntoAReplacementConnection() async throws {
        let (model, ble) = try await connected()
        let reading = expectation(description: "HF sample in flight")
        ble.onSample = { reading.fulfill() }
        model.startLiveTuning(.hf)
        await fulfillment(of: [reading], timeout: 2)
        ble.onDisconnect?("Link lost")
        ble.onReady?()
        ble.reply(0x0401, payload: Data([1, 0, 0, 0]))
        await model.waitForDeviceOperation()
        XCTAssertEqual(ble.tuningWrites, [Data([1]), Data([2])])
        XCTAssertFalse(model.tuning.isRunning)
        XCTAssertTrue(model.tuning.liveSamples.isEmpty)
    }

    func testSweepBaselineRestoredOnlyForTheSameEndpoint() async throws {
        let id = UUID()
        let (model, ble) = try await connected(endpoint: id)
        model.measureAntennaSweep()
        await model.waitForDeviceOperation()
        let original = try XCTUnwrap(model.tuning.sweep)
        model.captureSweepBaseline()
        func reconnect(_ endpoint: UUID) async {
            model.disconnect()
            await model.waitForBackgroundCleanup()
            XCTAssertNil(model.tuning.sweepBaseline)
            model.connect(to: endpoint)
            ble.onReady?()
            await model.waitForDeviceOperation()
            XCTAssertTrue(model.canUseRF)
        }
        await reconnect(id)
        XCTAssertEqual(model.tuning.sweepBaseline, original)
        await reconnect(UUID())
        XCTAssertNil(model.tuning.sweepBaseline)
        await reconnect(id)
        XCTAssertEqual(model.tuning.sweepBaseline, original)
        model.clearSweepBaseline()
        await reconnect(id)
        XCTAssertNil(model.tuning.sweepBaseline)
    }

    func testSweepBaselineStaysAtTheFirstMeasurementAcrossAnotherSweep() async throws {
        let (model, ble) = try await connected()
        model.measureAntennaSweep()
        await model.waitForDeviceOperation()
        model.tuning.captureSweepBaseline()
        ble.sweepVoltage = 7
        model.measureAntennaSweep()
        await model.waitForDeviceOperation()
        XCTAssertEqual(ble.sweepWrites, [Data(), Data()])
        XCTAssertEqual(model.tuning.sweep?.lf125Millivolts, 7)
        XCTAssertEqual(model.tuning.sweepBaseline?.lf125Millivolts, 90)
        XCTAssertEqual(ble.commands, [0x0400, PM5Command.hfDropField, 0x0400, PM5Command.hfDropField])
    }

    func testUnreviewedFirmwareAndMissingLFAreGatedBeforeSend() async throws {
        let (legacy, oldBLE) = try await connected(osLabel: "build-g85287c5ae-suspect")
        legacy.measureAntennaSweep()
        legacy.startLiveTuning(.hf)
        legacy.setAntennaRGB(.release)
        await legacy.waitForDeviceOperation()
        XCTAssertTrue(oldBLE.commands.isEmpty)
        let (noLF, noLFBLE) = try await connected(hasLF: false)
        noLF.measureAntennaSweep()
        noLF.startLiveTuning(.lf125)
        await noLF.waitForDeviceOperation()
        XCTAssertTrue(noLFBLE.commands.isEmpty)
        noLF.setAntennaRGB(PM5AntennaRGB(red: 120, green: 0, blue: 37))
        await noLF.waitForDeviceOperation()
        noLF.setAntennaRGB(.release)
        await noLF.waitForDeviceOperation()
        XCTAssertEqual(noLFBLE.rgbWrites, [Data([120, 0, 37]), Data([0, 0, 0])])
        XCTAssertFalse(noLFBLE.commands.contains(PM5Command.hfDropField))
        XCTAssertEqual(noLF.tuning.rgbState, .released)
    }

    private func connected(osLabel: String = "build-gc1dc5df9e-suspect", hasLF: Bool = true,
                           endpoint: UUID = UUID()) async throws -> (PM5ViewModel, TuningBLE) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let suite = "PM5TuningTests-" + UUID().uuidString
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let ble = TuningBLE(osLabel: osLabel, hasLF: hasLF)
        let model = PM5ViewModel(ble: ble, wifi: TuningWiFi(),
            vault: PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                   dumpLocation: { root.appendingPathComponent("dumps.json") }),
            defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        await model.waitForVaultOperations()
        model.connect(to: endpoint)
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        XCTAssertNil(model.errorText)
        ble.commands.removeAll()
        return (model, ble)
    }
}

@MainActor
private final class TuningBLE: PM5BLETransport {
    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)?
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    var commands: [UInt16] = []
    var tuningWrites: [Data] = []
    var rgbWrites: [Data] = []
    var sweepWrites: [Data] = []
    var sweepVoltage: UInt8 = 90
    var pingChallenge: Data?
    var onSample: (() -> Void)?
    var onOff: (() -> Void)?
    var onPing: (() -> Void)?
    private let osLabel: String
    private let hasLF: Bool

    init(osLabel: String, hasLF: Bool) { self.osLabel = osLabel; self.hasLF = hasLF }
    func scan() {}
    func stopScan() {}
    func connect(to id: UUID) {}
    func disconnect() { onDisconnect?(nil) }

    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        let command = PM5Wire.word16(data, at: 6)!
        let payload = Data(data.dropFirst(8).dropLast(2))
        commands.append(command)
        completion(.success(()))
        switch command {
        case PM5Wire.Command.ping:
            if let onPing { pingChallenge = payload; onPing() }
            else { reply(command, payload: payload) }
        case PM5Wire.Command.version:
            let text = Data("OS.... \(osLabel)".utf8)
            reply(command, payload: Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(UInt32(text.count))) + text)
        case PM5Command.capabilities:
            reply(command, payload: Data([13, 0, 0, 0, 0, 0x04, 0x32, 0x06, 0, hasLF ? 0x80 : 0,
                                          0xff, 0xbf, 0x3c, 0xe0, 0x0f, 0, 0x20, 0]))
        case PM5Command.hfDropField, PM5Command.breakLoop: break
        case 0x0400:
            sweepWrites.append(payload)
            var bytes = Data(repeating: 0, count: 284)
            bytes[4] = sweepVoltage
            bytes[24] = 95
            reply(command, payload: bytes)
        case 0x0401, 0x0402:
            tuningWrites.append(payload)
            switch payload.first {
            case 2: onSample?()
            case 3: onOff?()
            default: reply(command)
            }
        case 0x0178: rgbWrites.append(payload); reply(command)
        default: reply(command)
        }
    }

    func reply(_ command: UInt16, payload: Data = Data(), status: Int8 = 0) {
        let header = PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
            + [UInt8(bitPattern: status), 0] + PM5Wire.le16(command)
        onBytes?(Data(header) + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC)))
    }
}

@MainActor
private final class TuningWiFi: PM5WiFiTransporting {
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func connect(to target: PM5NetworkTarget) {}
    func disconnect(notify: Bool) { if notify { onDisconnect?(nil) } }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        completion(.failure(CocoaError(.featureUnsupported)))
    }
}

import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5IdentifyTests: XCTestCase {
    func testIdentifyRetriesTwoMissesThenPublishesTagAndDropsFieldOnce() async throws {
        let ble = IdentifyBLE(readerReplies: [.miss, .miss, .tag])
        let model = try await connected(using: ble)
        let baseline = ble.commands.count

        model.identifyUntilFound()
        await model.waitForDeviceOperation()

        XCTAssertEqual(model.lastTag?.uid, "04112233445566")
        XCTAssertEqual(model.tagFoundCount, 1)
        XCTAssertFalse(model.isIdentifying)
        XCTAssertNil(model.errorText)
        XCTAssertEqual(Array(ble.commands.dropFirst(baseline)), [
            PM5TypeA.reader, PM5TypeA.reader, PM5TypeA.reader, PM5Command.hfDropField
        ])
    }

    private static let inventory = Data([0, 1, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0xE0, 0xEE, 0x28])

    func testTypeVSilenceIsAMissAndAllowsTheNextIdentifyProbe() async throws {
        let ble = IdentifyBLE(readerReplies: [.miss, .miss], supportsTypeV: true)
        ble.typeVReplies = [(-4, Data()), (-4, Data()), (0, Self.inventory)]
        let model = try await connected(using: ble)
        model.scanISO15693()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.errorText, "No ISO 15693 tag found")
        model.isPresentingError = false
        let baseline = ble.commands.count
        model.identifyUntilFound()
        await model.waitForDeviceOperation()
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.lastTypeV?.uid, "E022334455667788")
        XCTAssertEqual(model.tagFoundCount, 1)
        XCTAssertEqual(Array(ble.commands.dropFirst(baseline)), [
            PM5TypeA.reader, PM5Command.hf15Command, PM5TypeA.reader, PM5Command.hf15Command, PM5Command.hfDropField
        ])
    }

    func testInventoryPreservesRFAndDeviceErrorsInBothScanModes() async throws {
        var badCRC = Self.inventory
        badCRC[11] ^= 1
        let cases: [(Int8, Data, String)] = [
            (0, badCRC, "Tag response CRC is invalid."),
            (0, Data([1, 1, 0x16, 0x07]), "ISO 15693 tag error 0x01"),
            (0, Data([0, 0x78, 0xF0]), "Unexpected or unsupported payload length."),
            (0, Data(), "ISO 15693 did not respond"),
            (-22, Data(), "PM5 status -22"),
            (-4, Data([1]), "PM5 status -4")
        ]
        for (status, payload, message) in cases {
            for handsFree in [false, true] {
                // A second HF-A hit would mask a swallowed Type V error.
                let ble = IdentifyBLE(readerReplies: [.miss, .tag], supportsTypeV: true)
                ble.typeVReplies = [(status, payload)]
                let model = try await connected(using: ble)
                let baseline = ble.commands.count
                if handsFree { model.identifyUntilFound() } else { model.scanISO15693() }
                await model.waitForDeviceOperation()
                XCTAssertTrue(model.errorText?.contains(message) == true, "Expected \(message), got \(model.errorText ?? "nil")")
                XCTAssertEqual(model.tagFoundCount, 0)
                XCTAssertTrue(model.isConnected)
                let prefix: [UInt16] = handsFree ? [PM5TypeA.reader] : []
                XCTAssertEqual(Array(ble.commands.dropFirst(baseline)), prefix + [PM5Command.hf15Command, PM5Command.hfDropField])
            }
        }
    }

    func testStopWaitsForInFlightProbeAndSkipsNextProtocol() async throws {
        let held = expectation(description: "HF-A command written without a reply yet")
        let ble = IdentifyBLE(readerReplies: [.hold { held.fulfill() }], supportsTypeV: true)
        let model = try await connected(using: ble)
        let baseline = ble.commands.count

        model.identifyUntilFound()
        await fulfillment(of: [held], timeout: 2)
        XCTAssertTrue(model.isIdentifying)

        model.stopIdentify()
        XCTAssertEqual(model.sessionStatus.stop, .stopping)
        XCTAssertTrue(model.isIdentifying)
        XCTAssertEqual(Array(ble.commands.dropFirst(baseline)), [PM5TypeA.reader])
        try XCTUnwrap(ble.releaseHeldMiss)()
        await model.waitForDeviceOperation()

        XCTAssertFalse(model.isIdentifying)
        XCTAssertTrue(model.isConnected, "Stopping must not desynchronize the command session")
        XCTAssertNil(model.errorText)
        XCTAssertNil(model.lastTag)
        XCTAssertEqual(model.tagFoundCount, 0)
        XCTAssertEqual(Array(ble.commands.dropFirst(baseline)), [PM5TypeA.reader, PM5Command.hfDropField])
    }

    func testStatusShowsChargingAndLowBatteryWithoutDuplicateImmediatePolls() async throws {
        let ble = IdentifyBLE()
        let model = try await connected(using: ble)

        XCTAssertEqual(model.sessionStatus.battery, "87% charging")
        XCTAssertFalse(model.sessionStatus.batteryLow)
        XCTAssertEqual(ble.commands.filter { $0 == PM5Command.battery }.count, 1)

        ble.batteryPercent = 10
        ble.chargingState = 0
        model.refreshBattery()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.sessionStatus.battery, "10%")
        XCTAssertTrue(model.sessionStatus.batteryLow)

        model.ping()
        await model.waitForDeviceOperation()
        XCTAssertNil(model.errorText)
        XCTAssertEqual(Array(ble.commands.suffix(2)), [PM5Command.battery, PM5Wire.Command.ping])
        XCTAssertEqual(ble.commands.filter { $0 == PM5Command.battery }.count, 2)
    }

    private func connected(using ble: IdentifyBLE) async throws -> PM5ViewModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let suite = "PM5IdentifyTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let model = PM5ViewModel(ble: ble, wifi: IdentifyWiFi(),
            vault: PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                   dumpLocation: { root.appendingPathComponent("dumps.json") }),
            defaults: defaults)
        await model.waitForVaultOperations()
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        XCTAssertNil(model.errorText)
        return model
    }
}

@MainActor
private final class IdentifyBLE: PM5BLETransport {
    enum ReaderReply {
        case miss, tag
        case hold(() -> Void)
    }

    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)?
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    private(set) var commands: [UInt16] = []
    private(set) var releaseHeldMiss: (() -> Void)?
    var batteryPercent: UInt16 = 87
    var chargingState: UInt8 = 2
    private var readerReplies: [ReaderReply]
    var typeVReplies: [(status: Int8, payload: Data)] = []
    private let supportsTypeV: Bool

    init(readerReplies: [ReaderReply] = [], supportsTypeV: Bool = false) {
        self.readerReplies = readerReplies
        self.supportsTypeV = supportsTypeV
    }

    func scan() {}
    func stopScan() {}
    func connect(to id: UUID) {}
    func disconnect() { onDisconnect?(nil) }

    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        guard let command = PM5Wire.word16(data, at: 6) else {
            completion(.failure(CocoaError(.fileReadCorruptFile)))
            return
        }
        commands.append(command)
        let payload: Data
        switch command {
        case PM5Wire.Command.ping:
            payload = Data(data.dropFirst(8).dropLast(2))
        case PM5Wire.Command.version:
            let text = Data("OS.... build-gc1dc5df9e-suspect".utf8)
            payload = Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(UInt32(text.count))) + text
        case PM5Command.capabilities:
            // Use the v13 PM5 settings fixture with optional Type V support (bit 16).
            payload = Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xff, supportsTypeV ? 0xbf : 0xbe,
                            0x3c, 0xe0, 0x0f, 0, 0x20, 2])
        case 0x011A:
            payload = Data()
        case PM5Command.battery:
            payload = batteryPayload
        case PM5TypeA.reader:
            sendReaderReply(completion: completion)
            return
        case PM5Command.hf15Command where supportsTypeV && !typeVReplies.isEmpty:
            let response = typeVReplies.removeFirst()
            completion(.success(()))
            reply(command, payload: response.payload, status: response.status)
            return
        case PM5Command.hfDropField:
            completion(.success(())) // This control has no reply.
            return
        default:
            completion(.failure(CocoaError(.featureUnsupported)))
            return
        }
        completion(.success(()))
        reply(command, payload: payload)
    }

    private var batteryPayload: Data {
        var battery = Data([1, 1]) // Present, gauge OK.
        for word: UInt16 in [batteryPercent, 4090, 0, 385, 473, 500, 318] {
            battery.append(contentsOf: PM5Wire.le16(word))
        }
        battery.append(contentsOf: [0, chargingState, 94])
        return battery
    }

    private func sendReaderReply(completion: (Result<Void, Error>) -> Void) {
        guard !readerReplies.isEmpty else {
            completion(.failure(CocoaError(.featureUnsupported)))
            return
        }
        let payload: Data
        switch readerReplies.removeFirst() {
        case .miss:
            payload = Self.miss
        case .tag:
            payload = Self.tag
        case .hold(let didHold):
            // Complete the write but keep the response in flight until the test releases it.
            releaseHeldMiss = { [weak self] in
                self?.releaseHeldMiss = nil
                self?.reply(PM5TypeA.reader, payload: Self.miss)
            }
            completion(.success(()))
            didHold()
            return
        }
        completion(.success(()))
        reply(PM5TypeA.reader, payload: payload)
    }

    private func reply(_ command: UInt16, payload: Data, status: Int8 = 0) {
        let header = PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
            + [UInt8(bitPattern: status), 0xFF] + PM5Wire.le16(command)
        onBytes?(Data(header) + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC)))
    }

    private static let miss = Data([0, 0, 0, 0]) // Empty iso14a_raw_resp_t (selection = 0).
    private static let tag: Data = {
        var card = [UInt8](repeating: 0, count: 271)
        card[0...6] = [0x04, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66]
        card[10] = 7
        card[11] = 0x44
        return Data(PM5Wire.le16(UInt16(card.count)) + [2, 0] + card)
    }()
}

@MainActor
private final class IdentifyWiFi: PM5WiFiTransporting {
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

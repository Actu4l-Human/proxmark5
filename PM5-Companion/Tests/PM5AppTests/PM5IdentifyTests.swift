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
        XCTAssertEqual(model.lastTypeVDetails?.memoryBytes, 64)
        XCTAssertEqual(model.tagFoundCount, 1)
        XCTAssertEqual(Array(ble.commands.dropFirst(baseline)), [
            PM5TypeA.reader, PM5Command.hf15Command, PM5TypeA.reader, PM5Command.hf15Command, PM5Command.hf15Command,
            PM5Command.hfDropField
        ])
    }

    func testFindsOnlySupportedAdditionalCardFamiliesInOrder() async throws {
        let cases: [(PM5OtherCard.Family, Data, String, [PM5OtherCard.Family])] = [
            (.typeB, Data([1, 2, 3, 4]) + Data(count: 6) + [4] + Data(count: 9), "01020304", [.typeB]),
            (.srx, Data([8, 7, 6, 5, 4, 3, 2, 0xD0]) + Data(count: 2) + [8] + Data(count: 9),
             "D002030405060708", [.typeB, .srx]),
            (.felica, Data([1, 0x2E, 3, 4, 5, 6, 7, 8]) + Data(count: 26), "012E030405060708", [.felica]),
            (.iclass, Data([1, 9, 8, 7, 6, 0xF9, 0xFF, 0x12, 0xE0]) + Data(count: 40), "09080706F9FF12E0", [.iclass])
        ]
        for (family, bytes, id, expectedProbes) in cases {
            let ble = IdentifyBLE(readerReplies: [.miss], supportsTypeV: true, otherFamily: family)
            ble.typeVReplies = [(-4, Data())]
            ble.otherReply = { $0 == family ? (0, bytes) : (-4, Data()) }
            let model = try await connected(using: ble)
            let baseline = ble.commands.count
            model.identifyUntilFound()
            await model.waitForDeviceOperation()
            XCTAssertEqual(model.lastOtherCard?.family, family)
            XCTAssertEqual(model.lastOtherCard?.id, id)
            XCTAssertEqual(model.tagFoundCount, 1)
            XCTAssertNil(model.errorText)
            XCTAssertEqual(ble.otherProbes, expectedProbes)
            XCTAssertEqual(Array(ble.commands.dropFirst(baseline)),
                           [PM5TypeA.reader, PM5Command.hf15Command] + expectedProbes.map(\.command) + [PM5Command.hfDropField])
        }
    }

    func testBothTypeAScanModesPublishNTAGDetailsAndDropField() async throws {
        for handsFree in [false, true] {
            let ble = IdentifyBLE(readerReplies: [.ntag, .ntag])
            let model = try await connected(using: ble)
            let baseline = ble.commands.count
            if handsFree { model.identifyUntilFound() } else { model.scanISO14443A() }
            await model.waitForDeviceOperation()
            XCTAssertEqual(model.lastTag?.uid, "04112233445566")
            XCTAssertEqual(model.lastTagDetails?.model, "NTAG215")
            XCTAssertEqual(model.lastTagDetails?.memoryBytes, 496)
            XCTAssertEqual(model.lastTagDetails?.writing, .open)
            XCTAssertEqual(model.lastTagDetails?.hasValidSignature, false)
            XCTAssertEqual(model.tagFoundCount, 1)
            XCTAssertNil(model.errorText)
            XCTAssertEqual(Array(ble.commands.dropFirst(baseline)),
                           Array(repeating: PM5TypeA.reader, count: 6) + [PM5Command.hfDropField])
        }
    }

    func testDetailsFailureClearsOldDetailsAndPreservesTheFoundTag() async throws {
        for handsFree in [false, true] {
            let ble = IdentifyBLE(readerReplies: [.ntag, .ntag, .ntag, .miss])
            let model = try await connected(using: ble)
            model.scanISO14443A()
            await model.waitForDeviceOperation()
            XCTAssertEqual(model.lastTagDetails?.model, "NTAG215")

            if handsFree { model.identifyUntilFound() } else { model.scanISO14443A() }
            await model.waitForDeviceOperation()
            XCTAssertEqual(model.lastTag?.uid, "04112233445566")
            XCTAssertNil(model.lastTagDetails)
            XCTAssertNil(model.errorText)
            XCTAssertEqual(model.tagFoundCount, 2)
            XCTAssertTrue(model.logs.contains { $0.contains("Tag details weren’t available") })
            XCTAssertEqual(ble.commands.last, PM5Command.hfDropField)
        }
    }

    func testNewSearchClearsEarlierResultsAndStopDiscardsAnInFlightCard() async throws {
        let held = expectation(description: "ISO 14443-B probe in flight")
        let ble = IdentifyBLE(readerReplies: [.tag, .miss, .miss], supportsTypeV: true, otherFamily: .typeB)
        ble.typeVReplies = [(0, Self.inventory), (-4, Data()), (-4, Data())]
        let model = try await connected(using: ble)
        model.scanISO14443A()
        await model.waitForDeviceOperation()
        model.scanISO15693()
        await model.waitForDeviceOperation()
        XCTAssertNotNil(model.lastTag)
        XCTAssertNotNil(model.lastTypeV)
        XCTAssertNotNil(model.lastTypeVDetails)

        let card = Data([1, 2, 3, 4]) + Data(count: 6) + [4] + Data(count: 9)
        ble.otherReply = { _ in (0, card) }
        model.identifyUntilFound()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.lastOtherCard?.family, .typeB)
        XCTAssertNil(model.lastTag)
        XCTAssertNil(model.lastTagDetails)
        XCTAssertNil(model.lastTypeV)
        XCTAssertNil(model.lastTypeVDetails)

        let baseline = ble.commands.count
        ble.holdOther = { held.fulfill() }
        model.identifyUntilFound()
        await fulfillment(of: [held], timeout: 2)
        XCTAssertNil(model.lastOtherCard)
        model.stopLongOperation()
        XCTAssertEqual(model.sessionStatus.stop, .stopping)
        try XCTUnwrap(ble.releaseHeldOther)()
        await model.waitForDeviceOperation()

        XCTAssertFalse(model.isIdentifying)
        XCTAssertTrue(model.isConnected)
        XCTAssertNil(model.errorText)
        XCTAssertNil(model.lastOtherCard)
        XCTAssertEqual(model.tagFoundCount, 3)
        XCTAssertEqual(Array(ble.commands.dropFirst(baseline)), [
            PM5TypeA.reader, PM5Command.hf15Command, PM5OtherCard.Family.typeB.command, PM5Command.hfDropField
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
        case miss, tag, ntag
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
    private let otherFamily: PM5OtherCard.Family?
    private(set) var otherProbes: [PM5OtherCard.Family] = []
    private(set) var releaseHeldOther: (() -> Void)?
    var otherReply: (PM5OtherCard.Family) -> (Int8, Data) = { _ in (-4, Data()) }
    var holdOther: (() -> Void)?

    init(readerReplies: [ReaderReply] = [], supportsTypeV: Bool = false, otherFamily: PM5OtherCard.Family? = nil) {
        self.readerReplies = readerReplies
        self.supportsTypeV = supportsTypeV
        self.otherFamily = otherFamily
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
            let otherBits: UInt32
            switch otherFamily {
            case .typeB, .srx: otherBits = 1 << 15
            case .felica: otherBits = 1 << 17
            case .iclass: otherBits = 1 << 19
            case nil: otherBits = 0
            }
            let flags: UInt32 = 0x3CB4_7F86 | (supportsTypeV ? 1 << 16 : 0) | otherBits
            payload = Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0] + PM5Wire.le32(flags) + [0xe0, 0x0f, 0, 0x20, 2])
        case 0x011A:
            payload = Data()
        case PM5Command.battery:
            payload = batteryPayload
        case PM5TypeA.reader:
            let raw = data.dropFirst(24).dropLast(2)
            if let opcode = raw.first {
                let bytes: Data
                switch opcode {
                case 0x60: bytes = Data([0, 4, 4, 2, 1, 0, 0x11, 3])
                case 0x30: bytes = raw.dropFirst().first == 0
                    ? Data(count: 12) + [0xE1, 0x10, 0x3E, 0] : Data(count: 7) + [0xFF] + Data(count: 8)
                case 0x3C: bytes = Data(count: 32)
                default: completion(.failure(CocoaError(.featureUnsupported))); return
                }
                let crc = PM5Wire.le16(PM5Wire.crcA(Array(bytes)))
                payload = Data(PM5Wire.le16(UInt16(bytes.count + crc.count)) + [0, 0]) + bytes + crc
            } else {
                sendReaderReply(completion: completion)
                return
            }
        case PM5Command.hf15Command where supportsTypeV && data[12] == 0x2B:
            let bytes = Data([0, 4, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0xE0, 15, 3])
            payload = bytes + Data(PM5Wire.le16(PM5TypeV.crc(bytes)))
        case PM5Command.hf15Command where supportsTypeV && !typeVReplies.isEmpty:
            let response = typeVReplies.removeFirst()
            completion(.success(()))
            reply(command, payload: response.payload, status: response.status)
            return
        case PM5Command.hfDropField:
            completion(.success(())) // This control has no reply.
            return
        default:
            guard let family = PM5OtherCard.Family.allCases.first(where: {
                $0.command == command && $0.payload.elementsEqual(data.dropFirst(8).dropLast(2))
            }) else {
                completion(.failure(CocoaError(.featureUnsupported)))
                return
            }
            otherProbes.append(family)
            let (status, bytes) = otherReply(family)
            completion(.success(()))
            if let holdOther {
                releaseHeldOther = { [weak self] in self?.reply(command, payload: bytes, status: status) }
                self.holdOther = nil
                holdOther()
            } else {
                reply(command, payload: bytes, status: status)
            }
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
        let response = readerReplies.removeFirst()
        switch response {
        case .miss:
            payload = Self.miss
        case .tag, .ntag:
            var card = Data(count: 19)
            card.replaceSubrange(0..<7, with: [0x04, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66])
            card[10] = 7
            card[11] = 0x44
            if case .tag = response { card[13] = 0x08 }
            payload = Data([19, 0, 1, 0]) + card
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

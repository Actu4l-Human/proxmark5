import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5InventoryAppTests: XCTestCase {
    func testStopDrainsInflightProbeWithoutRecordingItsLateTagOrProbingNextFamily() async throws {
        let held = expectation(description: "HF-A probe in flight")
        let ble = InventoryBLE()
        ble.onReader = { held.fulfill() }
        let (model, _) = try await connected(ble)
        let baseline = ble.commands.count

        model.startInventory()
        XCTAssertTrue(model.inventory.isRunning)
        await fulfillment(of: [held], timeout: 2)
        XCTAssertEqual(model.sessionStatus.stop, .available)
        model.stopLongOperation()
        XCTAssertEqual(model.sessionStatus.stop, .stopping)
        XCTAssertTrue(model.inventory.isRunning)
        ble.reply(PM5TypeA.reader, payload: InventoryBLE.card)
        await model.waitForDeviceOperation()

        XCTAssertFalse(model.inventory.isRunning)
        XCTAssertTrue(model.inventory.currentSession?.observations.isEmpty == true)
        XCTAssertEqual(Array(ble.commands.dropFirst(baseline)), [PM5TypeA.reader, PM5Command.hfDropField])
        XCTAssertTrue(model.isConnected)
        XCTAssertNil(model.errorText)
        await model.inventory.loadHistory()
    }

    func testDisconnectCancelsInventoryWithoutRearmingOnReconnect() async throws {
        let held = expectation(description: "HF-A probe in flight")
        let ble = InventoryBLE()
        ble.onReader = { held.fulfill() }
        let (model, _) = try await connected(ble)

        model.startInventory()
        await fulfillment(of: [held], timeout: 2)
        let disconnect = Task { ble.onDisconnect?(nil) }
        await model.waitForDeviceOperation()
        await disconnect.value
        let reads = ble.commands.filter { $0 == PM5TypeA.reader }.count
        ble.onReady?()
        await model.waitForDeviceOperation()

        XCTAssertFalse(model.inventory.isRunning)
        XCTAssertEqual(ble.commands.filter { $0 == PM5TypeA.reader }.count, reads)
        XCTAssertTrue(model.isConnected)
        await model.inventory.loadHistory()
    }

    func testContinuousInventoryReadsBothFamiliesBeforeRepeating() async throws {
        let nextCycle = expectation(description: "The next HF-A probe waits for its reply")
        let ble = InventoryBLE()
        var reads = 0
        ble.onReader = { [weak ble] in
            reads += 1
            if reads == 1 { ble?.reply(PM5TypeA.reader, payload: InventoryBLE.card) }
            else { nextCycle.fulfill() }
        }
        let (model, _) = try await connected(ble)
        let baseline = ble.commands.count

        model.startInventory()
        await fulfillment(of: [nextCycle], timeout: 2)
        model.inventory.stop()
        ble.reply(PM5TypeA.reader, payload: InventoryBLE.card)
        await model.waitForDeviceOperation()
        await model.inventory.loadHistory()

        let scan = try XCTUnwrap(model.inventory.history.first)
        XCTAssertEqual(scan.observations.map(\.id.family), [.hfA, .nfcV])
        XCTAssertEqual(scan.observations.map(\.readCount), [1, 1])
        XCTAssertEqual(Array(ble.commands.dropFirst(baseline)), [
            PM5TypeA.reader, PM5Command.hf15Command, PM5TypeA.reader, PM5Command.hfDropField
        ])
    }

    func testMalformedProbeStopsInsteadOfAdvancingToAnotherFamily() async throws {
        let ble = InventoryBLE()
        ble.onReader = { [weak ble] in ble?.reply(PM5TypeA.reader, payload: Data([0, 0, 1, 0])) }
        let (model, _) = try await connected(ble)
        let baseline = ble.commands.count

        model.startInventory()
        await model.waitForDeviceOperation()

        XCTAssertNotNil(model.errorText)
        XCTAssertTrue(model.inventory.currentSession?.observations.isEmpty == true)
        XCTAssertEqual(Array(ble.commands.dropFirst(baseline)), [PM5TypeA.reader, PM5Command.hfDropField])
        await model.inventory.loadHistory()
    }

    func testFindPersistsObservationAcrossInstancesAndDeleteRemovesIt() async throws {
        let ble = InventoryBLE()
        ble.onReader = { [weak ble] in ble?.reply(PM5TypeA.reader, payload: InventoryBLE.card) }
        let (model, vault) = try await connected(ble)
        let saved = SavedTag(uid: "04:11:22:33:44:55:66", label: "Shelf tag",
                             atqa: "4400", sak: "00", scanFamily: .typeA)
        let target = try XCTUnwrap(PM5InventoryKey(savedTag: saved))
        let baseline = ble.commands.count
        model.startInventory(target: target)
        await model.waitForDeviceOperation()
        await model.inventory.loadHistory()

        let reopened = PM5InventoryState(vault: vault)
        await reopened.loadHistory()
        let session = try XCTUnwrap(reopened.history.first)
        XCTAssertTrue(session.foundTarget)
        XCTAssertEqual(session.observations.map(\.id.uid), ["04112233445566"])
        XCTAssertEqual(Array(ble.commands.dropFirst(baseline)), [PM5TypeA.reader, PM5Command.hfDropField])
        let missing = SavedTag(uid: "04112233445577", label: "Other HF-A", atqa: "4400", sak: "00")
        let vicinity = SavedTag(uid: "E004112233445566", label: "ISO 15693")
        let comparison = PM5InventoryComparison(session: session, tags: [saved, missing, vicinity])
        XCTAssertEqual(comparison.missing.map(\.uid), [missing.uid])
        XCTAssertTrue(comparison.newKeys.isEmpty)

        await reopened.deleteSession(id: session.id)
        let afterDeletion = PM5InventoryState(vault: vault)
        await afterDeletion.loadHistory()
        XCTAssertTrue(afterDeletion.history.isEmpty)
    }

    func testSelectedObservationSavesWithItsProtocolAndOriginalTimestamp() async throws {
        let ble = InventoryBLE()
        let (model, _) = try await connected(ble)
        let target = try XCTUnwrap(PM5InventoryKey(family: .nfcV, uid: "E022334455667788"))
        model.startInventory(target: target)
        await model.waitForDeviceOperation()
        await model.inventory.loadHistory()
        let observation = try XCTUnwrap(model.inventory.history.first?.observations.first)

        model.saveInventoryTags([observation.savedTag])
        await model.waitForVaultOperations()

        let saved = try XCTUnwrap(model.savedTags.first)
        XCTAssertEqual(saved.uid, "E022334455667788")
        XCTAssertEqual(saved.scanFamily, .typeV)
        XCTAssertEqual(saved.timestamp, observation.firstSeen)
    }

    func testNFCVFinderOnlyProbesTheSavedTagsProtocol() async throws {
        let ble = InventoryBLE()
        let (model, _) = try await connected(ble)
        let saved = SavedTag(uid: "E022334455667788", label: "Renamed target", scanFamily: .typeV)
        let baseline = ble.commands.count

        model.startInventory(target: try XCTUnwrap(PM5InventoryKey(savedTag: saved)))
        await model.waitForDeviceOperation()
        await model.inventory.loadHistory()

        let observation = try XCTUnwrap(model.inventory.history.first?.observations.first)
        XCTAssertEqual(observation.id.family, .nfcV)
        XCTAssertEqual(observation.id.uid, "E022334455667788")
        XCTAssertEqual(observation.sample.dsfid, 1)
        XCTAssertEqual(Array(ble.commands.dropFirst(baseline)), [PM5Command.hf15Command, PM5Command.hfDropField])
    }

    func testEmptyScanCanBeReopenedToSeeWhichSavedTagsWereNotRead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let location: @Sendable () -> URL = { root.appendingPathComponent("history.json") }
        let date = Date(timeIntervalSince1970: 100)
        var scan = PM5InventoryAccumulator(families: [.hfA, .nfcV], target: nil, startedAt: date)
        _ = scan.record(.hfA, nil, at: date)
        scan.finish(.stopped, at: date)
        _ = try await PM5InventoryHistory(location: location).append(scan.session)

        let persisted = try await PM5InventoryHistory(location: location).load()
        let session = try XCTUnwrap(persisted.first)
        let tag = SavedTag(uid: "04112233445566", label: "ISO 14443-A")
        let comparison = PM5InventoryComparison(session: session, tags: [tag])
        XCTAssertTrue(session.observations.isEmpty)
        XCTAssertEqual(comparison.missing.map(\.id), [tag.id])
    }

    func testCombinedCSVIncludesEmptySessionsInOrderWithTheirStartTimes() throws {
        let key = try XCTUnwrap(PM5InventoryKey(family: .hfA, uid: String(repeating: "01", count: 4)))
        let sessions = [0, 60, 120].map { seconds in
            let start = Date(timeIntervalSince1970: Double(seconds))
            let end = start.addingTimeInterval(2)
            var scan = PM5InventoryAccumulator(families: [.hfA], target: nil, startedAt: start)
            let sample = seconds == 60 ? nil : PM5InventorySample(key: key)
            _ = scan.record(.hfA, sample, at: end)
            scan.finish(.stopped, at: end)
            return scan.session
        }
        let actual = String(decoding: PM5InventorySession.csv(sessions: sessions), as: UTF8.self)
        let header = "family,uid_hex,first_seen_utc,last_seen_utc,reads,presentations\r\n"
        let expected = "session_started_utc," + header
            + "1970-01-01T00:00:00Z,HF-A,0x\(key.uid),1970-01-01T00:00:02Z,1970-01-01T00:00:02Z,1,1\r\n"
            + "1970-01-01T00:01:00Z,,,,,0,0\r\n"
            + "1970-01-01T00:02:00Z,HF-A,0x\(key.uid),1970-01-01T00:02:02Z,1970-01-01T00:02:02Z,1,1\r\n"
        XCTAssertTrue(actual == expected, "Combined CSV must include a seven-field row for the empty session")
        XCTAssertTrue(sessions[1].csv() == Data(header.utf8), "An individual empty export must remain header-only")
    }

    func testHistoryEvictsOldestAtTheRetentionLimit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let location: @Sendable () -> URL = { root.appendingPathComponent("history.json") }
        let history = PM5InventoryHistory(location: location)
        let key = try XCTUnwrap(PM5InventoryKey(family: .hfA, uid: "04112233445566"))
        var oldest: UUID?
        var newest: UUID?
        for second in 0...PM5InventoryHistory.maximumSessions {
            let date = Date(timeIntervalSince1970: Double(second))
            var scan = PM5InventoryAccumulator(families: [.hfA], target: nil, startedAt: date)
            _ = scan.record(.hfA, .init(key: key, atqa: "4400", sak: "00"), at: date)
            scan.finish(.stopped, at: date)
            if oldest == nil { oldest = scan.session.id }
            newest = scan.session.id
            _ = try await history.append(scan.session)
        }

        let persisted = try await PM5InventoryHistory(location: location).load()
        XCTAssertEqual(persisted.count, PM5InventoryHistory.maximumSessions)
        XCTAssertEqual(persisted.first?.id, newest)
        XCTAssertFalse(persisted.contains { $0.id == oldest })
    }

    func testDamagedHistoryIsNotReplacedByAnInventory() async throws {
        let ble = InventoryBLE()
        ble.onReader = { [weak ble] in ble?.reply(PM5TypeA.reader, payload: InventoryBLE.card) }
        let (model, vault) = try await connected(ble, loadHistory: false)
        let url = try vault.inventoryLocation()
        let original = Data("not JSON".utf8)
        try PM5SecureStorage.save(original, to: url)
        await model.inventory.loadHistory()
        model.startInventory(target: try XCTUnwrap(PM5InventoryKey(family: .hfA, uid: "04112233445566")))
        await model.waitForDeviceOperation()
        await model.inventory.loadHistory()

        XCTAssertEqual(model.inventory.currentSession?.observations.first?.id.uid, "04112233445566")
        XCTAssertNotNil(model.inventory.historyError)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    private func connected(_ ble: InventoryBLE, loadHistory: Bool = true) async throws
        -> (PM5ViewModel, PM5VaultStorage) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let suite = "PM5InventoryAppTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let vault = PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                   dumpLocation: { root.appendingPathComponent("dumps.json") })
        let model = PM5ViewModel(ble: ble, wifi: InventoryWiFi(), vault: vault, defaults: defaults)
        await model.waitForVaultOperations()
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        if loadHistory { await model.inventory.loadHistory() }
        return (model, vault)
    }
}

@MainActor
private final class InventoryBLE: PM5BLETransport {
    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)?
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    var onReader: (() -> Void)?
    private(set) var commands: [UInt16] = []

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
            payload = Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xff, 0xbf, 0x3c, 0xe0, 0x0f, 0, 0x20, 2])
        case PM5Command.battery:
            payload = Data(repeating: 0, count: 19)
        case PM5TypeA.reader:
            completion(.success(()))
            onReader?()
            return
        case PM5Command.hf15Command:
            payload = Data([0, 1, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0xE0, 0xEE, 0x28])
        case PM5Command.hfDropField, PM5Command.breakLoop:
            completion(.success(()))
            return
        case 0x011A:
            payload = Data()
        default:
            completion(.failure(CocoaError(.featureUnsupported)))
            return
        }
        completion(.success(()))
        reply(command, payload: payload)
    }

    func reply(_ command: UInt16, payload: Data) {
        let header = PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
            + [0, 0] + PM5Wire.le16(command)
        onBytes?(Data(header) + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC)))
    }

    static let card: Data = {
        var card = [UInt8](repeating: 0, count: 271)
        card[0...6] = [0x04, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66]
        card[10] = 7
        card[11] = 0x44
        return Data(PM5Wire.le16(UInt16(card.count)) + [2, 0] + card)
    }()
}

@MainActor
private final class InventoryWiFi: PM5WiFiTransporting {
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

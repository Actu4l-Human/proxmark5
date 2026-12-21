import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5ViewModelTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    private func makeModel() -> (PM5ViewModel, FakeBLE, FakeWiFi) {
        let ble = FakeBLE(), wifi = FakeWiFi()
        let tags = directory.appendingPathComponent("tags.json")
        let dumps = directory.appendingPathComponent("dumps.json")
        return (PM5ViewModel(ble: ble, wifi: wifi,
                            vault: PM5VaultStorage(tagLocation: { tags }, dumpLocation: { dumps })), ble, wifi)
    }

    #if os(iOS) // SwiftPM deliberately excludes SwiftUI views.
    func testVaultSearchMatchesFormattedUIDsAndFamily() {
        XCTAssertTrue(PM5VaultView.vaultMatches(query: "04 a1:b2", fields: ["04A1B2C3"]))
        XCTAssertTrue(PM5VaultView.vaultMatches(query: "04a1b2", fields: ["04-A1:B2 C3"]))
        XCTAssertTrue(PM5VaultView.vaultMatches(query: "nfc", fields: ["Desk", "NFC Type 2", "04A1"]))
        XCTAssertTrue(PM5VaultView.vaultMatches(query: "  ", fields: []))
        XCTAssertFalse(PM5VaultView.vaultMatches(query: "ffff", fields: ["Desk", "NFC Type 2", "04A1"]))
    }

    func testVaultDeletionUsesIDsRatherThanVisiblePositions() {
        let all = [UUID(), UUID(), UUID(), UUID()]
        let visible = [all[1], all[3]]
        XCTAssertEqual(PM5VaultView.sourceOffsets(IndexSet(integer: 1), visible: visible, all: all), IndexSet(integer: 3))
        XCTAssertEqual(PM5VaultView.sourceOffsets([0, 1], visible: visible, all: [all[0], all[3]]), IndexSet(integer: 1))
    }
    #endif

    func testVaultRecoveryPreservesOtherVaultAndAllowsImport() async throws {
        let dumps = directory.appendingPathComponent("dumps.json")
        let tags = directory.appendingPathComponent("tags.json")
        let original = Data("corrupt dump evidence".utf8)
        try original.write(to: dumps)
        let healthy = [SavedTag(uid: "1234", label: "Keep me")]
        try JSONEncoder().encode(healthy).write(to: tags)
        let (model, _, _) = makeModel(); await model.waitForVaultOperations()
        await model.prepareVaultRecovery(.dumps)
        XCTAssertNotNil(model.vaultInspection)
        let refused = await model.recoverVault(.dumps, acknowledgeLoss: false)
        XCTAssertFalse(refused)
        XCTAssertEqual(try Data(contentsOf: dumps), original)
        let recovered = await model.recoverVault(.dumps, acknowledgeLoss: true)
        XCTAssertTrue(recovered)
        XCTAssertFalse(model.vaultNeedsRecovery)
        XCTAssertEqual(model.savedTags, healthy)
        XCTAssertTrue(model.savedDumps.isEmpty)
        let evidence = try await model.exportVaultEvidence(.dumps)
        XCTAssertEqual(evidence, original)
        let imported = directory.appendingPathComponent("new.bin")
        try Data([1, 2, 3]).write(to: imported)
        model.importDump(from: imported); await model.waitForVaultOperations()
        XCTAssertEqual(model.savedDumps.count, 1)
        let (fresh, _, _) = makeModel(); await fresh.waitForVaultOperations()
        XCTAssertFalse(fresh.vaultNeedsRecovery)
        XCTAssertEqual(fresh.savedTags, healthy)
        XCTAssertEqual(fresh.savedDumps, model.savedDumps)
    }

    func testStartupErrorsAreImmediatelyPresentedAndBothVaultsReported() async throws {
        try Data("broken".utf8).write(to: directory.appendingPathComponent("tags.json"))
        try Data("broken".utf8).write(to: directory.appendingPathComponent("dumps.json"))
        let (model, _, _) = makeModel()
        await model.waitForVaultOperations()
        XCTAssertTrue(model.isPresentingError)
        XCTAssertTrue(model.errorText?.contains("Tag vault") == true)
        XCTAssertTrue(model.errorText?.contains("Memory vault") == true)
        XCTAssertTrue(model.vaultNeedsRecovery)
        model.isPresentingError = false
        XCTAssertNil(model.errorText)
        XCTAssertTrue(model.vaultNeedsRecovery, "Dismissing an alert must retain the recovery action")
    }

    func testRetryRecoversRepairedVaultAndAllowsSavingWithoutRelaunch() async throws {
        let path = directory.appendingPathComponent("dumps.json")
        try Data("broken".utf8).write(to: path)
        let (model, _, _) = makeModel()
        await model.waitForVaultOperations()
        let original = SavedDump(name: "original", family: "Test", uid: "test", bytes: Data([1]))
        try JSONEncoder().encode([original]).write(to: path)
        model.retryVaultLoad()
        await model.waitForVaultOperations()
        XCTAssertFalse(model.vaultNeedsRecovery)
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.savedDumps, [original])
        let imported = directory.appendingPathComponent("new.bin")
        try Data([2]).write(to: imported)
        model.importDump(from: imported)
        await model.waitForVaultOperations()
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.savedDumps.count, 2)
        XCTAssertEqual(try JSONDecoder().decode([SavedDump].self, from: Data(contentsOf: path)).count, 2)
    }

    func testRetryFailurePreservesCorruptFileAndHealthyVault() async throws {
        let path = directory.appendingPathComponent("dumps.json")
        let corrupt = Data("broken".utf8)
        try corrupt.write(to: path)
        let tag = SavedTag(uid: "1234", label: "Keep")
        try JSONEncoder().encode([tag]).write(to: directory.appendingPathComponent("tags.json"))
        let (model, _, _) = makeModel()
        await model.waitForVaultOperations()
        model.retryVaultLoad()
        await model.waitForVaultOperations()
        XCTAssertTrue(model.vaultNeedsRecovery)
        XCTAssertEqual(model.savedTags, [tag])
        XCTAssertEqual(try Data(contentsOf: path), corrupt)
        let imported = directory.appendingPathComponent("new.bin")
        try Data([2]).write(to: imported)
        model.importDump(from: imported)
        await model.waitForVaultOperations()
        XCTAssertEqual(try Data(contentsOf: path), corrupt)
        XCTAssertTrue(model.savedDumps.isEmpty)
    }

    func testPartialRecoveryKeepsOtherVaultBlocked() async throws {
        let tags = directory.appendingPathComponent("tags.json")
        let dumps = directory.appendingPathComponent("dumps.json")
        try Data("broken".utf8).write(to: tags)
        try Data("broken".utf8).write(to: dumps)
        let (model, _, _) = makeModel()
        await model.waitForVaultOperations()
        try Data("[]".utf8).write(to: tags)
        model.retryVaultLoad()
        await model.waitForVaultOperations()
        XCTAssertNil(model.tagVaultError)
        XCTAssertNotNil(model.dumpVaultError)
        XCTAssertTrue(model.vaultNeedsRecovery)
        XCTAssertFalse(model.errorText?.contains("Tag vault") == true)
    }

    func testTransientReadFailureRecoversExistingTags() async throws {
        let tags = directory.appendingPathComponent("tags.json")
        let dumps = directory.appendingPathComponent("dumps.json")
        let tag = SavedTag(uid: "1234", label: "Existing")
        try JSONEncoder().encode([tag]).write(to: tags)
        let ioState = TestIOState()
        ioState.unavailable = true
        let model = PM5ViewModel(ble: FakeBLE(), wifi: FakeWiFi(),
            vault: PM5VaultStorage(tagLocation: {
                if ioState.unavailable { throw CocoaError(.fileReadNoPermission) }
                return tags
            }, dumpLocation: { dumps }))
        await model.waitForVaultOperations()
        XCTAssertTrue(model.vaultNeedsRecovery)
        ioState.unavailable = false
        model.retryVaultLoad()
        await model.waitForVaultOperations()
        XCTAssertEqual(model.savedTags, [tag])
        XCTAssertFalse(model.vaultNeedsRecovery)
        model.deleteTags(at: IndexSet(integer: 0))
        await model.waitForVaultOperations()
        XCTAssertNil(model.errorText)
        XCTAssertEqual(try JSONDecoder().decode([SavedTag].self, from: Data(contentsOf: tags)), [])
    }

    func testRetryDoesNotReloadHealthyStoreOrDismissUnrelatedError() async throws {
        let tags = directory.appendingPathComponent("tags.json")
        let dumps = directory.appendingPathComponent("dumps.json")
        try Data("broken".utf8).write(to: dumps)
        let ioState = TestIOState()
        let model = PM5ViewModel(ble: FakeBLE(), wifi: FakeWiFi(),
            vault: PM5VaultStorage(tagLocation: { ioState.increment(); return tags },
                                   dumpLocation: { dumps }))
        await model.waitForVaultOperations()
        let initialCalls = ioState.calls
        model.errorText = "Unrelated operation failed"
        try Data("[]".utf8).write(to: dumps)
        model.retryVaultLoad()
        await model.waitForVaultOperations()
        XCTAssertEqual(ioState.calls, initialCalls)
        XCTAssertEqual(model.errorText, "Unrelated operation failed")
        XCTAssertFalse(model.vaultNeedsRecovery)
    }

    func testRetryWaitsUntilCurrentDeviceOperationFinishes() async throws {
        let dumps = directory.appendingPathComponent("dumps.json")
        try Data("broken".utf8).write(to: dumps)
        let (model, ble, _) = makeModel()
        await model.waitForVaultOperations()
        let sent = expectation(description: "Handshake in flight")
        ble.didSend = { sent.fulfill() }
        ble.onReady?()
        await fulfillment(of: [sent], timeout: 2)
        try Data("[]".utf8).write(to: dumps)
        model.retryVaultLoad()
        await model.waitForVaultOperations()
        XCTAssertTrue(model.vaultNeedsRecovery)
        ble.onDisconnect?(nil)
        ble.completePending(.failure(PM5CommandSession.SessionError.disconnected))
        model.retryVaultLoad()
        await model.waitForVaultOperations()
        XCTAssertFalse(model.vaultNeedsRecovery)
    }

    func testReconnectIgnoresOldPongAndLateWriteFailure() async {
        let (model, ble, _) = makeModel()
        await model.waitForVaultOperations()
        let first = expectation(description: "First handshake")
        ble.didSend = { first.fulfill() }
        ble.onReady?()
        await fulfillment(of: [first], timeout: 2)
        let oldPacket = ble.packets[0]
        let oldCompletion = ble.takePending()
        ble.onDisconnect?(nil)
        let second = expectation(description: "Replacement handshake")
        ble.didSend = { second.fulfill() }
        ble.onReady?()
        await fulfillment(of: [second], timeout: 2)
        oldCompletion?(.failure(PM5CommandSession.SessionError.disconnected))
        ble.onBytes?(pong(for: oldPacket))
        XCTAssertTrue(model.isConnected)
        XCTAssertTrue(model.isBusy)
        XCTAssertFalse(model.isResponsive)
        XCTAssertEqual(ble.packets.count, 2)
        let version = expectation(description: "Fresh pong advances to version")
        ble.didSend = { version.fulfill() }
        ble.completePending(.success(()))
        ble.onBytes?(pong(for: ble.packets[1]))
        await fulfillment(of: [version], timeout: 2)
        XCTAssertEqual(PM5Wire.word16(ble.packets[2], at: 6), PM5Wire.Command.version)
        XCTAssertTrue(model.isResponsive)
        ble.onDisconnect?(nil)
        ble.completePending(.failure(PM5CommandSession.SessionError.disconnected))
    }

    func testStartupLoadDoesNotBlockMainActorAndShowsLoading() async throws {
        let root = directory!
        let entered = expectation(description: "Vault read started off-main")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let vault = PM5VaultStorage(tagLocation: {
            XCTAssertFalse(Thread.isMainThread)
            entered.fulfill()
            guard gate.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileReadUnknown) }
            return root.appendingPathComponent("tags.json")
        }, dumpLocation: { root.appendingPathComponent("dumps.json") })
        let model = PM5ViewModel(ble: FakeBLE(), wifi: FakeWiFi(), vault: vault)
        XCTAssertTrue(model.isVaultBusy)
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertTrue(Thread.isMainThread)
        XCTAssertTrue(model.isVaultBusy)
        gate.signal()
        await model.waitForVaultOperations()
        XCTAssertFalse(model.isVaultBusy)
        XCTAssertFalse(model.vaultNeedsRecovery)
    }

    func testQueuedImportsAndDeleteKeepAcceptedOrderAndDeleteCapturedID() async throws {
        let path = directory.appendingPathComponent("dumps.json")
        let first = SavedDump(name: "first", family: "Test", uid: "Test", bytes: Data([1]))
        let second = SavedDump(name: "second", family: "Test", uid: "Test", bytes: Data([2]))
        try JSONEncoder().encode([first, second]).write(to: path)
        let (model, _, _) = makeModel()
        await model.waitForVaultOperations()
        let inputA = directory.appendingPathComponent("a.bin")
        let inputB = directory.appendingPathComponent("b.bin")
        try Data([3]).write(to: inputA)
        try Data([4]).write(to: inputB)
        model.importDump(from: inputA)
        model.deleteDumps(at: IndexSet(integer: 0))
        model.importDump(from: inputB)
        XCTAssertTrue(model.isVaultBusy)
        await model.waitForVaultOperations()
        XCTAssertFalse(model.isVaultBusy)
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.savedDumps.map(\.name), ["b.bin", "a.bin", "second"])
        XCTAssertEqual(model.savedDumps.map(\.bytes), [Data([4]), Data([3]), Data([2])])
        XCTAssertEqual(try JSONDecoder().decode([SavedDump].self, from: Data(contentsOf: path)), model.savedDumps)
    }

    func testFirmwareImportIsQueuedAndDoesNotAllowOverlappingReplacement() async throws {
        let (model, _, _) = makeModel()
        await model.waitForVaultOperations()
        var bytes = Data(repeating: 0, count: 701)
        bytes[0] = 0xE9
        bytes[1] = 1
        bytes[12] = 0x0C
        bytes.replaceSubrange(32..<36, with: [0x32, 0x54, 0xCD, 0xAB])
        bytes.replaceSubrange(48..<53, with: Array("1.2.3".utf8))
        let file = directory.appendingPathComponent("valid.bin")
        try bytes.write(to: file)
        model.importFirmware(from: file)
        XCTAssertTrue(model.firmwareUpdate.isImporting)
        XCTAssertTrue(model.isVaultBusy)
        XCTAssertNil(model.firmwareUpdate.image)
        model.importFirmware(from: directory.appendingPathComponent("other.bin"))
        await model.waitForVaultOperations()
        XCTAssertFalse(model.firmwareUpdate.isImporting)
        XCTAssertFalse(model.isVaultBusy)
        XCTAssertEqual(model.firmwareUpdate.filename, "valid.bin")
        XCTAssertEqual(model.firmwareUpdate.image?.bytes, bytes)
        XCTAssertEqual(model.firmwareUpdate.image?.version, "1.2.3")
    }

    func testFailedFirmwareImportResetsMessageAndClearsImporting() async throws {
        let (model, _, _) = makeModel()
        await model.waitForVaultOperations()
        let file = directory.appendingPathComponent("too-short.bin")
        try Data(repeating: 0, count: 10).write(to: file)
        model.importFirmware(from: file)
        await model.waitForVaultOperations()
        XCTAssertFalse(model.firmwareUpdate.isImporting)
        XCTAssertNotNil(model.errorText)
        XCTAssertNil(model.firmwareUpdate.image)
        XCTAssertEqual(model.firmwareUpdate.message, PM5FirmwareUpdateState.selectImagePrompt)
    }

    private func pong(for packet: Data) -> Data {
        let payload = Data(packet.dropFirst(8).dropLast(2))
        return Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
            + [0, 0] + PM5Wire.le16(PM5Wire.Command.ping)) + payload
            + Data(PM5Wire.le16(PM5Wire.noResponseCRC))
    }

    func testDisconnectedCommandsDoNotSendTraffic() async {
        let (model, ble, wifi) = makeModel()
        await model.waitForVaultOperations()
        model.ping()
        XCTAssertEqual(ble.packets.count, 0)
        XCTAssertEqual(wifi.packets.count, 0)
        XCTAssertFalse(model.isBusy)
        XCTAssertNotNil(model.errorText)
    }

    func testCallbacksFromDeselectedTransportCannotConnectOrOverwriteState() async {
        let (model, ble, _) = makeModel()
        await model.waitForVaultOperations()
        model.selectTransport(.wifi)
        let status = model.connectionText
        ble.onReady?()
        ble.onDisconnect?("stale disconnect")
        ble.onStateChange?(.ready)
        XCTAssertFalse(model.isConnected)
        XCTAssertEqual(model.connectionText, status)
        XCTAssertNil(model.errorText)
    }

    func testDisconnectDuringHandshakeDoesNotRestoreOldSessionState() async {
        let (model, ble, _) = makeModel()
        await model.waitForVaultOperations()
        let sent = expectation(description: "Handshake ping sent")
        ble.didSend = { sent.fulfill() }
        ble.onReady?()
        await fulfillment(of: [sent], timeout: 2)
        XCTAssertTrue(model.isBusy)
        ble.onDisconnect?("link lost")
        ble.completePending(.failure(PM5CommandSession.SessionError.disconnected))
        await Task.yield()
        XCTAssertFalse(model.isConnected)
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(model.isResponsive)
        XCTAssertNil(model.capabilities)
        XCTAssertEqual(model.errorText, "link lost")
    }
}

@MainActor
private final class FakeBLE: PM5BLETransport {
    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)?
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    var packets: [Data] = []
    var didSend: (() -> Void)?
    private var pending: ((Result<Void, Error>) -> Void)?
    func scan() {}
    func stopScan() {}
    func connect(to id: UUID) {}
    func disconnect() { onDisconnect?(nil) }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        packets.append(data)
        pending = completion
        didSend?()
    }
    func takePending() -> ((Result<Void, Error>) -> Void)? {
        defer { pending = nil }
        return pending
    }
    func completePending(_ result: Result<Void, Error>) {
        takePending()?(result)
    }
}

@MainActor
private final class FakeWiFi: PM5WiFiTransporting {
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    var packets: [Data] = []
    func connect(to target: PM5NetworkTarget) {}
    func disconnect(notify: Bool) { if notify { onDisconnect?(nil) } }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        packets.append(data)
        completion(.success(()))
    }
}

private final class TestIOState: @unchecked Sendable {
    private let lock = NSLock()
    private var isUnavailable = false
    private var count = 0
    var unavailable: Bool {
        get { lock.withLock { isUnavailable } }
        set { lock.withLock { isUnavailable = newValue } }
    }
    var calls: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

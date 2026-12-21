import Foundation
import Combine
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5AsyncBackupTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    func testType2WaitsForDurableBackupWithoutBlockingMainActor() async throws {
        let entered = expectation(description: "Backup writer entered")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let (model, ble, path, original) = try await makeModel { data, url in
            entered.fulfill()
            XCTAssertFalse(Thread.isMainThread)
            guard gate.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileWriteUnknown) }
            try PM5SecureStorage.save(data, to: url)
        }
        let finished = expectation(description: "Write and verification finished")
        ble.didDropField = { finished.fulfill() }
        model.writeType2Page(page: 4, contents: "01020304")
        await fulfillment(of: [entered], timeout: 3)
        // This continuation runs on MainActor while the disk writer is paused.
        XCTAssertTrue(model.isBusy)
        XCTAssertEqual(ble.type2Writes, 0)
        XCTAssertEqual(model.savedDumps, [original])
        XCTAssertEqual(try diskDumps(path), [original])
        gate.signal()
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(ble.type2Writes, 1)
        XCTAssertNil(model.errorText)
        let backups = try diskDumps(path)
        XCTAssertEqual(backups.count, 2)
        XCTAssertEqual(backups.first?.bytes, Data(repeating: 9, count: 4))
        XCTAssertEqual(model.savedDumps, backups)
    }

    func testFailedType2BackupPreservesVaultAndDoesNotWriteTag() async throws {
        let (model, ble, path, original) = try await makeModel { _, _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        let finished = expectation(description: "Failed operation cleaned up")
        ble.didDropField = { finished.fulfill() }
        model.writeType2Page(page: 4, contents: "01020304")
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(ble.type2Writes, 0)
        XCTAssertEqual(model.savedDumps, [original])
        XCTAssertEqual(try diskDumps(path), [original])
        XCTAssertNotNil(model.errorText)
    }

    func testReconnectDuringBackupCannotWriteIntoReplacementSession() async throws {
        let entered = expectation(description: "Backup writer entered")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let (model, ble, _, _) = try await makeModel { data, url in
            entered.fulfill()
            XCTAssertFalse(Thread.isMainThread)
            guard gate.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileWriteUnknown) }
            try PM5SecureStorage.save(data, to: url)
        }
        model.writeType2Page(page: 4, contents: "01020304")
        await fulfillment(of: [entered], timeout: 3)
        ble.onDisconnect?(nil)
        let ready = expectation(description: "Replacement session ready")
        ble.didConfigure = { ready.fulfill() }
        ble.onReady?()
        await fulfillment(of: [ready], timeout: 3)
        let backupApplied = expectation(description: "Original backup continuation resumed")
        let observation = model.$savedDumps.dropFirst().sink { dumps in
            if dumps.count == 2 { backupApplied.fulfill() }
        }
        defer { observation.cancel() }
        gate.signal()
        await fulfillment(of: [backupApplied], timeout: 3)
        // Publishing the committed snapshot happens in the original device task.
        // Its cancellation check follows without suspension before MainActor can
        // resume this test and issue a command in the replacement session.
        let ping = expectation(description: "Replacement session remains usable")
        ble.didPing = { ping.fulfill() }
        model.ping()
        await fulfillment(of: [ping], timeout: 3)
        XCTAssertEqual(ble.type2Writes, 0)
        XCTAssertTrue(model.isConnected)
        XCTAssertTrue(model.canUseRF)
    }

    func testISO15693BackupCommitsBeforeWriteAndFailurePreventsWrite() async throws {
        let entered = expectation(description: "ISO15693 backup writer entered")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let (model, ble, path, _) = try await makeModel { data, url in
            entered.fulfill()
            XCTAssertFalse(Thread.isMainThread)
            guard gate.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileWriteUnknown) }
            try PM5SecureStorage.save(data, to: url)
        }
        let finished = expectation(description: "ISO15693 operation complete")
        ble.didDropField = { finished.fulfill() }
        model.writeTypeVBlock(block: 4, contents: "01020304")
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertEqual(ble.typeVWrites, 0)
        gate.signal()
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(ble.typeVWrites, 1)
        XCTAssertEqual(try diskDumps(path).first?.bytes, Data(repeating: 9, count: 4))
        XCTAssertNil(model.errorText)

        let (failed, failedBLE, failedPath, original) = try await makeModel { _, _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        let rejected = expectation(description: "ISO15693 failed backup cleaned up")
        failedBLE.didDropField = { rejected.fulfill() }
        failed.writeTypeVBlock(block: 4, contents: "01020304")
        await fulfillment(of: [rejected], timeout: 3)
        XCTAssertEqual(failedBLE.typeVWrites, 0)
        XCTAssertEqual(failed.savedDumps, [original])
        XCTAssertEqual(try diskDumps(failedPath), [original])
        XCTAssertNotNil(failed.errorText)
    }

    func testBackgroundDuringBackupNeverWritesTagAndFinishesOrderedCleanup() async throws {
        let entered = expectation(description: "Pre-write backup is persisting")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let (model, ble, path, _) = try await makeModel { data, url in
            entered.fulfill()
            guard gate.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileWriteUnknown) }
            try PM5SecureStorage.save(data, to: url)
        }
        model.writeType2Page(page: 4, contents: "01020304")
        await fulfillment(of: [entered], timeout: 2)
        model.appDidEnterBackground()
        XCTAssertTrue(model.isLifecycleTransitioning)
        XCTAssertEqual(ble.type2Writes, 0)
        gate.signal()
        await model.waitForBackgroundCleanup()
        XCTAssertEqual(ble.type2Writes, 0)
        XCTAssertEqual(try diskDumps(path).count, 2)
        XCTAssertFalse(model.isConnected)
        XCTAssertFalse(model.rfShutdownUnconfirmed)
        XCTAssertNil(model.errorText, "Intentional background cancellation should not present a failure alert")
    }

    func testType2BackupReplacesNDEFWithItsOwnEmptyInterpretation() async throws {
        let (model, ble, _, _) = try await makeModel()
        ble.type2Memory = ndefMemory("old")
        model.readType2Dump()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.ndefRecords.map(\.value), ["old"])
        model.writeType2Page(page: 4, contents: "01020304")
        await model.waitForDeviceOperation()
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.latestDump?.family, "Type 2 pre-write backup")
        XCTAssertTrue(model.ndefRecords.isEmpty, "A page backup is not the prior full tag's NDEF")
    }

    func testISO15693BackupClearsPreviousTagsNDEF() async throws {
        let (model, ble, _, _) = try await makeModel()
        ble.type2Memory = ndefMemory("old")
        model.readType2Dump()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.ndefRecords.map(\.value), ["old"])
        model.writeTypeVBlock(block: 0, contents: "01020304")
        await model.waitForDeviceOperation()
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.latestDump?.family, "ISO 15693 pre-write backup")
        XCTAssertTrue(model.ndefRecords.isEmpty)
    }

    func testEditingLatestCapturePreservesItsBytesAndDecodeAcrossReload() async throws {
        let (model, ble, path, _) = try await makeModel()
        ble.type2Memory = ndefMemory("inventory")
        model.readType2Dump()
        await model.waitForDeviceOperation()
        var edited = try XCTUnwrap(model.latestDump)
        edited.name = "Workshop"
        edited.collection = "Sample shelf"
        let committed = await model.updateVaultDump(edited)
        XCTAssertTrue(committed)
        XCTAssertEqual(model.latestDump, edited)
        XCTAssertEqual(model.latestDump?.bytes, ble.type2Memory)
        XCTAssertEqual(model.ndefRecords.map(\.value), ["inventory"])
        XCTAssertEqual(try diskDumps(path).first, edited)
    }

    func testFailedEditorSaveCannotPublishUncommittedChanges() async throws {
        let (model, _, path, original) = try await makeModel { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        var edited = original
        edited.name = "Uncommitted"
        let committed = await model.updateVaultDump(edited)
        XCTAssertFalse(committed)
        XCTAssertNotNil(model.errorText)
        XCTAssertEqual(model.savedDumps, [original])
        XCTAssertEqual(try diskDumps(path), [original])
    }

    func testCancellingRestoreWhileDecryptingDoesNotCommit() async throws {
        let (model, _, path, original) = try await makeModel()
        let started = expectation(description: "Restore started before file commit")
        var resume: CheckedContinuation<Void, Never>?
        let task = Task {
            await model.restoreVault { vault in
                await withCheckedContinuation { continuation in resume = continuation; started.fulfill() }
                return try await vault.addDump(SavedDump(name: "Partial", family: "Test", uid: "1", bytes: Data([1])))
            }
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        try XCTUnwrap(resume).resume()
        let committed = await task.value
        XCTAssertFalse(committed)
        XCTAssertFalse(model.isVaultBusy)
        XCTAssertEqual(model.savedDumps, [original])
        XCTAssertEqual(try diskDumps(path), [original])
    }

    func testFailedReadCommitRetainsCaptureAndNamesVaultError() async throws {
        let (model, ble, _, _) = try await makeModel { bytes, url in
            if try JSONDecoder().decode([SavedDump].self, from: bytes).count > 2 {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try PM5SecureStorage.save(bytes, to: url)
        }
        ble.type2Memory = ndefMemory("old")
        model.readType2Dump()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.ndefRecords.map(\.value), ["old"])
        ble.type2Memory = ndefMemory("new")
        model.readType2Dump()
        await model.waitForDeviceOperation()
        XCTAssertNotNil(model.errorText)
        // The capture stays in memory even though the vault did not persist it.
        XCTAssertEqual(model.ndefRecords.map(\.value), ["new"])
        XCTAssertEqual(model.latestDump?.bytes, ble.type2Memory)
        XCTAssertEqual(model.savedDumps.count, 2, "Only the saved artifacts remain in the vault")
    }

    func testVaultAtAggregateCapRetainsReadDumpWithVaultError() async throws {
        let tags = directory.appendingPathComponent("tags.json")
        let dumps = directory.appendingPathComponent("dumps.json")
        // Fill the vault to its 8 MiB aggregate dump budget.
        let full = (0..<8).map { SavedDump(name: "cap \($0)", family: "Test", uid: "cap", bytes: Data(repeating: 1, count: PM5ArchiveStore.maximumDumpBytes)) }
        try JSONEncoder().encode(full).write(to: dumps)
        let vault = PM5VaultStorage(tagLocation: { tags }, dumpLocation: { dumps })
        let ble = BackupBLE()
        let model = PM5ViewModel(ble: ble, wifi: BackupWiFi(), vault: vault)
        await model.waitForVaultOperations()
        let ready = expectation(description: "RF session configured")
        ble.didConfigure = { ready.fulfill() }
        ble.onReady?()
        await fulfillment(of: [ready], timeout: 3)
        await model.waitForDeviceOperation()
        ble.type2Memory = ndefMemory("capped")
        model.readType2Dump()
        await model.waitForDeviceOperation()
        // The capture stays in memory even though the vault refused to persist it.
        XCTAssertNotNil(model.errorText)
        XCTAssertEqual(model.latestDump?.bytes, ble.type2Memory)
        XCTAssertEqual(model.ndefRecords.map(\.value), ["capped"])
        XCTAssertEqual(model.savedDumps.count, 8, "The full vault must be unchanged")
    }

    private func ndefMemory(_ text: String) -> Data {
        // A 48-byte user area with one short Text record, language en.
        let payload = Data([2, 0x65, 0x6e]) + Data(text.utf8)
        let record = Data([0xd1, 1, UInt8(payload.count), 0x54]) + payload
        var memory = Data(repeating: 0, count: 64)
        memory.replaceSubrange(12..<16, with: [0xe1, 0x10, 6, 0])
        let tlv = Data([3, UInt8(record.count)]) + record + Data([0xfe])
        memory.replaceSubrange(16..<(16 + tlv.count), with: tlv)
        return memory
    }

    private func makeModel(writer: @escaping @Sendable (Data, URL) throws -> Void = {
        try PM5SecureStorage.save($0, to: $1)
    }) async throws
        -> (PM5ViewModel, BackupBLE, URL, SavedDump) {
        let tags = directory.appendingPathComponent("tags.json")
        let dumps = directory.appendingPathComponent("dumps.json")
        let original = SavedDump(name: "Existing", family: "Test", uid: "old", bytes: Data([0x55]))
        try JSONEncoder().encode([original]).write(to: dumps)
        let vault = PM5VaultStorage(tagLocation: { tags }, dumpLocation: { dumps }, writer: writer)
        let ble = BackupBLE()
        let model = PM5ViewModel(ble: ble, wifi: BackupWiFi(), vault: vault)
        await model.waitForVaultOperations()
        let ready = expectation(description: "RF session configured")
        ble.didConfigure = { ready.fulfill() }
        ble.onReady?()
        await fulfillment(of: [ready], timeout: 3)
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        return (model, ble, dumps, original)
    }

    private func diskDumps(_ url: URL) throws -> [SavedDump] {
        try JSONDecoder().decode([SavedDump].self, from: Data(contentsOf: url))
    }
}

@MainActor
private final class BackupBLE: PM5BLETransport {
    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)?
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    var didConfigure: (() -> Void)?
    var didDropField: (() -> Void)?
    var didPing: (() -> Void)?
    private(set) var type2Writes = 0
    private(set) var typeVWrites = 0
    private var written = false
    var type2Memory: Data?
    func scan() {}
    func stopScan() {}
    func connect(to id: UUID) {}
    func disconnect() { onDisconnect?(nil) }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        let command = PM5Wire.word16(data, at: 6)!
        let body = Data(data.dropFirst(8).dropLast(2))
        var payload = Data()
        switch command {
        case PM5Wire.Command.ping: payload = body
        case PM5Wire.Command.version:
            payload = Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(4)) + Data("test".utf8)
        case PM5Command.capabilities:
            payload = Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xff, 0xbf, 0x3c, 0xe0, 0x0f, 0, 0x20, 0])
        case PM5Command.hf15Command:
            let uid = Data([0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0xE0])
            switch body[4] {
            case 0x01: payload = Data([0, 1]) + uid
            case 0x2B: payload = Data([0, 4]) + uid + Data([15, 3])
            case 0x21:
                typeVWrites += 1
                written = true
                payload = Data([0])
            default: payload = Data([0]) + (written ? Data([1, 2, 3, 4]) : Data(repeating: 9, count: 4))
            }
            payload.append(contentsOf: PM5Wire.le16(PM5TypeV.crc(payload)))
        case PM5TypeA.reader:
            let frame = Data(body.dropFirst(16))
            if frame.isEmpty {
                var card = Data(repeating: 0, count: 19)
                card.replaceSubrange(0..<4, with: [0x04, 0x11, 0x22, 0x33])
                card[10] = 4
                payload = Data([19, 0, 1, 0]) + card
            } else if frame[0] == 0xA2 {
                type2Writes += 1
                written = true
                if type2Memory != nil {
                    let offset = Int(frame[1]) * 4
                    type2Memory?.replaceSubrange(offset..<(offset + 4), with: frame.dropFirst(2))
                }
                payload = Data([1, 0, 0, 0, 0x0A])
            } else {
                var bytes = Data(repeating: 9, count: 16)
                if let memory = type2Memory {
                    let offset = Int(frame[1]) * 4
                    bytes = memory.subdata(in: offset..<(offset + 16))
                } else if frame[1] == 0 { bytes[12] = 0xE1; bytes[13] = 0x10; bytes[14] = 6; bytes[15] = 0 }
                else if written { bytes.replaceSubrange(0..<4, with: [1, 2, 3, 4]) }
                bytes.append(contentsOf: PM5Wire.le16(PM5Wire.crcA(Array(bytes))))
                payload = Data([18, 0, 0, 0]) + bytes
            }
        default: break
        }
        let response = Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
            + [0, 0] + PM5Wire.le16(command)) + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC))
        Task { @MainActor in
            completion(.success(()))
            if command != PM5Command.hfDropField { self.onBytes?(response) }
            await Task.yield()
            if command == 0x011A { self.didConfigure?() }
            if command == PM5Command.hfDropField { self.didDropField?() }
            if command == PM5Wire.Command.ping { self.didPing?() }
        }
    }
}

@MainActor
private final class BackupWiFi: PM5WiFiTransporting {
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func connect(to target: PM5NetworkTarget) {}
    func disconnect(notify: Bool) { if notify { onDisconnect?(nil) } }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) { completion(.success(())) }
}

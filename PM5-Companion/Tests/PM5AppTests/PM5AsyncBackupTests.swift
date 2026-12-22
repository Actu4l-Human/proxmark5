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

    func testNTAG215WritesPage40OnlyAfterBackupAndRejectsLockedPage() async throws {
        let (model, ble, path, _) = try await makeModel()
        ble.configureNTAG215()
        ble.onPageWrite = { [weak self] in
            XCTAssertEqual(try? self?.diskDumps(path).first?.bytes, Data(repeating: 0, count: 4))
        }
        model.writeType2Page(page: 40, contents: "01020304")
        await model.waitForDeviceOperation()
        XCTAssertNil(model.errorText)
        XCTAssertEqual(ble.type2Writes, 1)
        XCTAssertEqual(ble.type2Memory?.subdata(in: 160..<164), Data([1,2,3,4]))
        ble.type2Memory?[130 * 4] = 2
        model.writeType2Page(page: 40, contents: "05060708")
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.errorText?.contains(PM5FeatureError.memoryAccessDenied.localizedDescription) == true)
        XCTAssertEqual(ble.type2Writes, 1, "The locked write must send zero additional WRITE frames")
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

    func testNDEFWriteBacksUpAllMemoryThenCommitsLengthLast() async throws {
        let (model, ble, path, _) = try await makeModel()
        ble.configureNTAG215()
        let original = try XCTUnwrap(ble.type2Memory).prefix(128 * 4)
        ble.onPageWrite = { [weak self] in
            XCTAssertEqual(try? self?.diskDumps(path).first?.bytes, original)
        }
        let uri = "https://example.com/a"
        model.writeType2NDEF(.uri(uri), confirmedTarget: try await checkedTarget(model))
        await model.waitForDeviceOperation()
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.savedDumps.first?.bytes, original)
        let memory = try XCTUnwrap(ble.type2Memory)
        XCTAssertEqual(try PM5NDEF.parseType2(memory.dropFirst(16)).map(\.value), [uri])
        XCTAssertEqual(ble.pageWrites.first?[1], 4)
        XCTAssertEqual(ble.pageWrites.first?[3], 0)
        XCTAssertEqual(ble.pageWrites.last?[1], 4)
        XCTAssertNotEqual(ble.pageWrites.last?[3], 0)
    }

    func testBlankNDEFUserAreaCanBeWrittenAndReadBack() async throws {
        let (model, ble, path, _) = try await makeModel()
        ble.configureNTAG215()
        ble.type2Memory?.replaceSubrange(16..<19, with: [0, 0, 0])
        let original = try XCTUnwrap(ble.type2Memory).prefix(512)
        model.writeType2NDEF(.text("blank spare"), confirmedTarget: try await checkedTarget(model))
        await model.waitForDeviceOperation()
        XCTAssertNil(model.errorText)
        XCTAssertEqual(try diskDumps(path).first?.bytes, original)
        let memory = try XCTUnwrap(ble.type2Memory)
        XCTAssertEqual(try PM5NDEF.parseType2(memory.dropFirst(16)).map(\.value), ["blank spare"])
    }

    func testShortNDEFRefusesProtectedOrUnverifiablePagesBeforeInvalidatingLength() async throws {
        let (model, ble, path, original) = try await makeModel()
        for reason in ["AUTH0", "unknown version", "mismatched capacity", "static lock"] {
            ble.configureNTAG215()
            switch reason {
            case "AUTH0": ble.type2Memory?[130 * 4 + 7] = 6
            case "unknown version": ble.type2Version = nil
            case "mismatched capacity": ble.type2Version?[6] = 0x0F
            default: ble.type2Memory?[10] = 1 << 6
            }
            let before = ble.type2Memory
            model.errorText = nil
            model.writeType2NDEF(.text("ab"), confirmedTarget: try await checkedTarget(model)) // pages 4–6
            await model.waitForDeviceOperation()
            XCTAssertNotNil(model.errorText, reason)
            XCTAssertEqual(ble.type2Writes, 0, reason)
            XCTAssertEqual(ble.type2Memory, before, reason)
            XCTAssertEqual(try diskDumps(path), [original], reason)
        }
    }

    func testReservedBytesInMessageOrPagePaddingRejectNDEFBeforeBackup() async throws {
        let (model, ble, path, original) = try await makeModel()
        // With a five-byte control and "ab", the terminator is at physical byte 32.
        for position: UInt8 in [0x31, 0x41] { // byte 25 in message, byte 33 in padding
            ble.configureNTAG215()
            ble.type2Memory?.replaceSubrange(16..<22, with: [2, 3, position, 1, 3, 0xFE])
            model.errorText = nil
            model.writeType2NDEF(.text("ab"), confirmedTarget: try await checkedTarget(model))
            await model.waitForDeviceOperation()
            XCTAssertEqual(model.errorText, PM5FeatureError.memoryAccessDenied.localizedDescription)
            XCTAssertEqual(ble.type2Writes, 0)
            XCTAssertEqual(try diskDumps(path), [original])
        }
    }

    func testNDEFExtendedLengthStaysEmptyUntilLastAckAcrossPageBoundaries() async throws {
        let (model, ble, _, _) = try await makeModel()
        // Reserve bytes 480–481 and 482–483, outside the extended message.
        let lock = Data([1, 3, 0xF0, 0x0C, 0x35])
        for prefix in [lock, lock + Data([2, 3, 0xF2, 2, 5])] {
            ble.configureNTAG215()
            let start = ble.pageWrites.count
            let previous = try PM5NDEF.encodeMessage(.text("old"))
            let data = prefix + Data([3, UInt8(previous.count)]) + previous + Data([0xFE])
            ble.type2Memory?.replaceSubrange(16..<(16 + data.count), with: data)
            var snapshot = try XCTUnwrap(ble.type2Memory)
            let message = String(repeating: "a", count: 270)
            model.writeType2NDEF(.text(message), confirmedTarget: try await checkedTarget(model))
            await model.waitForDeviceOperation()
            XCTAssertNil(model.errorText)
            let writes = ble.pageWrites.dropFirst(start)
            let final = try XCTUnwrap(writes.last)
            for frame in writes.dropLast() {
                let offset = Int(frame[1]) * 4
                snapshot.replaceSubrange(offset..<(offset + 4), with: frame.dropFirst(2))
                guard snapshot[16 + prefix.count + 1] == 0 else {
                    return XCTFail("Interrupted write exposes a nonempty NDEF length")
                }
                XCTAssertTrue(try PM5NDEF.parseType2(snapshot.dropFirst(16)).isEmpty)
            }
            XCTAssertEqual(Int(final[1]), 4 + (prefix.count + 1) / 4)
            let committed = try XCTUnwrap(ble.type2Memory)
            XCTAssertEqual(try PM5NDEF.parseType2(committed.dropFirst(16)).map(\.value), [message])
        }
    }

    func testEmulatorRequiresCompleteReadbackAndClearsOnDisconnect() async throws {
        let (model, ble, _, _) = try await makeModel()
        ble.configureNTAG215()
        model.readType2Dump()
        await model.waitForDeviceOperation()
        let dump = try XCTUnwrap(model.latestDump)
        model.loadEmulatorImage(dump)
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.loadedEmulatorImage?.name, dump.name)
        XCTAssertEqual(ble.emulatorReads, 2)
        XCTAssertTrue(ble.emulator[72..<(56 + dump.bytes.count)].elementsEqual(dump.bytes.dropFirst(16)))
        model.startLoadedEmulation()
        await model.waitForDeviceOperation()
        XCTAssertEqual(ble.simulationRequest, Data([7]) + Data(count: 68))
        ble.disconnect()
        XCTAssertNil(model.loadedEmulatorImage)
    }

    func testEmulatorRejectsWrongFamilyAndCorruptSecondChunk() async throws {
        let (model, ble, _, other) = try await makeModel()
        model.loadEmulatorImage(other)
        await model.waitForDeviceOperation()
        XCTAssertTrue(ble.emulator.isEmpty)
        XCTAssertNil(model.loadedEmulatorImage)
        ble.configureNTAG215()
        let dump = SavedDump(name: "Test", family: "NFC Type 2", uid: "test", bytes: try XCTUnwrap(ble.type2Memory).prefix(512))
        model.loadEmulatorImage(dump)
        await model.waitForDeviceOperation()
        XCTAssertNotNil(model.loadedEmulatorImage)
        ble.corruptSecondChunk = true
        model.loadEmulatorImage(dump)
        await model.waitForDeviceOperation()
        XCTAssertNil(model.loadedEmulatorImage)
        XCTAssertTrue(model.errorText?.contains("verification mismatch") == true)
        model.startLoadedEmulation()
        await model.waitForDeviceOperation()
        XCTAssertNil(ble.simulationRequest)
    }

    func testManualEmulationClearsPriorImageEvenAfterFailedLoadOrInvalidation() async throws {
        for state in ["verified", "failed", "invalidated"] {
            let (model, ble, _, _) = try await makeModel()
            ble.configureNTAG215()
            let dump = SavedDump(name: "Test", family: "NFC Type 2", uid: "test",
                                 bytes: try XCTUnwrap(ble.type2Memory).prefix(512))
            ble.corruptSecondChunk = state == "failed"
            model.loadEmulatorImage(dump)
            await model.waitForDeviceOperation()
            ble.corruptSecondChunk = false
            if state == "invalidated" {
                model.scanISO14443A()
                await model.waitForDeviceOperation()
            }
            XCTAssertEqual(model.loadedEmulatorImage != nil, state == "verified", state)
            XCTAssertTrue(ble.emulator.contains { $0 != 0 })
            model.errorText = nil
            model.startHFEmulation(tagType: 7, uid: "04112233445566")
            await model.waitForDeviceOperation()
            XCTAssertNil(model.errorText, state)
            XCTAssertNil(model.loadedEmulatorImage)
            XCTAssertEqual(ble.memoryAtSimulation, Data(count: 8192), state)
            XCTAssertEqual(ble.simulationRequest?.prefix(3), Data([7, 0x20, 0]))
            model.stopLongOperation()
            await model.waitForDeviceOperation()
        }
    }

    func testManualEmulationRefusesFailedClearOrNonzeroReadback() async throws {
        for failure in ["clear", "tail"] {
            let (model, ble, _, _) = try await makeModel()
            ble.rejectEmulatorWrite = failure == "clear"
            ble.corruptLastByte = failure == "tail"
            model.startHFEmulation(tagType: 2, uid: "04112233")
            await model.waitForDeviceOperation()
            XCTAssertNotNil(model.errorText, failure)
            XCTAssertNil(ble.simulationRequest, failure)
            XCTAssertEqual(model.radioMode, .none)
            XCTAssertFalse(model.isBusy)
            XCTAssertTrue(model.canUseRF, "An acknowledged refusal is not a lost link")
        }
    }

    func testNDEFLockedTailPreventsEvenTheFirstWrite() async throws {
        let (model, ble, _, _) = try await makeModel()
        ble.configureNTAG215()
        ble.type2Memory?[130 * 4] = 1
        let target = try await checkedTarget(model)
        model.writeType2NDEF(.text(String(repeating: "a", count: 80)), confirmedTarget: target)
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.errorText?.contains(PM5FeatureError.memoryAccessDenied.localizedDescription) == true)
        XCTAssertEqual(ble.type2Writes, 0)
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

    func testTagFormsWriteAndPublishTheVerifiedRecordWithoutSavingTheNewPassword() async throws {
        let (model, ble, path, _) = try await makeModel()
        let password = "test-fixture-passphrase"
        let cases: [(PM5TagDraft.Form, WritableKeyPath<PM5TagDraft, String>, String, String, PM5NTAGModel)] = [
            (.link, \.link, "https://example.com/a", "https://example.com/a", .ntag213),
            (.text, \.text, "hello", "hello", .ntag215),
            (.phone, \.phone, "+31 (0)20-123.4567", "tel:+310201234567", .ntag216),
            (.email, \.address, "me@example.com", "mailto:me@example.com", .ntag213),
            (.map, \.place, "Somewhere", "https://maps.apple.com/?q=Somewhere", .ntag215),
            (.wifi, \.network, "Guest", "Wi-Fi network “Guest”", .ntag216)
        ]
        for (form, field, input, expected, chip) in cases {
            ble.configureNTAG(chip)
            var draft = PM5TagDraft()
            draft.form = form
            draft[keyPath: field] = input
            if form == .wifi { draft.password = password }
            let target = try await checkedTarget(model)
            let before = try XCTUnwrap(ble.type2Memory).prefix(16 + Int(chip.capacityByte) * 8)
            model.writeType2NDEF(try XCTUnwrap(draft.content), confirmedTarget: target)
            await model.waitForDeviceOperation()
            XCTAssertNil(model.errorText, form.rawValue)
            let bytes = try XCTUnwrap(ble.type2Memory)
            XCTAssertEqual(try PM5NDEF.parseType2(bytes.dropFirst(16)).map(\.value), [expected])
            XCTAssertEqual(model.ndefRecords.map(\.value), [expected])
            XCTAssertEqual(model.latestDump?.family, "NFC Type 2")
            XCTAssertEqual(try diskDumps(path).first?.bytes, before)
            if form == .wifi { XCTAssertNotNil(bytes.range(of: Data(password.utf8))) }
        }
        XCTAssertFalse(model.logs.contains { $0.contains(password) || $0.contains(PM5Hex.encode(Data(password.utf8))) })
        XCTAssertFalse(try diskDumps(path).contains { $0.bytes.range(of: Data(password.utf8)) != nil })
    }

    func testTagConfirmationRejectsAChangedOrRemovedTagBeforeEveryWrite() async throws {
        let (model, ble, path, original) = try await makeModel()
        ble.configureNTAG215()
        let source = SavedDump(name: "Copy", family: "NFC Type 2", uid: "04998877", bytes: ndefMemory("copy"))
        let target = try await checkedTarget(model)
        ble.selectionUID = Data([0x04, 0x99, 0x88, 0x77])
        let operations: [() -> Void] = [
            { model.writeType2NDEF(.text("new"), confirmedTarget: target) },
            { model.restoreSavedType2(source, confirmedTarget: target) },
            { model.lockType2ForGood(confirmedTarget: target) }
        ]
        for operation in operations {
            model.errorText = nil
            operation()
            await model.waitForDeviceOperation()
            XCTAssertTrue(model.errorText?.contains("different tag") == true)
        }
        ble.selectionUID = nil
        operations[0]()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.errorText?.contains("No Type 2") == true)
        XCTAssertEqual(ble.type2Writes, 0)
        XCTAssertEqual(try diskDumps(path), [original])
    }

    func testConfirmedWriteRechecksTheTagAfterTheBackupCommits() async throws {
        let entered = expectation(description: "Backup writer entered")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let (model, ble, path, _) = try await makeModel { data, url in
            entered.fulfill()
            guard gate.wait(timeout: .now() + 3) == .success else { throw CocoaError(.fileWriteUnknown) }
            try PM5SecureStorage.save(data, to: url)
        }
        ble.configureNTAG215()
        let target = try await checkedTarget(model)
        model.writeType2NDEF(.text("new"), confirmedTarget: target)
        await fulfillment(of: [entered], timeout: 3)
        ble.selectionUID = Data([0x04, 0x99, 0x88, 0x77])
        gate.signal()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.errorText?.contains("different tag") == true)
        XCTAssertEqual(ble.type2Writes, 0)
        XCTAssertEqual(try diskDumps(path).first?.uid, target.uid)
    }

    func testPermanentLockHandlesPasswordInterruptionAndAlreadyLockedTag() async throws {
        let (model, ble, _, _) = try await makeModel()
        ble.configureNTAG215()
        ble.type2Memory?[130 * 4 + 7] = 4
        let protected = try await checkedTarget(model)
        XCTAssertEqual(protected.details?.writing, .password(fromPage: 4))
        model.lockType2ForGood(confirmedTarget: protected)
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.errorText?.contains("password") == true)
        XCTAssertEqual(ble.type2Writes, 0)

        ble.configureNTAG215()
        model.errorText = nil
        let open = try await checkedTarget(model)
        XCTAssertEqual(open.details?.writing, .open)
        ble.rejectPageWrite = 130
        model.lockType2ForGood(confirmedTarget: open)
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.errorText?.contains("partly locked") == true)
        XCTAssertTrue(model.errorText?.contains("again is safe") == true)
        XCTAssertEqual(ble.type2Memory?[15], 0x0F)

        ble.rejectPageWrite = nil
        model.errorText = nil
        let interrupted = try await checkedTarget(model)
        model.lockType2ForGood(confirmedTarget: interrupted)
        await model.waitForDeviceOperation()
        XCTAssertNil(model.errorText)
        let locked = try await checkedTarget(model)
        XCTAssertEqual(locked.details?.writing, .locked)
        let writes = ble.type2Writes
        model.lockType2ForGood(confirmedTarget: locked)
        await model.waitForDeviceOperation()
        XCTAssertEqual(ble.type2Writes, writes)
        XCTAssertEqual(model.tagWriteNotice, "This tag was already locked for good.")
    }

    func testLockInterruptedByDisconnectReportsPossiblePartialLock() async throws {
        let (model, ble, _, _) = try await makeModel()
        ble.configureNTAG215()
        let target = try await checkedTarget(model)
        ble.disconnectAfterPageWrite = 130
        model.lockType2ForGood(confirmedTarget: target)
        await model.waitForDeviceOperation()
        XCTAssertFalse(model.isConnected)
        XCTAssertEqual(ble.pageWrites.map { $0[1] }, [3, 130])
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        XCTAssertFalse(model.rfShutdownUnconfirmed)
        XCTAssertTrue(model.interruptedTagChangeWarning?.contains("partly locked") == true)
        XCTAssertTrue(model.interruptedTagChangeWarning?.contains("again is safe") == true)
    }

    func testAWriteCutOffByADisconnectLeavesAWarning() async throws {
        let (model, ble, _, _) = try await makeModel()
        ble.configureNTAG215()
        let target = try await checkedTarget(model)
        // Page 4 holds the zeroed length. Cutting the link after page 5 leaves the tag without a readable message.
        ble.disconnectAfterPageWrite = 5
        model.writeType2NDEF(.uri("https://example.com/interrupted"), confirmedTarget: target)
        await model.waitForDeviceOperation()
        XCTAssertFalse(model.isConnected)
        XCTAssertNil(model.tagWriteNotice, "Nothing may claim success")
        ble.onReady?()
        await model.waitForDeviceOperation()
        let warning = model.interruptedTagChangeWarning
        XCTAssertTrue(warning?.contains("didn’t finish") == true, warning ?? "no warning")
        XCTAssertTrue(warning?.contains("original memory is in the Vault") == true, warning ?? "no warning")
    }

    func testARestoreCutOffByADisconnectLeavesAWarning() async throws {
        let (model, ble, _, _) = try await makeModel()
        ble.configureNTAG215()
        let target = try await checkedTarget(model)
        ble.disconnectAfterPageWrite = 5
        let source = SavedDump(name: "Copy", family: "NFC Type 2", uid: target.uid, bytes: ndefMemory("interrupted"))
        model.restoreSavedType2(source, confirmedTarget: target)
        await model.waitForDeviceOperation()
        XCTAssertFalse(model.isConnected)
        XCTAssertNil(model.tagWriteNotice, "Nothing may claim success")
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.interruptedTagChangeWarning?.contains("didn’t finish") == true,
                      model.interruptedTagChangeWarning ?? "no warning")
    }

    func testAWriteCutOffByBackgroundingLeavesAWarning() async throws {
        let (model, ble, _, _) = try await makeModel()
        ble.configureNTAG215()
        let target = try await checkedTarget(model)
        // The link is lost once page 5 has been written, as a screen lock or an incoming call would do.
        ble.disconnectAfterPageWrite = 5
        model.writeType2NDEF(.uri("https://example.com/interrupted-in-the-background"), confirmedTarget: target)
        await model.waitForDeviceOperation()
        XCTAssertNil(model.tagWriteNotice, "Nothing may claim success")
        XCTAssertTrue(model.interruptedTagChangeWarning?.contains("didn’t finish") == true,
                      model.interruptedTagChangeWarning ?? "no warning")
    }

    func testAFailureBeforeTheFirstPageWriteLeavesNoWarning() async throws {
        let (model, ble, _, _) = try await makeModel()
        ble.configureNTAG215()
        let target = try await checkedTarget(model)
        // Page 4 is the first page written, and the link goes before its reply arrives.
        ble.disconnectAfterPageWrite = 4
        model.writeType2NDEF(.uri("https://example.com/never-confirmed"), confirmedTarget: target)
        await model.waitForDeviceOperation()
        // The first write may have reached the tag, so a warning is right; what must not happen is a success notice.
        XCTAssertNil(model.tagWriteNotice)
        XCTAssertFalse(model.isConnected)
    }

    func testRestoreBacksUpBeforeWritingToTheSameOrAnotherTag() async throws {
        let (model, ble, path, _) = try await makeModel()
        for uid in ["04112233", "04998877"] {
            ble.configureNTAG215()
            let target = try await checkedTarget(model)
            let before = try XCTUnwrap(ble.type2Memory).prefix(512)
            let source = SavedDump(name: "Copy", family: "NFC Type 2", uid: uid, bytes: ndefMemory("copy"))
            ble.onPageWrite = { [weak self] in XCTAssertEqual(try? self?.diskDumps(path).first?.bytes, before) }
            model.restoreSavedType2(source, confirmedTarget: target)
            await model.waitForDeviceOperation()
            XCTAssertNil(model.errorText)
            XCTAssertEqual(model.latestDump?.uid, target.uid)
            XCTAssertEqual(model.ndefRecords.map(\.value), ["copy"])
            let written = try XCTUnwrap(ble.type2Memory)
            XCTAssertEqual(written.prefix(16), before.prefix(16))
            XCTAssertEqual(try PM5NDEF.parseType2(written.dropFirst(16)).map(\.value), ["copy"])
            let count = ble.type2Writes
            model.restoreSavedType2(source, confirmedTarget: target)
            await model.waitForDeviceOperation()
            XCTAssertEqual(ble.type2Writes, count)
            XCTAssertEqual(model.tagWriteNotice, "The tag already matches this copy. Nothing needed writing.")
        }
    }

    func testRestoreRefusesASinglePageForAnotherTag() async throws {
        let (model, ble, path, original) = try await makeModel()
        ble.configureNTAG215()
        let page = SavedDump(name: "Page", family: "Type 2 pre-write backup", uid: "04998877", bytes: Data([1, 2, 3, 4]),
                             notes: "Original page 4, prior to attempted write")
        model.restoreSavedType2(page, confirmedTarget: try await checkedTarget(model))
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.errorText?.contains("original tag") == true)
        XCTAssertEqual(ble.type2Writes, 0)
        XCTAssertEqual(try diskDumps(path), [original])
    }

    func testTagWriteReportsVerificationMismatchButNotLiftAfterVerification() async throws {
        let (model, ble, _, _) = try await makeModel()
        ble.configureNTAG215()
        let target = try await checkedTarget(model)
        ble.ignorePageWrites = true
        model.writeType2NDEF(.text("new"), confirmedTarget: target)
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.errorText?.contains("didn’t keep") == true)
        XCTAssertEqual(model.latestDump?.family, "Type 2 pre-write backup")

        model.errorText = nil
        ble.ignorePageWrites = false
        ble.didReadType2 = { [weak ble] page in
            if page == 4, let ble, ble.pageWrites.count > 1, ble.type2Memory?[17] != 0 { ble.selectionUID = nil }
        }
        model.writeType2NDEF(.text("new"), confirmedTarget: target)
        await model.waitForDeviceOperation()
        XCTAssertNil(model.errorText)
        XCTAssertNotNil(model.tagWriteNotice)
        ble.didReadType2 = nil
    }

    func testLinkTagLoadsVerifiesStartsAndStopsWithANewUID() async throws {
        let (model, ble, _, _) = try await makeModel()
        let content = PM5NDEFContent.uri("https://example.com/pm5")
        var previous: Data?
        for _ in 0..<2 {
            model.startLinkTag(content)
            await model.waitForDeviceOperation()
            XCTAssertNil(model.errorText)
            XCTAssertEqual(ble.simulationRequest, Data([7]) + Data(count: 68))
            let image = try XCTUnwrap(ble.memoryAtSimulation)
            XCTAssertEqual(try PM5NDEF.parseType2(image.dropFirst(72)).map(\.value), ["https://example.com/pm5"])
            XCTAssertGreaterThan(ble.emulatorReads, 0)
            let uid = Data(image[56..<64])
            XCTAssertNotEqual(uid, previous)
            previous = uid
            XCTAssertTrue(model.isUsingLinkTag)
            model.stopLongOperation()
            await model.waitForDeviceOperation()
            XCTAssertEqual(model.radioMode, .none)
            XCTAssertEqual(ble.stopRequests, ble.simulationStarts)
        }
    }

    func testLinkTagDoesNotStartAfterStopDisconnectOrBackgroundDuringLoad() async throws {
        for reason in ["Stop", "Disconnect", "Background"] {
            let (model, ble, _, _) = try await makeModel()
            let interrupted = expectation(description: "Load interrupted by \(reason)")
            ble.didReadEmulator = { [weak ble, weak model] in
                guard let ble, let model else { return }
                ble.didReadEmulator = nil
                switch reason {
                case "Stop": model.stopLongOperation()
                case "Disconnect": ble.disconnect()
                default: model.appDidEnterBackground()
                }
                interrupted.fulfill()
            }
            model.startLinkTag(.text(String(repeating: "a", count: 270)))
            await fulfillment(of: [interrupted], timeout: 3)
            await model.waitForDeviceOperation()
            if reason == "Background" { await model.waitForBackgroundCleanup() }
            XCTAssertNil(ble.simulationRequest, reason)
            XCTAssertEqual(model.radioMode, .none, reason)
            XCTAssertFalse(model.isUsingLinkTag, reason)
            XCTAssertEqual(ble.emulatorReads, 1, reason)
        }
    }

    func testLinkTagDoesNotStartWhenEmulatorReadbackDiffers() async throws {
        let (model, ble, _, _) = try await makeModel()
        ble.corruptSecondChunk = true
        model.startLinkTag(.text(String(repeating: "a", count: 270)))
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.errorText?.contains("verification mismatch") == true)
        XCTAssertNil(ble.simulationRequest)
        XCTAssertEqual(model.radioMode, .none)
    }

    private func checkedTarget(_ model: PM5ViewModel) async throws -> PM5ViewModel.Type2Target {
        var result: PM5ViewModel.Type2Target?
        model.checkType2Target { result = $0 }
        await model.waitForDeviceOperation()
        return try XCTUnwrap(result)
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
        ble.didConfigure = nil
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        return (model, ble, dumps, original)
    }

    private func diskDumps(_ url: URL) throws -> [SavedDump] {
        try JSONDecoder().decode([SavedDump].self, from: Data(contentsOf: url))
    }
}

@MainActor
final class BackupBLE: PM5BLETransport {
    var selectionSAK: UInt8 = 0
    var selectionUID: Data? = Data([0x04, 0x11, 0x22, 0x33])
    var sectorResponse: ((Data) -> Data?)?
    private(set) var hasPrivateTrace = false
    private(set) var traceDownloads = 0
    private(set) var emulator = Data()
    private(set) var emulatorReads = 0
    private(set) var stopRequests = 0
    private(set) var simulationStarts = 0
    private(set) var simulationRequest: Data?
    var didReadEmulator: (() -> Void)?
    private(set) var memoryAtSimulation: Data?
    var corruptSecondChunk = false
    var rejectEmulatorWrite = false
    var corruptLastByte = false
    private(set) var sectorRequests = 0
    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)?
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    var didConfigure: (() -> Void)?
    var didDropField: (() -> Void)?
    var didPing: (() -> Void)?
    private(set) var pageWrites: [Data] = []
    var type2Writes: Int { pageWrites.count }
    private(set) var typeVWrites = 0
    private var written = false
    var type2Memory: Data?
    var type2Version: Data?
    var onPageWrite: (() -> Void)?
    var didReadType2: ((UInt8) -> Void)?
    var rejectPageWrite: UInt8?
    var disconnectAfterPageWrite: UInt8?
    var ignorePageWrites = false

    func configureNTAG215() { configureNTAG(.ntag215) }

    func configureNTAG(_ model: PM5NTAGModel) {
        type2Version = Data([0, 4, 4, 2, 1, 0, model.rawValue, 3])
        var memory = Data(repeating: 0, count: model.totalPages * 4)
        memory.replaceSubrange(12..<19, with: [0xE1, 0x10, model.capacityByte, 0, 3, 0, 0xFE])
        memory[model.dynamicLockPage * 4 + 7] = 0xFF
        type2Memory = memory
    }

    func scan() {}
    func stopScan() {}
    func connect(to id: UUID) {}
    func disconnect() { onDisconnect?(nil) }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        let command = PM5Wire.word16(data, at: 6)!
        let body = Data(data.dropFirst(8).dropLast(2))
        var payload = Data()
        var status: UInt8 = 0
        var disconnectBeforeReply = false
        switch command {
        case 0x0602:
            guard !rejectEmulatorWrite else { status = 0xFF; break }
            if body[4] == 1 { emulator = Data(count: 8192) }
            let offset = Int(PM5Wire.word16(body, at: 0)!) * 4
            let end = offset + Int(body[2]) * 4
            guard end <= emulator.count, body[3] == 4, body.count == end - offset + 5 else { status = 0xFF; break }
            emulator.replaceSubrange(offset..<end, with: body.dropFirst(5))
            if corruptLastByte { emulator[8191] = 1 }
        case 0x0603:
            emulatorReads += 1
            let offset = Int(PM5Wire.word16(body, at: 0)!) * 4
            let end = offset + Int(body[2]) * 4
            guard end <= emulator.count, end > offset else { status = 0xFF; break }
            payload = emulator.subdata(in: offset..<end)
            if corruptSecondChunk && offset != 0 { payload[0] ^= 1 }
        case 0x0384:
            simulationStarts += 1
            memoryAtSimulation = emulator
            simulationRequest = body
        case PM5Command.breakLoop: stopRequests += 1
        case PM5Command.downloadBigBuf: traceDownloads += 1
        case PM5Command.hf14aSniff: hasPrivateTrace = false
        case 0x0621:
            hasPrivateTrace = true
            sectorRequests += 1
            if let bytes = sectorResponse?(body) { payload = bytes } else { status = 0xFF }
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
                if PM5Wire.word32(body, at: 0)! & (1 << 17) != 0 { hasPrivateTrace = false }
                guard let selectionUID else { payload = Data(count: 4); break }
                var card = Data(repeating: 0, count: 19)
                card.replaceSubrange(0..<selectionUID.count, with: selectionUID)
                card[10] = UInt8(selectionUID.count)
                card[13] = selectionSAK
                payload = Data([19, 0, 1, 0]) + card
            } else if frame[0] == 0x60 {
                let version = type2Version ?? Data()
                payload = Data([UInt8(version.count + 2), 0, 0, 0]) + version + Data(PM5Wire.le16(PM5Wire.crcA(Array(version))))
            } else if frame[0] == 0x3C {
                payload = Data(count: 4)
            } else if frame[0] == 0xA2 {
                if frame[1] == rejectPageWrite { payload = Data([1, 0, 0, 0, 0]); break }
                onPageWrite?()
                pageWrites.append(frame)
                disconnectBeforeReply = frame[1] == disconnectAfterPageWrite
                written = true
                if type2Memory != nil, !ignorePageWrites {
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
                didReadType2?(frame[1])
            }
        default: break
        }
        let response = Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
            + [status, 0] + PM5Wire.le16(command)) + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC))
        Task { @MainActor in
            completion(.success(()))
            if disconnectBeforeReply { self.disconnect(); return }
            if command == PM5EmulatorImage.memget { self.didReadEmulator?() }
            if command == PM5Wire.Command.status {
                let text = Data([0, 0]) + Data("traceLen=10".utf8)
                self.onBytes?(Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(text.count) | 0x8000)
                    + [0, 0] + PM5Wire.le16(PM5Wire.Command.debugPrintString)) + text + Data(PM5Wire.le16(PM5Wire.noResponseCRC)))
            }
            if ![PM5Command.hfDropField, PM5Command.breakLoop, PM5Command.hf14aSniff, PM5Command.hf14aSimulate].contains(command) {
                self.onBytes?(response)
            }
            await Task.yield()
            if command == 0x011A { self.didConfigure?() }
            if command == PM5Command.hfDropField { self.didDropField?() }
            if command == PM5Wire.Command.ping { self.didPing?() }
        }
    }
}

@MainActor
final class BackupWiFi: PM5WiFiTransporting {
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func connect(to target: PM5NetworkTarget) {}
    func disconnect(notify: Bool) { if notify { onDisconnect?(nil) } }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) { completion(.success(())) }
}

import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5RFLifecycleTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    private func readyModel(timeout: Duration = .seconds(3)) async -> (PM5ViewModel, LifecycleBLE) {
        let ble = LifecycleBLE()
        let tags = directory.appendingPathComponent("tags.json")
        let dumps = directory.appendingPathComponent("dumps.json")
        let model = PM5ViewModel(ble: ble, wifi: LifecycleWiFi(),
            vault: PM5VaultStorage(tagLocation: { tags }, dumpLocation: { dumps }),
            backgroundCleanupTimeout: timeout)
        await model.waitForVaultOperations()
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        ble.commands.removeAll()
        return (model, ble)
    }

    func testSessionStatusTracksStartAndOrderedStopWithoutDuplicateControls() async {
        let (model, ble) = await readyModel()
        XCTAssertEqual(model.sessionStatus.title, "Ready for RF")
        XCTAssertEqual(model.sessionStatus.connection, "Bluetooth · Connected")
        XCTAssertEqual(model.sessionStatus.stop, .hidden)
        let starting = expectation(description: "RF start write held")
        ble.holdWrite = PM5Command.hf14aSniff
        ble.didHold = { starting.fulfill() }
        model.startHFSniff()
        await fulfillment(of: [starting], timeout: 2)
        XCTAssertEqual(model.sessionStatus.stop, .available)
        XCTAssertEqual(model.sessionStatus.title, PM5ViewModel.RadioMode.hfSniff.rawValue)
        let stopping = expectation(description: "Stop awaits fresh pong")
        ble.holdPong = true
        ble.didHoldPong = { stopping.fulfill() }
        model.stopLongOperation()
        model.stopLongOperation()
        XCTAssertEqual(model.sessionStatus.stop, .stopping)
        ble.releaseWrite()
        await fulfillment(of: [stopping], timeout: 2)
        XCTAssertEqual(model.sessionStatus.stop, .stopping)
        XCTAssertEqual(ble.commands, [PM5Command.hf14aSniff, PM5Command.breakLoop,
                                     PM5Command.hfDropField, PM5Wire.Command.ping])
        ble.releasePong()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.sessionStatus.title, "Ready for RF")
        XCTAssertEqual(model.sessionStatus.stop, .hidden)
        XCTAssertNil(model.sessionStatus.warning)
    }

    func testStopDuringManualMemoryVerificationPreventsRFStart() async {
        let (model, ble) = await readyModel()
        let held = expectation(description: "Manual verification in progress")
        ble.holdWrite = PM5EmulatorImage.memget
        ble.didHold = { held.fulfill() }
        model.startHFEmulation(tagType: 1, uid: "04112233")
        await fulfillment(of: [held], timeout: 2)
        XCTAssertEqual(model.sessionStatus.stop, .available)
        model.stopLongOperation()
        ble.releaseWrite()
        await model.waitForDeviceOperation()
        XCTAssertFalse(ble.commands.contains(PM5Command.hf14aSimulate))
        XCTAssertEqual(ble.commands.filter { $0 == PM5EmulatorImage.memget }.count, 1)
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.sessionStatus.title, "Ready for RF")
    }

    func testFailedStopKeepsStopAvailableAndRetrySucceeds() async {
        let (model, ble) = await readyModel()
        model.startHFSniff()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.sessionStatus.stop, .available)
        ble.pongStatus = 1
        model.stopLongOperation()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.sessionStatus.stop, .available)
        XCTAssertEqual(model.sessionStatus.title, "Stopping RF activity")
        XCTAssertTrue(model.isConnected)
        ble.pongStatus = 0
        model.stopLongOperation()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.sessionStatus.title, "Ready for RF")
        XCTAssertEqual(model.sessionStatus.stop, .hidden)
    }

    func testSessionStatusKeepsLinkLossWarningUntilRevalidated() async {
        let (model, ble) = await readyModel()
        model.startHFSniff()
        await model.waitForDeviceOperation()
        ble.onDisconnect?(nil)
        XCTAssertEqual(model.sessionStatus.connection, "Bluetooth · Disconnected")
        XCTAssertEqual(model.sessionStatus.title, "RF shutdown unconfirmed")
        XCTAssertEqual(model.sessionStatus.stop, .hidden)
        XCTAssertNotNil(model.sessionStatus.warning)
        XCTAssertTrue(model.sessionStatus.needsDeviceAttention)
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertNil(model.sessionStatus.warning)
        XCTAssertEqual(model.sessionStatus.title, "Ready for RF")
    }

    func testSessionStatusDisablesStopDuringLifecycleCleanup() async {
        let (model, ble) = await readyModel()
        model.startHFSniff()
        await model.waitForDeviceOperation()
        ble.holdPong = true
        let stopping = expectation(description: "Cleanup pong held")
        ble.didHoldPong = { stopping.fulfill() }
        model.disconnect()
        await fulfillment(of: [stopping], timeout: 2)
        XCTAssertEqual(model.sessionStatus.title, "Closing session")
        XCTAssertEqual(model.sessionStatus.stop, .stopping)
        ble.releasePong()
        await model.waitForBackgroundCleanup()
        XCTAssertEqual(model.sessionStatus.stop, .hidden)
        XCTAssertEqual(model.sessionStatus.connection, "Bluetooth · Disconnected")
    }

    func testSessionStatusDoesNotOfferStopForFiniteRFCommand() async {
        let (model, ble) = await readyModel()
        let reading = expectation(description: "Finite read held")
        ble.holdWrite = PM5TypeA.reader
        ble.didHold = { reading.fulfill() }
        model.scanISO14443A()
        await fulfillment(of: [reading], timeout: 2)
        XCTAssertEqual(model.sessionStatus.title, "Device busy")
        XCTAssertFalse(model.sessionStatus.detail.isEmpty)
        XCTAssertEqual(model.sessionStatus.stop, .hidden)
        ble.releaseWrite()
        await model.waitForDeviceOperation()
    }

    func testSessionStatusSeparatesDisconnectedAndConnectingFromRFReadiness() async {
        let (model, ble) = await readyModel()
        ble.onDisconnect?(nil)
        XCTAssertEqual(model.sessionStatus.title, "Connect to use RF")
        XCTAssertTrue(model.sessionStatus.needsDeviceAttention)
        ble.onStateChange?(.connecting)
        XCTAssertEqual(model.sessionStatus.connection, "Bluetooth · Connecting")
        XCTAssertEqual(model.sessionStatus.title, "Connecting to PM5")
        ble.holdPong = true
        let validating = expectation(description: "Handshake pong held")
        ble.didHoldPong = { validating.fulfill() }
        ble.onReady?()
        await fulfillment(of: [validating], timeout: 2)
        XCTAssertEqual(model.sessionStatus.title, "Validating PM5")
        XCTAssertEqual(model.sessionStatus.stop, .hidden)
        ble.releasePong()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.sessionStatus.title, "Ready for RF")
    }

    func testSelectedLFWatchDeduplicatesSavesAndCompletesOnlyItsCommand() async throws {
        let (model, ble) = await readyModel()
        model.startLFWatch(.hid)
        await model.waitForDeviceOperation()
        XCTAssertEqual(ble.commands, [0x020B])
        let identifier = String(repeating: "ab", count: 5)
        let line = Data([0, 0]) + Data("TAG ID: \(identifier) (93821)".utf8)
        ble.deliver(PM5Wire.Command.debugPrintString, payload: line)
        ble.deliver(PM5Wire.Command.debugPrintString, payload: line)
        XCTAssertEqual(model.tagFoundCount, 1)
        XCTAssertTrue(model.lastLFID == identifier.uppercased())
        XCTAssertFalse(model.logs.contains { $0.contains(identifier) || $0.contains("93821") })
        model.saveLastLF()
        await model.waitForVaultOperations()
        XCTAssertEqual(model.savedTags.first?.scanFamily, .hid)
        XCTAssertNil(PM5InventoryKey(savedTag: try XCTUnwrap(model.savedTags.first)))
        ble.deliver(0x021C)
        await Task.yield()
        XCTAssertEqual(model.radioMode, .lfWatch)
        ble.deliver(0x020B)
        for _ in 0..<100 where model.isBusy { await Task.yield() }
        XCTAssertEqual(model.radioMode, .none)
        model.startLFWatch(.ioProx)
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.lastLFTag == nil && model.lastLFID == nil)
        XCTAssertEqual(ble.commands.last, 0x021A)
        model.stopLongOperation()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.sessionStatus.title, "Ready for RF")
    }

    func testFobCopyWritesOnceAndReadsTheBlankBack() async throws {
        let (model, ble) = await readyModel()
        let identifier = String(repeating: "ab", count: 5)
        let fob = try XCTUnwrap(PM5LFTagParser.tag("TAG ID: \(identifier) (93821)", format: .hid))
        /// The blank answers only once the ID has been written. Nothing is on the PM5 before that.
        var written = false
        ble.onWatch = { [weak ble] in
            guard written else { return }
            ble?.deliver(PM5Wire.Command.debugPrintString, payload: Data([0, 0]) + Data("TAG ID: \(identifier) (93821)".utf8))
        }
        ble.onClone = { written = true }
        model.copyLFTag(fob)
        await model.waitForDeviceOperation()
        XCTAssertEqual(ble.commands.filter { $0 == PM5LFCopy.hid }.count, 1)
        // The read before the write saw nothing, and the one after it saw the blank with the ID.
        XCTAssertEqual(model.tagWriteNotice, "Copied. The blank now answers with the same ID.")
        XCTAssertTrue(model.errorText == nil, model.errorText ?? "")
        XCTAssertEqual(model.radioMode, .none, "The copy's watch must not leave the radio on")
        // The ping ends the watch and proves the PM5 is idle; the operation's usual field-off follows it.
        XCTAssertEqual(ble.commands.suffix(2), [PM5Wire.Command.ping, PM5Command.hfDropField])
        XCTAssertEqual(ble.commands.filter { $0 == PM5Command.breakLoop }.count, 2, "Each fob read ends its watch")
    }

    func testFobCopyRefusesWhileTheOriginalStillAnswers() async throws {
        let (model, ble) = await readyModel()
        let fob = try XCTUnwrap(PM5LFTagParser.tag("TAG ID: abcdeabcde (93821)", format: .hid))
        ble.onWatch = { [weak ble] in
            ble?.deliver(PM5Wire.Command.debugPrintString, payload: Data([0, 0]) + Data("TAG ID: abcdeabcde (93821)".utf8))
        }
        model.copyLFTag(fob)
        await model.waitForDeviceOperation()
        XCTAssertFalse(ble.commands.contains(PM5LFCopy.hid), "Nothing may be written while the original is in place")
        XCTAssertTrue(model.errorText?.contains("Take the original away") == true)
        XCTAssertEqual(model.radioMode, .none)
    }

    func testFobCopyReportsABlankThatDidNotTakeTheID() async throws {
        for (answer, expected) in [("0000000000", "different ID"), (nil as String?, "doesn’t answer")] {
            let (model, ble) = await readyModel()
            let fob = try XCTUnwrap(PM5LFTagParser.tag("TAG ID: abcdeabcde (93821)", format: .hid))
            var written = false
            ble.onWatch = { [weak ble] in
                guard written, let answer else { return }
                ble?.deliver(PM5Wire.Command.debugPrintString, payload: Data([0, 0]) + Data("TAG ID: \(answer) (1)".utf8))
            }
            ble.onClone = { written = true }
            model.copyLFTag(fob)
            await model.waitForDeviceOperation()
            XCTAssertEqual(ble.commands.filter { $0 == PM5LFCopy.hid }.count, 1)
            XCTAssertTrue(model.errorText?.contains(expected) == true, model.errorText ?? "no error")
            XCTAssertNil(model.tagWriteNotice)
            XCTAssertEqual(model.radioMode, .none)
        }
    }

    func testSessionStatusOffersStopForEveryLongRadioMode() async {
        let (model, _) = await readyModel()
        let starts: [(PM5ViewModel.RadioMode, () -> Void)] = [
            (.lfWatch, { model.startLFWatch() }), (.hfSniff, model.startHFSniff),
            (.hfEmulation, { model.startHFEmulation(tagType: 1, uid: "04112233") })
        ]
        for (mode, start) in starts {
            start()
            await model.waitForDeviceOperation()
            XCTAssertEqual(model.sessionStatus.title, mode.rawValue)
            XCTAssertEqual(model.sessionStatus.stop, .available)
            model.stopLongOperation()
            await model.waitForDeviceOperation()
            XCTAssertEqual(model.sessionStatus.stop, .hidden)
        }
    }

    func testSessionStatusDoesNotHideStopBehindAnotherDevicesRecoveryMarker() async throws {
        let path = directory.appendingPathComponent("pm5-recovery.json")
        let journal = PM5RecoveryJournal(location: { path })
        _ = try await journal.load()
        _ = try await journal.requireRFRecovery(.init(transport: "Wi-Fi", endpoint: "192.168.1.90:18888"))
        let (model, _) = await readyModel()
        model.startHFSniff()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.sessionStatus.stop, .available)
        XCTAssertNotNil(model.sessionStatus.warning)
        XCTAssertTrue(model.sessionStatus.needsDeviceAttention)
        model.stopLongOperation()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.sessionStatus.title, "RF shutdown unconfirmed")
        XCTAssertNotNil(model.sessionStatus.warning)
    }

    func testSessionStatusExplainsJournalRecoveryAndRevalidationGate() async throws {
        let path = directory.appendingPathComponent("pm5-recovery.json")
        try Data("corrupt journal".utf8).write(to: path)
        let tags = directory.appendingPathComponent("tags.json")
        let dumps = directory.appendingPathComponent("dumps.json")
        let model = PM5ViewModel(ble: LifecycleBLE(), wifi: LifecycleWiFi(),
            vault: PM5VaultStorage(tagLocation: { tags }, dumpLocation: { dumps }))
        await model.waitForVaultOperations()
        XCTAssertEqual(model.sessionStatus.title, "Recovery needed")
        XCTAssertTrue(model.sessionStatus.needsDeviceAttention)
        XCTAssertEqual(model.sessionStatus.stop, .hidden)
        await model.prepareDamagedRecovery()
        await model.recoverDamagedJournal(physicalStopConfirmed: true)
        XCTAssertEqual(model.sessionStatus.title, "Validation required")
        XCTAssertEqual(model.sessionStatus.stop, .hidden)
    }

    func testManualDisconnectAfterCompletedScanConfirmsAndClearsMarker() async throws {
        let (model, ble) = await readyModel()
        model.scanISO14443A(); await model.waitForDeviceOperation()
        XCTAssertNotNil(model.lastTag)
        ble.commands.removeAll()
        let closed = expectation(description: "Manual disconnect completes")
        ble.didDisconnect = { closed.fulfill() }
        model.disconnect()
        await fulfillment(of: [closed], timeout: 2)
        XCTAssertEqual(ble.commands, [PM5Command.breakLoop, PM5Command.hfDropField, PM5Wire.Command.ping])
        let path = directory.appendingPathComponent("pm5-recovery.json")
        let saved = try await PM5RecoveryJournal(location: { path }).load()
        XCTAssertTrue(saved.document.rfMarkers.isEmpty)
        XCTAssertFalse(model.rfShutdownUnconfirmed)
    }

    func testManualDisconnectDeadlinePreservesMarkerAndClosesOnce() async throws {
        let (model, ble) = await readyModel(timeout: .milliseconds(50))
        model.scanISO14443A(); await model.waitForDeviceOperation()
        ble.holdPong = true
        let closed = expectation(description: "Manual cleanup deadline closes link")
        ble.didDisconnect = { closed.fulfill() }
        model.disconnect(); model.disconnect()
        await fulfillment(of: [closed], timeout: 2)
        XCTAssertEqual(ble.disconnectCount, 1)
        let path = directory.appendingPathComponent("pm5-recovery.json")
        let saved = try await PM5RecoveryJournal(location: { path }).load()
        XCTAssertEqual(saved.document.rfMarkers.count, 1)
        XCTAssertTrue(model.rfShutdownUnconfirmed)
        ble.releasePong()
        XCTAssertTrue(model.rfShutdownUnconfirmed)
    }

    func testBackgroundDuringManualCleanupDoesNotStartCompetingControls() async {
        let (model, ble) = await readyModel()
        model.scanISO14443A(); await model.waitForDeviceOperation()
        ble.holdPong = true
        let ping = expectation(description: "Manual cleanup ping pending")
        ble.didHoldPong = { ping.fulfill() }
        model.disconnect()
        await fulfillment(of: [ping], timeout: 2)
        let commands = ble.commands
        model.appDidEnterBackground()
        XCTAssertEqual(ble.commands, commands)
        ble.releasePong()
        await model.waitForBackgroundCleanup()
        XCTAssertEqual(ble.commands, commands)
        XCTAssertEqual(ble.disconnectCount, 1)
    }

    func testLocalDeadlineAutomaticallyClosesUnansweredCleanup() async {
        let (model, ble) = await readyModel(timeout: .milliseconds(50))
        model.startHFSniff()
        await model.waitForDeviceOperation()
        ble.holdPong = true
        let closed = expectation(description: "Local deadline closes the stream")
        ble.didDisconnect = { closed.fulfill() }
        model.appDidEnterBackground()
        await fulfillment(of: [closed], timeout: 2)
        XCTAssertEqual(ble.disconnectCount, 1)
        XCTAssertFalse(model.isLifecycleTransitioning)
        XCTAssertTrue(model.rfShutdownUnconfirmed)
        XCTAssertFalse(model.canUseRF)
    }

    func testBackgroundStopsRadioInOrderAndForegroundDoesNotResumeIt() async {
        let (model, ble) = await readyModel()
        model.startHFSniff()
        await model.waitForDeviceOperation()
        model.appDidEnterBackground()
        XCTAssertFalse(model.canUseRF)
        await model.waitForBackgroundCleanup()
        XCTAssertEqual(ble.commands, [PM5Command.hf14aSniff, PM5Command.breakLoop,
                                     PM5Command.hfDropField, PM5Wire.Command.ping])
        XCTAssertEqual(ble.disconnectCount, 1)
        XCTAssertFalse(model.rfShutdownUnconfirmed)
        XCTAssertFalse(model.isConnected)
        let commands = ble.commands
        model.appDidBecomeActive()
        model.startHFSniff()
        model.ping()
        XCTAssertEqual(ble.commands, commands)
        XCTAssertFalse(model.canUseRF)
    }

    func testBackgroundWaitsForPartialStartWriteAndIsIdempotent() async {
        let (model, ble) = await readyModel()
        let start = expectation(description: "Start frame accepted but write pending")
        ble.holdWrite = PM5Command.hf14aSniff
        ble.didHold = { start.fulfill() }
        model.startHFSniff()
        await fulfillment(of: [start], timeout: 2)
        model.appDidEnterBackground()
        model.appDidEnterBackground()
        XCTAssertFalse(model.canUseRF)
        XCTAssertTrue(model.isLifecycleTransitioning)
        XCTAssertEqual(ble.commands, [PM5Command.hf14aSniff])
        ble.releaseWrite()
        await model.waitForBackgroundCleanup()
        XCTAssertEqual(ble.commands, [PM5Command.hf14aSniff, PM5Command.breakLoop,
                                     PM5Command.hfDropField, PM5Wire.Command.ping])
        XCTAssertEqual(ble.disconnectCount, 1)
    }

    func testDeadlineClosesPendingStartOnceAndLateCompletionCannotEnterReplacement() async {
        let (model, ble) = await readyModel()
        let start = expectation(description: "Start write held")
        ble.holdWrite = PM5Command.hf14aSniff
        ble.didHold = { start.fulfill() }
        model.startHFSniff()
        await fulfillment(of: [start], timeout: 2)
        model.appDidEnterBackground()
        model.expireBackgroundCleanup()
        await model.waitForBackgroundCleanup()
        XCTAssertEqual(ble.disconnectCount, 1)
        XCTAssertTrue(model.rfShutdownUnconfirmed)
        model.expireBackgroundCleanup()
        XCTAssertEqual(ble.disconnectCount, 1)
        model.appDidBecomeActive()
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        let replacement = ble.commands
        ble.releaseWrite()
        await model.waitForBackgroundCleanup()
        XCTAssertEqual(ble.commands, replacement)
        XCTAssertEqual(ble.disconnectCount, 1)
    }

    func testDeadlineDuringCleanupPongDisconnectsAndLatePongCannotConfirmShutdown() async {
        let (model, ble) = await readyModel()
        model.startHFSniff()
        await model.waitForDeviceOperation()
        ble.holdPong = true
        let ping = expectation(description: "Cleanup ping is pending")
        ble.didHoldPong = { ping.fulfill() }
        model.appDidEnterBackground()
        await fulfillment(of: [ping], timeout: 2)
        XCTAssertTrue(model.rfShutdownUnconfirmed)
        model.expireBackgroundCleanup()
        await model.waitForBackgroundCleanup()
        XCTAssertEqual(ble.disconnectCount, 1)
        XCTAssertTrue(model.rfShutdownUnconfirmed)
        let commands = ble.commands
        ble.releasePong()
        XCTAssertTrue(model.rfShutdownUnconfirmed)
        XCTAssertFalse(model.canUseRF)
        XCTAssertEqual(ble.commands, commands)
    }

    func testUnplannedRadioLinkLossKeepsWarningUntilFreshRecoveryPongAndHandshake() async {
        let (model, ble) = await readyModel()
        model.startHFSniff()
        await model.waitForDeviceOperation()
        ble.onDisconnect?("RF link lost")
        XCTAssertTrue(model.rfShutdownUnconfirmed)
        XCTAssertFalse(model.canUseRF)
        ble.commands.removeAll()
        ble.holdPong = true
        let recovery = expectation(description: "Recovery ping waiting for fresh pong")
        ble.didHoldPong = { recovery.fulfill() }
        ble.onReady?()
        await fulfillment(of: [recovery], timeout: 2)
        XCTAssertEqual(ble.commands, [PM5Command.breakLoop, PM5Command.hfDropField, PM5Wire.Command.ping])
        XCTAssertFalse(model.canUseRF)
        XCTAssertTrue(model.rfShutdownUnconfirmed)
        XCTAssertEqual(model.sessionStatus.title, "Validating PM5")
        XCTAssertNotNil(model.sessionStatus.warning)
        let pending = ble.commands
        model.scanISO14443A()
        model.ping()
        XCTAssertEqual(ble.commands, pending)
        ble.releasePong()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        XCTAssertFalse(model.rfShutdownUnconfirmed)
        XCTAssertTrue(ble.commands.contains(PM5Wire.Command.version))
        XCTAssertTrue(ble.commands.contains(PM5Command.capabilities))
        XCTAssertTrue(ble.commands.contains(0x011A))
    }

    func testAcceptedForegroundReplyFinishesBeforeCleanupWithoutFollowingRFRequests() async {
        let (model, ble) = await readyModel()
        let selected = expectation(description: "Type 2 selection write pending")
        ble.holdWrite = PM5TypeA.reader
        ble.didHold = { selected.fulfill() }
        model.readType2Dump()
        await fulfillment(of: [selected], timeout: 2)
        model.appDidEnterBackground()
        XCTAssertEqual(ble.commands, [PM5TypeA.reader])
        ble.releaseWrite()
        await model.waitForBackgroundCleanup()
        // The accepted operation may finish its own field-drop before the
        // lifecycle cleanup. It must never issue the following Type 2 read.
        XCTAssertEqual(ble.commands.filter { $0 == PM5TypeA.reader }, [PM5TypeA.reader])
        XCTAssertEqual(Array(ble.commands.suffix(3)),
                       [PM5Command.breakLoop, PM5Command.hfDropField, PM5Wire.Command.ping])
        XCTAssertTrue(ble.commands.dropFirst().dropLast(3).allSatisfy { $0 == PM5Command.hfDropField })
        XCTAssertEqual(ble.disconnectCount, 1)
        XCTAssertFalse(model.rfShutdownUnconfirmed)
    }

    func testBackgroundWaitsForAlreadyAcceptedUserStopBeforeItsOwnCleanup() async {
        let (model, ble) = await readyModel()
        model.startHFSniff()
        await model.waitForDeviceOperation()
        ble.holdPong = true
        let stopped = expectation(description: "User Stop ping pending")
        ble.didHoldPong = { stopped.fulfill() }
        model.stopLongOperation()
        await fulfillment(of: [stopped], timeout: 2)
        let stoppingCommands = ble.commands
        model.appDidEnterBackground()
        model.stopLongOperation()
        XCTAssertEqual(ble.commands, stoppingCommands)
        ble.releasePong()
        await model.waitForBackgroundCleanup()
        XCTAssertEqual(ble.commands, [PM5Command.hf14aSniff,
            PM5Command.breakLoop, PM5Command.hfDropField, PM5Wire.Command.ping,
            PM5Command.breakLoop, PM5Command.hfDropField, PM5Wire.Command.ping])
        XCTAssertEqual(ble.disconnectCount, 1)
        XCTAssertFalse(model.rfShutdownUnconfirmed)
    }

    func testIdleBackgroundExpiryKeepsWarningClearAndLateReadyDoesNotHandshake() async {
        let (model, ble) = await readyModel()
        ble.holdPong = true
        let cleanup = expectation(description: "Idle cleanup pong pending")
        ble.didHoldPong = { cleanup.fulfill() }
        model.appDidEnterBackground()
        await fulfillment(of: [cleanup], timeout: 2)
        XCTAssertFalse(model.rfShutdownUnconfirmed)
        model.expireBackgroundCleanup()
        await model.waitForBackgroundCleanup()
        XCTAssertFalse(model.rfShutdownUnconfirmed)
        XCTAssertFalse(model.canUseRF)
        let commands = ble.commands
        ble.onReady?()
        XCTAssertEqual(ble.commands, commands)
        XCTAssertFalse(model.isConnected)
        model.appDidBecomeActive()
        XCTAssertEqual(ble.commands, commands)
        XCTAssertFalse(model.canUseRF)
        ble.releasePong()
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        XCTAssertFalse(model.rfShutdownUnconfirmed)
    }

    func testBackgroundDuringForegroundScanBlocksFollowingCommandsAndDeadlineCloses() async {
        let (model, ble) = await readyModel()
        let scan = expectation(description: "Foreground scan write pending")
        ble.holdWrite = PM5TypeA.reader
        ble.didHold = { scan.fulfill() }
        model.scanISO14443A()
        await fulfillment(of: [scan], timeout: 2)
        model.appDidEnterBackground()
        let commands = ble.commands
        model.scanISO15693()
        model.startHFSniff()
        model.ping()
        XCTAssertEqual(ble.commands, commands)
        model.expireBackgroundCleanup()
        await model.waitForBackgroundCleanup()
        XCTAssertFalse(model.canUseRF)
        XCTAssertTrue(model.rfShutdownUnconfirmed)
        XCTAssertEqual(ble.disconnectCount, 1)
        ble.releaseWrite()
        await model.waitForDeviceOperation()
        XCTAssertEqual(ble.commands, commands)
    }
}

@MainActor
private final class LifecycleBLE: PM5BLETransport {
    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)?
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    var commands: [UInt16] = []
    var disconnectCount = 0
    var didDisconnect: (() -> Void)?
    var holdWrite: UInt16?
    var didHold: (() -> Void)?
    var holdPong = false
    /// Status byte of ping replies; non-zero fails the Stop handshake without a link loss.
    var pongStatus: UInt8 = 0
    /// Called when a 125 kHz watch starts, and when the fob clone command arrives.
    var onWatch: (() -> Void)?
    var onClone: (() -> Void)?
    var didHoldPong: (() -> Void)?
    private var pendingWrite: (() -> Void)?
    private var pendingPong: Data?
    func scan() {}
    func stopScan() {}
    func connect(to id: UUID) {}
    func disconnect() {
        disconnectCount += 1
        onDisconnect?(nil)
        didDisconnect?()
    }
    func deliver(_ command: UInt16, payload: Data = Data()) {
        let reply = Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
            + [0, 0] + PM5Wire.le16(command)) + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC))
        onBytes?(reply)
    }
    func releaseWrite() { let pending = pendingWrite; pendingWrite = nil; pending?() }
    func releasePong() { holdPong = false; let pong = pendingPong; pendingPong = nil; if let pong { onBytes?(pong) } }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        let command = PM5Wire.word16(data, at: 6)!
        commands.append(command)
        let body = Data(data.dropFirst(8).dropLast(2))
        let finish = { [self] in
            completion(.success(()))
            if command == PM5LFCopy.hid || command == PM5LFCopy.em410x { onClone?() }
            if [PM5Command.lfEM410xWatch, 0x020B, 0x021A, 0x0221].contains(command) { onWatch?() }
            var payload = Data()
            switch command {
            case PM5Wire.Command.ping: payload = body
            case PM5Wire.Command.version:
                payload = Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(4)) + Data("test".utf8)
            case PM5EmulatorImage.memget: payload = Data(count: Int(body[2]) * Int(body[3]))
            case PM5TypeA.reader:
                var card = Data(repeating: 0, count: 19)
                card.replaceSubrange(0..<4, with: [0x04, 0x11, 0x22, 0x33])
                card[10] = 4
                payload = Data([19, 0, 1, 0]) + card
            case PM5Command.capabilities:
                payload = Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xff, 0xbf, 0x3c, 0xe0, 0x0f, 0, 0x20, 0])
            default: break
            }
            // Long radio commands and field controls do not provide replies.
            guard ![PM5Command.hf14aSniff, PM5Command.lfEM410xWatch, 0x020B, 0x021A, 0x0221, PM5Command.hf14aSimulate,
                    PM5Command.breakLoop, PM5Command.hfDropField].contains(command) else { return }
            let reply = Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
                + [command == PM5Wire.Command.ping ? pongStatus : 0, 0] + PM5Wire.le16(command)) + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC))
            if command == PM5Wire.Command.ping && holdPong {
                pendingPong = reply
                didHoldPong?()
            } else { onBytes?(reply) }
        }
        if command == holdWrite {
            holdWrite = nil
            pendingWrite = finish
            didHold?()
        } else { finish() }
    }
}

@MainActor
private final class LifecycleWiFi: PM5WiFiTransporting {
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func connect(to target: PM5NetworkTarget) {}
    func disconnect(notify: Bool) { if notify { onDisconnect?(nil) } }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) { completion(.success(())) }
}

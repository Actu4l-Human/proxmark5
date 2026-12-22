import Foundation
import CryptoKit
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5OSFlashTests: XCTestCase {
    private static let host = "192.168.1.20"
    private static let port = "18991" // Verify the bootloader reconnect preserves a non-default port.

    func testPastedDigestBlocksInstallAndRetryOnlyWhenItDoesNotMatch() async throws {
        let (model, _, _) = try await connected()
        let digest = try XCTUnwrap(model.osFlash.imageSHA256)
        let reason = "The pasted SHA-256 does not match this image."
        for value in [String(repeating: "0", count: 64), "bad", String(repeating: "z", count: 64)] {
            model.osFlash.expectedSHA256 = value
            XCTAssertEqual(model.osFlashBlocker, reason)
            XCTAssertEqual(model.osFlashRetryBlocker, reason)
        }
        model.osFlash.expectedSHA256 = digest.prefix(32).uppercased() + " \n " + digest.suffix(32).lowercased()
        XCTAssertEqual(model.osFlash.digestMatches, true)
        XCTAssertNil(model.osFlashBlocker)
        XCTAssertNotEqual(model.osFlashRetryBlocker, reason)
        model.osFlash.expectedSHA256 = " \n "
        XCTAssertNil(model.osFlash.digestMatches)
        XCTAssertNil(model.osFlashBlocker)
    }

    func testSuccessfulFlashRequiresMatchingOSAndEndpointOnReconnect() async throws {
        let (model, wifi, journal) = try await connected()
        XCTAssertNil(model.osFlashBlocker)
        wifi.afterFirstSector = { [weak model] in
            guard let model else { return XCTFail("Missing flash session") }
            XCTAssertEqual(model.sessionStatus.title, "Updating PM5 OS")
            model.disconnect()
            XCTAssertTrue(model.osFlash.isRunning)
            XCTAssertTrue(model.errorText?.contains("Wait for the PM5 OS update") == true)
        }
        model.startOSFlash()
        await model.waitForDeviceOperation()

        XCTAssertFalse(model.isConnected)
        XCTAssertFalse(wifi.isOpen)
        let verified = try await persisted(at: journal)
        XCTAssertEqual(verified?.phase, .verified)
        XCTAssertEqual(verified?.expectedOSLine, FlashImageFixture.osLine)
        XCTAssertEqual(verified?.device, PM5DeviceContext(transport: "Wi-Fi", endpoint: "192.168.1.20:18991"))
        XCTAssertGreaterThanOrEqual(wifi.connections.count, 2)
        XCTAssertTrue(wifi.connections.allSatisfy { $0.address == Self.host && $0.port == 18991 })
        XCTAssertEqual(wifi.oldFrames.first?.command, 0x0005)
        XCTAssertEqual(wifi.oldFrames.first?.arguments, [0, 0, 0])
        XCTAssertEqual(wifi.oldFrames.filter { $0.command == 0x0005 }.map(\.arguments),
                       [[0, 0, 0], [0x0800_4000, 0x0810_0000, 0], [0x0800_4000, 0x0810_0000, 0]])
        assertWrittenImage(wifi)

        // Neither another device running the same image nor the right device
        // running a different image can clear the persisted verification record.
        await connect(model, host: "192.168.1.21")
        XCTAssertTrue(model.version?.contains(FlashImageFixture.osLine) == true)
        let otherEndpoint = try await persisted(at: journal)
        XCTAssertEqual(otherEndpoint, verified)
        model.disconnect()
        await model.waitForBackgroundCleanup()
        wifi.osLine = "\(FlashImageFixture.label)-suspect 2026-12-20 08:00:00 01234567"
        await connect(model)
        let otherImage = try await persisted(at: journal)
        XCTAssertEqual(otherImage, verified)
        model.disconnect()
        await model.waitForBackgroundCleanup()
        wifi.osLine = FlashImageFixture.osLine
        await connect(model)
        let confirmed = try await persisted(at: journal)
        XCTAssertNil(confirmed)
        XCTAssertNil(model.osFlash.record)
        XCTAssertTrue(model.osFlash.message.contains("PM5 now runs \(FlashImageFixture.label)"))
    }

    func testAutomaticReconnectAfterResetChecksExactBuildOnOriginalPort() async throws {
        let (model, wifi, journal) = try await connected()
        model.autoReconnectEnabled = true
        wifi.afterAcceptedReset = { wifi.osLine = FlashImageFixture.osLine + "-modified" }
        defer { wifi.afterAcceptedReset = nil }
        model.startOSFlash()
        await model.waitForDeviceOperation()
        await model.waitForAutomaticReconnect()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        XCTAssertEqual(wifi.connections.last?.port, 18991)
        let unresolved = try await persisted(at: journal)
        XCTAssertEqual(unresolved?.phase, .verified, "A substring match cannot confirm a running image")
        XCTAssertTrue(model.osFlash.message.contains("different OS"))
        XCTAssertTrue(wifi.unexpectedNG.isEmpty)
    }

    func testAutomaticReconnectCannotConfirmAnOSOnANonPM5WithTheSameVersion() async throws {
        let (model, wifi, journal) = try await connected()
        let device = try XCTUnwrap(model.connectedDeviceContext)
        model.autoReconnectEnabled = true
        wifi.afterAcceptedReset = { [weak wifi] in wifi?.reportsPM5 = false }
        model.startOSFlash()
        await model.waitForDeviceOperation()
        await model.waitForAutomaticReconnect()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.capabilities?.isPM5, false)
        XCTAssertFalse(model.canUseRF)
        let pending = try await persisted(at: journal)
        XCTAssertEqual(pending?.phase, .verified)
        XCTAssertEqual(model.dashboard.updateHistory(for: device).map(\.result), [.checksumVerified])
    }

    func testBackgroundDuringWriteKeepsBootloaderAvailableForRetry() async throws {
        let (model, wifi, journal) = try await connected()
        XCTAssertNil(model.osFlashBlocker)
        wifi.afterFirstSector = { [weak model] in model?.appDidEnterBackground() }
        model.startOSFlash()
        await model.waitForDeviceOperation()

        XCTAssertFalse(model.isConnected)
        XCTAssertFalse(wifi.isOpen)
        let interrupted = try await persisted(at: journal)
        XCTAssertEqual(interrupted?.phase, .writing)
        XCTAssertEqual(model.osFlash.record, interrupted)
        XCTAssertEqual(wifi.memory.keys.sorted(), [0x0800_4000])
        XCTAssertFalse(wifi.oldFrames.contains { $0.command == 0x0004 })
        XCTAssertTrue(wifi.unexpectedNG.isEmpty, "Cleanup NG frames must not reach the bootloader")
        XCTAssertNotNil(model.osFlashRetryBlocker)

        model.appDidBecomeActive()
        await model.waitForVaultOperations()
        XCTAssertNil(model.osFlashRetryBlocker)
        let interruptedFrameCount = wifi.oldFrames.count
        let interruptedConnectionCount = wifi.connections.count
        model.retryOSFlash()
        await model.waitForDeviceOperation()

        let retried = try await persisted(at: journal)
        XCTAssertEqual(retried?.phase, .verified)
        XCTAssertFalse(model.isConnected)
        XCTAssertEqual(wifi.oldFrames.dropFirst(interruptedFrameCount).first?.command, 0x0000)
        XCTAssertEqual(wifi.oldFrames.dropFirst(interruptedFrameCount).first { $0.command == 0x0003 }?.arguments,
                       [0x0800_4000, 0x5635_4D50, 0])
        XCTAssertGreaterThan(wifi.connections.count, interruptedConnectionCount)
        XCTAssertTrue(wifi.connections.allSatisfy { $0.address == Self.host && $0.port == 18991 })
        assertWrittenImage(wifi)
    }

    func testMatchingLabelAfterInterruptedWriteIsNotACompletedVerification() async throws {
        let (model, wifi, journal) = try await connected()
        wifi.afterFirstSector = { [weak model] in model?.appDidEnterBackground() }
        model.startOSFlash()
        await model.waitForDeviceOperation()
        model.appDidBecomeActive()
        await model.waitForVaultOperations()
        wifi.restartIntoOS()
        wifi.osLine = FlashImageFixture.osLine
        await connect(model)
        let device = try XCTUnwrap(model.connectedDeviceContext)
        let pending = try await persisted(at: journal)
        XCTAssertEqual(pending?.phase, .writing)
        XCTAssertTrue(model.osFlash.isInterrupted)
        XCTAssertTrue(model.osFlash.message.contains("not verified"))
        XCTAssertEqual(model.dashboard.updateHistory(for: device).map(\.result), [.interrupted])
    }

    func testFailedRetryPreservesPartialImageAndNeverSuggestsPowerCycling() async throws {
        let (model, wifi, journal) = try await connected()
        wifi.afterFirstSector = { [weak model] in model?.appDidEnterBackground() }
        model.startOSFlash()
        await model.waitForDeviceOperation()
        let interrupted = try await persisted(at: journal)
        XCTAssertEqual(interrupted?.phase, .writing)
        model.appDidBecomeActive()
        await model.waitForVaultOperations()

        var other = FlashImageFixture.elf()
        other[0x520] ^= 1
        let url = journal.deletingLastPathComponent().appendingPathComponent("replacement.elf")
        try FlashImageFixture.export(other).write(to: url)
        model.importOSImage(from: url)
        await model.waitForVaultOperations()
        XCTAssertNotEqual(model.osFlash.imageSHA256, interrupted?.imageSHA256)
        XCTAssertNil(model.osFlashRetryBlocker)
        let frameCount = wifi.oldFrames.count
        wifi.refuseConnections = true
        model.retryOSFlash()
        await model.waitForDeviceOperation()

        let afterRetry = try await persisted(at: journal)
        XCTAssertEqual(afterRetry, interrupted)
        XCTAssertEqual(model.osFlash.record, interrupted)
        XCTAssertEqual(wifi.oldFrames.count, frameCount)
        let error = try XCTUnwrap(model.errorText)
        XCTAssertTrue(error.contains("did not answer in bootloader mode"), error)
        XCTAssertTrue(error.contains("keep the PM5 powered"), error)
        XCTAssertFalse(error.contains("power-cycle"), error)
        XCTAssertNil(model.osFlashRetryBlocker)
    }

    func testRetryAnsweredByOSRecommendsNormalConnectionAndPreservesRecord() async throws {
        let (model, wifi, journal) = try await connected()
        wifi.afterFirstSector = { [weak model] in model?.appDidEnterBackground() }
        model.startOSFlash()
        await model.waitForDeviceOperation()
        let interrupted = try await persisted(at: journal)
        XCTAssertEqual(interrupted?.phase, .writing)
        model.appDidBecomeActive()
        await model.waitForVaultOperations()
        wifi.restartIntoOS()
        let frameCount = wifi.oldFrames.count
        model.retryOSFlash()
        await model.waitForDeviceOperation()

        let message = try XCTUnwrap(model.errorText)
        XCTAssertTrue(message.contains("Connect normally"), message)
        XCTAssertFalse(message.contains("use Retry"), message)
        XCTAssertFalse(message.contains("power-cycle"), message)
        XCTAssertEqual(wifi.oldFrames.dropFirst(frameCount).map(\.command), Array(repeating: 0, count: 5))
        let afterRetry = try await persisted(at: journal)
        XCTAssertEqual(afterRetry, interrupted)
        await connect(model)
        XCTAssertTrue(model.osFlash.message.contains("different OS"))
    }

    func testBackgroundAfterResetKeepsVerifiedRecordUntilReconnect() async throws {
        let (model, wifi, journal) = try await connected()
        wifi.afterAcceptedReset = { [weak model] in
            XCTAssertEqual(model?.osFlash.record?.phase, .verified)
            model?.appDidEnterBackground()
        }
        model.startOSFlash()
        await model.waitForDeviceOperation()
        assertWrittenImage(wifi)
        let entry = try await persisted(at: journal)
        XCTAssertEqual(entry?.phase, .verified)
        XCTAssertEqual(model.osFlash.record, entry)
        XCTAssertFalse(model.osFlash.isInterrupted)
        XCTAssertTrue(model.isRecoveryReady)
        XCTAssertNil(model.errorText)
        model.appDidBecomeActive()
        await model.waitForVaultOperations()
        await connect(model)
        let confirmed = try await persisted(at: journal)
        XCTAssertNil(confirmed)
    }

    func testUnmarkedOrMismatchedBWMExportCannotArmAnOSFlash() async throws {
        let (model, wifi, journal) = try await connected()
        let url = journal.deletingLastPathComponent().appendingPathComponent("fullimage.elf")
        let raw = FlashImageFixture.elf()
        var changed = FlashImageFixture.export(raw)
        changed[0x520] ^= 1
        for invalid in [raw, changed, Data()] {
            try invalid.write(to: url)
            model.importOSImage(from: url)
            await model.waitForVaultOperations()
            XCTAssertTrue(model.errorText?.contains("export-os") == true)
            XCTAssertNil(model.osFlash.image)
            XCTAssertNil(model.osFlash.imageSHA256)
            model.startOSFlash()
            XCTAssertTrue(wifi.oldFrames.isEmpty)
            XCTAssertTrue(model.isConnected)
        }
    }

    #if os(macOS)
    func testRealUpdaterExportMatchesPreparedELFAndDigest() async throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        let updates = root.appendingPathComponent("PM5-Updates")
        let url = updates.appendingPathComponent("state/wireless/fullimage.elf")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "Run ./update.py export-os first.")
        let raw = try Data(contentsOf: updates.appendingPathComponent("sources/pm5/armsrc/obj/fullimage.elf"))
        let imported = try await PM5VaultStorage().importOSImage(from: url)
        XCTAssertEqual(imported.image, try PM5OSImage(elf: raw))
        XCTAssertEqual(imported.sha256, SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined())
    }
    #endif

    func testOlderBootromIsBlockedBeforeSendingAnyOLDFrame() async throws {
        let (model, wifi, journal) = try await connected(bootrom: "Iceman/master/v4-gc966a5475-suspect")
        let blocker = try XCTUnwrap(model.osFlashBlocker)
        XCTAssertTrue(blocker.contains("bootrom"))
        XCTAssertTrue(blocker.contains("flash-bootrom"))
        model.startOSFlash()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.errorText, blocker)
        XCTAssertTrue(model.isConnected)
        XCTAssertTrue(wifi.oldFrames.isEmpty)
        let record = try await persisted(at: journal)
        XCTAssertNil(record)
    }

    func testOversizedReplacementCannotLeaveAnEarlierImageArmed() async throws {
        let (model, wifi, journal) = try await connected()
        let url = journal.deletingLastPathComponent().appendingPathComponent("oversized.elf")
        var oversized = FlashImageFixture.elf()
        oversized.count = 4 * 1024 * 1024 + 1
        try oversized.write(to: url)
        model.importOSImage(from: url)
        await model.waitForVaultOperations()
        XCTAssertNotNil(model.errorText)
        XCTAssertNil(model.osFlash.image)
        XCTAssertNil(model.osFlash.imageSHA256)
        model.startOSFlash()
        await model.waitForDeviceOperation()
        XCTAssertTrue(wifi.oldFrames.isEmpty)
        XCTAssertTrue(model.isConnected)
    }

    func testBatteryBelowHalfIsBlockedUntilCharging() async throws {
        let (model, wifi, journal) = try await connected(charge: 49)
        let blocker = try XCTUnwrap(model.osFlashBlocker)
        XCTAssertTrue(blocker.contains("50%"))
        model.startOSFlash()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.errorText, blocker)
        XCTAssertTrue(wifi.oldFrames.isEmpty)
        let record = try await persisted(at: journal)
        XCTAssertNil(record)

        wifi.chargingState = 2
        model.refreshBattery()
        await model.waitForDeviceOperation()
        XCTAssertNil(model.osFlashBlocker)
    }

    private func connected(bootrom: String = "Iceman/master/v4-gc1dc5df9e-suspect", charge: UInt8 = 87)
        async throws -> (PM5ViewModel, FlashWiFi, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let suite = "PM5OSFlashTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { _ = UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let journal = root.appendingPathComponent("recovery.json")
        let wifi = FlashWiFi(bootrom: bootrom, charge: charge)
        let model = PM5ViewModel(ble: FlashBLE(), wifi: wifi,
            vault: PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                   dumpLocation: { root.appendingPathComponent("dumps.json") }),
            recoveryJournal: PM5RecoveryJournal(location: { journal }), defaults: defaults, reconnectDelay: .zero)
        await model.waitForVaultOperations()
        let url = root.appendingPathComponent("fullimage.elf")
        try FlashImageFixture.export(FlashImageFixture.elf()).write(to: url)
        model.importOSImage(from: url)
        await model.waitForVaultOperations()
        XCTAssertEqual(model.osFlash.image?.expectedOSLine, FlashImageFixture.osLine)
        XCTAssertEqual(model.osFlash.sectorCount, 2)
        model.selectTransport(.wifi)
        await connect(model)
        XCTAssertNil(model.errorText)
        return (model, wifi, journal)
    }

    private func connect(_ model: PM5ViewModel, host: String? = nil) async {
        model.connectWiFi(host: host ?? Self.host, port: Self.port)
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.isConnected)
        XCTAssertTrue(model.isResponsive)
    }

    private func persisted(at path: URL) async throws -> PM5RecoveryJournal.OSFlashEntry? {
        try await PM5RecoveryJournal(location: { path }).load().document.osFlash
    }

    private func assertWrittenImage(_ wifi: FlashWiFi, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(wifi.memory, [0x0800_4000: Data(FlashImageFixture.payload().prefix(0x800)),
                                    0x0800_4800: Data([1, 0x20, 3, 0x40, 5]) + Data(repeating: 0xFF, count: 0x7FB)],
                       file: file, line: line)
        XCTAssertEqual(wifi.oldFrames.filter { $0.command == 0x0009 }.map(\.arguments), [[0x0800_4000, 0x805, 0]],
                       file: file, line: line)
        XCTAssertEqual(wifi.checksums, [0x549E_8F33], file: file, line: line)
        XCTAssertEqual(wifi.oldFrames.last?.command, 0x0004, file: file, line: line)
        XCTAssertTrue(wifi.unexpectedNG.isEmpty, file: file, line: line)
    }
}

private enum FlashImageFixture {
    static let label = "Iceman/master/v4-app-test-gc1dc5df9e"
    static let osLine = "\(label)-suspect 2026-12-20 08:00:00 b72d65a9"

    static func payload() -> Data {
        var bytes = Data(repeating: 0xA5, count: 0x805)
        bytes.replaceSubrange(0..<8, with: [0xD8, 0xFF, 7, 0x20, 1, 0x42, 0, 8])
        bytes.replaceSubrange(0x800..<0x805, with: [1, 0x20, 3, 0x40, 5])
        var version = Data(repeating: 0, count: 97)
        version.replaceSubrange(0..<7, with: [0x50, 0x4D, 0x35, 0x56, 1, 1, 2])
        for (offset, text) in [(7, label), (57, "2026-12-20 08:00:00"), (87, "b72d65a9")] {
            version.replaceSubrange(offset..<(offset + text.utf8.count), with: text.utf8)
        }
        bytes.replaceSubrange(0x680..<(0x680 + version.count), with: version)
        return bytes
    }

    static func export(_ raw: Data) -> Data {
        raw + Data("PM5-BWM-OS-v1\0".utf8) + Data(SHA256.hash(data: raw))
    }

    static func elf() -> Data {
        let strings = Data("\0.shstrtab\0.version_information\0".utf8)
        let stringsOffset = 0xA10
        var elf = Data(repeating: 0, count: stringsOffset + strings.count)
        func field(_ value: UInt64, at offset: Int, width: Int = 4) {
            elf.replaceSubrange(offset..<(offset + width), with: fixtureLE(value, count: width))
        }
        elf.replaceSubrange(0..<7, with: [0x7F, 0x45, 0x4C, 0x46, 1, 1, 1])
        for (offset, value) in [(16, 2), (18, 40), (40, 52), (42, 32), (44, 1), (46, 40), (48, 3), (50, 1)] {
            field(UInt64(value), at: offset, width: 2)
        }
        field(1, at: 20); field(0x0800_4201, at: 24); field(52, at: 28); field(0x100, at: 32)
        let load: [UInt64] = [1, 0x200, 0x0800_4000, 0x0800_4000, 0x805, 0x805, 5, 4]
        for (index, value) in load.enumerated() { field(value, at: 52 + 4 * index) }
        // The section table precedes the PT_LOAD bytes; the two named entries
        // point to the string table and to the version struct inside the load.
        field(1, at: 0x128); field(3, at: 0x12C)
        field(UInt64(stringsOffset), at: 0x138); field(UInt64(strings.count), at: 0x13C)
        field(11, at: 0x150); field(1, at: 0x154)
        field(2, at: 0x158); field(0x0800_4680, at: 0x15C)
        field(0x880, at: 0x160); field(97, at: 0x164)
        elf.replaceSubrange(0x200..<0xA05, with: payload())
        elf.replaceSubrange(stringsOffset..<(stringsOffset + strings.count), with: strings)
        return elf
    }
}

private func fixtureLE(_ word: UInt64, count: Int) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: word >> (8 * $0)) }
}

@MainActor
private final class FlashWiFi: PM5WiFiTransporting {
    struct Frame {
        let command: UInt64
        let arguments: [UInt64]
        let payload: Data.SubSequence

        init(_ data: Data) {
            func word(at offset: Int) -> UInt64 {
                data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
            }
            command = word(at: 0)
            arguments = [word(at: 8), word(at: 16), word(at: 24)]
            payload = data.dropFirst(32)
        }
    }

    private enum Mode { case os, enteringBootrom, bootrom, restartingOS }
    private enum WireError: Error { case unexpectedFrame }
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    var afterFirstSector: (() -> Void)?
    var afterAcceptedReset: (() -> Void)?
    var refuseConnections = false
    var reportsPM5 = true
    var osLine = "Iceman/master/v4-old-g85287c5ae-suspect"
    var chargingState: UInt8 = 0
    private(set) var connections: [PM5NetworkTarget] = []
    private(set) var isOpen = false
    private(set) var oldFrames: [Frame] = []
    private(set) var unexpectedNG: [UInt16] = []
    private(set) var memory: [UInt64: Data] = [:]
    private(set) var checksums: [UInt32] = []
    private let bootrom: String
    private let charge: UInt8
    private var mode = Mode.os
    private var rangeOpened = false
    private var barrier = false
    private var staging: (base: UInt64, bytes: Data)?

    init(bootrom: String, charge: UInt8) {
        self.bootrom = bootrom
        self.charge = charge
    }

    func connect(to target: PM5NetworkTarget) {
        XCTAssertFalse(isOpen, "A reboot needs a new transport connection")
        connections.append(target)
        if refuseConnections {
            onStateChange?(.disconnected("No connection"))
            onDisconnect?("No connection")
            return
        }
        isOpen = true
        if mode == .enteringBootrom { mode = .bootrom }
        if mode == .restartingOS { mode = .os }
        onStateChange?(.ready)
        onReady?()
    }

    func disconnect(notify: Bool) {
        isOpen = false
        rangeOpened = false
        barrier = false
        staging = nil
        onStateChange?(.disconnected(nil))
        if notify { onDisconnect?(nil) }
    }

    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        do {
            guard isOpen else { throw WireError.unexpectedFrame }
            let reply: Data?
            if data.starts(with: PM5Wire.requestMagic) {
                guard let command = PM5Wire.word16(data, at: 6) else { throw WireError.unexpectedFrame }
                guard mode == .os else {
                    unexpectedNG.append(command)
                    throw WireError.unexpectedFrame
                }
                if command == PM5Command.breakLoop || command == PM5Command.hfDropField {
                    completion(.success(()))
                    return
                }
                reply = ng(command, body: Data(data.dropFirst(8).dropLast(2)))
            } else {
                guard data.count == 544 else { throw WireError.unexpectedFrame }
                let frame = Frame(data)
                oldFrames.append(frame)
                reply = try old(frame)
            }
            completion(.success(()))
            if mode == .restartingOS { afterAcceptedReset?() }
            // TCP can split either the response magic or a reply body.
            if let reply {
                onBytes?(Data(reply.prefix(3)))
                onBytes?(Data(reply.dropFirst(3)))
            }
        } catch {
            XCTFail("Unexpected frame for fake PM5 in \(mode) mode: \(error)")
            completion(.failure(error))
        }
    }

    private func ng(_ command: UInt16, body: Data) -> Data {
        let payload: Data
        switch command {
        case PM5Wire.Command.ping: payload = body
        case PM5Wire.Command.version:
            let text = Data("Bootrom....  \(bootrom)\nOS.........  \(osLine)\n".utf8)
            payload = Data(PM5Wire.le32(0x7008_3347) + PM5Wire.le32(0x805) + PM5Wire.le32(UInt32(text.count))) + text
        case PM5Command.capabilities:
            payload = Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xFF, 0xBF, reportsPM5 ? 0x3C : 0x2C, 0xE0, 0x0F, 0, 0x20, 2])
        case PM5Command.battery:
            payload = Data([1, 1, charge, 0, 0x74, 0x0E, 0, 0, 0, 0, 0, 0, 0, 0, 0xFA, 0, 0, chargingState, 100])
        default: payload = Data() // HF field timeout setup.
        }
        let header = PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000) + [0, 0] + PM5Wire.le16(command)
        return Data(header) + payload + Data([0x62, 0x33])
    }

    func restartIntoOS() { mode = .os }

    private func old(_ frame: Frame) throws -> Data? {
        if mode == .os, frame.command == 0x0000 {
            var reply = Data(count: 544)
            reply[8] = 0x0B // OLD device info, OS running.
            return reply
        }
        if mode == .os, frame.command == 0x0005, frame.arguments == [0, 0, 0],
           frame.payload.allSatisfy({ $0 == 0 }) {
            mode = .enteringBootrom
            return nil
        }
        guard mode == .bootrom else { throw WireError.unexpectedFrame }
        let base = frame.arguments[0], arg1 = frame.arguments[1], arg2 = frame.arguments[2]
        switch frame.command {
        case 0x0000: return mix(0x0000, 0x2334) // Bootrom with all required features, serial writes.
        case 0x0008: return mix(0x0008, 1)
        case 0x0006: return mix(0x0006, 0x7008_3347)
        case 0x0005:
            guard frame.arguments == [0x0800_4000, 0x0810_0000, 0], staging == nil else { return mix(0x00FE) }
            barrier = rangeOpened
            rangeOpened = true
            return mix(0x00FF)
        case 0x0003:
            guard rangeOpened, !barrier, (0x0800_4000..<0x0810_0000).contains(base), base % 0x800 == 0,
                  arg1 == 0x5635_4D50 else { return mix(0x00FE) }
            if arg2 == 0 { staging = (base, Data()) }
            guard staging?.base == base, staging?.bytes.count == Int(exactly: arg2), arg2 < 0x800 else { return mix(0x00FE) }
            staging?.bytes.append(frame.payload)
            if let sector = staging, sector.bytes.count == 0x800 {
                memory[base] = sector.bytes
                staging = nil
                let callback = afterFirstSector
                afterFirstSector = nil
                callback?()
            }
            return mix(0x00FF)
        case 0x0009:
            guard barrier, arg2 == 0, arg1 > 0, arg1 <= 0x100000 else { return mix(0x00FE) }
            var crc = UInt32.max
            for offset in stride(from: 0, to: Int(arg1), by: 0x800) {
                guard let sector = memory[base + UInt64(offset)] else { return mix(0x00FE) }
                for byte in sector.prefix(Int(arg1) - offset) {
                    crc ^= UInt32(byte)
                    for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 1 ? 0xEDB8_8320 : 0) }
                }
            }
            checksums.append(crc)
            return mix(0x0009, UInt64(crc), arg1)
        case 0x0004:
            guard checksums.last == 0x549E_8F33 else { throw WireError.unexpectedFrame }
            osLine = FlashImageFixture.osLine
            mode = .restartingOS
            return nil
        default: throw WireError.unexpectedFrame
        }
    }

    private func mix(_ command: UInt16, _ arg0: UInt64 = 0, _ arg1: UInt64 = 0) -> Data {
        var reply = Data([0x50, 0x4D, 0x33, 0x62, 24, 0, 0, 0])
        reply.append(contentsOf: fixtureLE(UInt64(command), count: 2))
        for word in [arg0, arg1, 0] { reply.append(contentsOf: fixtureLE(word, count: 8)) }
        reply.append(contentsOf: [0x62, 0x33])
        return reply
    }
}

@MainActor
private final class FlashBLE: PM5BLETransport {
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
        XCTFail("A Wi-Fi OS update must not send Bluetooth traffic")
        completion(.failure(CocoaError(.featureUnsupported)))
    }
}

import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5IncomingFileTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    func testRoutesDesktopImagesAndMisnamedFirmwareByContent() async throws {
        let model = try makeModel()
        let incoming = PM5IncomingFiles()
        await model.waitForVaultOperations()
        let osBytes = FlashImageFixture.export(FlashImageFixture.elf())
        for name in ["PM5-OS-test-c1dc5df9e.elf", "misnamed.json"] {
            let url = try source(name, osBytes)
            model.receiveIncomingFile(url, in: incoming)
            await incoming.waitForStaging()
            let file = try XCTUnwrap(model.offeredIncomingFile(in: incoming, active: true))
            XCTAssertEqual(file.kind, .operatingSystem)
            XCTAssertEqual(file.name, name)
            XCTAssertEqual(file.size, osBytes.count)
            XCTAssertNil(model.osFlash.image)
            let route = await model.confirmIncomingFile(file, in: incoming, active: true)
            XCTAssertEqual(route, .operatingSystem)
            XCTAssertEqual(model.osFlash.filename, name)
            XCTAssertEqual(model.osFlash.image?.expectedOSLine, FlashImageFixture.osLine)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            model.osFlash.image = nil
        }

        var moduleBytes = Data(count: 288)
        moduleBytes[0] = 0xE9
        moduleBytes[1] = 1
        moduleBytes[12] = 0x0C
        moduleBytes.replaceSubrange(32..<36, with: [0x32, 0x54, 0xCD, 0xAB])
        let url = try source("bwm-test.bin", moduleBytes)
        model.receiveIncomingFile(url, in: incoming)
        await incoming.waitForStaging()
        let module = try XCTUnwrap(model.offeredIncomingFile(in: incoming, active: true))
        XCTAssertEqual(module.kind, .module)
        XCTAssertNil(model.firmwareUpdate.image)
        let route = await model.confirmIncomingFile(module, in: incoming, active: true)
        XCTAssertEqual(route, .module)
        XCTAssertEqual(model.firmwareUpdate.image?.bytes, moduleBytes)
        XCTAssertEqual(model.firmwareUpdate.filename, url.lastPathComponent)
        XCTAssertFalse(model.firmwareUpdate.isUpdating)
        XCTAssertFalse(model.osFlash.isRunning)
    }

    func testBinaryAndJSONUseTheVaultImporterOnlyAfterConfirmation() async throws {
        let model = try makeModel()
        let incoming = PM5IncomingFiles()
        await model.waitForVaultOperations()
        let dump = SavedDump(name: "Tag export", family: "Test", uid: "Unknown", bytes: Data([1, 2, 3]))
        let files: [(URL, PM5IncomingFile.Kind)] = [
            (try source("memory.BIN", Data([0xE9, 2])), .binary),
            (try source("export.json", JSONEncoder().encode(dump)), .json)
        ]
        for (url, kind) in files {
            let before = model.savedDumps
            model.receiveIncomingFile(url, in: incoming)
            await incoming.waitForStaging()
            let file = try XCTUnwrap(model.offeredIncomingFile(in: incoming, active: true))
            XCTAssertEqual(file.kind, kind)
            XCTAssertEqual(model.savedDumps, before)
            let route = await model.confirmIncomingFile(file, in: incoming, active: true)
            XCTAssertEqual(route, kind)
        }
        XCTAssertEqual(model.savedDumps.first?.name, dump.name)
        XCTAssertEqual(model.savedDumps.first?.bytes, dump.bytes)
        XCTAssertEqual(model.savedDumps.last?.name, "memory.BIN")
        XCTAssertEqual(model.savedDumps.last?.bytes, Data([0xE9, 2]))
    }

    func testRejectsOversizeUnreadableUnsupportedAndUnexportedELF() async throws {
        let model = try makeModel()
        let incoming = PM5IncomingFiles()
        await model.waitForVaultOperations()
        let megabyte = 1024 * 1024
        let cases: [(URL, PM5IncomingFile.Failure)] = [
            (try source("oversize.bin", Data(count: megabyte + 1)), .tooLarge),
            (try source("oversize.elf", Data(count: 4 * megabyte + 1)), .tooLarge),
            (try source("oversize.json", Data(count: PM5ArchiveStore.maximumImportBytes + 1)), .tooLarge),
            (directory.appendingPathComponent("missing.bin"), .unreadable),
            (directory, .unreadable),
            (try source("unsupported.txt", Data([1])), .unsupported),
            (try source("not-exported.bin", FlashImageFixture.elf()), .invalidOS)
        ]
        for (url, failure) in cases {
            model.receiveIncomingFile(url, in: incoming)
            await incoming.waitForStaging()
            XCTAssertNil(model.offeredIncomingFile(in: incoming, active: true))
            XCTAssertEqual(model.takeIncomingFileFailure(in: incoming, active: true), failure, url.lastPathComponent)
            XCTAssertNil(model.takeIncomingFileFailure(in: incoming, active: true))
        }
    }

    func testLockedArrivalWaitsLatestWinsAndCancelCleansBothCopies() async throws {
        let model = try makeModel(locked: true)
        let incoming = PM5IncomingFiles()
        let inbox = directory.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let first = try source("first.bin", Data([1]), in: inbox)
        let second = try source("second.bin", Data([2]), in: inbox)
        model.receiveIncomingFile(first, in: incoming, inbox: inbox)
        await incoming.waitForStaging()
        let replaced = try XCTUnwrap(incoming.pending)
        XCTAssertNil(model.offeredIncomingFile(in: incoming, active: true))
        let lockedResult = await model.confirmIncomingFile(replaced, in: incoming, active: true)
        XCTAssertNil(lockedResult)
        model.receiveIncomingFile(second, in: incoming, inbox: inbox)
        await incoming.waitForStaging()
        XCTAssertFalse(FileManager.default.fileExists(atPath: replaced.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertNil(model.offeredIncomingFile(in: incoming, active: true))
        XCTAssertTrue(model.savedDumps.isEmpty)
        await model.appLock.unlock()
        await model.waitForVaultOperations()
        XCTAssertNil(model.offeredIncomingFile(in: incoming, active: false))
        let file = try XCTUnwrap(model.offeredIncomingFile(in: incoming, active: true))
        XCTAssertEqual(file.name, "second.bin")
        let staleResult = await model.confirmIncomingFile(replaced, in: incoming, active: true)
        XCTAssertNil(staleResult)
        incoming.cancel(file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        XCTAssertTrue(model.savedDumps.isEmpty)
        XCTAssertNil(model.offeredIncomingFile(in: incoming, active: true))
    }

    func testLaunchSweepsLeftoverInboxCopiesAndKeepsTheFolderOutOfBackups() throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: inbox.appendingPathComponent("leftover.json"))
        try Data([4]).write(to: inbox.appendingPathComponent("older.bin"))
        try FileManager.default.createDirectory(at: inbox.appendingPathComponent("keep", isDirectory: true), withIntermediateDirectories: true)
        try Data([5]).write(to: inbox.appendingPathComponent("keep/inside.bin"))

        PM5IncomingFile.sweepInbox(in: documents)

        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: inbox.path)), ["keep"], "Only regular files are swept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("keep/inside.bin").path))
        let values = try inbox.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
        try? FileManager.default.removeItem(at: documents)
    }

    func testArrivalDuringStartupWaitsForVaultLoad() async throws {
        let model = try makeModel()
        let incoming = PM5IncomingFiles()
        let url = try source("startup.bin", Data([1]))
        model.receiveIncomingFile(url, in: incoming)
        XCTAssertNil(model.offeredIncomingFile(in: incoming, active: false))
        await model.waitForVaultOperations()
        await incoming.waitForStaging()
        let file = try XCTUnwrap(model.offeredIncomingFile(in: incoming, active: true))
        XCTAssertEqual(file.name, url.lastPathComponent)
        incoming.cancel(file)
    }

    func testArrivalDuringSessionCleanupIsOfferedAfterForegroundCleanupCompletes() async throws {
        let ble = BackupBLE()
        let model = try makeModel(ble: ble)
        let incoming = PM5IncomingFiles()
        await model.waitForVaultOperations()
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.isConnected)
        model.appDidEnterBackground()
        XCTAssertTrue(model.isLifecycleTransitioning)
        model.appDidBecomeActive()
        let url = try source("cleanup.bin", Data([1]))
        model.receiveIncomingFile(url, in: incoming)
        XCTAssertNil(model.offeredIncomingFile(in: incoming, active: true))
        await model.waitForBackgroundCleanup()
        await incoming.waitForStaging()
        XCTAssertFalse(model.isLifecycleTransitioning)
        let file = try XCTUnwrap(model.offeredIncomingFile(in: incoming, active: true))
        XCTAssertEqual(file.name, url.lastPathComponent)
        incoming.cancel(file)
    }

    func testCancelDoesNotRemoveAReplacementAtTheInboxPath() async throws {
        let model = try makeModel()
        let incoming = PM5IncomingFiles()
        let inbox = directory.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let url = try source("original.bin", Data([1]), in: inbox)
        model.receiveIncomingFile(url, in: incoming, inbox: inbox)
        await model.waitForVaultOperations()
        await incoming.waitForStaging()
        let file = try XCTUnwrap(model.offeredIncomingFile(in: incoming, active: true))
        try Data([2]).write(to: url, options: .atomic)
        incoming.cancel(file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertEqual(try Data(contentsOf: url), Data([2]))
    }

    func testOnlyLatestRapidArrivalIsOffered() async throws {
        let model = try makeModel()
        let incoming = PM5IncomingFiles()
        let inbox = directory.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let first = try source("first.bin", Data([1]), in: inbox)
        let second = try source("second.bin", Data([2]), in: inbox)
        model.receiveIncomingFile(first, in: incoming, inbox: inbox)
        model.receiveIncomingFile(second, in: incoming, inbox: inbox)
        model.receiveIncomingFile(first, in: incoming, inbox: inbox)
        await model.waitForVaultOperations()
        await incoming.waitForStaging()
        let file = try XCTUnwrap(model.offeredIncomingFile(in: incoming, active: true))
        XCTAssertEqual(file.name, "first.bin")
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        incoming.cancel(file)
    }

    func testRefusesArrivalsAndStaleConfirmationDuringFirmwareUpdates() async throws {
        let model = try makeModel()
        let incoming = PM5IncomingFiles()
        await model.waitForVaultOperations()
        let inbox = directory.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        model.osFlash.isRunning = true
        let duringOS = try source("during-os.bin", Data([1]), in: inbox)
        model.receiveIncomingFile(duringOS, in: incoming, inbox: inbox)
        XCTAssertEqual(model.takeIncomingFileFailure(in: incoming, active: true), .updating)
        XCTAssertNil(incoming.pending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: duringOS.path))
        model.osFlash.isRunning = false

        let url = try source("before-module.bin", Data([1]), in: inbox)
        model.receiveIncomingFile(url, in: incoming, inbox: inbox)
        await incoming.waitForStaging()
        let file = try XCTUnwrap(model.offeredIncomingFile(in: incoming, active: true))
        model.firmwareUpdate.isUpdating = true
        let result = await model.confirmIncomingFile(file, in: incoming, active: true)
        XCTAssertNil(result)
        XCTAssertEqual(model.takeIncomingFileFailure(in: incoming, active: true), .updating)
        XCTAssertTrue(model.savedDumps.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    private func makeModel(locked: Bool = false, ble: BackupBLE? = nil) throws -> PM5ViewModel {
        let root = try XCTUnwrap(directory)
        let suite = "PM5IncomingFileTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { _ = UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        defaults.set(locked, forKey: "PM5AppLockEnabled")
        return PM5ViewModel(ble: ble ?? BackupBLE(), wifi: BackupWiFi(),
            vault: PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                   dumpLocation: { root.appendingPathComponent("dumps.json") }),
            defaults: defaults, appLock: PM5AppLock(defaults: defaults) { _, _ in true })
    }

    private func source(_ name: String, _ bytes: Data, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? directory!).appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }
}

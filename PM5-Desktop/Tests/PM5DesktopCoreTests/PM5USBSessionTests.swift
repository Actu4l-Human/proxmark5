import Foundation
import PM5Wire
import XCTest
@testable import PM5DesktopCore

@MainActor
final class PM5USBSessionTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func connected(_ cards: [SimulatedPM5.Card]) async -> (PM5USBSession, SimulatedPM5) {
        let session = PM5USBSession(backupFolder: folder)
        let device = SimulatedPM5(cards: cards)
        await session.connect(over: device)
        XCTAssertEqual(session.state, .connected, session.problem ?? "")
        return (session, device)
    }

    private func finish(_ session: PM5USBSession) async throws {
        for _ in 0..<600 where session.operation != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(session.operation)
    }

    func testConnectingQuietsAnEarlierSessionBeforeAnythingElse() async throws {
        let (session, device) = await connected([.ntag215])
        XCTAssertEqual(device.commands.prefix(3), [PM5Command.breakLoop, PM5Command.hfDropField, PM5Wire.Command.ping])
        XCTAssertNotNil(session.osVersion)
    }

    func testStopBeforeAFobCopyWritesNothing() async throws {
        let (session, device) = await connected([.ntag215])
        let fob = try XCTUnwrap(PM5LFTagParser.tag("EM TAG ID: 0F0368568B - (00086_104_06837771)", format: .em410x))
        session.copyFob(fob)
        // The first read is the check that the original is gone. Stop it while it runs.
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(session.operation?.canStop == true)
        session.stop()
        try await finish(session)
        XCTAssertTrue(device.lfClones.isEmpty, "Stop during the first read must not go on to write the blank")
        XCTAssertEqual(session.problem, "Stopped. Nothing was written to the blank.")
        XCTAssertNil(session.notice)
        XCTAssertEqual(device.commands.last, PM5Command.hfDropField)
    }

    func testALockCutOffByAnUnpluggedCableKeepsItsWarning() async throws {
        let (session, device) = await connected([.ntag215])
        session.findTag()
        try await finish(session)
        let uid = try XCTUnwrap(session.tag?.uid)
        device.unplugsDuringWrite = true
        session.lockForGood(uid)
        try await finish(session)
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertTrue(session.problem?.contains("partly locked") == true, session.problem ?? "no problem")
        XCTAssertTrue(session.problem?.contains("Locking it again is safe") == true, session.problem ?? "no problem")
    }

    func testASingleSavedPageStaysOnItsOwnTag() async throws {
        let (session, _) = await connected([.ntag215])
        session.findTag()
        try await finish(session)
        let uid = try XCTUnwrap(session.tag?.uid)
        let page = Data([1, 2, 3, 4])
        session.restore(.page(10, page), fromUID: "04112233445566", toTag: uid)
        try await finish(session)
        XCTAssertTrue(session.problem?.contains("only go back to the tag it came from") == true, session.problem ?? "no problem")
        XCTAssertNil(session.backup)
        session.restore(.page(10, page), fromUID: uid, toTag: uid)
        try await finish(session)
        XCTAssertNil(session.problem)
        XCTAssertEqual(try PM5Hex.decode(uid).count, 7, "The page went to its own tag")
    }

    func testASwappedTagIsNeverWritten() async throws {
        let (session, device) = await connected([.ntag215])
        let original = device.ntag
        session.write(.text("new"), toTag: "04112233445566")
        try await finish(session)
        XCTAssertEqual(session.problem?.contains("A different tag"), true, session.problem ?? "")
        XCTAssertNil(session.backup)
        XCTAssertNil(session.notice)
        XCTAssertEqual(device.ntag, original)
    }

    func testReadAndVerifiedWriteKeepABackupOfTheOriginalTag() async throws {
        let (session, device) = await connected([.ntag215])
        session.findTag()
        try await finish(session)
        XCTAssertEqual(session.tag?.uid, "04A1B2C3D4E580")
        session.readMemory()
        try await finish(session)
        let before = try XCTUnwrap(session.capture)
        XCTAssertEqual(before.records?.map(\.value), ["https://example.com/badge"])

        session.write(.uri("https://example.com/visitor"), toTag: "04A1B2C3D4E580")
        try await finish(session)
        XCTAssertNil(session.problem)
        XCTAssertNotNil(session.notice)
        XCTAssertEqual(session.capture?.records?.map(\.value), ["https://example.com/visitor"])
        let backup = try MemoryFile.open(XCTUnwrap(session.backup))
        XCTAssertEqual(backup.bytes, before.bytes)
        XCTAssertEqual(backup.records?.map(\.value), ["https://example.com/badge"])
        let mode = try FileManager.default.attributesOfItem(atPath: XCTUnwrap(session.backup).path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(device.commands.last, PM5Command.hfDropField, "The antenna is off after every operation")
        session.findTag()
        XCTAssertNil(session.backup, "A backup belongs to the write it was made for")
        try await finish(session)
    }

    func testNothingIsWrittenWhenTheBackupCannotBeSaved() async throws {
        try Data().write(to: folder) // A file where the backup folder should be.
        let (session, device) = await connected([.ntag215])
        let original = device.ntag
        session.findTag()
        try await finish(session)
        session.write(.text("new"), toTag: "04A1B2C3D4E580")
        try await finish(session)
        XCTAssertNotNil(session.problem)
        XCTAssertNil(session.backup)
        XCTAssertEqual(device.ntag, original)
    }

    func testUnpluggingDuringAWriteSaysSoAndKeepsTheBackup() async throws {
        let (session, device) = await connected([.ntag215])
        let original = device.ntag.prefix(4 * 130)
        device.unplugsDuringWrite = true
        session.write(.uri("https://example.com/visitor"), toTag: "04A1B2C3D4E580")
        try await finish(session)
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(session.problem?.contains("may hold incomplete data"), true, session.problem ?? "")
        XCTAssertNil(session.notice)
        XCTAssertEqual(try MemoryFile.open(XCTUnwrap(session.backup)).bytes, original.prefix(16 + 496))
    }

    func testClassicReadRecordsTheSectorItCouldNotOpen() async throws {
        let (session, _) = await connected([.classic])
        session.readClassic(key: SimulatedPM5.classicKey, keyType: .a)
        try await finish(session)
        let capture = try XCTUnwrap(session.capture, session.problem ?? "")
        XCTAssertEqual(capture.unread, [SimulatedPM5.lockedSector])
        XCTAssertEqual(capture.location(of: 320..<336), "Sector 5 · block 20")
        // The iPhone app reads this file, and the unread sector survives the trip.
        XCTAssertEqual(try MemoryFile.decode(capture.encoded()).unread, [SimulatedPM5.lockedSector])

        session.readClassic(key: Data(count: 6), keyType: .a)
        try await finish(session)
        XCTAssertEqual(session.problem, "No sector could be read with the entered key")
        XCTAssertEqual(session.state, .connected)
    }

    func testISO15693ReadUsesTheReportedGeometry() async throws {
        let (session, _) = await connected([.vicinity])
        session.findTag()
        try await finish(session)
        XCTAssertEqual(session.tag?.isTypeV, true)
        session.readMemory()
        try await finish(session)
        XCTAssertEqual(session.capture?.bytes, Data((0..<112).map(UInt8.init)))
    }

    func testWatchReportsATagAndStopLeavesThePM5Idle() async throws {
        let (session, device) = await connected([])
        session.watch(.hid)
        for _ in 0..<100 where session.tag == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(session.tag?.uid, "2004E2C8A6")
        XCTAssertNotNil(session.operation)
        session.stop()
        try await finish(session)
        XCTAssertNil(session.problem)
        XCTAssertEqual(device.commands.suffix(4), [PM5Command.breakLoop, PM5Command.hfDropField, PM5Wire.Command.ping, PM5Command.hfDropField])
    }

    func testStopEndsASearchThatFindsNothing() async throws {
        let (session, _) = await connected([])
        session.findTag()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNotNil(session.operation)
        session.stop()
        try await finish(session)
        XCTAssertNil(session.problem)
        XCTAssertNil(session.tag)
    }

    func testUnpluggingEndsTheSessionAndAllowsReconnecting() async throws {
        for start in [{ $0.findTag() }, { $0.watch(.awid) }] as [(PM5USBSession) -> Void] {
            let (session, device) = await connected([])
            start(session)
            try await Task.sleep(for: .milliseconds(60))
            device.unplug()
            XCTAssertEqual(session.state, .disconnected)
            XCTAssertEqual(session.problem, "The PM5 was disconnected.")
            await session.connect(over: SimulatedPM5(cards: [.ntag215]))
            XCTAssertEqual(session.state, .connected)
            XCTAssertNil(session.operation)
        }
    }

    func testDisconnectingWhileConnectingReleasesThePort() async throws {
        let session = PM5USBSession(backupFolder: folder)
        let connecting = Task { await session.connect(over: SimulatedPM5()) }
        while session.state != .connecting { await Task.yield() }
        await session.disconnect()
        await connecting.value
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertNil(session.problem)
        await session.connect(over: SimulatedPM5())
        XCTAssertEqual(session.state, .connected)
    }

    func testDisconnectStopsAWatchAndReleasesThePort() async throws {
        let (session, device) = await connected([])
        session.watch(.em410x)
        try await Task.sleep(for: .milliseconds(60))
        await session.disconnect()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertNil(session.operation)
        XCTAssertNil(session.problem)
        let commands = device.commands.count
        session.findTag()
        XCTAssertEqual(device.commands.count, commands, "Nothing is sent after disconnecting")
    }
}

import Foundation
import PM5Wire
import XCTest
@testable import PM5DesktopCore

@MainActor
final class BatchTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    func testQuotedCellsBOMAndCRLFKeepLogicalRowNumbers() throws {
        let plan = try parse("\u{FEFF}LABEL;Text\r\n\"A; B\";\"hi, \"\"there\"\"\r\nnext\"\r\n\r\n;last\r\n")
        XCTAssertEqual(plan.rows.map(\.number), [2, 3, 4])
        XCTAssertEqual(plan.rows.map(\.name), ["A; B", "", ""])
        XCTAssertEqual(plan.rows.map(\.value), ["hi, \"there\"\r\nnext", "", "last"])
        XCTAssertEqual(plan.emptyCount, 1)
        XCTAssertTrue(plan.canStart)
        let tsv = try parse("Name\tURI\r\n\"Van\tOne\"\t\"https://example.com/a,b;c\"\r\n", ext: "tsv")
        XCTAssertEqual(tsv.rows.first?.name, "Van\tOne")
        XCTAssertEqual(tsv.rows.first?.content, .uri("https://example.com/a,b;c"))
    }

    func testTSVAllowsUnquotedCommasAndSemicolonsWithinCells() throws {
        let plan = try parse("alpha,beta;gamma,delta\tunused\nnext\tignored", ext: "tsv")
        XCTAssertEqual(plan.rows.map(\.content), [.text("alpha,beta;gamma,delta"), .text("next")])
    }

    func testHeaderlessUsesOnlyTheFirstColumnAndPreservesText() throws {
        let plan = try parse(" https://example.com/a ,ignored\n\"  plain, text  \",ignored\n")
        XCTAssertEqual(plan.rows.map(\.content), [.uri("https://example.com/a"), .text("  plain, text  ")])
        XCTAssertEqual(plan.rows.map(\.name), ["", ""])
    }

    func testInvalidLinkAndAmbiguousContentAreReportedBeforeStarting() throws {
        let plan = try parse("link,text,name\nexample.com,,missing scheme\n,valid,OK\n"
                             + "https://example.com,also text,ambiguous\n")
        XCTAssertEqual(plan.errorCount, 2)
        XCTAssertEqual(plan.rows[1].content, .text("valid"))
        XCTAssertFalse(plan.canStart)
    }

    func testMalformedOrUnboundedFilesAreRejected() throws {
        for csv in ["text\n\"unclosed", "text\n\"quoted\"junk", "text\nun\"quoted"] {
            XCTAssertThrowsError(try parse(csv))
        }
        XCTAssertThrowsError(try BatchPlan.parse(Data([0xFF]), fileExtension: "csv"))
        XCTAssertThrowsError(try BatchPlan.parse(Data(count: 5_000_001), fileExtension: "csv"))
        let maximumRows = "text\n" + String(repeating: "a\n", count: 5_000)
        XCTAssertEqual(try parse(maximumRows).rows.count, 5_000)
        XCTAssertThrowsError(try parse(maximumRows + "extra\n"))
        for ext in ["numbers", "xlsx"] {
            XCTAssertThrowsError(try parse("text", ext: ext)) { XCTAssertTrue($0.localizedDescription.contains("CSV")) }
        }
    }

    func testExactEncodedCapacityOfEachTag() throws {
        // 213: 4 record + 3 language + 3 TLV bytes. 215/216: 7 + 3 + 5.
        let sizes = [134, 135, 481, 482, 857, 858]
        let plan = try parse("text\n" + sizes.map { String(repeating: "é", count: $0 / 2) + ($0 % 2 == 0 ? "" : "a") }
            .joined(separator: "\n"))
        XCTAssertEqual(plan.rows.map(\.minimumTag), [.ntag213, .ntag215, .ntag215, .ntag216, .ntag216, nil])
        XCTAssertEqual(plan.errorCount, 1)
        let link = "https://www." + String(repeating: "a", count: 136)
        XCTAssertEqual(try parse("url\n" + link).rows.first?.minimumTag, .ntag213, "Use the compressed URI prefix")
    }

    func testBatchWritesDistinctTagsAndSavesBothBackups() async throws {
        let (session, device) = await connected()
        device.presentBatchTag(.ntag215, number: 1)
        let batch = try run("text\nFirst\nSecond")
        let original = device.ntag
        session.runBatch(batch)
        try await until { batch.results.count == 1 && batch.status == .replaceTag }
        XCTAssertEqual(batch.results.map(\.outcome), [.written])
        XCTAssertEqual(try ndef(in: device), ["First"])
        device.presentBatchTag(nil)
        try await until { batch.status == .waitingForTag }
        device.presentBatchTag(.ntag215, number: 1)
        try await until { batch.status == .replaceTag }
        XCTAssertEqual(try ndef(in: device), ["First"], "Presenting the same UID again must not change the first tag")
        device.presentBatchTag(.ntag215, number: 2)
        try await until { session.operation == nil }
        XCTAssertTrue(batch.isComplete)
        XCTAssertEqual(Set(batch.results.compactMap(\.uid)).count, 2)
        XCTAssertEqual(batch.results.map(\.outcome), [.written, .written])
        XCTAssertEqual(try ndef(in: device), ["Second"])
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let backups = try files.map(MemoryFile.open)
        XCTAssertEqual(backups.count, 2)
        XCTAssertEqual(backups.first { $0.uid == batch.results.first?.uid }?.bytes, original.prefix(512))
        XCTAssertEqual(device.commands.last, PM5Command.hfDropField)
    }

    func testTooSmallTagIsUntouchedAndRetryWritesTheFullCapacityOfALargerTag() async throws {
        let (session, device) = await connected()
        device.presentBatchTag(.ntag215, number: 1)
        let original = device.ntag
        let text = String(repeating: "a", count: 857)
        let batch = try run("text\n" + text)
        session.runBatch(batch)
        try await until { session.operation == nil }
        XCTAssertTrue(batch.failure?.contains("too small") == true)
        XCTAssertEqual(device.ntag, original)
        XCTAssertNil(session.backup)
        device.presentBatchTag(.ntag215, number: 2, model: .ntag216)
        session.runBatch(batch)
        try await until(timeout: .seconds(8)) { session.operation == nil }
        XCTAssertEqual(batch.results.map(\.outcome), [.failed, .written])
        XCTAssertEqual(try ndef(in: device), [text])
    }

    func testUnsupportedTagStaysPendingUntilSkipped() async throws {
        let (session, device) = await connected()
        device.presentBatchTag(.classic, number: 1)
        let batch = try run("text\nFirst\nSecond")
        session.runBatch(batch)
        try await until { session.operation == nil }
        XCTAssertEqual(batch.current?.number, 2)
        XCTAssertNotNil(batch.failure)
        XCTAssertEqual(batch.results.first?.uid, "DEADBEEF")
        XCTAssertEqual(batch.results.first?.outcome, .failed)
        batch.skipFailedRow()
        device.presentBatchTag(.ntag215, number: 1)
        session.runBatch(batch)
        try await until { session.operation == nil }
        XCTAssertTrue(batch.isComplete)
        XCTAssertEqual(batch.results.map(\.outcome), [.failed, .skipped, .written])
        XCTAssertEqual(try ndef(in: device), ["Second"])
    }

    func testTagRemovedDuringWriteRetriesItsOwnRowButNoLaterRow() async throws {
        let (session, device) = await connected()
        device.presentBatchTag(.ntag215, number: 1)
        device.removesTagDuringWrite = true
        let transfer = try run("text\nFirst")
        session.runBatch(transfer)
        try await until { session.operation == nil }
        XCTAssertEqual(transfer.current?.number, 2)
        XCTAssertTrue(transfer.failure?.contains("incomplete data") == true)
        XCTAssertEqual(session.state, .connected)
        XCTAssertNotNil(session.backup)

        // The same tag may try its own row again: its memory was saved before the first write.
        device.presentBatchTag(.ntag215, number: 1)
        session.runBatch(transfer)
        try await until { session.operation == nil }
        XCTAssertTrue(transfer.isComplete)
        XCTAssertEqual(transfer.results.map(\.outcome), [.failed, .written])
        XCTAssertEqual(try ndef(in: device), ["First"])

        // A tag that failed a row must not quietly take a later one.
        let later = try run("text\nFirst\nSecond")
        device.removesTagDuringWrite = true
        device.presentBatchTag(.ntag215, number: 3)
        session.runBatch(later)
        try await until { session.operation == nil }
        XCTAssertEqual(later.results.map(\.outcome), [.failed])
        later.skipFailedRow()
        device.presentBatchTag(.ntag215, number: 3)
        session.runBatch(later)
        try await until { later.status == .replaceTag }
        device.presentBatchTag(.ntag215, number: 4)
        try await until { session.operation == nil }
        XCTAssertTrue(later.isComplete)
        XCTAssertEqual(later.results.map(\.outcome), [.failed, .skipped, .written])
        XCTAssertEqual(Set(later.results.compactMap(\.uid)).count, 2)
    }

    func testAThatFailedARowStaysOutOfLaterRowsAfterAnotherTagCompletesIt() async throws {
        let (session, device) = await connected()
        let batch = try run("text\nFirst\nSecond\nThird")
        // Row 1 goes onto tag 1, which is then lifted.
        device.presentBatchTag(.ntag215, number: 1)
        session.runBatch(batch)
        try await until { batch.status == .replaceTag }
        XCTAssertEqual(batch.results.map(\.outcome), [.written])
        // Row 2: tag 2 is lifted mid-write, so it fails and may only ever retry row 2.
        device.presentBatchTag(nil)
        device.removesTagDuringWrite = true
        device.presentBatchTag(.ntag215, number: 2)
        session.runBatch(batch)
        try await until { session.operation == nil }
        XCTAssertEqual(batch.results.map(\.outcome), [.written, .failed])
        // Row 2 is completed by tag 3. Tag 2 must then stay out of row 3.
        device.presentBatchTag(.ntag215, number: 3)
        session.runBatch(batch)
        try await until { batch.status == .replaceTag }
        XCTAssertEqual(batch.results.map(\.outcome), [.written, .failed, .written])
        // Offer tag 2 again for row 3: it must be refused until another tag arrives.
        device.presentBatchTag(nil)
        try await until { batch.status == .waitingForTag }
        device.presentBatchTag(.ntag215, number: 2)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(batch.status, .replaceTag, "The tag that failed row 2 must not write row 3")
        XCTAssertEqual(batch.results.map(\.outcome), [.written, .failed, .written])
        device.presentBatchTag(.ntag215, number: 4)
        try await until { session.operation == nil }
        XCTAssertTrue(batch.isComplete)
        XCTAssertEqual(batch.results.map(\.outcome), [.written, .failed, .written, .written])
    }

    func testUnplugWhileWaitingPausesWithoutRecordingAWriteAttempt() async throws {
        let (session, device) = await connected()
        device.presentBatchTag(nil)
        let batch = try run("text\nFirst")
        session.runBatch(batch)
        try await until { device.commands.contains(PM5TypeA.reader) }
        device.unplug()
        try await until { session.operation == nil }
        XCTAssertEqual(batch.status, .paused)
        XCTAssertEqual(batch.current?.number, 2)
        XCTAssertTrue(batch.results.isEmpty)
    }

    func testUnplugDuringWriteThenReconnectRetainsCurrentRowAndUsedUIDs() async throws {
        let (session, device) = await connected()
        device.presentBatchTag(.ntag215, number: 1)
        device.unplugsDuringWrite = true
        let batch = try run("text\nFirst")
        session.runBatch(batch)
        try await until { session.operation == nil }
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(batch.current?.number, 2)
        XCTAssertNotNil(session.backup)
        XCTAssertEqual(batch.results.map(\.outcome), [.failed])
        // After a reconnect the batch remembers which tags were written, and goes on with the row that failed.
        let nextDevice = SimulatedPM5()
        nextDevice.presentBatchTag(.ntag215, number: 1)
        await session.connect(over: nextDevice)
        session.runBatch(batch)
        try await until { session.operation == nil }
        XCTAssertTrue(batch.isComplete)
        XCTAssertEqual(batch.results.map(\.outcome), [.failed, .written])
        XCTAssertEqual(try ndef(in: nextDevice), ["First"])
    }

    func testAWrittenTagIsNeverWrittenAgainAfterAReconnect() async throws {
        let (session, device) = await connected()
        let batch = try run("text\nFirst\nSecond")
        device.presentBatchTag(.ntag215, number: 1)
        session.runBatch(batch)
        try await until { batch.status == .replaceTag }
        device.unplug()
        try await until { session.operation == nil }
        let nextDevice = SimulatedPM5()
        nextDevice.presentBatchTag(.ntag215, number: 1)
        await session.connect(over: nextDevice)
        session.runBatch(batch)
        try await until { device.commands.contains(PM5TypeA.reader) || nextDevice.commands.contains(PM5TypeA.reader) }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(batch.status, .replaceTag, "The tag written before must not take the second row")
        XCTAssertTrue(batch.results.map(\.outcome) == [.written])
        nextDevice.presentBatchTag(.ntag215, number: 2)
        try await until { session.operation == nil }
        XCTAssertTrue(batch.isComplete)
        XCTAssertEqual(batch.results.map(\.outcome), [.written, .written])
    }

    func testStopRequestedDuringWriteFinishesThatTagAndCanContinue() async throws {
        let (session, device) = await connected()
        device.presentBatchTag(.ntag215, number: 1)
        let batch = try run("text\nFirst\nSecond")
        session.runBatch(batch) { outcome in
            if outcome == .written { XCTAssertTrue(session.stopRequested) }
        }
        try await until { session.backup != nil && session.operation != nil }
        session.stop()
        try await until { session.operation == nil }
        XCTAssertEqual(batch.current?.number, 3)
        XCTAssertEqual(batch.results.map(\.outcome), [.written])
        XCTAssertEqual(try ndef(in: device), ["First"])
        device.presentBatchTag(.ntag215, number: 2)
        session.runBatch(batch)
        try await until { session.operation == nil }
        XCTAssertTrue(batch.isComplete)
        XCTAssertEqual(try ndef(in: device), ["Second"])
    }

    func testExportKeepsColumnsAndNeutralizesFormulas() async throws {
        let (session, device) = await connected()
        device.presentBatchTag(.ntag215, number: 1)
        let batch = try run("name,text\n\"=SUM(1,2)\",\" \t@call\r\n\"\"quoted\"\"\"\n")
        let header = "row,name,content,tag_uid,result,time_utc\r\n"
        XCTAssertEqual(String(data: batch.csv(), encoding: .utf8), header)
        session.runBatch(batch)
        try await until { session.operation == nil }
        let csv = try XCTUnwrap(String(data: batch.csv(), encoding: .utf8))
        let uid = try XCTUnwrap(batch.results.first?.uid)
        let fields = "2,\"'=SUM(1,2)\",\"' \t@call\r\n\"\"quoted\"\"\",0x\(uid),\"Written and verified\","
        XCTAssertTrue(csv.hasPrefix(header + fields))
        let timestamp = String(csv.dropLast().split(separator: ",").last ?? "")
        XCTAssertNotNil(ISO8601DateFormatter().date(from: timestamp))
    }

    private func parse(_ csv: String, ext: String = "csv") throws -> BatchPlan {
        try BatchPlan.parse(Data(csv.utf8), fileExtension: ext)
    }

    private func run(_ csv: String) throws -> BatchRun { BatchRun(plan: try parse(csv)) }

    private func connected() async -> (PM5USBSession, SimulatedPM5) {
        let device = SimulatedPM5()
        let session = PM5USBSession(backupFolder: folder)
        await session.connect(over: device)
        XCTAssertEqual(session.state, .connected, session.problem ?? "")
        return (session, device)
    }

    private func ndef(in device: SimulatedPM5) throws -> [String] {
        try PM5NDEF.parseType2(device.ntag.dropFirst(16)).map(\.value)
    }

    private func until(timeout: Duration = .seconds(4), file: StaticString = #filePath, line: UInt = #line,
                       _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard condition() else {
            XCTFail("Batch did not reach the expected state", file: file, line: line)
            throw CocoaError(.executableLoad)
        }
    }
}

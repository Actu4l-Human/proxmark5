import XCTest
@testable import PM5Wire
final class PM5DownloadReceiptTests: XCTestCase {
    private func reply(_ data: Data, status: Int8 = 0, command: UInt16 = PM5Command.downloadBigBuf) -> PM5Reply {
        PM5Reply(command: command, status: status, reason: 0, payload: data)
    }
    func testReceiptVerifiesActualDownloadLength() throws {
        let response = reply(Data(PM5Wire.le32(4096) + PM5Wire.le32(4096)))
        let receipt = try PM5DownloadReceipt(reply: response, requestedBytes: 4096)
        XCTAssertEqual(receipt.bytesSent, 4096)
        XCTAssertEqual(receipt.reportedTraceLength, 4096)
    }
    func testRejectsShortOrUnsuccessfulDownload() throws {
        let mismatch = reply(Data(PM5Wire.le32(2000) + PM5Wire.le32(4096)))
        XCTAssertThrowsError(try PM5DownloadReceipt(reply: mismatch, requestedBytes: 4096))
        XCTAssertThrowsError(try PM5DownloadReceipt(reply: reply(Data([1,2,3])), requestedBytes: 4096))
        XCTAssertThrowsError(try PM5DownloadReceipt(reply: reply(Data(PM5Wire.le32(4096) + PM5Wire.le32(4096)),status: -4), requestedBytes: 4096))
        XCTAssertThrowsError(try PM5DownloadReceipt(reply: reply(Data(PM5Wire.le32(4096) + PM5Wire.le32(4096)),command: PM5Command.downloadedBigBuf), requestedBytes: 4096))
    }
    func testRejectsMalformedTraceTail() throws {
        var trace = Data(PM5Wire.le32(100) + PM5Wire.le16(10) + PM5Wire.le16(1))
        trace.append(contentsOf: [0x26, 0x00]) // one-byte payload and parity byte
        XCTAssertEqual(try PM5Trace.decode(trace).count, 1)
        trace.append(0xAB)
        XCTAssertThrowsError(try PM5Trace.decode(trace))
    }
}

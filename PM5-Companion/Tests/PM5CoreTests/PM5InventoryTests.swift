import Foundation
import XCTest
@testable import PM5Wire

final class PM5InventoryTests: XCTestCase {
    func testHeldTagStaysOnePresentationUntilTwoMissesInItsOwnFamily() throws {
        let key = try XCTUnwrap(PM5InventoryKey(family: .hfA, uid: "04112233"))
        let sample = PM5InventorySample(key: key, atqa: "0400", sak: "08")
        let start = Date(timeIntervalSince1970: 100)
        var scan = PM5InventoryAccumulator(families: [.hfA, .nfcV], target: nil, startedAt: start)

        XCTAssertEqual(scan.record(.hfA, sample, at: start), .firstSeen)
        XCTAssertNil(scan.record(.hfA, sample, at: start.addingTimeInterval(1)))
        _ = scan.record(.nfcV, nil, at: start)
        _ = scan.record(.nfcV, nil, at: start)
        _ = scan.record(.hfA, nil, at: start)
        XCTAssertNil(scan.record(.hfA, sample, at: start.addingTimeInterval(2)))
        _ = scan.record(.hfA, nil, at: start)
        _ = scan.record(.hfA, nil, at: start)
        XCTAssertEqual(scan.record(.hfA, sample, at: start.addingTimeInterval(5)), .returned)

        let saved = try XCTUnwrap(scan.session.observations.first)
        XCTAssertEqual(scan.session.observations.count, 1)
        XCTAssertEqual(saved.readCount, 4)
        XCTAssertEqual(saved.presentationCount, 2)
        XCTAssertEqual(saved.firstSeen, start)
        XCTAssertEqual(saved.lastSeen, start.addingTimeInterval(5))
    }

    func testFinderSignalsOnlyTheRequestedFamilyAndUID() throws {
        let target = try XCTUnwrap(PM5InventoryKey(family: .nfcV, uid: "E004112233445566"))
        let other = try XCTUnwrap(PM5InventoryKey(family: .nfcV, uid: "E004112233445577"))
        var scan = PM5InventoryAccumulator(families: [.nfcV], target: target, startedAt: Date())
        XCTAssertEqual(scan.record(.nfcV, .init(key: other), at: Date()), .firstSeen)
        XCTAssertEqual(scan.record(.nfcV, .init(key: target), at: Date()), .targetFound)
        XCTAssertTrue(scan.session.foundTarget)
        XCTAssertNil(PM5InventoryKey(family: .hfA, uid: target.uid), "An NFC-V UID cannot become an HF-A key")
    }

    func testRecognitionSeparatesProtocolHintsFromManufacturerClaims() throws {
        let short = try XCTUnwrap(PM5InventoryKey(family: .hfA, uid: "04112233"))
        XCTAssertNil(PM5InventorySample(key: short, atqa: "0400", sak: "08").manufacturerHint)
        let long = try XCTUnwrap(PM5InventoryKey(family: .hfA, uid: "04112233445566"))
        let candidate = PM5InventorySample(key: long, atqa: "4400", sak: "00")
        XCTAssertEqual(candidate.protocolHint, .type2Candidate)
        XCTAssertEqual(candidate.manufacturerHint, "NXP Semiconductors")
        XCTAssertEqual(PM5InventorySample(key: long, atqa: "0400", sak: "00").protocolHint, .unclassified)
        XCTAssertEqual(PM5InventorySample(key: long, atqa: "0044", sak: "00").protocolHint, .unclassified)
        XCTAssertEqual(PM5InventorySample(key: long, atqa: "4400", sak: "20").protocolHint, .isoDEPAdvertised)
        let vicinity = try XCTUnwrap(PM5InventoryKey(family: .nfcV, uid: "E007112233445566"))
        XCTAssertEqual(PM5InventorySample(key: vicinity).manufacturerHint, "Texas Instruments")
        let unknown = try XCTUnwrap(PM5InventoryKey(family: .nfcV, uid: "E0FF112233445566"))
        XCTAssertNil(PM5InventorySample(key: unknown).manufacturerHint)
    }

    func testTypeAOnlyTreatsWellFormedZeroSelectionAsAMiss() throws {
        func response(_ payload: [UInt8]) -> PM5Reply {
            PM5Reply(command: PM5TypeA.reader, status: 0, reason: 0, payload: Data(payload))
        }
        XCTAssertNil(try PM5TagRecognition.parseTypeA(response([0, 0, 0, 0])))
        let emptyCard = [UInt8](repeating: 0, count: 271)
        XCTAssertNil(try PM5TagRecognition.parseTypeA(response([15, 1, 0, 0] + emptyCard)))
        XCTAssertNil(try PM5TagRecognition.parseTypeA(response([15, 1, 3, 0] + emptyCard)))
        XCTAssertThrowsError(try PM5TagRecognition.parseTypeA(response([1, 0, 0, 0])))
        XCTAssertThrowsError(try PM5TagRecognition.parseTypeA(response([0, 0, 1, 0])))
        XCTAssertThrowsError(try PM5TagRecognition.parseTypeA(response([0, 0, 0])))
        XCTAssertThrowsError(try PM5TagRecognition.parseTypeA(response([0, 0, 0, 1])))
        var card = [UInt8](repeating: 0, count: 19)
        card[0...3] = [0x04, 0x11, 0x22, 0x33]
        card[10] = 4
        XCTAssertEqual(try PM5TagRecognition.parseTypeA(response([19, 0, 2, 0] + card))?.uid, "04112233")
        card[10] = 5
        XCTAssertThrowsError(try PM5TagRecognition.parseTypeA(response([19, 0, 2, 0] + card)))
    }

    func testCSVKeepsNumericUIDsAsTextAndOmitsRawSelectionMetadata() throws {
        let start = Date(timeIntervalSince1970: 0)
        let key = try XCTUnwrap(PM5InventoryKey(family: .hfA, uid: "00112233445566"))
        var scan = PM5InventoryAccumulator(families: [.hfA], target: nil, startedAt: start)
        _ = scan.record(.hfA, .init(key: key, atqa: "4400", sak: "00"), at: start)
        XCTAssertEqual(String(decoding: scan.session.csv(), as: UTF8.self),
                       "family,uid_hex,first_seen_utc,last_seen_utc,reads,presentations\r\n"
                       + "HF-A,0x00112233445566,1970-01-01T00:00:00Z,1970-01-01T00:00:00Z,1,1\r\n")
    }
}

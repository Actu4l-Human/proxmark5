import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

final class PM5MemoryInspectorTests: XCTestCase {
    func testComparisonReportsByteValuesAndTailDirection() {
        let original = Data([0x41, 0x00, 0x7E])
        let current = Data([0x41, 0xFF, 0x7E, 0x20])
        let additions = PM5MemoryInspector.rows(page: 0, current: current, baseline: original)
        XCTAssertEqual(additions.first?.differences, [
            .init(offset: 1, before: 0x00, after: 0xFF), .init(offset: 3, before: nil, after: 0x20)
        ])
        XCTAssertEqual(additions.first?.current, current)
        XCTAssertEqual(additions.first?.baseline, original)
        XCTAssertEqual(PM5MemoryInspector.ascii(current), "A.~ ")
        let removals = PM5MemoryInspector.rows(page: 0, current: original, baseline: current)
        XCTAssertEqual(removals.first?.differences, [
            .init(offset: 1, before: 0xFF, after: 0x00), .init(offset: 3, before: 0x20, after: nil)
        ])
    }

    func testPagingReachesSparseChangesAndRemovedTailAtFullSize() throws {
        var before = Data(repeating: 0, count: 1_048_576)
        before[1_048_575] = 0x0A
        var now = Data(repeating: 0, count: 300)
        now[257] = 0x52
        let summary = PM5MemoryInspector.summary(current: now, baseline: before)
        XCTAssertEqual(summary.changed, 1)
        XCTAssertEqual(summary.added, 0)
        XCTAssertEqual(summary.removed, 1_048_276)
        XCTAssertEqual(Array(summary.changedPages.prefix(2)), [1, 2])
        XCTAssertEqual(summary.changedPages.last, 4_095)
        let final = try XCTUnwrap(PM5MemoryInspector.rows(page: 4_095, current: now, baseline: before).last)
        XCTAssertEqual(final.offset, 1_048_568)
        XCTAssertEqual(final.current, Data())
        XCTAssertEqual(final.differences.last, .init(offset: 1_048_575, before: 0x0A, after: nil))
        XCTAssertEqual(PM5MemoryInspector.hexOffset(final.offset), "0x0FFFF8")
        XCTAssertTrue(PM5MemoryInspector.rows(page: 4_096, current: now, baseline: before).isEmpty)
    }

    func testAbsolutePositionsAreRelativeToSnapshotNotDataSlice() throws {
        let container = Data([0xFF, 0x12, 0x34, 0xFF])
        let row = try XCTUnwrap(PM5MemoryInspector.rows(page: 0, current: container[1..<3]).first)
        XCTAssertEqual(row.offset, 0)
        XCTAssertEqual(row.current, Data([0x12, 0x34]))
        XCTAssertNil(row.baseline)
        XCTAssertTrue(row.differences.isEmpty)
    }

    func testType2LayoutRequiresFullMatchingSnapshotAndSupportedContainer() {
        var memory = Data(repeating: 0, count: 32)
        memory.replaceSubrange(12..<16, with: [0xE1, 0x10, 0x02, 0x00])
        let regions = PM5MemoryInspector.type2Regions(family: "NFC Type 2", bytes: memory)
        XCTAssertEqual(regions.map(\.range), [0..<9, 9..<10, 10..<12, 12..<16, 16..<32])
        XCTAssertTrue(PM5MemoryInspector.type2Regions(family: "Imported binary", bytes: memory).isEmpty)
        XCTAssertTrue(PM5MemoryInspector.type2Regions(family: "Type 2 pre-write backup", bytes: memory).isEmpty)
        XCTAssertTrue(PM5MemoryInspector.type2Regions(family: "NFC Type 2", bytes: memory.dropLast()).isEmpty)
        memory[13] = 0x20
        XCTAssertTrue(PM5MemoryInspector.type2Regions(family: "NFC Type 2", bytes: memory).isEmpty)
    }

    func testHexJumpRejectsPartialAndOutOfRangeOffsets() {
        XCTAssertEqual(PM5MemoryInspector.offset(from: " 0x00a1 ", byteCount: 200), 161)
        XCTAssertNil(PM5MemoryInspector.offset(from: "00a1", byteCount: 161))
        XCTAssertNil(PM5MemoryInspector.offset(from: "+12", byteCount: 200))
        XCTAssertNil(PM5MemoryInspector.offset(from: "0001junk", byteCount: 200))
        XCTAssertNil(PM5MemoryInspector.offset(from: "fffffffffffffffff", byteCount: 200))
    }
}

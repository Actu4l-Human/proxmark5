import Foundation
import XCTest
@testable import PM5Wire

private enum ELF {
    static let programs = 52
    static let secondLoad = programs + 32
    static let bss = programs + 64
    static let sections = 0xC00
    static let stringSection = sections + 40
    static let textSection = sections + 80
    static let versionSection = sections + 120
    static let strings = 0xD00
    static let firstData = 0x100
    static let secondData = 0xA00
    static let versionData = 0x180
    static let bootphaseName: UInt32 = 32
    static let textName: UInt32 = 44
}

// Two file-backed loads share the final sector; the second runs from RAM but lives in flash.
func makePM5ELF() -> Data {
    let names = Data("\0.shstrtab\0.version_information\0.bootphase1\0.text\0".utf8)
    var elf = Data(repeating: 0, count: ELF.strings + names.count)
    elf.replaceSubrange(0..<7, with: [0x7F, 0x45, 0x4C, 0x46, 1, 1, 1])
    setELF16(2, at: 16, in: &elf) // ET_EXEC
    setELF16(40, at: 18, in: &elf) // EM_ARM
    setELF32(1, at: 20, in: &elf)
    setELF32(0x0800_4201, at: 24, in: &elf)
    setELF32(UInt32(ELF.programs), at: 28, in: &elf)
    setELF32(UInt32(ELF.sections), at: 32, in: &elf)
    setELF16(52, at: 40, in: &elf)
    setELF16(32, at: 42, in: &elf)
    setELF16(3, at: 44, in: &elf)
    setELF16(40, at: 46, in: &elf)
    setELF16(4, at: 48, in: &elf)
    setELF16(1, at: 50, in: &elf)

    // Type, file offset, virtual and physical addresses, file and memory sizes, flags, alignment.
    setELFWords([1, UInt32(ELF.firstData), 0x0800_4000, 0x0800_4000, 0x900, 0x900, 5, 4],
                at: ELF.programs, in: &elf)
    setELFWords([1, UInt32(ELF.secondData), 0x2000_0000, 0x0800_4900, 0x124, 0x124, 6, 4],
                at: ELF.secondLoad, in: &elf)
    setELFWords([1, 0, 0x2000_0124, 0x2000_0124, 0, 0x80, 6, 4], at: ELF.bss, in: &elf)
    elf.replaceSubrange(ELF.firstData..<ELF.secondData, with: Data(repeating: 0xA5, count: 0x900))
    setELFWords([0x2007_FFD8, 0x0800_4201], at: ELF.firstData, in: &elf)
    elf.replaceSubrange(ELF.secondData..<(ELF.secondData + 0x124), with: Data(repeating: 0x5A, count: 0x124))

    setELFWords([1, 3, 0, 0, UInt32(ELF.strings), UInt32(names.count), 0, 0, 1, 0],
                at: ELF.stringSection, in: &elf)
    setELFWords([ELF.textName, 1, 6, 0x0800_4000, UInt32(ELF.firstData), 0x80, 0, 0, 4, 0],
                at: ELF.textSection, in: &elf)
    setELFWords([11, 1, 2, 0x0800_4080, UInt32(ELF.versionData), 97, 0, 0, 4, 0],
                at: ELF.versionSection, in: &elf)
    elf.replaceSubrange(ELF.strings..<elf.count, with: names)
    let version = ELF.versionData
    elf.resetBytes(in: version..<(version + 97))
    setELF32(0x5635_4D50, at: version, in: &elf) // PM5V
    elf[version + 4] = 1
    elf[version + 5] = 1
    elf[version + 6] = 2
    for (offset, text) in [(7, "Iceman/master/v4-test-gc1dc5df9e"), (57, "2026-12-20 08:00:00"), (87, "b72d65a9")] {
        let start = version + offset
        elf.replaceSubrange(start..<(start + text.utf8.count), with: text.utf8)
    }
    return elf
}

final class PM5OSImageTests: XCTestCase {
    func testMergesContiguousLoadsAtPhysicalAddressesWithoutPaddingTheTail() throws {
        let elf = makePM5ELF()
        let image = try PM5OSImage(elf: elf)
        XCTAssertEqual(image.segments.map(\.address), [0x0800_4000])
        XCTAssertEqual(image.segments.map(\.bytes), [Data(elf[0x100..<0xB24])])
        XCTAssertEqual(image.sectorCount, 2)
        XCTAssertEqual(image.label, "Iceman/master/v4-test-gc1dc5df9e")
        XCTAssertEqual(image.clean, 2)
        XCTAssertEqual(image.buildTime, "2026-12-20 08:00:00")
        XCTAssertEqual(image.sourceHash, "b72d65a9")
        XCTAssertEqual(image.expectedOSLine, "Iceman/master/v4-test-gc1dc5df9e-suspect 2026-12-20 08:00:00 b72d65a9")
    }

    func testFillsGapWithinSharedSectorWithErasedBytes() throws {
        var elf = makePM5ELF()
        setELF32(0x0800_4920, at: ELF.secondLoad + 12, in: &elf)
        let image = try PM5OSImage(elf: elf)
        let expected = Data(elf[0x100..<0xA00]) + Data(repeating: 0xFF, count: 0x20) + Data(elf[0xA00..<0xB24])
        XCTAssertEqual(image.segments.map(\.address), [0x0800_4000])
        XCTAssertEqual(image.segments.map(\.bytes), [expected])
        XCTAssertEqual(image.sectorCount, 2)
    }

    func testStartsNewSegmentAtDifferentSectorWithoutIncludingUntouchedSectors() throws {
        let cases: [(UInt32, UInt32, Int)] = [(0x0800_5000, 0x0800_5000, 0), (0x0800_5904, 0x0800_5800, 0x104)]
        for (load, base, prefix) in cases {
            var elf = makePM5ELF()
            setELF32(load, at: ELF.secondLoad + 12, in: &elf)
            let image = try PM5OSImage(elf: elf)
            let second = Data(repeating: 0xFF, count: prefix) + Data(elf[0xA00..<0xB24])
            XCTAssertEqual(image.segments.map(\.address), [0x0800_4000, base])
            XCTAssertEqual(image.segments.map(\.bytes), [Data(elf[0x100..<0xA00]), second])
            XCTAssertEqual(image.sectorCount, 3)
        }
    }

    func testLoadEndingAtSectorBoundaryDoesNotShareNextSector() throws {
        var elf = makePM5ELF()
        setELF32(0x800, at: ELF.programs + 16, in: &elf)
        setELF32(0x800, at: ELF.programs + 20, in: &elf)
        let image = try PM5OSImage(elf: elf)
        let second = Data(repeating: 0xFF, count: 0x100) + Data(elf[0xA00..<0xB24])
        XCTAssertEqual(image.segments.map(\.address), [0x0800_4000, 0x0800_4800])
        XCTAssertEqual(image.segments.map(\.bytes), [Data(elf[0x100..<0x900]), second])
        XCTAssertEqual(image.sectorCount, 2)
    }

    func testAllowsLoadEndingExactlyAtFlashLimit() throws {
        var elf = makePM5ELF()
        setELF32(0x080F_FEDC, at: ELF.secondLoad + 12, in: &elf)
        let image = try PM5OSImage(elf: elf)
        XCTAssertEqual(image.segments.map(\.address), [0x0800_4000, 0x080F_F800])
        XCTAssertEqual(image.segments.last?.bytes.count, 0x800)
        XCTAssertEqual(image.sectorCount, 3)
    }

    func testRejectsUnsupportedELFHeaders() {
        let valid = makePM5ELF()
        let message = "Choose the PM5 fullimage.elf built by PM5-Updates."
        assertRejected(Data(valid.prefix(51)), "short ELF header", message: message)
        for offset in [0, 1, 2, 3, 4, 5] {
            var elf = valid
            elf[offset] = 0
            assertRejected(elf, "invalid identification byte at \(offset)", message: message)
        }
        let fields: [(Int, UInt16)] = [(16, 1), (18, 62), (42, 31), (46, 39)]
        for (offset, value) in fields {
            var elf = valid
            setELF16(value, at: offset, in: &elf)
            assertRejected(elf, "unsupported header field at \(offset)", message: message)
        }
        var elf = valid
        setELF32(2, at: 20, in: &elf)
        assertRejected(elf, "unsupported ELF version", message: message)
    }

    func testRejectsOutOfBoundsTablesAndSectionData() {
        let valid = makePM5ELF()
        let size = UInt32(valid.count)
        let cases: [(String, Int, UInt32)] = [
            ("program table offset", 28, .max),
            ("program table end", 28, size - 3 * 32 + 1),
            ("section table offset", 32, .max),
            ("section table end", 32, size - 4 * 40 + 1),
            ("string table offset", ELF.stringSection + 16, .max),
            ("string table size", ELF.stringSection + 20, size - UInt32(ELF.strings) + 1),
            ("version name outside string table", ELF.versionSection, .max),
            ("version data offset", ELF.versionSection + 16, size - 96),
            ("version data size", ELF.versionSection + 20, .max),
        ]
        for (name, offset, value) in cases {
            var elf = valid
            setELF32(value, at: offset, in: &elf)
            assertRejected(elf, name)
        }
        for offset in [44, 48, 50] {
            var elf = valid
            setELF16(.max, at: offset, in: &elf)
            assertRejected(elf, "table count or index at \(offset)")
        }
    }

    func testRejectsInvalidLoadHeaders() {
        let valid = makePM5ELF()
        let cases: [(String, Int, UInt32)] = [
            ("mismatched file and memory sizes", ELF.secondLoad + 20, 0x125),
            ("file data past EOF", ELF.secondLoad + 4, UInt32(valid.count) - 0x124 + 1),
            ("file offset beyond EOF", ELF.secondLoad + 4, .max),
            ("overlapping physical ranges", ELF.secondLoad + 12, 0x0800_48FC),
            ("writable virtual address in flash", ELF.secondLoad + 8, 0x0800_4900),
        ]
        for (name, offset, value) in cases {
            var elf = valid
            setELF32(value, at: offset, in: &elf)
            assertRejected(elf, name)
        }
        var elf = valid
        setELF32(.max, at: ELF.secondLoad + 16, in: &elf)
        setELF32(.max, at: ELF.secondLoad + 20, in: &elf)
        assertRejected(elf, "load sizes extend beyond EOF")

        elf = valid
        setELF32(0x0800_6000, at: ELF.secondLoad + 12, in: &elf)
        setELFWords([1, UInt32(ELF.secondData) + 0x120, 0x2000_0124, 0x0800_5000, 4, 4, 6, 4],
                    at: ELF.bss, in: &elf)
        assertRejected(elf, "descending non-overlapping physical ranges after the first OS sector")
    }

    func testRejectsWritesOutsideOSRange() {
        let message = "This image writes outside the PM5 OS area (bootrom images are not supported)."
        var elf = makePM5ELF()
        setELF32(0x0800_0000, at: ELF.programs + 12, in: &elf)
        assertRejected(elf, "bootrom physical address", message: message)
        let addresses: [UInt32] = [0x080F_FEE0, 0xFFFF_FFFC]
        for address in addresses {
            elf = makePM5ELF()
            setELF32(address, at: ELF.secondLoad + 12, in: &elf)
            assertRejected(elf, "load end beyond flash", message: message)
        }
    }

    func testRequiresAtLeastOneLoadStartingInFirstOSSector() {
        var elf = makePM5ELF()
        setELF32(0, at: ELF.programs, in: &elf)
        setELF32(0x0800_5000, at: ELF.secondLoad + 12, in: &elf)
        assertRejected(elf, "first loaded sector is not the first OS sector")
        setELF32(0, at: ELF.secondLoad, in: &elf)
        assertRejected(elf, "no file-backed loads")
    }

    func testRequiresActualOSVectorsAndExecutableResetCodeBeforeSectorPadding() {
        for (offset, value) in [(ELF.programs + 12, UInt32(0x0800_4004)),
                                (ELF.firstData, 0xFFFF_FFFF), (ELF.firstData, 0x2007_FFD9),
                                (ELF.firstData + 4, 0x0800_4200), (ELF.firstData + 4, 0x0800_0001),
                                (ELF.firstData + 4, 0x0800_4901), (ELF.firstData + 4, 0x0800_4F01),
                                (ELF.programs + 24, 4)] {
            var elf = makePM5ELF()
            setELF32(value, at: offset, in: &elf)
            assertRejected(elf, "invalid vector or load at \(offset): \(value)")
        }
        var truncated = makePM5ELF()
        setELFWords([4, 4], at: ELF.programs + 16, in: &truncated)
        assertRejected(truncated, "only the initial stack pointer is present")
    }

    func testVersionMustBeMappedInFullAtItsDeclaredAddress() {
        var elf = makePM5ELF()
        let detached = elf.count
        elf.append(elf[ELF.versionData..<(ELF.versionData + 97)])
        setELF32(UInt32(detached), at: ELF.versionSection + 16, in: &elf)
        elf[ELF.versionData] = 0
        assertRejected(elf, "a valid label appended outside the load cannot authorize the flashed bytes")

        elf = makePM5ELF()
        setELF32(0x0800_4084, at: ELF.versionSection + 12, in: &elf)
        assertRejected(elf, "the file offset and flash address must agree")

        elf = makePM5ELF()
        let partial = ELF.secondData - 96
        let descriptor = Data(elf[ELF.versionData..<(ELF.versionData + 97)])
        elf.replaceSubrange(partial..<(partial + 97), with: descriptor)
        setELFWords([0x0800_48A0, UInt32(partial)], at: ELF.versionSection + 12, in: &elf)
        assertRejected(elf, "the last byte belongs to a separate RAM load")
    }

    func testRejectsBootromSectionBeforeVersionSection() {
        var elf = makePM5ELF()
        setELF32(ELF.bootphaseName, at: ELF.textSection, in: &elf)
        assertRejected(elf, "boot phase takes precedence over later OS metadata", message: "This is a bootrom image.")
    }

    func testFirstVersionSectionTakesPrecedenceOverLaterBootromSection() throws {
        var elf = makePM5ELF()
        let versionHeader = Data(elf[ELF.versionSection..<(ELF.versionSection + 40)])
        elf.replaceSubrange(ELF.textSection..<(ELF.textSection + 40), with: versionHeader)
        setELF32(ELF.bootphaseName, at: ELF.versionSection, in: &elf)
        let image = try PM5OSImage(elf: elf)
        XCTAssertEqual(image.label, "Iceman/master/v4-test-gc1dc5df9e")
    }

    func testRejectsMissingOrInvalidVersionInformation() {
        var elf = makePM5ELF()
        setELF32(ELF.textName, at: ELF.versionSection, in: &elf)
        assertRejected(elf, "missing version section", message: "This image has no version information.")

        elf = makePM5ELF()
        setELF32(0x5633_4D50, at: ELF.versionData, in: &elf) // PM3V
        assertRejected(elf, "wrong platform magic", message: "This image is not built for the PM5.")

        elf = makePM5ELF()
        setELF32(96, at: ELF.versionSection + 20, in: &elf)
        assertRejected(elf, "short version section")
        let fields: [(Int, UInt8)] = [(4, 2), (5, 0)]
        for (offset, value) in fields {
            elf = makePM5ELF()
            elf[ELF.versionData + offset] = value
            assertRejected(elf, "unsupported or absent version information at \(offset)")
        }
    }

    func testRealPM5Image() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        let url = root.appendingPathComponent("PM5-Updates/sources/pm5/armsrc/obj/fullimage.elf")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "Build fullimage.elf with PM5-Updates first.")
        let image = try PM5OSImage(elf: Data(contentsOf: url))
        XCTAssertEqual(image.segments.first?.address, 0x0800_4000)
        XCTAssertFalse(image.label.isEmpty)
    }

    private func assertRejected(_ elf: Data, _ reason: String, message: String? = nil,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try PM5OSImage(elf: elf), reason, file: file, line: line) { error in
            guard let featureError = error as? PM5FeatureError, case .invalidResponse(let text) = featureError else {
                XCTFail("\(reason): expected invalidResponse, got \(error)", file: file, line: line)
                return
            }
            if let message { XCTAssertEqual(text, message, reason, file: file, line: line) }
        }
    }
}

private func setELF16(_ value: UInt16, at offset: Int, in elf: inout Data) {
    elf[offset] = UInt8(truncatingIfNeeded: value)
    elf[offset + 1] = UInt8(value >> 8)
}

private func setELF32(_ value: UInt32, at offset: Int, in elf: inout Data) {
    for byte in 0..<4 {
        elf[offset + byte] = UInt8(truncatingIfNeeded: value >> (8 * byte))
    }
}

private func setELFWords(_ values: [UInt32], at offset: Int, in elf: inout Data) {
    for (index, value) in values.enumerated() {
        setELF32(value, at: offset + 4 * index, in: &elf)
    }
}

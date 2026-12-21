import Foundation

public struct PM5OSImage: Equatable, Sendable {
    public struct Segment: Equatable, Sendable {
        public let address: UInt32
        public fileprivate(set) var bytes: Data
    }

    public let segments: [Segment]
    public let sectorCount: Int
    public let label: String
    public let clean: UInt8
    public let buildTime: String
    public let sourceHash: String
    public var expectedOSLine: String {
        let suffix = clean == 0 ? "-unclean" : clean == 2 ? "-suspect" : ""
        return "\(label)\(suffix) \(buildTime) \(sourceHash)"
    }

    public init(elf: Data) throws {
        let file = try ELF(elf)
        let (version, address) = try file.versionSection()
        guard file.u32(version) == PM5Flash.platformMagic else {
            throw PM5FeatureError.invalidResponse("This image is not built for the PM5.")
        }
        guard file.data[version + 4] == 1, file.data[version + 5] == 1 else {
            throw PM5FeatureError.invalidResponse("This image has no version information.")
        }
        clean = file.data[version + 6]
        label = try file.string(at: version + 7, length: 50)
        buildTime = try file.string(at: version + 57, length: 30)
        sourceHash = try file.string(at: version + 87, length: 10)
        segments = try file.loadSegments(versionOffset: version, versionAddress: address)
        sectorCount = segments.reduce(0) { $0 + ($1.bytes.count + PM5Flash.sectorSize - 1) / PM5Flash.sectorSize }
    }
}

/// All reads are relative to a validated ELF32 table, section, or fixed header.
private struct ELF {
    let data: Data
    static let invalid = PM5FeatureError.invalidResponse("Choose the PM5 fullimage.elf built by PM5-Updates.")
    static let outside = PM5FeatureError.invalidResponse("This image writes outside the PM5 OS area (bootrom images are not supported).")

    init(_ bytes: Data) throws {
        data = Data(bytes)
        guard data.count >= 52, data.starts(with: [0x7F, 0x45, 0x4C, 0x46, 1, 1]),
              u16(16) == 2, u16(18) == 40, u32(20) == 1, u16(42) == 32, u16(46) == 40 else {
            throw Self.invalid
        }
    }

    func u16(_ offset: Int) -> Int { Int(PM5Wire.word16(data, at: offset)!) }
    func u32(_ offset: Int) -> UInt32 { PM5Wire.word32(data, at: offset)! }

    // Widen 32-bit offsets before indexing and check lengths by subtraction.
    // Entry counts are 16-bit, with fixed strides of 32 or 40 bytes.
    func range(_ offset: UInt32, length: Int) throws -> Range<Int> {
        let start = Int(offset)
        guard start <= data.count, length <= data.count - start else { throw Self.invalid }
        return start..<(start + length)
    }

    func string(at start: Int, length: Int) throws -> String {
        guard let end = data[start..<(start + length)].firstIndex(of: 0),
              let text = String(data: data[start..<end], encoding: .utf8) else { throw Self.invalid }
        return text
    }

    func versionSection() throws -> (offset: Int, address: UInt32) {
        let count = u16(48), index = u16(50)
        let sections = try range(u32(32), length: count * 40)
        guard index < count else { throw Self.invalid }
        let table = sections.lowerBound + 40 * index
        let names = try range(u32(table + 16), length: Int(u32(table + 20)))
        for header in stride(from: sections.lowerBound, to: sections.upperBound, by: 40) {
            let offset = Int(u32(header))
            guard offset < names.count else { throw Self.invalid }
            let name = data[(names.lowerBound + offset)..<names.upperBound]
            if name.starts(with: ".bootphase1\0".utf8) {
                throw PM5FeatureError.invalidResponse("This is a bootrom image.")
            }
            if name.starts(with: ".version_information\0".utf8) {
                let section = try range(u32(header + 16), length: Int(u32(header + 20)))
                guard u32(header + 4) == 1, u32(header + 8) & 2 != 0, section.count >= 97 else { throw Self.invalid }
                return (section.lowerBound, u32(header + 12))
            }
        }
        throw PM5FeatureError.invalidResponse("This image has no version information.")
    }

    func loadSegments(versionOffset: Int, versionAddress: UInt32) throws -> [PM5OSImage.Segment] {
        let headers = try range(u32(28), length: u16(44) * 32)
        let sector = UInt32(PM5Flash.sectorSize)
        var segments: [PM5OSImage.Segment] = []
        var end = PM5Flash.osStart
        var mappedVersion = false
        for ph in stride(from: headers.lowerBound, to: headers.upperBound, by: 32) {
            let size = u32(ph + 16)
            guard u32(ph) == 1, size != 0 else { continue }
            let virtual = u32(ph + 8), address = u32(ph + 12)
            guard size == u32(ph + 20) else { throw Self.invalid }
            let bytes = try range(u32(ph + 4), length: Int(size))
            guard address >= end, address < PM5Flash.flashEnd, size <= PM5Flash.flashEnd - address,
                  u32(ph + 24) & 2 == 0 || !(0x0800_0000..<PM5Flash.flashEnd).contains(virtual) else {
                throw Self.outside
            }
            if segments.isEmpty {
                // The AT32 boots from the original stack and Thumb reset vectors,
                // not from the sector-aligned address produced by padding below.
                guard address == PM5Flash.osStart, virtual == address, u32(ph + 24) & 1 != 0,
                      bytes.count >= 8 else { throw Self.invalid }
                let stack = u32(bytes.lowerBound), reset = u32(bytes.lowerBound + 4)
                guard stack > 0x2000_0000, stack <= 0x2008_0000, stack % 8 == 0,
                      reset & 1 == 1, reset == u32(24), reset >= address + 8, reset < address + size else {
                    throw PM5FeatureError.invalidResponse("This image has invalid PM5 OS boot vectors.")
                }
            }
            if virtual == address, bytes.lowerBound <= versionOffset, versionOffset + 97 <= bytes.upperBound,
               address + UInt32(versionOffset - bytes.lowerBound) == versionAddress {
                mappedVersion = true
            }
            // Two loads can share an erase sector. Merge them so the second
            // load never erases the first, but leave the final CRC length exact.
            let base = address - address % sector
            if base < end {
                segments[segments.count - 1].bytes.append(Data(repeating: 0xFF, count: Int(address - end)))
                segments[segments.count - 1].bytes.append(data[bytes])
            } else {
                var payload = Data(repeating: 0xFF, count: Int(address - base))
                payload.append(data[bytes])
                segments.append(.init(address: base, bytes: payload))
            }
            end = address + size
        }
        guard mappedVersion else {
            throw PM5FeatureError.invalidResponse("The PM5 version record is not part of the OS being written.")
        }
        return segments
    }
}

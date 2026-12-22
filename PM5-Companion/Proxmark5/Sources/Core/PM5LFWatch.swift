import Foundation

public enum PM5LFFormat: String, CaseIterable, Sendable {
    case em410x, hid, awid, ioProx

    public var command: UInt16 {
        switch self {
        case .em410x: return PM5Command.lfEM410xWatch
        case .hid: return 0x020B
        case .awid: return 0x0221
        case .ioProx: return 0x021A
        }
    }

    public var name: String {
        switch self {
        case .em410x: return "EM410x"
        case .hid: return "HID Prox"
        case .awid: return "AWID"
        case .ioProx: return "IO Prox"
        }
    }

    public var label: String { name + " LF" }
}

public struct PM5LFTag: Equatable, Sendable {
    public let format: PM5LFFormat
    public let id: String
    public let detail: String?
}

extension PM5LFTagParser {
    // Match the complete, labeled lfops.c debug lines for the active decoder.
    private static let hidPattern = try! NSRegularExpression(
        pattern: #"(?i)^TAG ID: ([0-9a-f]{1,24}) \(\d+\)(?: - Format Len: (\d+) bit - FC: (\d+) - Card: (\d+))?$"#)
    private static let awidPattern = try! NSRegularExpression(
        pattern: #"(?i)^AWID Found - Bit length: (\d+)(?:, FC: (\d+), Card: (\d+)| -unknown bit length- \(\d+\)) - Wiegand: [0-9a-f]+, Raw: ([0-9a-f]{24})$"#)
    private static let ioPattern = try! NSRegularExpression(
        pattern: #"(?i)^IO Prox XSF\(([1-9]?[0-9]{2})\)([0-9a-f]{2}):(\d{5}) \(([0-9a-f]{16})\)(?: \([^\r\n]*\))?$"#)

    public static func tag(_ debugString: String, format: PM5LFFormat) -> PM5LFTag? {
        let line = PM5LogRedactor.strippingANSI(debugString).trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern: NSRegularExpression
        switch format {
        case .em410x:
            // Electra fobs and 128-bit frames carry data after the ID, so the ID alone isn't the whole fob.
            let holdsMore = line.contains("Electra") || line.contains("128b frame")
            return em410xID(line).map { PM5LFTag(format: format, id: $0, detail: holdsMore ? "Holds more data than this ID" : nil) }
        case .hid: pattern = hidPattern
        case .awid: pattern = awidPattern
        case .ioProx: pattern = ioPattern
        }
        guard let match = pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        func group(_ index: Int) -> String? {
            Range(match.range(at: index), in: line).map { String(line[$0]) }
        }
        func description(_ length: String?, _ facility: String?, _ card: String?) -> String? {
            guard let length else { return nil }
            guard let facility, let card else { return "\(length) bit" }
            return "\(length) bit · FC \(facility) · Card \(card)"
        }
        guard let identifier = group(format == .hid ? 1 : 4) else { return nil }
        let detail: String?
        switch format {
        case .hid: detail = description(group(2), group(3), group(4))
        case .awid: detail = description(group(1), group(2), group(3))
        case .ioProx:
            // The firmware prints an 8-bit version with %02d (minimum width two).
            guard let version = group(1), UInt8(version) != nil,
                  let facility = group(2), let number = group(3) else { return nil }
            detail = "XSF(\(version))\(facility.uppercased()):\(number)"
        case .em410x: return nil
        }
        return PM5LFTag(format: format, id: identifier.uppercased(), detail: detail)
    }
}

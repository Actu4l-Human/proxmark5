import Foundation

/// Packed capabilities_t from RRG proxmark3 c1dc5df9e, include/pm3_cmd.h.
/// Refuse unknown layouts: that version changes when command payloads change.
public struct PM5Capabilities: Equatable {
    public static let supportedVersion: UInt8 = 13
    /// Upstream bumps CAPABILITIES_VERSION when command payloads change shape.
    /// Initialization validates the exact supported layout; build labels are diagnostic.
    public var supportsRFProtocol: Bool { isPM5 && version == Self.supportedVersion }

    public static let reviewedRevisions = ["c1dc5df9e", "85287c5ae"]
    public static let wirelessFlashBootromRevisions = ["c1dc5df9e"]
    public static let bwmInfoRevisions = ["c1dc5df9e"]

    public static func line(_ name: String, in text: String) -> String? {
        let clean = text.replacingOccurrences(of: "\u{001B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        let pattern = #"^[ \t]*\#(NSRegularExpression.escapedPattern(for: name))\.+[ \t]+"#
        let lines = clean.components(separatedBy: .newlines).filter {
            $0.range(of: pattern, options: .regularExpression) != nil
        }
        return lines.count == 1 ? lines.first : nil
    }

    /// `-suspect` is upstream's default Makefile label, not evidence of a modified tree.
    private static func matches(_ value: String?, revisions: [String]) -> Bool {
        guard let value, !["dirty", "unclean"].contains(where: { value.localizedCaseInsensitiveContains($0) }) else { return false }
        let pattern = #"\bg(?:\#(revisions.joined(separator: "|")))\b"#
        return value.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    public static func reportsReviewedOS(_ text: String) -> Bool {
        matches(line("OS", in: text), revisions: reviewedRevisions)
    }

    public static func reportsBWMInfoOS(_ text: String) -> Bool {
        matches(line("OS", in: text), revisions: bwmInfoRevisions)
    }

    /// The legacy reviewed OS does not keep the LF sweep on the 125 kHz tank.
    public static func reportsAntennaTuningOS(_ text: String) -> Bool {
        matches(line("OS", in: text), revisions: ["c1dc5df9e"])
    }

    public static func reportsWirelessFlashBootrom(_ text: String) -> Bool {
        matches(line("Bootrom", in: text), revisions: wirelessFlashBootromRevisions)
    }

    public static func reviews(label: String) -> Bool { matches(label, revisions: reviewedRevisions) }
    public static func allowsWirelessFlash(bootrom label: String) -> Bool {
        matches(label, revisions: wirelessFlashBootromRevisions)
    }

    public let version: UInt8
    public let baudrate: UInt32
    public let bigBufferBytes: Int
    public let maximumPayload: Int
    public let emulatorBytes: Int
    public let isPM5: Bool
    public let hasBWM: Bool
    private let flags: UInt32

    public init(reply: PM5Reply) throws {
        let p = Data(reply.payload)
        guard reply.command == PM5Command.capabilities, reply.status == 0,
              p.count == 18, p[0] == Self.supportedVersion,
              let baud = PM5Wire.word32(p, at: 1),
              let big = PM5Wire.word32(p, at: 5), big > 0,
              let bits = PM5Wire.word32(p, at: 9),
              let maximum = PM5Wire.word16(p, at: 13),
              maximum > 0, maximum <= PM5Wire.maximumPayload,
              let emulator = PM5Wire.word16(p, at: 15) else {
            throw PM5FeatureError.invalidResponse("Unsupported capabilities; PM5 Companion requires capability protocol v13 with a valid 18-byte layout.")
        }
        version = p[0]
        baudrate = baud
        bigBufferBytes = Int(big)
        flags = bits
        maximumPayload = Int(maximum)
        emulatorBytes = Int(emulator)
        isPM5 = bits & (1 << 28) != 0
        hasBWM = p[17] & (1 << 1) != 0
    }

    public func supports(_ command: UInt16) -> Bool {
        switch command {
        case PM5TypeA.reader, PM5Command.hf14aSimulate, PM5Command.hf14aSniff, PM5MifareClassic.readSector,
             PM5EmulatorImage.memset, PM5EmulatorImage.memget:
            // HF-A sniff lives inside WITH_ISO14443a, not WITH_HFSNIFF.
            return flags & (1 << 14) != 0
        case PM5OtherCard.Family.typeB.command: return flags & (1 << 15) != 0
        case PM5Command.hf15Command: return flags & (1 << 16) != 0
        case PM5OtherCard.Family.felica.command: return flags & (1 << 17) != 0
        case PM5OtherCard.Family.iclass.command: return flags & (1 << 19) != 0
        case PM5Command.lfEM410xWatch, PM5LFFormat.hid.command, PM5LFFormat.awid.command, PM5LFFormat.ioProx.command,
             PM5LFCopy.em410x, PM5LFCopy.hid:
            return flags & (1 << 7) != 0
        case PM5AntennaSweep.command, PM5AntennaTuning.Mode.lfCommand:
            return isPM5 && flags & (1 << 7) != 0 // compiled_with_lf, byte 9 bit 7
        case PM5AntennaTuning.Mode.hfCommand, PM5AntennaRGB.command:
            return isPM5
        case PM5Command.battery, PM5Command.bleSecurity, PM5BWMNetwork.command, PM5BWMFirmware.command,
             PM5BWMAutoOff.command, PM5BWMInfo.command, PM5BWMPowerSave.command,
             PM5BWMWiFiSleep.command, PM5BWMCharge.command: return hasBWM
        case PM5PowerSave.command: return isPM5
        // Utility commands this app itself sends on every accepted layout.
        case PM5Wire.Command.ping, PM5Wire.Command.version, PM5Wire.Command.status,
             PM5Wire.Command.debugPrintString, PM5Wire.Command.debugPrintIntegers, PM5Wire.Command.debugPrintBytes,
             PM5Command.capabilities, PM5Command.breakLoop, PM5Command.hfDropField,
             PM5Command.downloadBigBuf, PM5Command.downloadedBigBuf,
             0x011A, 0x0004: return true
        default: return false
        }
    }
}

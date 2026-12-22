import Foundation

/// Proxmark3 NG protocol, as used by Proxmark5 OS.
/// Reference: RRG proxmark3/doc/new_frame_format.md and include/pm3_cmd.h.
public enum PM5Wire {
    public static let requestMagic: [UInt8] = [0x50, 0x4D, 0x33, 0x61]  // "PM3a"
    public static let responseMagic: [UInt8] = [0x50, 0x4D, 0x33, 0x62] // "PM3b"
    public static let noRequestCRC: UInt16 = 0x3361
    public static let noResponseCRC: UInt16 = 0x3362
    /// The user's PM5 advertises a 4064-byte maximum frame. Bound even malformed input.
    public static let maximumPayload = 4064

    public enum Command {
        public static let debugPrintString: UInt16 = 0x0100
        public static let debugPrintIntegers: UInt16 = 0x0101
        public static let debugPrintBytes: UInt16 = 0x0102
        public static let version: UInt16 = 0x0107
        public static let status: UInt16 = 0x0108
        public static let ping: UInt16 = 0x0109
        public static let iso14aReader: UInt16 = 0x0385
    }

    public enum WireError: Error, LocalizedError, Equatable {
        case payloadTooLarge
        case truncated
        case malformed(String)
        case invalidCRC

        public var errorDescription: String? {
            switch self {
            case .payloadTooLarge: return "PM5 packet exceeds the maximum payload."
            case .truncated: return "The PM5 response is incomplete."
            case .malformed(let message): return message
            case .invalidCRC: return "PM5 response checksum mismatch."
            }
        }
    }

    /// RRG's CRC-16/A. The firmware can also send its no-CRC placeholder.
    /// Generic over any byte sequence so callers avoid copying into [UInt8].
    public static func crcA<S: Sequence>(_ bytes: S) -> UInt16 where S.Element == UInt8 {
        var crc: UInt16 = 0x6363
        for value in bytes {
            var c = UInt16(value) ^ (crc & 0xff)
            c = (c ^ (c << 4)) & 0xff
            crc = (crc >> 8) ^ (c << 8) ^ (c << 3) ^ (c >> 4)
        }
        return crc
    }

    public static func request(command: UInt16, payload: Data = Data(), checksum: Bool = true) throws -> Data {
        guard payload.count <= maximumPayload, payload.count <= 0x7fff else { throw WireError.payloadTooLarge }
        var bytes = requestMagic
        bytes.append(contentsOf: le16(UInt16(payload.count) | 0x8000))
        bytes.append(contentsOf: le16(command))
        bytes.append(contentsOf: payload)
        if checksum {
            // RRG client/src/comms.c computes (first << 8) | second, where
            // compute_crc reports first=low and second=high. The packed
            // uint16_t is then sent little-endian, so the CRC is *high, low*
            // on the PM3 NG wire (the reverse of ISO14443A on-tag CRC order).
            let crc = crcA(bytes)
            bytes.append(UInt8((crc >> 8) & 0xff))
            bytes.append(UInt8(crc & 0xff))
        } else {
            bytes.append(contentsOf: le16(noRequestCRC))
        }
        return Data(bytes)
    }

    public static func le16(_ number: UInt16) -> [UInt8] {
        [UInt8(number & 0xff), UInt8((number >> 8) & 0xff)]
    }

    public static func le32(_ number: UInt32) -> [UInt8] {
        [UInt8(number & 0xff), UInt8((number >> 8) & 0xff),
         UInt8((number >> 16) & 0xff), UInt8((number >> 24) & 0xff)]
    }

    public static func word16(_ data: Data, at offset: Int) -> UInt16? {
        guard offset >= 0, data.count >= 2, offset <= data.count - 2 else { return nil }
        let i = data.startIndex + offset
        return UInt16(data[i]) | (UInt16(data[i+1]) << 8)
    }

    public static func word32(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, data.count >= 4, offset <= data.count - 4 else { return nil }
        let i = data.startIndex + offset
        return UInt32(data[i]) | (UInt32(data[i+1]) << 8)
             | (UInt32(data[i+2]) << 16) | (UInt32(data[i+3]) << 24)
    }
}

public struct PM5Reply: Equatable {
    public let command: UInt16
    public let status: Int8
    public let reason: Int8
    public let payload: Data

    public init(command: UInt16, status: Int8, reason: Int8, payload: Data) {
        self.command = command
        self.status = status
        self.reason = reason
        // Foundation Data slices can retain nonzero indices. All binary
        // structures use offsets from the start of the payload.
        self.payload = Data(payload)
    }

    /// Text of a CMD_DEBUG_PRINT_STRING reply: a two-byte flags prefix, then raw UTF-8 (not a C string).
    public var debugText: String? {
        guard command == PM5Wire.Command.debugPrintString, payload.count > 2 else { return nil }
        let text = String(decoding: payload.dropFirst(2).prefix { $0 != 0 }, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || text.count > 4000 ? nil : text
    }
}

/// Incremental parser: BLE notifications are an arbitrary byte stream; a frame
/// may be split across notifications or several frames may arrive together.
public struct PM5FrameDecoder {
    private var pending = Data()
    public private(set) var discardedBytes = 0
    public private(set) var checksumFailures = 0

    public init() {}

    public mutating func reset() {
        pending.removeAll(keepingCapacity: true)
        discardedBytes = 0
        checksumFailures = 0
    }

    public mutating func append(_ chunk: Data) -> [PM5Reply] {
        guard !chunk.isEmpty else { return [] }
        var replies: [PM5Reply] = []
        // Bound working storage even when callers hand us a huge chunk. Keep
        // at most one partial frame between windows; discard noise in batches.
        var source = chunk.startIndex
        while source < chunk.endIndex {
            let end = min(source + 8192, chunk.endIndex)
            pending.append(contentsOf: chunk[source..<end])
            replies.append(contentsOf: decodePending())
            source = end
        }
        return replies
    }

    private mutating func decodePending() -> [PM5Reply] {
        var replies: [PM5Reply] = []
        let magic = Data(PM5Wire.responseMagic)
        var cursor = pending.startIndex
        while pending.endIndex - cursor >= 4 {
            guard let match = pending.range(of: magic, in: cursor..<pending.endIndex) else {
                // Retain a possible partial magic suffix for the next chunk.
                let keepFrom = pending.endIndex - 3
                discardedBytes += keepFrom - cursor
                cursor = keepFrom
                break
            }
            discardedBytes += match.lowerBound - cursor
            cursor = match.lowerBound
            guard pending.endIndex - cursor >= 12 else { break }
            let lengthFlag = UInt16(pending[cursor + 4]) | UInt16(pending[cursor + 5]) << 8
            let payloadSize = Int(lengthFlag & 0x7fff)
            if lengthFlag & 0x8000 == 0 || payloadSize > PM5Wire.maximumPayload {
                cursor += 1
                discardedBytes += 1
                continue
            }
            let size = 10 + payloadSize + 2
            guard pending.endIndex - cursor >= size else {
                // A corrupt length must not stall nested valid frames until the
                // bogus span fills. If a later PM3b begins a complete CRC-valid
                // frame inside the claimed span, discard this candidate's first
                // byte and resynchronize instead of waiting.
                if hasNestedCompleteFrame(after: cursor) {
                    cursor += 1
                    discardedBytes += 1
                    continue
                }
                break
            }
            // CRC is computed on the slice; only the payload is copied once.
            let crcRead = UInt16(pending[cursor + size - 2]) | UInt16(pending[cursor + size - 1]) << 8
            let expectedCRC = PM5Wire.crcA(pending[cursor..<(cursor + size - 2)])
            // 0b9597e8f comms.c/common/cmd.c accept exactly high,low CRC-A
            // on the wire, or the documented no-CRC placeholder.
            let checksumValid = crcRead == PM5Wire.noResponseCRC ||
                crcRead == expectedCRC.byteSwapped
            if !checksumValid {
                checksumFailures += 1
                cursor += 1 // resync, don't accept corrupted payload
                discardedBytes += 1
                continue
            }
            let command = UInt16(pending[cursor + 8]) | UInt16(pending[cursor + 9]) << 8
            let status = Int8(bitPattern: pending[cursor + 6])
            let reason = Int8(bitPattern: pending[cursor + 7])
            replies.append(PM5Reply(command: command,
                                    status: status,
                                    reason: reason,
                                    payload: Data(pending[(cursor + 10)..<(cursor + size - 2)])))
            cursor += size
        }
        if cursor > pending.startIndex { pending = Data(pending[cursor...]) }
        return replies
    }

    /// True when a later PM3b in the buffered span begins a complete,
    /// CRC-valid frame — proof that the current candidate's claimed length is
    /// bogus rather than merely incomplete.
    private func hasNestedCompleteFrame(after cursor: Data.Index) -> Bool {
        let magic = Data(PM5Wire.responseMagic)
        guard let match = pending.range(of: magic, in: (cursor + 1)..<pending.endIndex) else { return false }
        let start = match.lowerBound
        guard pending.endIndex - start >= 12 else { return false }
        let lengthFlag = UInt16(pending[start + 4]) | UInt16(pending[start + 5]) << 8
        let payloadSize = Int(lengthFlag & 0x7fff)
        guard lengthFlag & 0x8000 != 0, payloadSize <= PM5Wire.maximumPayload else { return false }
        let size = 10 + payloadSize + 2
        guard pending.endIndex - start >= size else { return false }
        let crcRead = UInt16(pending[start + size - 2]) | UInt16(pending[start + size - 1]) << 8
        if crcRead == PM5Wire.noResponseCRC { return true }
        return crcRead == PM5Wire.crcA(pending[start..<(start + size - 2)]).byteSwapped
    }
}

public struct PM5DeviceInfo: Equatable {
    public let chipID: UInt32
    public let imageSize: UInt32
    public let version: String

    public init(response: PM5Reply) throws {
        guard response.command == PM5Wire.Command.version, response.status == 0,
              response.payload.count >= 12,
              let chip = PM5Wire.word32(response.payload, at: 0),
              let size = PM5Wire.word32(response.payload, at: 4),
              let length = PM5Wire.word32(response.payload, at: 8),
              length <= response.payload.count - 12, length > 0 else {
            throw PM5Wire.WireError.malformed("Invalid CMD_VERSION reply")
        }
        chipID = chip
        imageSize = size
        let versionData = Data(response.payload.dropFirst(12).prefix(Int(length)))
        version = String(decoding: versionData.prefix { $0 != 0 }, as: UTF8.self)
    }
}

public struct ISO14443ATag: Equatable, Identifiable {
    public var id: String { uid }
    public let uid: String
    public let atqa: String
    public let sak: String
    public let ats: String
    public let selectionStatus: UInt8

    /// RRG `iso14a_raw_resp_t` (len:UInt16, sel:UInt8, rfu:UInt8, data[]),
    /// followed by packed `iso14a_card_select_t`.
    public init?(response: PM5Reply) {
        guard response.command == PM5Wire.Command.iso14aReader,
              response.status == 0,
              response.payload.count >= 4 + 19,
              let dataLength = PM5Wire.word16(response.payload, at: 0),
              dataLength >= 19,
              response.payload.count >= 4 + Int(dataLength) else { return nil }
        let payload = Data(response.payload)
        let selected = payload[payload.startIndex + 2]
        guard (1...3).contains(selected) else { return nil }
        let start = payload.startIndex + 4
        let uidLength = Int(payload[start + 10])
        guard [4, 7, 10].contains(uidLength) else { return nil }
        let atsLength = Int(payload[start + 14])
        guard atsLength <= 256, Int(dataLength) >= 15 + atsLength else { return nil }
        uid = Self.hex(payload[start..<(start + uidLength)])
        atqa = Self.hex(payload[(start + 11)..<(start + 13)])
        sak = Self.hex(payload[(start + 13)..<(start + 14)])
        ats = Self.hex(payload[(start + 15)..<(start + 15 + atsLength)])
        selectionStatus = selected
    }

    private static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02X", $0) }.joined()
    }
}


import Foundation

/// Interpretation of a captured frame, leaving PM5TraceRecord's bytes intact.
public struct PM5TraceFrameAnalysis: Equatable, Identifiable, Sendable {
    public enum CRCStatus: String, Equatable, Sendable {
        case valid = "Valid CRC-A"
        case invalid = "Invalid CRC-A"
        case notChecked = "CRC-A not classified"
    }

    public let id: Int
    public let annotation: String
    public let crcA: CRCStatus
    public let timestampMicroseconds: Double
    public let durationMicroseconds: Double
    /// Firmware clamps the 16-bit duration to 0xFFFF; this value is a lower bound.
    public let durationIsSaturated: Bool
    public let startDeltaMicroseconds: Double?
    /// Nil for the first frame, a reset/backward timestamp, overlap, or a
    /// saturated preceding duration. It is not evidence of a missing frame.
    public let gapMicroseconds: Double?
    public let parityHex: String
}

/// Conservative analysis exclusively for HF-A traces. Do not apply these timing
/// conversions to ISO15693 (whose firmware duration is divided by 32) or LF.
///
/// RRG 0b9597e8f: iso14443a.c:962–974 logs carrier-cycle timestamps;
/// command shapes are in iso14443a.c:2022–2252 and include/protocols.h.
/// BigBuf.c:314–326 saturates duration. The trace header has no RF bit count,
/// tag model, encryption flag, or capture-loss flag. Annotations therefore are
/// pattern interpretations, not proof of protocol state or successful commands.
public enum PM5TraceAnalysis {
    public static let carrierMegahertz = 13.56

    public static func microseconds(carrierTicks: UInt32) -> Double {
        Double(carrierTicks) / carrierMegahertz
    }

    /// Start unknown, infer plaintext only after a one-byte REQA/WUPA candidate,
    /// and stop classifying after authentication, RATS, HALT, an unknown reader
    /// frame, invalid CRC, or timestamp discontinuity. Never decrypt a frame or
    /// infer tag contents, parity correctness, or authentication success.
    public static func hf14a(_ records: [PM5TraceRecord]) -> [PM5TraceFrameAnalysis] {
        hf14a(records, checkCancellation: {})
    }

    public static func hf14a(_ records: [PM5TraceRecord],
                             checkCancellation: () throws -> Void) rethrows -> [PM5TraceFrameAnalysis] {
        try checkCancellation()
        var plaintext = false
        var previous: PM5TraceRecord?
        return try records.map { record in
            try checkCancellation()
            let delta: UInt32?
            if let previous {
                let distance = record.timestamp &- previous.timestamp
                // A >1 s gap between frames of one exchange is a discontinuity;
                // sub-second poll cycles remain one session. The bound also
                // absorbs the modular half-range ambiguity after one wrap.
                let limit: UInt32 = 13_560_000
                delta = distance <= limit ? distance : nil
                if delta == nil { plaintext = false }
            } else {
                delta = nil
            }
            let gap: Double?
            if let previous, previous.duration != UInt16.max,
               let delta, delta >= UInt32(previous.duration) {
                gap = microseconds(carrierTicks: delta - UInt32(previous.duration))
            } else {
                gap = nil
            }
            let interpretation: (String, PM5TraceFrameAnalysis.CRCStatus)
            if record.fromTag {
                interpretation = ("Tag frame (unclassified)", .notChecked)
            } else {
                interpretation = interpret(Array(record.frame), plaintext: &plaintext)
            }
            previous = record
            return PM5TraceFrameAnalysis(
                id: record.id, annotation: interpretation.0, crcA: interpretation.1,
                timestampMicroseconds: microseconds(carrierTicks: record.timestamp),
                durationMicroseconds: microseconds(carrierTicks: UInt32(record.duration)),
                durationIsSaturated: record.duration == UInt16.max,
                startDeltaMicroseconds: delta.map { microseconds(carrierTicks: $0) },
                gapMicroseconds: gap, parityHex: PM5Hex.encode(record.parity)
            )
        }
    }

    private static func interpret(_ bytes: [UInt8], plaintext: inout Bool)
        -> (String, PM5TraceFrameAnalysis.CRCStatus) {
        if bytes == [0x26] || bytes == [0x52] {
            plaintext = true
            return (bytes[0] == 0x26 ? "REQA candidate" : "WUPA candidate", .notChecked)
        }
        guard plaintext, let command = bytes.first else {
            return ("Reader frame (unclassified)", .notChecked)
        }

        var annotation: String?
        var crcRequired = true
        var endsContext = false
        if let cascade = [UInt8(0x93): 1, 0x95: 2, 0x97: 3][command] {
            if bytes.count == 2 && bytes[1] == 0x20 {
                annotation = "Anticollision CL\(cascade)"
                crcRequired = false
            } else if bytes.count == 9 && bytes[1] == 0x70 {
                annotation = "SELECT CL\(cascade)"
            }
        } else {
            switch (command, bytes.count) {
            case (0x30, 4): annotation = "READ block/page \(bytes[1])"
            case (0x3A, 5) where bytes[1] <= bytes[2]:
                annotation = "FAST_READ pages \(bytes[1])–\(bytes[2])"
            case (0xA2, 8): annotation = "WRITE page \(bytes[1])"
            case (0xA0, 4):
                annotation = "Compatible WRITE block/page \(bytes[1])"
                endsContext = true // Its subsequent data frame is not a command.
            case (0x60, 3): annotation = "GET_VERSION"
            case (0x50, 4) where bytes[1] == 0:
                annotation = "HALT"
                endsContext = true
            case (0xE0, 4):
                annotation = "RATS"
                endsContext = true // ISO14443-4 traffic is outside this decoder.
            case (0x60, 4), (0x61, 4):
                annotation = command == 0x60 ? "Authenticate key A" : "Authenticate key B"
                endsContext = true
            case (0x1A, 4):
                annotation = "Ultralight authentication request"
                endsContext = true
            case (0x1B, 7):
                annotation = "PWD_AUTH"
                endsContext = true
            default: break
            }
        }
        guard let annotation else {
            plaintext = false
            return ("Reader frame (unclassified)", .notChecked)
        }
        let crc: PM5TraceFrameAnalysis.CRCStatus = crcRequired
            ? (PM5Wire.crcA(bytes) == 0 ? .valid : .invalid) : .notChecked
        if endsContext || crc == .invalid { plaintext = false }
        return (annotation, crc)
    }
}

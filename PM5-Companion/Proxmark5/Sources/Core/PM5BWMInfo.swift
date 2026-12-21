import Foundation

/// CMD_PM5_BWM_INFO: an empty request returns a packed bwm_info_t and an optional runtime tail.
public struct PM5BWMInfo: Equatable {
    public static let command: UInt16 = 0x018D

    private struct Chip: Equatable {
        let model: UInt8
        let revision: UInt16
        let flashBytes: UInt32
    }

    private struct HeapHistory: Equatable {
        let lowest: UInt32
        let largestBlock: UInt32
    }

    private struct Runtime: Equatable {
        let uptime: UInt32
        let resetCode: UInt8
        let overflow: UInt16
        let ringFull: UInt16
        let crcErrors: UInt16
        let timeouts: UInt16

        private static let resetReasons = [
            "unknown", "power-on", "external", "software", "panic", "int watchdog", "task watchdog",
            "watchdog", "deep sleep", "brownout", "sdio", "usb", "jtag", "efuse", "power glitch", "cpu lockup"
        ]

        var resetReason: String {
            let index = Int(resetCode)
            return Self.resetReasons.indices.contains(index) ? Self.resetReasons[index] : "?"
        }
    }

    private let answered: Bool
    private let chip: Chip?
    private let powerSave: Bool?
    private let freeHeap: UInt32?
    private let heapHistory: HeapHistory?
    private let frames: UInt32
    private let acks: UInt32
    private let errors: UInt32
    private let timeouts: UInt32
    private let forgotten: UInt32
    private let runtime: Runtime?

    public init(reply: PM5Reply) throws {
        let payload = reply.payload
        let headerSize = 60
        guard reply.command == Self.command, reply.status == 0, payload.count >= headerSize else {
            throw PM5FeatureError.invalidResponse("BWM diagnostics are unavailable in this firmware.")
        }

        // All fixed-header offsets are within the validated 60-byte prefix.
        let flags = payload[0]
        answered = flags & 0x01 != 0
        chip = answered && flags & 0x02 != 0
            ? Chip(model: payload[1], revision: PM5Wire.word16(payload, at: 3)!,
                   flashBytes: PM5Wire.word32(payload, at: 9)!) : nil
        powerSave = answered && flags & 0x04 != 0 ? payload[13] != 0 : nil
        let heapCount = payload[14]
        freeHeap = answered && heapCount >= 1 ? PM5Wire.word32(payload, at: 15) : nil
        heapHistory = answered && heapCount >= 3
            ? HeapHistory(lowest: PM5Wire.word32(payload, at: 19)!,
                          largestBlock: PM5Wire.word32(payload, at: 23)!) : nil
        frames = PM5Wire.word32(payload, at: 29)!
        acks = PM5Wire.word32(payload, at: 33)!
        errors = PM5Wire.word32(payload, at: 37)!
        timeouts = PM5Wire.word32(payload, at: 41)!
        forgotten = PM5Wire.word32(payload, at: 45)!

        let runtimeLength = min(Int(PM5Wire.word16(payload, at: 58)!), payload.count - headerSize)
        // The runtime prefix includes a task count at offset 13; no task names are logged.
        if answered && runtimeLength >= 14 {
            runtime = Runtime(uptime: PM5Wire.word32(payload, at: headerSize)!, resetCode: payload[headerSize + 4],
                              overflow: PM5Wire.word16(payload, at: headerSize + 5)!,
                              ringFull: PM5Wire.word16(payload, at: headerSize + 7)!,
                              crcErrors: PM5Wire.word16(payload, at: headerSize + 9)!,
                              timeouts: PM5Wire.word16(payload, at: headerSize + 11)!)
        } else {
            runtime = nil
        }
    }

    public var summaryLines: [String] {
        var lines: [String] = []
        if !answered {
            lines.append("BWM did not answer; PM5-side counters only")
        }
        if let chip {
            let model = chip.model == 12 ? "ESP32-C2" : "ESP32 model \(chip.model)"
            let revision = "\(chip.revision / 100).\(chip.revision % 100)"
            lines.append("Chip: \(model) v\(revision), flash \(chip.flashBytes) bytes")
        }
        if let powerSave {
            lines.append("BWM power save: \(powerSave ? "on" : "off")")
        }
        if let freeHeap {
            lines.append("Free heap: \(freeHeap) bytes")
        }
        if let heapHistory {
            lines.append("Heap lowest: \(heapHistory.lowest) bytes, largest block: \(heapHistory.largestBlock) bytes")
        }
        lines.append("Forwarding: \(frames) frames, \(acks) ACKs, \(errors) errors")
        lines.append("Forwarding gate: \(timeouts) timeouts, \(forgotten) forgotten")
        if let runtime {
            lines.append("Uptime: \(runtime.uptime) s, last reset: \(runtime.resetReason)")
            lines.append("UART RX errors: overflow \(runtime.overflow), ring full \(runtime.ringFull), "
                         + "CRC \(runtime.crcErrors), timeouts \(runtime.timeouts)")
        }
        return lines
    }
}

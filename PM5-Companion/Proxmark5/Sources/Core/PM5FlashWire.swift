import Foundation

/// The PM5 bootrom consumes OLD commands, not the OS's NG request stream.
public enum PM5Flash {
    public static let frameSize = 544, sliceSize = 512, sectorSize = 0x800
    public static let osStart: UInt32 = 0x0800_4000, flashEnd: UInt32 = 0x0810_0000
    public static let platformMagic: UInt64 = 0x5635_4D50
    public static let chipTypeAT32: UInt64 = 1, chipID: UInt64 = 0x7008_3347

    public enum Command {
        public static let deviceInfo: UInt16 = 0, finishWrite: UInt16 = 3, hardwareReset: UInt16 = 4
        public static let startFlash: UInt16 = 5, chipInfo: UInt16 = 6, chipType: UInt16 = 8, flashCRC: UInt16 = 9
        public static let nack: UInt16 = 0xFE, ack: UInt16 = 0xFF
    }

    public enum Info {
        public static let bootromMode: UInt64 = 4, osMode: UInt64 = 8, startFlash: UInt64 = 0x10
        public static let chipInfo: UInt64 = 0x20, chipType: UInt64 = 0x100, bwmStream: UInt64 = 0x200
        public static let flashCRC: UInt64 = 0x2000, bwmPipeline: UInt64 = 0x4000
    }

    public static func frame(_ command: UInt16, _ arg0: UInt64 = 0, _ arg1: UInt64 = 0, _ arg2: UInt64 = 0,
                             data: Data = Data()) -> Data {
        precondition(data.count <= sliceSize)
        var bytes = Data(count: frameSize)
        bytes.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt64(command).littleEndian, toByteOffset: 0, as: UInt64.self)
            raw.storeBytes(of: arg0.littleEndian, toByteOffset: 8, as: UInt64.self)
            raw.storeBytes(of: arg1.littleEndian, toByteOffset: 16, as: UInt64.self)
            raw.storeBytes(of: arg2.littleEndian, toByteOffset: 24, as: UInt64.self)
            _ = data.copyBytes(to: UnsafeMutableRawBufferPointer(rebasing: raw[32...]))
        }
        return bytes
    }

    /// Unlike the usual finalized CRC-32, the bootrom reports the running accumulator.
    public static func crc32(_ bytes: Data) -> UInt32 {
        var crc = UInt32.max
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xEDB88320) }
        }
        return crc
    }
}

public struct PM5FlashReply: Equatable {
    public let command: UInt16
    public let arg0, arg1, arg2: UInt64
}

public struct PM5FlashDecoder {
    private var pending = Data()
    public init() {}
    public mutating func reset() { pending.removeAll(keepingCapacity: true) }

    public mutating func append(_ chunk: Data) -> [PM5FlashReply] {
        pending.append(chunk)
        var replies: [PM5FlashReply] = []
        while !pending.isEmpty {
            if pending.starts(with: PM5Wire.responseMagic) {
                guard pending.count >= 10 else { break }
                let flags = PM5Wire.word16(pending, at: 4)!
                let n = Int(flags & 0x7FFF)
                guard n <= PM5Wire.maximumPayload else { pending.removeFirst(); continue }
                guard pending.count >= 12 + n else { break }
                let trailer = PM5Wire.word16(pending, at: 10 + n)!
                guard trailer == PM5Wire.noResponseCRC || trailer.byteSwapped == PM5Wire.crcA(pending.prefix(10 + n)) else {
                    pending.removeFirst()
                    continue
                }
                // Discard OS debug/NG packets even when embedded in a burst of ACKs.
                if flags & 0x8000 == 0, n >= 24 { replies.append(reply(commandAt: 8, argumentsAt: 10)) }
                pending.removeFirst(12 + n)
            } else {
                // A partial magic prefix is shorter than an OLD packet and also waits here.
                guard pending.count >= PM5Flash.frameSize else { break }
                guard pending.dropFirst(2).prefix(6).allSatisfy({ $0 == 0 }) else { pending.removeFirst(); continue }
                replies.append(reply(commandAt: 0, argumentsAt: 8))
                pending.removeFirst(PM5Flash.frameSize)
            }
        }
        return replies
    }

    private func reply(commandAt command: Int, argumentsAt base: Int) -> PM5FlashReply {
        pending.withUnsafeBytes { raw in
            func argument(_ offset: Int) -> UInt64 {
                UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: base + offset, as: UInt64.self))
            }
            return PM5FlashReply(command: UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: command, as: UInt16.self)),
                                 arg0: argument(0), arg1: argument(8), arg2: argument(16))
        }
    }
}

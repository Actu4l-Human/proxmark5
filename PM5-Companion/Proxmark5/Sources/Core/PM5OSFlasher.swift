import Foundation

@MainActor public protocol PM5FlashLink: AnyObject {
    func open(timeout: TimeInterval) async throws
    func close()
    func send(_ frame: Data) async throws
    func next(timeout: TimeInterval) async throws -> PM5FlashReply
    func discardPending()
}

public enum PM5OSFlasher {
    public enum Phase: String, Sendable { case enteringBootloader, identifying, writing, verifying, restarting }
    public enum FlashError: LocalizedError, Equatable {
        case timeout(String), linkLost(String), stillInOS, bootloaderUnreachable
        case unsupportedBootrom(String), wrongChip, rejected(String), verifyMismatch

        public var errorDescription: String? {
            switch self {
            case .timeout(let message), .linkLost(let message), .rejected(let message): return message
            case .stillInOS:
                return "The PM5 answered from its OS instead of the bootloader."
            case .bootloaderUnreachable: return "The PM5 did not answer in bootloader mode."
            case .unsupportedBootrom(let feature): return "This bootrom lacks \(feature)."
            case .wrongChip: return "The bootloader did not identify a standard PM5."
            case .verifyMismatch: return "The bootloader's checksum of the written image does not match."
            }
        }
    }

    @MainActor public static func run(image: PM5OSImage, link: PM5FlashLink, startsInOS: Bool,
                                      sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                                      progress: (Phase, Int, Int) -> Void,
                                      beforeFirstWrite: () async throws -> Void,
                                      afterVerification: () async throws -> Void) async throws {
        let session = Session(link: link)
        defer { link.close() }
        let total = image.sectorCount
        progress(.enteringBootloader, 0, total)
        if startsInOS {
            try await session.send(PM5Flash.frame(PM5Flash.Command.startFlash))
            try await sleep(.milliseconds(600))
            link.close()
            try await sleep(.milliseconds(300))
        }
        let flags = try await session.probe(sleep: sleep)
        progress(.identifying, 0, total)
        do {
            try await session.identify(flags)
        } catch let error as FlashError {
            switch error {
            case .wrongChip, .unsupportedBootrom:
                // This session entered from an intact OS. Never reset a recovery session.
                if startsInOS {
                    try? await session.send(PM5Flash.frame(PM5Flash.Command.hardwareReset))
                    try? await sleep(.milliseconds(600))
                }
            default: break
            }
            throw error
        }

        // From here on any failure leaves the powered bootloader available for recovery.
        try await session.openOSRange()
        try Task.checkCancellation()
        try await beforeFirstWrite()
        progress(.writing, 0, total)
        var pipelined = flags & PM5Flash.Info.bwmPipeline != 0
        var done = 0
        for segment in image.segments {
            for start in stride(from: 0, to: segment.bytes.count, by: PM5Flash.sectorSize) {
                let end = min(start + PM5Flash.sectorSize, segment.bytes.count)
                var sector = segment.bytes[start..<end]
                if sector.count < PM5Flash.sectorSize {
                    sector.append(Data(repeating: 0xFF, count: PM5Flash.sectorSize - sector.count))
                }
                let address = UInt64(segment.address) + UInt64(start)
                for attempt in 1...4 {
                    do {
                        try await session.write(sector, at: address, pipelined: pipelined)
                        break
                    } catch FlashError.timeout where attempt < 4 {
                        // Restart the complete erase sector, never a single ambiguous slice.
                        pipelined = false
                        try await sleep(.milliseconds(400))
                        link.discardPending()
                    }
                }
                done += 1
                progress(.writing, done, total)
            }
        }
        try await session.openOSRange() // Barrier: the final program operation can fail after its ACK.
        progress(.verifying, total, total)
        for segment in image.segments {
            let length = UInt64(segment.bytes.count)
            try await session.send(PM5Flash.frame(PM5Flash.Command.flashCRC, UInt64(segment.address), length))
            let reply = try await session.expect(PM5Flash.Command.flashCRC, timeout: 5)
            guard reply.arg1 == length, UInt32(truncatingIfNeeded: reply.arg0) == PM5Flash.crc32(segment.bytes) else {
                throw FlashError.verifyMismatch
            }
        }
        try await afterVerification()
        progress(.restarting, total, total)
        // Verification is durable. Cancellation must not strand a complete OS in the bootloader.
        try await link.send(PM5Flash.frame(PM5Flash.Command.hardwareReset))
        do { try await sleep(.milliseconds(600)) }
        catch is CancellationError { /* The reset has already been sent. */ }
    }

    @MainActor private struct Session {
        let link: PM5FlashLink

        func send(_ frame: Data) async throws {
            try Task.checkCancellation()
            try await link.send(frame)
        }

        @discardableResult
        func expect(_ wanted: UInt16, timeout: TimeInterval) async throws -> PM5FlashReply {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while true {
                try Task.checkCancellation()
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw FlashError.timeout("PM5 bootloader response timed out.") }
                let reply = try await link.next(timeout: remaining)
                if reply.command == wanted { return reply }
                if reply.command == PM5Flash.Command.nack {
                    throw FlashError.rejected("PM5 bootloader refused the request (\(Int64(bitPattern: reply.arg1)), \(reply.arg0)).")
                }
            }
        }

        func probe(sleep: (Duration) async throws -> Void) async throws -> UInt64 {
            var sawOS = false
            for cycle in 0..<5 {
                try Task.checkCancellation()
                do {
                    try await link.open(timeout: 20)
                    link.discardPending()
                    try await send(PM5Flash.frame(PM5Flash.Command.deviceInfo))
                    let reply = try await expect(PM5Flash.Command.deviceInfo, timeout: 1)
                    if reply.arg0 & PM5Flash.Info.bootromMode != 0 { return reply.arg0 }
                    if reply.arg0 & PM5Flash.Info.osMode != 0 { sawOS = true }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as FlashError {
                    switch error {
                    case .timeout, .linkLost: break
                    default: throw error
                    }
                } catch {
                    // A transport may report its native connection error while rebooting.
                    try Task.checkCancellation()
                }
                link.close()
                if cycle < 4 { try await sleep(.milliseconds(300)) }
            }
            throw sawOS ? FlashError.stillInOS : FlashError.bootloaderUnreachable
        }

        func identify(_ flags: UInt64) async throws {
            let required = [(PM5Flash.Info.startFlash, "startFlash"), (PM5Flash.Info.chipInfo, "chipInfo"),
                            (PM5Flash.Info.chipType, "chipType"), (PM5Flash.Info.bwmStream, "bwmStream"),
                            (PM5Flash.Info.flashCRC, "flashCRC")]
            for (mask, name) in required where flags & mask == 0 { throw FlashError.unsupportedBootrom(name) }
            for (command, expected) in [(PM5Flash.Command.chipType, PM5Flash.chipTypeAT32),
                                        (PM5Flash.Command.chipInfo, PM5Flash.chipID)] {
                for attempt in 0...1 {
                    try await send(PM5Flash.frame(command))
                    do {
                        let reply = try await expect(command, timeout: 8)
                        guard reply.arg0 == expected else { throw FlashError.wrongChip }
                        break
                    } catch FlashError.timeout where attempt == 0 { continue }
                }
            }
        }

        func openOSRange() async throws {
            try await send(PM5Flash.frame(PM5Flash.Command.startFlash, UInt64(PM5Flash.osStart), UInt64(PM5Flash.flashEnd)))
            try await expect(PM5Flash.Command.ack, timeout: 15)
        }

        func write(_ sector: Data, at address: UInt64, pipelined: Bool) async throws {
            let offsets = stride(from: 0, to: PM5Flash.sectorSize, by: PM5Flash.sliceSize)
            for offset in offsets {
                let start = sector.startIndex + offset
                try await send(PM5Flash.frame(PM5Flash.Command.finishWrite, address, PM5Flash.platformMagic,
                                              UInt64(offset), data: sector[start..<(start + PM5Flash.sliceSize)]))
                if !pipelined { try await expect(PM5Flash.Command.ack, timeout: 15) }
            }
            if pipelined {
                for _ in offsets { try await expect(PM5Flash.Command.ack, timeout: 2) }
            }
        }
    }
}

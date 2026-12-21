import Foundation
import XCTest
@testable import PM5Wire

final class PM5OSFlasherTests: XCTestCase {
    @MainActor func testPipelinedFlashWritesOnlyTheOSRangeAndVerifiesUnpaddedBytes() async throws {
        let link = FakeBootrom(startsInOS: true)
        var journalCalls: [[FakeBootrom.Command]] = []
        var sectorProgress: [Int] = []
        try await flash(link, progress: { phase, done, total in
            if phase == .writing {
                XCTAssertEqual(total, 2)
                sectorProgress.append(done)
            }
        }, beforeFirstWrite: {
            journalCalls.append(link.commands)
        })

        let setup: [FakeBootrom.Command] = [.startFlash, .deviceInfo, .chipType, .chipInfo, .startFlash]
        XCTAssertEqual(journalCalls, [setup])
        XCTAssertEqual(link.commands, setup + Array(repeating: .finishWrite, count: 8)
                       + [.startFlash, .flashCRC, .hardwareReset])
        XCTAssertEqual(link.frames.filter { $0.command == .startFlash }.map(\.arguments), [
            [0, 0, 0], [0x0800_4000, 0x0810_0000, 0], [0x0800_4000, 0x0810_0000, 0]
        ])
        XCTAssertFalse(link.frames.contains {
            $0.arguments.contains(0x5449_4F44) || $0.arguments.contains(0x4C41_5544)
        })
        let offsets: [UInt64] = [0, 0x200, 0x400, 0x600]
        XCTAssertEqual(link.writes.map(\.arg2), offsets + offsets)
        XCTAssertEqual(link.writes.map(\.arg0), Array(repeating: 0x0800_4000, count: 4)
                       + Array(repeating: 0x0800_4800, count: 4))
        XCTAssertTrue(link.writes.allSatisfy { $0.arg1 == 0x5635_4D50 })
        XCTAssertEqual(link.writeACKsBeforeSend, [0, 0, 0, 0, 4, 4, 4, 4])
        XCTAssertEqual(link.memory, [
            0x0800_4000: Data(makePM5ELF()[0x100..<0x900]), // Includes the version descriptor.
            0x0800_4800: Data(repeating: 0xA5, count: 0x100)
                + Data(repeating: 0x5A, count: 0x124) + Data(repeating: 0xFF, count: 0x5DC)
        ])
        XCTAssertEqual(link.frames.filter { $0.command == .flashCRC }.map(\.arguments), [[0x0800_4000, 0xA24, 0]])
        XCTAssertEqual(sectorProgress, [0, 1, 2])
        XCTAssertFalse(link.isOpen)
    }

    @MainActor func testDroppedACKResendsTheWholeSectorAndKeepsLaterSectorsSerial() async throws {
        let link = FakeBootrom()
        link.writeResponse = { $0 == 4 ? .dropACK : .ack }
        try await flash(link)

        let offsets: [UInt64] = [0, 0x200, 0x400, 0x600]
        XCTAssertEqual(link.writes.map(\.arg2), offsets + offsets + offsets)
        XCTAssertEqual(link.writes.map(\.arg0), Array(repeating: 0x0800_4000, count: 8)
                       + Array(repeating: 0x0800_4800, count: 4))
        XCTAssertEqual(link.writeACKsBeforeSend, [0, 0, 0, 0, 3, 4, 5, 6, 7, 8, 9, 10])
        XCTAssertEqual(link.discards, 2) // First probe, then the timed-out sector.
        XCTAssertEqual(link.commands, [.deviceInfo, .chipType, .chipInfo, .startFlash]
                       + Array(repeating: .finishWrite, count: 12) + [.startFlash, .flashCRC, .hardwareReset])
    }

    @MainActor func testFourthSectorTimeoutStopsWithoutWritingAnotherSectorOrResetting() async throws {
        let link = FakeBootrom(startsInOS: true)
        link.writeResponse = { _ in .dropACK }
        guard case .timeout? = try await flashError(link) else { return XCTFail("Expected the fourth timeout") }
        XCTAssertEqual(link.writes.map(\.arg2), [0, 0x200, 0x400, 0x600, 0, 0, 0])
        XCTAssertTrue(link.writes.allSatisfy { $0.arg0 == 0x0800_4000 })
        XCTAssertEqual(link.discards, 4) // First probe and three retries.
        XCTAssertEqual(link.commands.filter { $0 == .startFlash }.count, 2) // OS entry and range, no barrier.
        XCTAssertFalse(link.commands.contains(.flashCRC))
        assertClosedWithoutReset(link)
    }

    @MainActor func testBootromWithoutFlashCRCIsRefusedAndOnlyAnOSStartIsReset() async throws {
        for startsInOS in [false, true] {
            let link = FakeBootrom(startsInOS: startsInOS)
            link.flags &= ~UInt64(0x2000)
            guard case let .unsupportedBootrom(feature)? = try await flashError(link) else {
                return XCTFail("Expected refusal for lack of flash CRC support")
            }
            XCTAssertTrue(feature.localizedCaseInsensitiveContains("CRC"), feature)
            XCTAssertEqual(link.commands, startsInOS ? [.startFlash, .deviceInfo, .hardwareReset] : [.deviceInfo])
            XCTAssertFalse(link.isOpen)
        }
    }

    @MainActor func testWrongCRCOrReportedLengthStopsWithoutResetting() async throws {
        for fault in [FakeBootrom.CRCFault.wrongChecksum, .wrongLength] {
            let link = FakeBootrom(startsInOS: true)
            link.crcFault = fault
            let error = try await flashError(link)
            XCTAssertEqual(error, .verifyMismatch)
            XCTAssertEqual(link.commands.filter { $0 == .flashCRC }.count, 1)
            XCTAssertEqual(link.commands.last, .flashCRC)
            assertClosedWithoutReset(link)
        }
    }

    @MainActor func testWriteNACKStopsImmediatelyWithoutRetryOrReset() async throws {
        let link = FakeBootrom(startsInOS: true)
        link.flags &= ~UInt64(0x4000) // Serial mode makes a subsequent write observable.
        link.writeResponse = { _ in .nack }
        guard case let .rejected(reason)? = try await flashError(link) else {
            return XCTFail("Expected write rejection")
        }
        XCTAssertTrue(reason.contains("(-6, 161)"), reason)
        XCTAssertEqual(link.writes.map(\.arg2), [0])
        XCTAssertEqual(link.commands.last, .finishWrite)
        assertClosedWithoutReset(link)
    }

    @MainActor func testStillInOSAfterFiveProbesNeverOpensTheWriteRange() async throws {
        let link = FakeBootrom(startsInOS: true)
        link.entersBootrom = false
        let error = try await flashError(link)
        XCTAssertEqual(error, .stillInOS)
        XCTAssertEqual(link.opens, 5)
        XCTAssertEqual(link.commands, [.startFlash] + Array(repeating: .deviceInfo, count: 5))
        assertClosedWithoutReset(link)
    }

    @MainActor func testCancellationBetweenSectorsClosesWithoutSendingTheNextSectorOrReset() async throws {
        let link = FakeBootrom(startsInOS: true)
        let task = Task { @MainActor in
            try await flash(link, progress: { phase, done, _ in
                if phase == .writing && done == 1 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            })
        }
        do {
            try await task.value
            XCTFail("Flash continued after cancellation")
        } catch is CancellationError {
            XCTAssertEqual(link.writes.map(\.arg0), Array(repeating: 0x0800_4000, count: 4))
            XCTAssertEqual(link.commands.last, .finishWrite)
            assertClosedWithoutReset(link)
        }
    }

    @MainActor func testWrongChipTypeOrIDIsRefusedBeforeOpeningTheWriteRange() async throws {
        for wrongType in [true, false] {
            let link = FakeBootrom(startsInOS: true)
            if wrongType { link.chipType = 2 } else { link.chipID = 0x7008_3346 }
            let error = try await flashError(link)
            XCTAssertEqual(error, .wrongChip)
            let setup: [FakeBootrom.Command] = [.startFlash, .deviceInfo, .chipType]
            XCTAssertEqual(link.commands, setup + (wrongType ? [] : [.chipInfo]) + [.hardwareReset])
            XCTAssertFalse(link.isOpen)
        }
    }

    @MainActor func testChipQueriesRetryExactlyOnceOnTimeout() async throws {
        let recovered = FakeBootrom()
        recovered.chipTimeouts = [.chipType: 1, .chipInfo: 1]
        try await flash(recovered)
        let chipQueries = recovered.commands.filter { $0 == .chipType || $0 == .chipInfo }
        XCTAssertEqual(chipQueries, [.chipType, .chipType, .chipInfo, .chipInfo])
        XCTAssertEqual(recovered.commands.last, .hardwareReset)
        for query in [FakeBootrom.Command.chipType, .chipInfo] {
            let link = FakeBootrom()
            link.chipTimeouts = [query: 2]
            guard case .timeout? = try await flashError(link) else { return XCTFail("Expected chip query timeout") }
            let setup: [FakeBootrom.Command] = query == .chipType ? [.deviceInfo] : [.deviceInfo, .chipType]
            XCTAssertEqual(link.commands, setup + [query, query])
            assertClosedWithoutReset(link)
        }
    }

    @MainActor func testCancellationDuringVerificationCommitStillResetsTheVerifiedOS() async throws {
        let link = FakeBootrom()
        let task = Task { @MainActor in
            try await flash(link, afterVerification: {
                XCTAssertEqual(link.commands.last, .flashCRC)
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        try await task.value
        XCTAssertEqual(Array(link.commands.suffix(2)), [.flashCRC, .hardwareReset])
        XCTAssertFalse(link.isOpen)
    }

    @MainActor func testVerifiedRecordMustCommitAfterCRCAndBeforeReset() async throws {
        let link = FakeBootrom()
        do {
            try await flash(link, afterVerification: {
                XCTAssertEqual(link.commands.last, .flashCRC)
                throw JournalError.unavailable
            })
            XCTFail("Flash reset without durable verification")
        } catch JournalError.unavailable {
            XCTAssertEqual(link.commands.last, .flashCRC)
            assertClosedWithoutReset(link)
        }

        let mismatch = FakeBootrom()
        mismatch.crcFault = .wrongChecksum
        do {
            try await flash(mismatch, afterVerification: { XCTFail("Persisted an unverified image") })
            XCTFail("Accepted a mismatched CRC")
        } catch PM5OSFlasher.FlashError.verifyMismatch {
            assertClosedWithoutReset(mismatch)
        }
    }

    @MainActor func testJournalHookFailureClosesWithoutWritingOrResetting() async throws {
        let link = FakeBootrom(startsInOS: true)
        var hookCalls = 0
        do {
            try await flash(link, beforeFirstWrite: {
                hookCalls += 1
                throw JournalError.unavailable
            })
            XCTFail("Flash continued after the journal write failed")
        } catch JournalError.unavailable {
            XCTAssertEqual(hookCalls, 1)
            XCTAssertEqual(link.commands, [.startFlash, .deviceInfo, .chipType, .chipInfo, .startFlash])
            assertClosedWithoutReset(link)
        }
    }

    private enum JournalError: Error { case unavailable }

    @MainActor private func flash(_ link: FakeBootrom,
                                  progress: (PM5OSFlasher.Phase, Int, Int) -> Void = { _, _, _ in },
                                  beforeFirstWrite: () async throws -> Void = {},
                                  afterVerification: () async throws -> Void = {}) async throws {
        let image = try PM5OSImage(elf: makePM5ELF())
        try await PM5OSFlasher.run(image: image, link: link, startsInOS: link.isOpen, sleep: { _ in },
                                  progress: progress, beforeFirstWrite: beforeFirstWrite, afterVerification: afterVerification)
    }

    @MainActor private func flashError(_ link: FakeBootrom) async throws -> PM5OSFlasher.FlashError? {
        do { try await flash(link) } catch let error as PM5OSFlasher.FlashError { return error }
        return nil
    }

    @MainActor private func assertClosedWithoutReset(
        _ link: FakeBootrom, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertFalse(link.isOpen, file: file, line: line)
        XCTAssertFalse(link.commands.contains(.hardwareReset), file: file, line: line)
    }
}

@MainActor private final class FakeBootrom: PM5FlashLink {
    enum Command: UInt64 {
        case deviceInfo = 0, finishWrite = 3, hardwareReset = 4, startFlash = 5
        case chipInfo = 6, chipType = 8, flashCRC = 9, nack = 0xFE, ack = 0xFF
    }

    struct Frame {
        let command: Command
        let arg0, arg1, arg2: UInt64
        let payload: Data
        var arguments: [UInt64] { [arg0, arg1, arg2] }

        init?(_ bytes: Data) {
            guard bytes.count == 544 else { return nil }
            func word(_ offset: Int) -> UInt64 {
                let start = bytes.startIndex + offset
                return bytes[start..<(start + 8)].enumerated().reduce(0) { value, byte in
                    value | UInt64(byte.element) << (8 * byte.offset)
                }
            }
            guard let command = Command(rawValue: word(0)) else { return nil }
            self.command = command
            arg0 = word(8)
            arg1 = word(16)
            arg2 = word(24)
            payload = bytes.dropFirst(32)
        }
    }

    enum WriteResponse { case ack, dropACK, nack }
    enum CRCFault { case wrongChecksum, wrongLength }
    private enum LinkError: Error { case invalidRequest, testBudgetExceeded }

    private struct Sector {
        let base: UInt64
        var slices = 0
        var bytes = Data(repeating: 0xFF, count: 0x800)
    }

    var flags: UInt64 = 0x6330 // All required capabilities and the optional pipeline bit.
    var chipID: UInt64 = 0x7008_3347
    var chipType: UInt64 = 1
    var chipTimeouts: [Command: Int] = [:]
    var entersBootrom = true
    var crcFault: CRCFault?
    var writeResponse: (Int) -> WriteResponse = { _ in .ack }
    private(set) var isOpen: Bool
    private(set) var frames: [Frame] = []
    private(set) var memory: [UInt64: Data] = [:]
    private(set) var writeACKsBeforeSend: [Int] = []
    private(set) var opens = 0
    private(set) var discards = 0
    var commands: [Command] { frames.map(\.command) }
    var writes: [Frame] { frames.filter { $0.command == .finishWrite } }

    private var runningOS: Bool
    private var range: Range<UInt64>?
    private var staging: Sector?
    private var pending: [(frame: PM5FlashReply, isWriteACK: Bool)] = []
    private var writeACKsRead = 0
    private var reads = 0

    init(startsInOS: Bool = false) {
        runningOS = startsInOS
        isOpen = startsInOS
    }

    func open(timeout: TimeInterval) async throws {
        opens += 1
        guard opens <= 6 else { throw LinkError.testBudgetExceeded }
        guard !isOpen else { throw LinkError.invalidRequest }
        isOpen = true
    }

    func close() {
        isOpen = false
        pending.removeAll()
    }

    func discardPending() {
        discards += 1
        pending.removeAll()
    }

    func send(_ bytes: Data) async throws {
        guard frames.count < 64 else { throw LinkError.testBudgetExceeded }
        guard isOpen, let frame = Frame(bytes) else { throw LinkError.invalidRequest }
        frames.append(frame)
        switch frame.command {
        case .deviceInfo:
            reply(.deviceInfo, runningOS ? 0x0008 : flags | 0x0004)
        case .startFlash:
            try startFlash(frame)
        case .chipType, .chipInfo:
            try identify(frame.command)
        case .finishWrite: try write(frame)
        case .flashCRC:
            let crc = try checksum(frame)
            let value = crcFault == .wrongChecksum ? crc ^ 1 : crc
            let length = crcFault == .wrongLength ? frame.arg1 + 1 : frame.arg1
            reply(.flashCRC, UInt64(value), length)
        case .hardwareReset:
            runningOS = true
            range = nil
        case .ack, .nack: throw LinkError.invalidRequest
        }
    }

    private func startFlash(_ frame: Frame) throws {
        if runningOS {
            guard frame.arguments == [0, 0, 0] else { throw LinkError.invalidRequest }
            runningOS = !entersBootrom
        } else {
            guard frame.arguments == [0x0800_4000, 0x0810_0000, 0] else { throw LinkError.invalidRequest }
            range = frame.arg0..<frame.arg1
            reply(.ack)
        }
    }

    private func identify(_ command: Command) throws {
        guard !runningOS else { throw LinkError.invalidRequest }
        if let remaining = chipTimeouts[command], remaining > 0 {
            chipTimeouts[command] = remaining - 1
        } else {
            reply(command, command == .chipType ? chipType : chipID)
        }
    }

    func next(timeout: TimeInterval) async throws -> PM5FlashReply {
        reads += 1
        guard reads <= 64 else { throw LinkError.testBudgetExceeded }
        guard isOpen else { throw PM5OSFlasher.FlashError.linkLost("Fake bootrom link is closed") }
        guard !pending.isEmpty else { throw PM5OSFlasher.FlashError.timeout("No fake bootrom reply") }
        let next = pending.removeFirst()
        if next.isWriteACK { writeACKsRead += 1 }
        return next.frame
    }

    private func reply(_ command: Command, _ arg0: UInt64 = 0, _ arg1: UInt64 = 0, isWriteACK: Bool = false) {
        let frame = PM5FlashReply(command: UInt16(command.rawValue), arg0: arg0, arg1: arg1, arg2: 0)
        pending.append((frame, isWriteACK))
    }

    private func write(_ frame: Frame) throws {
        guard !runningOS, let range, range.contains(frame.arg0), frame.arg0 % 0x800 == 0,
              frame.arg1 == 0x5635_4D50, frame.arg2 <= 0x600, frame.arg2 % 0x200 == 0 else {
            throw LinkError.invalidRequest
        }
        writeACKsBeforeSend.append(writeACKsRead)
        let response = writeResponse(writeACKsBeforeSend.count)
        if response == .nack {
            reply(.nack, 0xA1, UInt64(bitPattern: -6))
            return
        }

        let offset = Int(frame.arg2)
        if offset == 0 { staging = Sector(base: frame.arg0) }
        guard staging?.base == frame.arg0 else { throw LinkError.invalidRequest }
        staging?.bytes.replaceSubrange(offset..<(offset + 0x200), with: frame.payload)
        staging?.slices |= 1 << (offset / 0x200)
        if let sector = staging, sector.slices == 0xF {
            memory[sector.base] = sector.bytes
            staging = nil
        }
        if response == .ack { reply(.ack, isWriteACK: true) }
    }

    // Check what was written, not the source ELF or the flasher's CRC implementation.
    private func checksum(_ frame: Frame) throws -> UInt32 {
        guard let range, range.contains(frame.arg0), frame.arg1 > 0,
              frame.arg1 <= range.upperBound - frame.arg0, frame.arg2 == 0 else { throw LinkError.invalidRequest }
        var crc = UInt32.max
        var base = frame.arg0
        var remaining = Int(frame.arg1)
        while remaining > 0 {
            guard let sector = memory[base] else { throw LinkError.invalidRequest }
            let bytes = sector.prefix(remaining)
            for byte in bytes {
                crc ^= UInt32(byte)
                for _ in 0..<8 {
                    let polynomial: UInt32 = crc & 1 == 0 ? 0 : 0xEDB8_8320
                    crc = (crc >> 1) ^ polynomial
                }
            }
            remaining -= bytes.count
            base += 0x800
        }
        return crc
    }
}

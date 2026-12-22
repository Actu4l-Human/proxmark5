import Foundation
import PM5Wire

/// Answers the commands this app sends, with sample tags instead of an antenna.
@MainActor
public final class SimulatedPM5: PM5USBTransport {
    public enum Card: CaseIterable { case ntag215, classic, vicinity }

    public var onBytes: ((Data) -> Void)?
    public var onDisconnect: ((String) -> Void)?
    private var cards: [Card]
    private let osRevision: String
    private let hasTypeA: Bool
    private(set) var ntag: Data
    private(set) var commands: [UInt16] = []
    var unplugsDuringWrite = false
    var removesTagDuringWrite = false
    /// Cards of other families that answer the identification requests.
    var otherCards: Set<PM5OtherCard.Family> = []
    /// The clone commands the PM5 received, in order.
    private(set) var lfClones: [UInt16] = []
    var truncatesTraceDownload = false
    var unplugsDuringTraceDownload = false
    var corruptsEmulatorReadback = false
    var sniffCompletionStatus: UInt8 = 0
    var omitsSniffCompletion = false
    private var currentBatchTag: (card: Card?, number: Int, model: PM5NTAGModel)?
    private var batchMemory: [Int: Data] = [:]
    private var demoTagNumber = 0
    private var card: Card? { currentBatchTag == nil ? cards.first : currentBatchTag?.card }
    private(set) var fieldIsOn = false
    private(set) var recordingTraffic = false
    private(set) var emulating = false
    private(set) var emulatorMemory = Data(count: PM5EmulatorImage.maximumBytes)
    private var trace = Data()
    private var tuningButtonPressed = false
    private var isOpen = false
    private var pendingReplies: Task<Void, Never>?

    private static let sampleTrace = Data([
        1, 0, 0, 0, 8, 0, 1, 0, 0x26, 0,
        0x6D, 0, 0, 0, 16, 0, 2, 0x80, 0x44, 0, 0
    ])

    static let classicKey = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    static let lockedSector = 5

    public convenience init(cards: [Card] = Card.allCases) {
        self.init(cards: cards, osRevision: "c1dc5df9e", hasTypeA: true)
    }

    init(cards: [Card] = Card.allCases, osRevision: String, hasTypeA: Bool) {
        self.cards = cards
        self.osRevision = osRevision
        self.hasTypeA = hasTypeA
        ntag = Self.sampleTag(number: 0)
    }

    private static func sampleTag(number: Int, model: PM5NTAGModel = .ntag215) -> Data {
        let capacity = Int(model.capacityByte) * 8
        var ntag = Data(count: model.totalPages * 4)
        ntag.replaceSubrange(0..<9, with: [0x04, 0xA1, 0xB2, 0x9F, 0xC3, 0xD4, 0xE5, 0x80, 0x72])
        if number != 0 {
            ntag[6] = UInt8(truncatingIfNeeded: number >> 16)
            ntag[7] = UInt8(truncatingIfNeeded: 0x80 ^ (number >> 8))
            ntag[5] = UInt8(truncatingIfNeeded: 0xD4 ^ number)
            ntag[8] = ntag[4] ^ ntag[5] ^ ntag[6] ^ ntag[7]
        }
        ntag.replaceSubrange(12..<16, with: [0xE1, 0x10, model.capacityByte, 0])
        ntag[model.dynamicLockPage * 4 + 7] = 0xFF
        if let link = try? PM5NDEF.encodeType2(message: PM5NDEF.encodeMessage(.uri("https://example.com/badge")),
                                               existingUserMemory: Data(), capacity: capacity) {
            ntag.replaceSubrange(16..<(16 + link.count), with: link)
        }
        return ntag
    }

    public func open() throws { isOpen = true }

    public func close() {
        isOpen = false
        pendingReplies?.cancel()
        pendingReplies = nil
        fieldIsOn = false
        recordingTraffic = false
        emulating = false
        tuningButtonPressed = false
        // A reconnect starts with the sample card, not a tag left from an earlier session.
        currentBatchTag = nil
        batchMemory.removeAll()
        ntag = Self.sampleTag(number: 0)
    }

    func unplug() {
        guard isOpen else { return }
        close()
        onDisconnect?("The PM5 was disconnected.")
    }

    func pressButton() {
        guard isOpen else { return }
        if recordingTraffic || emulating {
            for reply in finishRadio(status: sniffCompletionStatus) { onBytes?(reply) }
        } else if fieldIsOn {
            tuningButtonPressed = true
        }
    }

    public func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        guard isOpen, let command = PM5Wire.word16(data, at: 6) else {
            completion(.failure(PM5PreWriteFailure(PM5CommandSession.SessionError.disconnected)))
            return
        }
        commands.append(command)
        completion(.success(()))
        let body = Data(data.dropFirst(8).dropLast(2))
        let previous = pendingReplies
        pendingReplies = Task {
            await previous?.value
            // Long enough to see progress in the demo, short enough for tests.
            do { try await Task.sleep(for: .milliseconds(4)) } catch { return }
            guard isOpen else { return }
            for reply in replies(to: command, body: body) where isOpen { onBytes?(reply) }
        }
    }

    private func replies(to command: UInt16, body: Data) -> [Data] {
        switch command {
        case PM5Command.breakLoop:
            return finishRadio(status: sniffCompletionStatus)
        case PM5Command.hfDropField:
            fieldIsOn = false
            tuningButtonPressed = false
            return []
        case PM5Wire.Command.ping: return [frame(command, body)]
        case PM5Wire.Command.version:
            let text = Data("Bootrom.... demo-gc1dc5df9e\nOS......... Iceman/master/v4.21611-900-g\(osRevision)-suspect\n".utf8)
            return [frame(command, Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(UInt32(text.count))) + text)]
        case PM5Command.capabilities:
            let typeA: UInt8 = hasTypeA ? 0xFF : 0xBF
            return [frame(command, Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, typeA, 0xBF, 0x3C, 0xE0, 0x0F, 0, 0x20, 2]))]
        case PM5AntennaSweep.command: return [sweep()]
        case PM5AntennaTuning.Mode.lfCommand, PM5AntennaTuning.Mode.hfCommand:
            return tune(command, step: body.first)
        case PM5Command.hf14aSniff:
            trace.removeAll(keepingCapacity: true)
            recordingTraffic = true
            return []
        case PM5Wire.Command.status:
            return [debug("  traceLen ............... \(trace.count)"), frame(command, Data())]
        case PM5Command.downloadBigBuf:
            return downloadTrace(body)
        case PM5EmulatorImage.memset, PM5EmulatorImage.memget:
            return [emulator(command, body)]
        case PM5OtherCard.Family.typeB.command:
            return otherCards.contains(.typeB) ? [frame(command, Data([0x04, 0x11, 0x22, 0x33]) + Data(count: 16))] : [frame(command, Data(), status: 2)]
        case PM5OtherCard.Family.srx.command:
            return otherCards.contains(.srx) ? [frame(command, Data([0x08, 0x07, 0x06, 0x05, 0xD0, 0x02]) + Data(count: 12))] : [frame(command, Data(), status: 2)]
        case PM5OtherCard.Family.felica.command:
            return otherCards.contains(.felica) ? [frame(command, Data([1, 0x2E, 3, 4, 5, 6, 7, 8]) + Data(count: 26))] : [frame(command, Data(), status: 2)]
        case PM5OtherCard.Family.iclass.command:
            return otherCards.contains(.iclass) ? [frame(command, Data([1, 9, 8, 7, 6, 0xF9, 0xFF, 0x12, 0xE0]) + Data(count: 40))] : [frame(command, Data(), status: 2)]
        case PM5LFCopy.em410x, PM5LFCopy.hid:
            lfClones.append(command)
            return [frame(command, Data())]
        case PM5Command.hf14aSimulate:
            guard body.count == 69, body[0] == 7, body.dropFirst().allSatisfy({ $0 == 0 }) else {
                return [frame(0x0610, Data(), status: 0xFE)]
            }
            emulating = true
            return []
        case PM5TypeA.reader: return [typeA(Data(body.dropFirst(16)))]
        case PM5MifareClassic.readSector: return [sector(body)]
        case PM5Command.hf15Command: return [vicinity(Data(body.dropFirst(3)))]
        case PM5LFFormat.em410x.command: return [debug("EM TAG ID: 0F0368568B - (00086_104_06837771)")]
        case PM5LFFormat.hid.command: return [debug("TAG ID: 2004e2c8a6 (25939) - Format Len: 26 bit - FC: 113 - Card: 25939")]
        case PM5LFFormat.awid.command, PM5LFFormat.ioProx.command: return []
        default: return [frame(command, Data())]
        }
    }

    private func finishRadio(status: UInt8) -> [Data] {
        if recordingTraffic {
            recordingTraffic = false
            trace = Self.sampleTrace
            return omitsSniffCompletion ? [] : [frame(PM5Command.hf14aSniff, Data(), status: status)]
        }
        if emulating {
            emulating = false
            return [frame(0x0610, Data())]
        }
        return []
    }

    private func sweep() -> Data {
        var payload = Data()
        for value: UInt32 in [18_250, 23_400, 23_400, 12_750, 23_400, 95, 95] {
            payload.append(contentsOf: PM5Wire.le32(value))
        }
        for divisor in 0...255 {
            payload.append(divisor < 19 ? 0 : UInt8(max(3, 45 - abs(divisor - 95) / 2)))
        }
        return frame(PM5AntennaSweep.command, payload)
    }

    private func tune(_ command: UInt16, step: UInt8?) -> [Data] {
        switch step {
        case PM5AntennaTuning.Operation.start.rawValue:
            fieldIsOn = true
            return [frame(command, Data())]
        case PM5AntennaTuning.Operation.sample.rawValue:
            let millivolts: UInt32 = command == PM5AntennaTuning.Mode.hfCommand ? 12_750 : 23_400
            let sample = frame(command, Data(PM5Wire.le32(millivolts)))
            if tuningButtonPressed {
                tuningButtonPressed = false
                return [frame(command, Data(), status: UInt8(bitPattern: PM5AntennaTuning.buttonAbortStatus)), sample]
            }
            return [sample]
        case PM5AntennaTuning.Operation.off.rawValue:
            fieldIsOn = false
            return [frame(command, Data())]
        default:
            return [frame(command, Data(), status: 0xFE)]
        }
    }

    private func downloadTrace(_ request: Data) -> [Data] {
        guard PM5Wire.word32(request, at: 0) == 0, PM5Wire.word32(request, at: 4) == UInt32(trace.count), !trace.isEmpty else {
            return [frame(PM5Command.downloadBigBuf, Data(), status: 0xFE)]
        }
        let cut = trace.count / 2
        let first = frame(PM5Command.downloadedBigBuf, Data(count: 4) + trace.prefix(cut))
        if unplugsDuringTraceDownload {
            onBytes?(first)
            unplug()
            return []
        }
        let second = frame(PM5Command.downloadedBigBuf, Data(PM5Wire.le32(UInt32(cut))) + trace.dropFirst(cut))
        let size = PM5Wire.le32(UInt32(trace.count))
        let receipt = frame(PM5Command.downloadBigBuf, Data(size + size))
        return truncatesTraceDownload ? [first, receipt] : [first, second, receipt]
    }

    private func emulator(_ command: UInt16, _ payload: Data) -> Data {
        guard payload.count >= 4, let block = PM5Wire.word16(payload, at: 0), payload[3] == 4 else {
            return frame(command, Data(), status: 0xFE)
        }
        let start = 4 * Int(block), end = start + 4 * Int(payload[2])
        guard start < end, end <= emulatorMemory.count else { return frame(command, Data(), status: 0xFE) }
        if command == PM5EmulatorImage.memset {
            guard payload.count == 5 + end - start else { return frame(command, Data(), status: 0xFE) }
            if payload[4] == 1 { emulatorMemory.resetBytes(in: 0..<emulatorMemory.count) }
            emulatorMemory.replaceSubrange(start..<end, with: payload.dropFirst(5))
            return frame(command, Data())
        }
        var readback = emulatorMemory.subdata(in: start..<end)
        if corruptsEmulatorReadback { readback[0] ^= 0x01 }
        return frame(command, readback)
    }

    private func typeA(_ exchange: Data) -> Data {
        if exchange.isEmpty {
            let uid: Data, sak: UInt8
            switch card {
            case .ntag215: (uid, sak) = (ntag.prefix(3) + ntag[4..<8], 0)
            case .classic: (uid, sak) = (Data([0xDE, 0xAD, 0xBE, 0xEF]), 0x08)
            default: return frame(PM5TypeA.reader, Data(count: 4))
            }
            var card = Data(count: 19)
            card.replaceSubrange(0..<uid.count, with: uid)
            card[10] = UInt8(uid.count)
            card[13] = sak
            return frame(PM5TypeA.reader, Data([19, 0, 1, 0]) + card)
        }
        guard card == .ntag215 else { return frame(PM5TypeA.reader, Data(count: 4)) }
        let answer: Data
        switch exchange[0] {
        case 0x60: answer = (currentBatchTag?.model ?? .ntag215).version
        case 0x30: answer = ntag.subdata(in: (Int(exchange[1]) * 4)..<(Int(exchange[1]) * 4 + 16))
        case 0x3C: answer = Data(repeating: 0, count: 32)
        default:
            let offset = Int(exchange[1]) * 4
            ntag.replaceSubrange(offset..<(offset + 4), with: exchange.dropFirst(2).prefix(4))
            if unplugsDuringWrite { unplug() }
            if removesTagDuringWrite {
                removesTagDuringWrite = false
                presentBatchTag(nil)
                return frame(PM5TypeA.reader, Data(count: 4))
            }
            return frame(PM5TypeA.reader, Data([1, 0, 0, 0, 0x0A]))
        }
        return frame(PM5TypeA.reader, Data([UInt8(answer.count + 2), 0, 0, 0]) + answer + Data(PM5Wire.le16(PM5Wire.crcA(answer))))
    }

    private func sector(_ request: Data) -> Data {
        let number = request[0]
        guard request.dropFirst(2) == Self.classicKey, number != Self.lockedSector else {
            return frame(PM5MifareClassic.readSector, Data(), status: 0xFF)
        }
        let blocks = Data((0..<48).map { number &* 16 &+ UInt8($0) })
        return frame(PM5MifareClassic.readSector, blocks + Data(count: 6) + Data([0xFF, 0x07, 0x80, 0x69]) + Data(count: 6))
    }

    private func vicinity(_ request: Data) -> Data {
        guard card == .vicinity else { return frame(PM5Command.hf15Command, Data(), status: 0xFC) }
        let uid = Data([0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x04, 0xE0])
        var answer: Data
        switch request[1] {
        case 0x01: answer = Data([0, 0]) + uid
        case 0x2B: answer = Data([0, 4]) + uid + Data([27, 3])
        default: answer = Data([0]) + Data((0..<4).map { request[10] &* 4 &+ $0 })
        }
        answer.append(contentsOf: PM5Wire.le16(PM5TypeV.crc(answer)))
        return frame(PM5Command.hf15Command, answer)
    }

    /// Puts the next sample card on the antenna.
    public func nextCard() {
        if currentBatchTag != nil {
            currentBatchTag = nil
            batchMemory.removeAll()
            ntag = Self.sampleTag(number: 0)
        }
        if cards.count > 1 { cards.append(cards.removeFirst()) }
    }

    public func presentNextBatchTag() {
        demoTagNumber += 1
        presentBatchTag(.ntag215, number: demoTagNumber, model: .ntag216)
    }

    func presentBatchTag(_ card: Card?, number: Int = 0, model: PM5NTAGModel = .ntag215) {
        if let previous = currentBatchTag, previous.card == .ntag215 { batchMemory[previous.number] = ntag }
        currentBatchTag = (card, number, model)
        if card == .ntag215 { ntag = batchMemory[number] ?? Self.sampleTag(number: number, model: model) }
    }

    /// One debug line, the way the PM5's own monitors report what they find.
    func debug(_ text: String) -> Data {
        frame(PM5Wire.Command.debugPrintString, Data([0, 0]) + Data(text.utf8))
    }

    private func frame(_ command: UInt16, _ payload: Data, status: UInt8 = 0) -> Data {
        Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000) + [status, 0] + PM5Wire.le16(command))
            + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC))
    }
}

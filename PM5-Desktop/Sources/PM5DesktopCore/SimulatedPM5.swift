import Foundation
import PM5Wire

/// Answers the commands this app sends, with sample tags instead of an antenna.
@MainActor
public final class SimulatedPM5: PM5USBTransport {
    public enum Card: CaseIterable { case ntag215, classic, vicinity }

    public var onBytes: ((Data) -> Void)?
    public var onDisconnect: ((String) -> Void)?
    private var cards: [Card]
    private(set) var ntag: Data
    private(set) var commands: [UInt16] = []
    var unplugsDuringWrite = false
    private var isOpen = false

    static let classicKey = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    static let lockedSector = 5

    public init(cards: [Card] = Card.allCases) {
        self.cards = cards
        ntag = Data(count: 135 * 4)
        ntag.replaceSubrange(0..<9, with: [0x04, 0xA1, 0xB2, 0x9F, 0xC3, 0xD4, 0xE5, 0x80, 0x72])
        ntag.replaceSubrange(12..<16, with: [0xE1, 0x10, 0x3E, 0])
        ntag[130 * 4 + 7] = 0xFF
        if let link = try? PM5NDEF.encodeType2(message: PM5NDEF.encodeMessage(.uri("https://example.com/badge")),
                                               existingUserMemory: Data(), capacity: 496) {
            ntag.replaceSubrange(16..<(16 + link.count), with: link)
        }
    }

    public func open() throws { isOpen = true }
    public func close() { isOpen = false }

    func unplug() {
        guard isOpen else { return }
        isOpen = false
        onDisconnect?("The PM5 was disconnected.")
    }

    public func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        guard isOpen, let command = PM5Wire.word16(data, at: 6) else {
            completion(.failure(PM5PreWriteFailure(PM5CommandSession.SessionError.disconnected)))
            return
        }
        commands.append(command)
        completion(.success(()))
        let body = Data(data.dropFirst(8).dropLast(2))
        Task {
            // Long enough to see progress in the demo, short enough for tests.
            try? await Task.sleep(for: .milliseconds(4))
            for reply in replies(to: command, body: body) where isOpen { onBytes?(reply) }
        }
    }

    private func replies(to command: UInt16, body: Data) -> [Data] {
        switch command {
        case PM5Command.breakLoop, PM5Command.hfDropField: return []
        case PM5Wire.Command.ping: return [frame(command, body)]
        case PM5Wire.Command.version:
            let text = Data("Bootrom.... demo-gc1dc5df9e\nOS......... Iceman/master/v4.21611-900-gc1dc5df9e-suspect\n".utf8)
            return [frame(command, Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(UInt32(text.count))) + text)]
        case PM5Command.capabilities:
            return [frame(command, Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xFF, 0xBF, 0x3C, 0xE0, 0x0F, 0, 0x20, 2]))]
        case PM5TypeA.reader: return [typeA(Data(body.dropFirst(16)))]
        case PM5MifareClassic.readSector: return [sector(body)]
        case PM5Command.hf15Command: return [vicinity(Data(body.dropFirst(3)))]
        case PM5LFFormat.em410x.command: return [debug("EM TAG ID: 0F0368568B - (00086_104_06837771)")]
        case PM5LFFormat.hid.command: return [debug("TAG ID: 2004e2c8a6 (25939) - Format Len: 26 bit - FC: 113 - Card: 25939")]
        case PM5LFFormat.awid.command, PM5LFFormat.ioProx.command: return []
        default: return [frame(command, Data())]
        }
    }

    private func typeA(_ exchange: Data) -> Data {
        if exchange.isEmpty {
            let uid: Data, sak: UInt8
            switch cards.first {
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
        let answer: Data
        switch exchange[0] {
        case 0x60: answer = Data([0, 4, 4, 2, 1, 0, 0x11, 3])
        case 0x30: answer = ntag.subdata(in: (Int(exchange[1]) * 4)..<(Int(exchange[1]) * 4 + 16))
        default:
            let offset = Int(exchange[1]) * 4
            ntag.replaceSubrange(offset..<(offset + 4), with: exchange.dropFirst(2).prefix(4))
            if unplugsDuringWrite { unplug() }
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
        guard cards.first == .vicinity else { return frame(PM5Command.hf15Command, Data(), status: 0xFC) }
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
    public func nextCard() { if cards.count > 1 { cards.append(cards.removeFirst()) } }

    private func debug(_ text: String) -> Data {
        frame(PM5Wire.Command.debugPrintString, Data([0, 0]) + Data(text.utf8))
    }

    private func frame(_ command: UInt16, _ payload: Data, status: UInt8 = 0) -> Data {
        Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000) + [status, 0] + PM5Wire.le16(command))
            + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC))
    }
}

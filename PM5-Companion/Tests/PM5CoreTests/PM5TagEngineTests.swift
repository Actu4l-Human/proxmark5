import XCTest
@testable import PM5Wire

@MainActor
final class PM5TagEngineTests: XCTestCase {
    private var backups: [PM5TagIO.Capture] = []

    // MARK: - Restore

    func testRestorePutsTheSavedMemoryBackAfterSavingTheCurrentOne() async throws {
        let tag = FakeNTAG(.ntag215)
        try tag.store(.uri("https://example.com/original"))
        let saved = try XCTUnwrap(PM5Type2Saved(family: "NFC Type 2", bytes: tag.dump, notes: ""))
        try tag.store(.uri("https://example.com/a-much-longer-replacement-that-must-not-survive"))
        let replaced = tag.dump

        let result = try await tag.io.restore(saved, to: tag.select()) { [unowned self] in
            XCTAssertTrue(tag.writes.isEmpty, "The backup must exist before the first write")
            backups.append($0)
        }

        XCTAssertEqual(result, .written)
        XCTAssertEqual(saved, .memory(tag.dump))
        XCTAssertEqual(backups.map(\.bytes), [replaced])
        XCTAssertEqual(tag.writes.first?.data[1], 0, "The message length is cleared before anything else changes")
        XCTAssertEqual(tag.writes.last?.page, 4, "The message length is published last")
        let repeated = try await tag.io.restore(saved, to: tag.select()) { [unowned self] in backups.append($0) }
        XCTAssertEqual(repeated, .unchanged)
        XCTAssertEqual(backups.count, 1)
    }

    func testRestoreToAnotherSizeCarriesOnlyTheMessage() async throws {
        let source = FakeNTAG(.ntag213)
        source.memory.replaceSubrange(16..<24, with: [1, 3, 0xA0, 0x0C, 0x34, 3, 0, 0xFE])
        try source.store(.uri("https://example.com/badge"))
        let saved = try XCTUnwrap(PM5Type2Saved(family: "Type 2 pre-write backup", bytes: source.dump, notes: "Full memory"))
        let tag = FakeNTAG(.ntag215)
        try tag.store(.text(String(repeating: "old ", count: 60)))

        let result = try await tag.io.restore(saved, to: tag.select()) { _ in }

        XCTAssertEqual(result, .written)
        let user = Data(tag.dump.dropFirst(16))
        XCTAssertEqual(user.first, 3, "NTAG213's lock control block would point into NTAG215's user memory")
        XCTAssertEqual(try PM5NDEF.parseType2(user).map(\.value), ["https://example.com/badge"])
        let end = try XCTUnwrap(user.firstIndex(of: 0xFE))
        XCTAssertTrue(user[(end + 1)...].allSatisfy { $0 == 0 }, "Nothing of the old text may stay behind")
    }

    func testRestoreRefusesContentThatDoesNotFitWithoutWriting() async throws {
        let source = FakeNTAG(.ntag215)
        try source.store(.text(String(repeating: "x", count: 300)))
        let tag = FakeNTAG(.ntag213)
        let saved = try XCTUnwrap(PM5Type2Saved(family: "NFC Type 2", bytes: source.dump, notes: ""))
        await assertThrows(containing: "doesn’t fit") {
            _ = try await tag.io.restore(saved, to: tag.select()) { [unowned self] in backups.append($0) }
        }
        XCTAssertTrue(tag.writes.isEmpty)
        XCTAssertTrue(backups.isEmpty)
    }

    func testRestoreChecksEveryPageBeforeTheFirstWrite() async throws {
        let source = FakeNTAG(.ntag215)
        try source.store(.uri("https://example.com/original"))
        let saved = try XCTUnwrap(PM5Type2Saved(family: "NFC Type 2", bytes: source.dump, notes: ""))
        let changes: [(FakeNTAG) -> Void] = [
            { $0.memory[130 * 4] = 0x80 }, // the last lock bit covers pages 128 and 129
            { $0.memory[130 * 4] = 0x40 }, // pages 112–127
            { $0.memory[130 * 4 + 7] = 0x20 }, // password from page 32
            { $0.version = nil }
        ]
        for (index, change) in changes.enumerated() {
            let tag = FakeNTAG(.ntag215)
            change(tag)
            tag.wake()
            do {
                _ = try await tag.io.restore(saved, to: tag.select()) { [unowned self] in backups.append($0) }
                // NDEF memory ends at page 127, so a lock on 128 and 129 is not in the way.
                XCTAssertEqual(index, 0)
            } catch {
                XCTAssertNotEqual(index, 0, "\(error)")
                XCTAssertTrue(tag.writes.isEmpty)
            }
        }
        XCTAssertEqual(backups.count, 1)
    }

    func testAnInterruptedRestoreLeavesAnEmptyMessageAndCanBeRepeated() async throws {
        let source = FakeNTAG(.ntag215)
        try source.store(.text("The original text, long enough to span several pages"))
        let saved = try XCTUnwrap(PM5Type2Saved(family: "NFC Type 2", bytes: source.dump, notes: ""))
        let tag = FakeNTAG(.ntag215)
        try tag.store(.uri("https://example.com/new"))
        tag.leavesAfterWrites = 4
        await assertThrows { _ = try await tag.io.restore(saved, to: tag.select()) { _ in } }
        XCTAssertEqual(try PM5NDEF.parseType2(Data(tag.dump.dropFirst(16))), [])

        tag.leavesAfterWrites = nil
        _ = try await tag.io.restore(saved, to: tag.select()) { _ in }
        XCTAssertEqual(saved, .memory(tag.dump))
    }

    func testRestoresTheOnePageAnEarlierWriteReplaced() async throws {
        let tag = FakeNTAG(.ntag215)
        try tag.store(.text("Some text on the tag"))
        let original = Data(tag.memory[40..<44])
        _ = try await tag.io.writeType2Page(10, data: Data([1, 2, 3, 4]), tag: tag.select()) { [unowned self] in backups.append($0) }
        let backup = try XCTUnwrap(backups.first)
        let saved = try XCTUnwrap(PM5Type2Saved(family: backup.family, bytes: backup.bytes, notes: backup.notes))
        XCTAssertEqual(saved, .page(10, original))
        _ = try await tag.io.restore(saved, to: tag.select()) { _ in }
        XCTAssertEqual(Data(tag.memory[40..<44]), original)
    }

    func testOnlyType2CopiesCanBeRestored() {
        let dump = FakeNTAG(.ntag213).dump
        XCTAssertNil(PM5Type2Saved(family: "MIFARE Classic", bytes: Data(count: 1_024), notes: ""))
        XCTAssertNil(PM5Type2Saved(family: "ISO 15693", bytes: dump, notes: ""))
        XCTAssertNil(PM5Type2Saved(family: "NFC Type 2", bytes: dump.dropLast(), notes: ""), "Truncated copy")
        XCTAssertNil(PM5Type2Saved(family: "Type 2 pre-write backup", bytes: Data(count: 4), notes: "renamed"))
        XCTAssertNil(PM5Type2Saved(family: "Type 2 pre-write backup", bytes: Data(count: 4), notes: "Original page 3, prior to attempted write"))
        // A copy of a locked tag is still good content for another tag.
        var locked = dump
        locked[15] = 0x0F
        XCTAssertNotNil(PM5Type2Saved(family: "NFC Type 2", bytes: locked, notes: ""))
    }

    // MARK: - Permanent lock

    func testLockWritesOnlyTheThreeLockPagesAndTheTagThenRefusesWrites() async throws {
        for (model, bits) in [(PM5NTAGModel.ntag213, [UInt8](arrayLiteral: 0xFF, 0x0F, 0x3F, 0)), (.ntag215, [0xFF, 0, 0x0F, 0]), (.ntag216, [0xFF, 0x3F, 0x7F, 0])] {
            let tag = FakeNTAG(model)
            try tag.store(.uri("https://example.com/final"))
            let before = Data(tag.dump.dropFirst(16))

            let result = try await tag.io.lockForGood(tag.select())

            XCTAssertEqual(result, .written)
            XCTAssertEqual(tag.writes.map(\.page), [3, model.dynamicLockPage, 2])
            XCTAssertEqual(tag.writes[0].data, Data([0xE1, 0x10, model.capacityByte, 0x0F]))
            XCTAssertEqual(tag.writes[1].data, Data(bits))
            XCTAssertEqual(tag.writes[2].data.suffix(2), Data([0xFF, 0xFF]))
            XCTAssertEqual(Data(tag.dump.dropFirst(16)), before, "Locking must not touch the content")
            let details = try await tag.io.details(of: tag.select())
            XCTAssertEqual(details?.writing, .locked)
            await assertThrows { _ = try await tag.io.writeNDEF(.text("no"), to: tag.select()) { _ in } }
            let repeated = try await tag.io.lockForGood(tag.select())
            XCTAssertEqual(repeated, .unchanged)
            XCTAssertEqual(tag.writes.count, 3)
        }
    }

    func testALiftAfterTheReadOnlyMarkIsOnlyPartlyLocked() async throws {
        // One or two of the three lock writes made: the tag is read-only but not fully locked, so it must still be
        // offered a lock. All three made: the interruption is only in the read-back, and the tag is locked.
        // The tag leaves before its next write, after one or two of the three lock writes.
        for writes in 1...2 {
            let tag = FakeNTAG(.ntag215)
            tag.leavesAfterWrites = writes
            await assertThrows { _ = try await tag.io.lockForGood(tag.select()) }
            tag.leavesAfterWrites = nil
            let details = try await tag.io.details(of: tag.select())
            XCTAssertEqual(details?.writing, .partlyLocked, "\(writes) lock writes were made")
            // Locking again is safe and completes the job.
            _ = try await tag.io.lockForGood(tag.select())
            let after = try await tag.io.details(of: tag.select())
            XCTAssertEqual(after?.writing, .locked)
        }
        // The engine also refuses to treat the mark alone as a finished lock.
        let tag = FakeNTAG(.ntag215)
        tag.memory[15] = 0x0F
        tag.wake()
        let details = try await tag.io.details(of: tag.select())
        XCTAssertEqual(details?.writing, .partlyLocked)
    }

    func testLockResumesAfterAnInterruption() async throws {
        for writes in 0...2 {
            let tag = FakeNTAG(.ntag215)
            tag.leavesAfterWrites = writes
            await assertThrows(containing: "partly locked") { _ = try await tag.io.lockForGood(tag.select()) }
            tag.leavesAfterWrites = nil
            let result = try await tag.io.lockForGood(tag.select())
            XCTAssertEqual(result, .written)
            let details = try await tag.io.details(of: tag.select())
            XCTAssertEqual(details?.writing, .locked)
        }
    }

    func testLockRefusesTagsItCannotFinish() async throws {
        let changes: [(FakeNTAG) -> Void] = [
            { $0.memory[130 * 4 + 7] = 0x04 }, // password from page 4
            { $0.memory[130 * 4 + 7] = 0x82 }, // password from the lock page itself
            { $0.version = Data([0, 4, 3, 1, 1, 0, 0x0B, 3]) },
            { $0.version = nil }
        ]
        for change in changes {
            let tag = FakeNTAG(.ntag215)
            change(tag)
            tag.wake()
            do {
                _ = try await tag.io.lockForGood(tag.select())
                XCTFail("Expected a refusal")
            } catch { XCTAssertFalse(error.localizedDescription.contains("partly locked"), "Nothing was written") }
            XCTAssertTrue(tag.writes.isEmpty)
        }
    }

    // MARK: - Details

    func testDetailsDescribeModelMemoryAndWriting() async throws {
        let tag = FakeNTAG(.ntag215)
        func details() async throws -> PM5TagDetails? { try await tag.io.details(of: tag.select()) }
        var found = try await details()
        XCTAssertEqual(found?.model, "NTAG215")
        XCTAssertEqual(found?.memoryBytes, 496)
        XCTAssertEqual(found?.writing, .open)
        XCTAssertNil(found?.hasValidSignature, "No answer to the signature request proves nothing")

        tag.memory[130 * 4] = 0x02
        found = try await details()
        XCTAssertEqual(found?.writing, .partlyLocked)
        tag.memory[130 * 4 + 7] = 0x04
        found = try await details()
        XCTAssertEqual(found?.writing, .password(fromPage: 4))
        tag.hidesProtectedPages = true
        found = try await details()
        XCTAssertEqual(found?.writing, .password(fromPage: nil))
        XCTAssertTrue(tag.writes.isEmpty)
    }

    func testDetailsOfChipsWithoutAVersion() async throws {
        let tag = FakeNTAG(.ntag213)
        tag.version = nil
        let found = try await tag.io.details(of: tag.select())
        XCTAssertEqual(found?.model, "NFC Type 2, model not reported")
        XCTAssertEqual(found?.memoryBytes, 144)
        XCTAssertNil(found?.writing)
    }

    func testDetailsCheckTheFactorySignature() async throws {
        let tag = FakeNTAG(.ntag213)
        tag.memory.replaceSubrange(0..<9, with: [0x04, 0xE1, 0x0C, 0x61, 0xDA, 0x99, 0x3C, 0x80, 0xFF])
        tag.signature = try PM5Hex.decode("8B76052EE42F5567BEB53238B3E3F9950707C0DCC956B5C5EFCFDB709B2D82B3")
        var found = try await tag.io.details(of: tag.select())
        XCTAssertEqual(found?.hasValidSignature, true)
        tag.memory[7] = 0x81
        found = try await tag.io.details(of: tag.select())
        XCTAssertEqual(found?.hasValidSignature, false)
    }

    func testRealNXPSignatures() throws {
        // UID and signature pairs published with the official client, tools/recover_pk.py:100-110.
        let genuine = [
            ("04C1285A373080", "CEA2EB0B3C95D0844A95B824A7553703B3702378033BF0987899DB70151A19E7"),
            ("04C2285A373080", "A561506723D422D29ED9F93E60D20B9ED1E05CC1BF81DA19FE500CA0B81CC0ED"),
            ("04E10CDA993C80", "8B76052EE42F5567BEB53238B3E3F9950707C0DCC956B5C5EFCFDB709B2D82B3"),
            ("04DB0BDA993C80", "6048EFD9417CD10F6B7F1818D471A7FE5B46868D2EABDC6307A1E0AAE139D8D0")
        ]
        for (uid, signature) in genuine {
            let uid = try PM5Hex.decode(uid)
            var signature = try PM5Hex.decode(signature)
            XCTAssertTrue(PM5NXPSignature.isValid(signature, uid: uid))
            signature[31] ^= 1
            XCTAssertFalse(PM5NXPSignature.isValid(signature, uid: uid))
        }
        XCTAssertFalse(PM5NXPSignature.isValid(Data(count: 32), uid: Data([4, 1, 2, 3, 4, 5, 6])))
        XCTAssertFalse(PM5NXPSignature.isValid(Data(repeating: 0xFF, count: 32), uid: Data([4, 1, 2, 3, 4, 5, 6])))
        XCTAssertFalse(PM5NXPSignature.isValid(Data(count: 31), uid: Data([4, 1, 2, 3, 4, 5, 6])))
    }

    func testDetailsNameSmartCards() async throws {
        var version: Data? = Data([0x04, 0x01, 0x01, 0x12, 0x00, 0x18, 0x05])
        let io = PM5TagIO(request: { command, payload, _, _ in
            let raw = payload.dropFirst(16)
            guard !raw.isEmpty else {
                var card = Data(count: 21)
                card.replaceSubrange(0..<7, with: [4, 1, 2, 3, 4, 5, 6])
                card[10] = 7; card[13] = 0x20; card[14] = 6
                card.replaceSubrange(15..<21, with: [6, 0x75, 0x77, 0x81, 2, 0x80])
                return PM5Reply(command: command, status: 0, reason: 0, payload: Data([21, 0, 1, 0]) + card)
            }
            XCTAssertEqual(Data(raw), Data([0x02, 0x90, 0x60, 0, 0, 0]))
            return FakeNTAG.answer(version.map { [0x02] + $0 + [0x91, 0xAF] } ?? Data([0x02, 0x6E, 0x00]))
        }, progress: { _ in })
        let probed = try await io.probeA()
        let card = try XCTUnwrap(probed)
        var found = try await io.details(of: card)
        XCTAssertEqual(found, PM5TagDetails(model: "MIFARE DESFire EV2", memoryBytes: 4_096))
        version = nil
        found = try await io.details(of: card)
        XCTAssertEqual(found?.model, "Smart card, such as a bank card, an ID or a phone")
    }

    private func assertThrows(containing text: String = "", _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Expected an error")
        } catch {
            if !text.isEmpty { XCTAssertTrue(error.localizedDescription.contains(text), error.localizedDescription) }
        }
    }
}

/// An NTAG21x that follows the data sheet: lock and capability bits only add up, new locks count after
/// the next selection, a password covers every page from AUTH0, and a refused command silences the tag.
@MainActor
final class FakeNTAG {
    let model: PM5NTAGModel
    var memory: Data
    var version: Data?
    var signature: Data?
    var hidesProtectedPages = false
    var leavesAfterWrites: Int?
    private(set) var writes: [(page: Int, data: Data)] = []
    private var locks = Data(count: 5)
    private var isAwake = false

    init(_ model: PM5NTAGModel) {
        self.model = model
        version = model.version
        memory = Data(count: model.totalPages * 4)
        memory.replaceSubrange(0..<9, with: [0x04, 0xA1, 0xB2, 0x9F, 0xC3, 0xD4, 0xE5, 0x80, 0x72])
        memory.replaceSubrange(12..<16, with: [0xE1, 0x10, model.capacityByte, 0])
        memory.replaceSubrange(16..<19, with: [3, 0, 0xFE])
        memory[model.dynamicLockPage * 4 + 7] = 0xFF
    }

    /// What the apps save: pages 0–3 and the user memory the capability container declares.
    var dump: Data { memory.prefix(16 + Int(model.capacityByte) * 8) }

    var io: PM5TagIO {
        PM5TagIO(request: { [unowned self] _, payload, _, _ in reply(to: Data(payload.dropFirst(16))) }, progress: { _ in })
    }

    func store(_ content: PM5NDEFContent) throws {
        let user = Data(dump.dropFirst(16))
        let new = try PM5NDEF.encodeType2(message: PM5NDEF.encodeMessage(content), existingUserMemory: user, capacity: user.count)
        memory.replaceSubrange(16..<(16 + user.count), with: new + Data(count: user.count - new.count))
    }

    func select() async throws -> ISO14443ATag { try await io.selectType2() }

    func wake() {
        isAwake = true
        locks = Data(memory[10..<12]) + Data(memory[(model.dynamicLockPage * 4)..<(model.dynamicLockPage * 4 + 3)])
    }

    static func answer(_ data: Data) -> PM5Reply {
        let bytes = data + Data(PM5Wire.le16(PM5Wire.crcA(Array(data))))
        return PM5Reply(command: PM5TypeA.reader, status: 0, reason: 0, payload: Data(PM5Wire.le16(UInt16(bytes.count))) + [0, 0] + bytes)
    }

    private func reply(to raw: Data) -> PM5Reply {
        let isGone = leavesAfterWrites.map { writes.count >= $0 } ?? false
        if raw.isEmpty {
            wake()
            var card = Data(count: 19)
            card.replaceSubrange(0..<7, with: memory[0..<3] + memory[4..<8])
            card[10] = 7
            card[11] = 0x44
            return PM5Reply(command: PM5TypeA.reader, status: 0, reason: 0, payload: Data([19, 0, 1, 0]) + card)
        }
        guard isAwake, !(isGone && raw[0] == 0xA2) else { return silence }
        let page = raw.count > 1 ? Int(raw[1]) : 0
        switch raw[0] {
        case 0x60: return version.map(Self.answer) ?? refusal
        case 0x3C: return signature.map(Self.answer) ?? refusal
        case 0x30:
            guard page < model.totalPages, !(hidesProtectedPages && page + 3 >= firstProtectedPage) else { return refusal }
            return Self.answer(Data((0..<16).map { memory[(page * 4 + $0) % memory.count] }))
        case 0xA2:
            let data = Data(raw.dropFirst(2))
            guard page >= 2, page < firstProtectedPage, !isLocked(page) else { return refusal }
            writes.append((page, data))
            for (index, byte) in data.enumerated() {
                let offset = page * 4 + index
                switch page {
                case 2: if index > 1 { memory[offset] |= byte }
                case 3: memory[offset] |= byte
                case model.dynamicLockPage: if index < 3 { memory[offset] |= byte }
                default: memory[offset] = byte
                }
            }
            return PM5Reply(command: PM5TypeA.reader, status: 0, reason: 0, payload: Data([1, 0, 0, 0, 0x0A]))
        default: return refusal
        }
    }

    private var firstProtectedPage: Int { Int(memory[model.dynamicLockPage * 4 + 7]) }

    private func isLocked(_ page: Int) -> Bool {
        if (3...15).contains(page) { return locks[page / 8] & (1 << (page % 8)) != 0 }
        guard model.userPages.contains(page) else { return false }
        let bit = (page - 16) / model.pagesPerDynamicLockBit
        return locks[2 + bit / 8] & (1 << (bit % 8)) != 0
    }

    private var silence: PM5Reply { PM5Reply(command: PM5TypeA.reader, status: 0, reason: 0, payload: Data([0, 0, 0, 0])) }

    private var refusal: PM5Reply {
        isAwake = false
        return PM5Reply(command: PM5TypeA.reader, status: 0, reason: 0, payload: Data([1, 0, 0, 0, 0]))
    }
}

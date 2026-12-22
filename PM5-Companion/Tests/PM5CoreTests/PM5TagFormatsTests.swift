import XCTest
@testable import PM5Wire

@MainActor
final class PM5TagFormatsTests: XCTestCase {
    // MARK: - Forms

    private func state(_ form: PM5TagDraft.Form, _ fill: (inout PM5TagDraft) -> Void) -> PM5TagDraft.State {
        var draft = PM5TagDraft()
        draft.form = form
        fill(&draft)
        return draft.state
    }

    private func assertProblem(_ state: PM5TagDraft.State, line: UInt = #line) {
        guard case .problem = state else { return XCTFail("Expected a problem, got \(state)", line: line) }
    }

    func testFormsBecomeTheLinksPhonesOpen() {
        for form in PM5TagDraft.Form.allCases { XCTAssertEqual(state(form) { _ in }, .empty) }
        XCTAssertEqual(state(.link) { $0.link = " https://example.com/a b " }, .ready(.uri("https://example.com/a%20b")))
        XCTAssertEqual(state(.text) { $0.text = "Hello\n" }, .ready(.text("Hello\n")))
        XCTAssertEqual(state(.phone) { $0.phone = "+31 (0)20-123.4567" }, .ready(.uri("tel:+310201234567")))
        XCTAssertEqual(state(.email) { $0.address = "me@example.com" }, .ready(.uri("mailto:me@example.com")))
        XCTAssertEqual(state(.email) { $0.address = "me@example.com"; $0.subject = "Lost & found"; $0.message = "Hi\nthere" },
                       .ready(.uri("mailto:me@example.com?subject=Lost%20%26%20found&body=Hi%0D%0Athere")))
        XCTAssertEqual(state(.map) { $0.place = "52.3702, 4.8952" },
                       .ready(.uri("https://maps.apple.com/?ll=52.3702,4.8952&q=52.3702,4.8952")))
        XCTAssertEqual(state(.map) { $0.place = "Café 1+1, Dam 1" }, .ready(.uri("https://maps.apple.com/?q=Caf%C3%A9%201%2B1,%20Dam%201")))
        XCTAssertEqual(state(.wifi) { $0.network = "Guest"; $0.password = "correct horse" },
                       .ready(.wifi(PM5WiFiNetwork(name: "Guest", password: "correct horse"))))
        XCTAssertEqual(state(.wifi) { $0.network = "Open" }, .ready(.wifi(PM5WiFiNetwork(name: "Open", password: nil))))
    }

    func testFormsExplainWhatIsWrong() {
        assertProblem(state(.link) { $0.link = "example.com" })
        assertProblem(state(.link) { $0.link = "example.com:8080/a" })
        assertProblem(state(.phone) { $0.phone = "call me" })
        assertProblem(state(.phone) { $0.phone = "12" })
        assertProblem(state(.phone) { $0.phone = "0800+123" })
        for address in ["me", "me@", "@example.com", "me@example", "a@b.com, c@d.com", "me@.com", "me@example.com?cc=x@y.com"] {
            assertProblem(state(.email) { $0.address = address })
        }
        assertProblem(state(.wifi) { $0.network = "Guest"; $0.password = "short" })
        assertProblem(state(.wifi) { $0.network = "Guest"; $0.password = "pässword" })
        assertProblem(state(.wifi) { $0.network = String(repeating: "é", count: 17) })
        assertProblem(state(.text) { $0.text = String(repeating: "x", count: 900) })
    }

    func testSmallestTagLeavesRoomForTheFactoryLockBlock() {
        // Text needs 7 bytes of record header, then a length, terminator and type; NTAG213 also starts with 5 lock control bytes.
        func text(_ count: Int) -> PM5NDEFContent { .text(String(repeating: "x", count: count)) }
        XCTAssertEqual(PM5NTAGModel.smallest(for: text(144 - 5 - 3 - 7)), .ntag213)
        XCTAssertEqual(PM5NTAGModel.smallest(for: text(144 - 5 - 3 - 7 + 1)), .ntag215)
        XCTAssertEqual(PM5NTAGModel.smallest(for: text(496 - 5 - 10)), .ntag215)
        XCTAssertEqual(PM5NTAGModel.smallest(for: text(496 - 5 - 10 + 1)), .ntag216)
        XCTAssertEqual(PM5NTAGModel.smallest(for: text(872 - 5 - 10)), .ntag216)
        XCTAssertNil(PM5NTAGModel.smallest(for: text(872 - 5 - 10 + 1)))
    }

    func testWiFiRecordMatchesWhatAndroidReads() throws {
        let message = try PM5NDEF.encodeMessage(.wifi(PM5WiFiNetwork(name: "Cafe", password: "12345678")))
        let type = Data("application/vnd.wfa.wsc".utf8)
        let credential = Data([0x10, 0x26, 0, 1, 1, 0x10, 0x45, 0, 4]) + Data("Cafe".utf8)
            + Data([0x10, 0x03, 0, 2, 0, 0x20, 0x10, 0x0F, 0, 2, 0, 0x08, 0x10, 0x27, 0, 8]) + Data("12345678".utf8)
            + Data([0x10, 0x20, 0, 6, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        XCTAssertEqual(message, Data([0xD2, UInt8(type.count), UInt8(credential.count + 4)]) + type
            + Data([0x10, 0x0E, 0, UInt8(credential.count)]) + credential)
        let record = try XCTUnwrap(PM5NDEF.parseMessage(message).first)
        XCTAssertEqual(record.value, "Wi-Fi network “Cafe”")
        XCTAssertFalse(record.value.contains("12345678"))

        let open = try PM5NDEF.encodeMessage(.wifi(PM5WiFiNetwork(name: "Cafe", password: nil)))
        XCTAssertNil(open.range(of: Data([0x10, 0x27])), "Android ignores an open network that carries a key")
        XCTAssertNotNil(open.range(of: Data([0x10, 0x03, 0, 2, 0, 1, 0x10, 0x0F, 0, 2, 0, 1])))
    }

    func testAMalformedWiFiRecordStaysReadableAsBytes() throws {
        let type = Data("application/vnd.wfa.wsc".utf8)
        let message = Data([0xD2, UInt8(type.count), 4]) + type + Data([0x10, 0x0E, 0, 9])
        XCTAssertEqual(try PM5NDEF.parseMessage(message).first?.value, "100E0009")
    }

    func testLinkTagImageHoldsTheLinkAndNothingElse() throws {
        let image = try PM5EmulatorImage.type2(content: .uri("https://example.com/hello"))
        XCTAssertEqual(image.tagType, 7)
        XCTAssertEqual(image.bytes.count, 56 + 45 * 4)
        let memory = Data(image.bytes.dropFirst(56))
        XCTAssertEqual(memory[12..<16], Data([0xE1, 0x10, 0x12, 0x0F]), "Phones must see a read-only tag")
        XCTAssertEqual(try PM5NDEF.parseType2(Data(memory[16..<160])).map(\.value), ["https://example.com/hello"])
        XCTAssertEqual(try PM5EmulatorImage.type2(content: .text(String(repeating: "x", count: 400))).bytes.count, 56 + 135 * 4)
        XCTAssertThrowsError(try PM5EmulatorImage.type2(content: .text(String(repeating: "x", count: 1_000))))
    }

    // MARK: - Other cards

    private func reply(_ family: PM5OtherCard.Family, _ payload: Data, status: Int8 = 0) -> PM5Reply {
        PM5Reply(command: family.command, status: status, reason: 0, payload: payload)
    }

    func testOtherCardRequestsMatchTheFirmwareStructures() {
        XCTAssertEqual(PM5OtherCard.Family.typeB.payload, Data([0x43, 0x08, 0, 0, 0, 0, 0, 0]))
        XCTAssertEqual(PM5OtherCard.Family.srx.payload, Data([0x83, 0x08, 0, 0, 0, 0, 0, 0]))
        XCTAssertEqual(PM5OtherCard.Family.felica.payload, Data([0x81, 0, 0, 0, 0]))
        XCTAssertEqual(PM5OtherCard.Family.iclass.payload, Data([3, 0]))
    }

    func testOtherCardsAreNamedByTheirOwnID() throws {
        let typeB = Data([1, 2, 3, 4]) + Data(count: 6) + Data([4]) + Data(count: 9)
        XCTAssertEqual(try PM5OtherCard.parse(reply(.typeB, typeB), family: .typeB)?.id, "01020304")
        let srx = Data([8, 7, 6, 5, 4, 3, 2, 0xD0]) + Data(count: 2) + Data([8]) + Data(count: 9)
        XCTAssertEqual(try PM5OtherCard.parse(reply(.srx, srx), family: .srx)?.id, "D002030405060708")
        let felica = Data([1, 0x2E, 3, 4, 5, 6, 7, 8]) + Data(count: 26)
        XCTAssertEqual(try PM5OtherCard.parse(reply(.felica, felica), family: .felica)?.id, "012E030405060708")
        let iclass = Data([1, 9, 8, 7, 6, 0xF9, 0xFF, 0x12, 0xE0]) + Data(count: 40)
        XCTAssertEqual(try PM5OtherCard.parse(reply(.iclass, iclass), family: .iclass)?.id, "09080706F9FF12E0")
    }

    func testNoCardIsNotAnErrorButAMalformedReplyIs() throws {
        for family in PM5OtherCard.Family.allCases {
            XCTAssertNil(try PM5OtherCard.parse(reply(family, Data(), status: -4), family: family))
            XCTAssertThrowsError(try PM5OtherCard.parse(reply(family, Data([1, 2, 3])), family: family))
        }
        XCTAssertNil(try PM5OtherCard.parse(reply(.iclass, Data(count: 49)), family: .iclass), "The status byte reports no serial number")
        XCTAssertThrowsError(try PM5OtherCard.parse(reply(.felica, Data(count: 34)), family: .felica))
        XCTAssertThrowsError(try PM5OtherCard.parse(reply(.typeB, Data(count: 20)), family: .iclass))
    }

    func testNewCommandsNeedTheMatchingFirmwareFeature() throws {
        func capabilities(_ flags: UInt32) throws -> PM5Capabilities {
            try PM5Capabilities(reply: PM5Reply(command: PM5Command.capabilities, status: 0, reason: 0, payload:
                Data([13, 0, 0, 0, 0, 0, 4, 0, 0]) + Data(PM5Wire.le32(flags)) + Data([0xE0, 0x0F, 0, 0x20, 2])))
        }
        for (bit, commands) in [(7, [PM5LFCopy.em410x, PM5LFCopy.hid]), (15, [PM5OtherCard.Family.typeB.command, PM5OtherCard.Family.srx.command]),
                                (17, [PM5OtherCard.Family.felica.command]), (19, [PM5OtherCard.Family.iclass.command])] {
            for command in commands {
                XCTAssertTrue(try capabilities(1 << bit).supports(command))
                XCTAssertFalse(try capabilities(~(1 << bit)).supports(command))
            }
        }
    }

    // MARK: - Fob copies

    private func fob(_ line: String, _ format: PM5LFFormat) throws -> PM5LFTag { try XCTUnwrap(PM5LFTagParser.tag(line, format: format)) }

    func testFobCopiesRebuildTheExactID() throws {
        let em = try PM5LFCopy.request(for: fob("EM TAG ID: 0F0368568B - (00086_104_06837771)", .em410x))
        XCTAssertEqual(em.command, 0x0211)
        XCTAssertEqual(em.payload, Data([0, 0, 64, 0x0F, 0, 0, 0, 0x8B, 0x56, 0x68, 0x03]))
        let short = try PM5LFCopy.request(for: fob("TAG ID: 2004e2c8a6 (25939) - Format Len: 26 bit - FC: 113 - Card: 25939", .hid))
        XCTAssertEqual(short.command, 0x0210)
        XCTAssertEqual(short.payload, Data([0, 0, 0, 0, 0x20, 0, 0, 0, 0xA6, 0xC8, 0xE2, 0x04, 0, 0, 0]))
        let long = try PM5LFCopy.request(for: fob("TAG ID: 1234567fedcba9876543210 (6408)", .hid))
        XCTAssertEqual(long.payload, Data(PM5Wire.le32(0x1234567) + PM5Wire.le32(0xFEDCBA98) + PM5Wire.le32(0x76543210)) + Data([1, 0, 0]))
        // Above 44 bits the firmware drops a short-format request without answering it.
        let wide = try PM5LFCopy.request(for: PM5LFTag(format: .hid, id: "100000000001", detail: nil))
        XCTAssertEqual(wide.payload.suffix(3), Data([1, 0, 0]))
    }

    func testACopyCountsOnlyWhenTheBlankAnswersWithTheID() async throws {
        let original = try fob("TAG ID: 2004e2c8a6 (25939) - Format Len: 26 bit - FC: 113 - Card: 25939", .hid)
        let other = try fob("TAG ID: 2004e2c8a8 (25940) - Format Len: 26 bit - FC: 113 - Card: 25940", .hid)
        /// Copies with these reads before and after the write. Returns the error text and the number of writes.
        func copy(before: PM5LFTag?, after: PM5LFTag?, status: Int8 = 0) async -> (problem: String?, writes: Int) {
            var writes = 0
            let io = PM5TagIO(request: { command, _, _, _ in
                writes += 1
                return PM5Reply(command: command, status: status, reason: 0, payload: Data())
            }, progress: { _ in })
            do {
                try await io.copy(original) { _ in writes == 0 ? before : after }
                return (nil, writes)
            } catch { return (error.localizedDescription, writes) }
        }
        var result = await copy(before: nil, after: original)
        XCTAssertNil(result.problem)
        result = await copy(before: other, after: original)
        XCTAssertNil(result.problem, "A used blank may hold another ID")
        result = await copy(before: original, after: original)
        XCTAssertTrue(result.problem?.contains("Take the original away") == true)
        XCTAssertEqual(result.writes, 0)
        result = await copy(before: nil, after: nil)
        XCTAssertTrue(result.problem?.contains("doesn’t answer") == true)
        result = await copy(before: nil, after: other)
        XCTAssertTrue(result.problem?.contains("different ID") == true)
        result = await copy(before: nil, after: original, status: -1)
        XCTAssertNotNil(result.problem)
    }

    func testFobsACopyWouldChangeAreRefused() throws {
        XCTAssertFalse(PM5LFCopy.supports(try fob("EM TAG ID: 0F0368568B - ( 00086_104_06837771 ) Electra 7", .em410x)))
        XCTAssertFalse(PM5LFCopy.supports(try fob("EM TAG ID: 0F0368568B - ( 00086_104_06837771 ) on 128b frame with data 0010002A", .em410x)))
        XCTAssertFalse(PM5LFCopy.supports(PM5LFTag(format: .hid, id: "F" + String(repeating: "0", count: 22) + "1", detail: nil)))
        XCTAssertFalse(PM5LFCopy.supports(PM5LFTag(format: .awid, id: String(repeating: "A", count: 24), detail: nil)))
        XCTAssertFalse(PM5LFCopy.supports(PM5LFTag(format: .ioProx, id: String(repeating: "A", count: 16), detail: nil)))
        XCTAssertFalse(PM5LFCopy.supports(PM5LFTag(format: .em410x, id: "0F03", detail: nil)))
    }
}

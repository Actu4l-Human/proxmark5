import XCTest
@testable import PM5Wire

final class PM5FeatureTests: XCTestCase {
    private func reply(_ command: UInt16, _ data: Data) -> PM5Reply {
        PM5Reply(command: command, status: 0, reason: 0, payload: data)
    }

    func testCompactBatteryTelemetry() throws {
        var packet = Data([1, 1])
        for word: UInt16 in [82, 4090, 0, 385, 473, 500, 318] {
            packet.append(contentsOf: PM5Wire.le16(word))
        }
        packet.append(contentsOf: [0, 3, 94])
        XCTAssertEqual(packet.count, 19)
        let battery = try PM5Battery(reply: reply(PM5Command.battery, packet))
        XCTAssertEqual(battery.chargePercent, 82)
        XCTAssertEqual(battery.voltageMillivolts, 4090)
        XCTAssertEqual(battery.temperatureCelsius, 31.8, accuracy: 0.0001)
        XCTAssertEqual(battery.healthPercent, 94)
        XCTAssertThrowsError(try PM5Battery(reply: reply(PM5Command.battery, packet.prefix(18))))
    }

    func testType2ReadCRCAndWriteSafety() throws {
        XCTAssertThrowsError(try PM5TypeA.writeUserPage(3, data: Data([1,2,3,4])))
        XCTAssertThrowsError(try PM5TypeA.writeUserPage(4, data: Data([1,2,3])))
        XCTAssertEqual(try PM5TypeA.writeUserPage(225, data: Data([1,2,3,4])).suffix(6), Data([0xA2,225,1,2,3,4]))
        XCTAssertThrowsError(try PM5TypeA.writeUserPage(226, data: Data([1,2,3,4])))
        XCTAssertEqual(try PM5TypeA.getVersion().last, 0x60)
        let payload = try PM5TypeA.readFourPages(from: 4)
        XCTAssertEqual(PM5Wire.word32(payload, at: 0), PM5TypeA.raw | PM5TypeA.appendCRC | PM5TypeA.keepField)
        XCTAssertEqual(Data(payload.suffix(2)), Data([0x30,0x04]))
        var bytes = Data((0..<16).map(UInt8.init))
        let check = PM5Wire.crcA(Array(bytes))
        bytes.append(contentsOf: PM5Wire.le16(check))
        XCTAssertEqual(PM5Wire.crcA(Array(bytes)), 0)
        var frame = Data(PM5Wire.le16(18))
        frame.append(contentsOf: [0,0])
        frame.append(bytes)
        XCTAssertEqual(try PM5TypeAResponse(reply: reply(PM5TypeA.reader, frame)).type2ReadData().count, 16)
    }

    func testNTAGModelFromVersionAndDynamicLockMapping() throws {
        let version = Data([0, 4, 4, 2, 1, 0, 0x11, 3])
        var wire = Data([10, 0, 0, 0]) + version + Data(PM5Wire.le16(PM5Wire.crcA(Array(version))))
        let decoded = try PM5TypeAResponse(reply: reply(PM5TypeA.reader, wire)).type2Version()
        let model = try XCTUnwrap(PM5NTAGModel(version: decoded))
        XCTAssertEqual(model, .ntag215)
        XCTAssertNil(PM5NTAGModel(version: version.dropFirst()))
        wire[5] ^= 1
        XCTAssertThrowsError(try PM5TypeAResponse(reply: reply(PM5TypeA.reader, wire)).type2Version())
        let first = Data(repeating: 0, count: 12) + Data([0xE1, 0x10, 0x3E, 0])
        let geometry = try PM5Type2Memory(first16: first)
        var locks = Data(repeating: 0, count: 16)
        locks[7] = 0xFF
        locks[0] = 1
        func validate(_ page: Int) throws { try geometry.validateWrite(page: page, model: model, lockAndConfig: locks) }
        XCTAssertThrowsError(try validate(16)) { XCTAssertEqual($0 as? PM5FeatureError, .memoryAccessDenied) }
        XCTAssertNoThrow(try validate(32))
        XCTAssertNoThrow(try validate(129))
        XCTAssertThrowsError(try validate(130))
        locks[0] = 0
        locks[7] = 0x20
        XCTAssertThrowsError(try validate(0x20))
        XCTAssertNoThrow(try validate(0x1F))
        locks[7] = 7
        XCTAssertNoThrow(try validate(6))
        XCTAssertThrowsError(try validate(7))
        XCTAssertThrowsError(try validate(15))
        XCTAssertThrowsError(try geometry.validateWrite(page: 4, model: model, lockAndConfig: nil))
        XCTAssertThrowsError(try geometry.validateWrite(page: 16, model: .ntag213, lockAndConfig: locks))
        XCTAssertThrowsError(try geometry.validateWrite(page: 16, model: nil, lockAndConfig: locks))
        XCTAssertThrowsError(try geometry.validateWrite(page: 16, model: model, lockAndConfig: locks.prefix(8)))
        for (variant, capacity, page) in [(PM5NTAGModel.ntag213, UInt8(0x12), 39), (.ntag216, 0x6D, 225)] {
            var bytes = first
            bytes[14] = capacity
            let layout = try PM5Type2Memory(first16: bytes)
            locks[7] = 0xFF
            locks[1] = 0
            XCTAssertNoThrow(try layout.validateWrite(page: page, model: variant, lockAndConfig: locks))
            locks[1] = variant == .ntag213 ? 0x08 : 0x20
            XCTAssertThrowsError(try layout.validateWrite(page: page, model: variant, lockAndConfig: locks))
        }
    }

    func testISO15693PacketInventoryAndCRC() throws {
        let packet = try PM5TypeV.inventory()
        XCTAssertEqual(packet[0], 0x31)
        XCTAssertEqual(PM5Wire.word16(packet, at: 1), 5)
        XCTAssertEqual(Data(packet[3..<6]), Data([0x26,0x01,0x00]))
        let raw = Data(packet.dropFirst(3))
        XCTAssertEqual(PM5TypeV.crc(Data(raw.dropLast(2))), PM5Wire.word16(raw, at: raw.count - 2))
        let uid = Data([0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0xE0])
        let write = try PM5TypeV.writeBlock(4, uidLSB: uid, contents: Data([1,2,3,4]))
        XCTAssertTrue(write[0] & 0x40 != 0, "ISO15693 writes need the extended wait flag")
        var rf = Data([0x00, 0x01]) + uid
        rf.append(contentsOf: PM5Wire.le16(PM5TypeV.crc(rf)))
        let tag = try PM5TypeVTag(reply: reply(PM5Command.hf15Command, rf))
        XCTAssertEqual(tag.uid, "E022334455667788")
        XCTAssertEqual(tag.dsfid, 1)
    }

    func testNDEFTextAndMalformedInputs() throws {
        let msg = Data([0xD1, 0x01, 0x08, 0x54, 0x02, 0x65, 0x6E, 0x48, 0x65, 0x6C, 0x6C, 0x6F])
        let bytes = Data([0x00,0x03,UInt8(msg.count)]) + msg + Data([0xFE])
        let records = try PM5NDEF.parseType2(bytes)
        XCTAssertEqual(records.first?.type, "T")
        XCTAssertEqual(records.first?.value, "Hello")
        XCTAssertThrowsError(try PM5NDEF.parseType2(Data([0x03,0xFF,0x00])))
    }

    func testEmulationPayloadContainsOnlySpecifiedUID() throws {
        let uid = Data([0x11,0x22,0x33,0x44,0x55,0x66,0x77])
        let packet = try PM5Emulation.hf14a(tagType: 7, uid: uid)
        XCTAssertEqual(packet.count, 69)
        XCTAssertEqual(packet[0], 7)
        XCTAssertEqual(Data(packet[3..<10]), uid)
        XCTAssertEqual(packet[3+10], 0)
        XCTAssertThrowsError(try PM5Emulation.hf14a(tagType: 16, uid: uid))
        // Pinned firmware treats an all-zero UID as "load UID from emulator
        // memory" even with UID_IN_DATA; never silently select unrelated data.
        XCTAssertThrowsError(try PM5Emulation.hf14a(tagType: 2, uid: Data(repeating: 0, count: 7)))
    }

    func testBigBufAssemblesOutOfOrderAndDetectsHoles() throws {
        var chunks = try PM5ChunkBuffer(byteCount: 8)
        let b = Data(PM5Wire.le32(4) + [5,6,7,8])
        let a = Data(PM5Wire.le32(0) + [1,2,3,4])
        chunks = try PM5ChunkBuffer(byteCount: 8)
        try chunks.ingest(reply(PM5Command.downloadedBigBuf, b))
        XCTAssertEqual(chunks.bytesReceived, 4)
        XCTAssertThrowsError(try chunks.completed())
        try chunks.ingest(reply(PM5Command.downloadedBigBuf, a))
        XCTAssertEqual(try chunks.completed(), Data([1,2,3,4,5,6,7,8]))
        XCTAssertThrowsError(try chunks.ingest(reply(PM5Command.downloadedBigBuf, a)))
    }

    func testTraceRecordsAndLFDebugExtractor() throws {
        var trace = Data(PM5Wire.le32(100) + PM5Wire.le16(10) + PM5Wire.le16(0x8002))
        trace.append(contentsOf: [0x26, 0x52, 0x00]) // two-byte RF frame + parity byte
        let frames = try PM5Trace.decode(trace)
        XCTAssertEqual(frames.count, 1)
        XCTAssertTrue(frames[0].fromTag)
        XCTAssertEqual(frames[0].frame, Data([0x26,0x52]))
        XCTAssertEqual(PM5LFTagParser.em410xID("Found EM410x tag 1122334455"), "1122334455")
        XCTAssertNil(PM5LFTagParser.em410xID("unrelated hex 1122334455"))
        XCTAssertNil(PM5LFTagParser.em410xID("EM TAG ID: AABBCCDDEEFF0011"), "16-hex runs must not yield a suffix ID")
        XCTAssertNil(PM5LFTagParser.em410xID("EM XL TAG ID: 0A1B2C3D4E5F60718293A4B - ( 00123_045_67891234 )"),
                     "EM410x XL identifiers create no standard tag record")
        XCTAssertEqual(PM5LFTagParser.em410xID("EM TAG ID: 0x1122334455"), "1122334455")
    }

    func testLFWatchFirmwareFormatsAndMatchingFormatOnly() throws {
        let hid = "TAG ID: 2004e2c8a6 (25939) - Format Len: 26 bit - FC: 113 - Card: 25939"
        let colored = hid.replacingOccurrences(of: "ID: ", with: "ID: \u{1B}[32m") + "\u{1B}[0m"
        let awid = String(repeating: "ab", count: 12)
        let ioCode = String(repeating: "bc", count: 8)
        let em = String(repeating: "cd", count: 5)
        let examples: [(PM5LFFormat, UInt16, String, String, String?)] = [
            (.em410x, 0x021C, "EM TAG ID: \(em)", em.uppercased(), nil),
            (.hid, 0x020B, hid, "2004E2C8A6", "26 bit · FC 113 · Card 25939"),
            (.hid, 0x020B, colored, "2004E2C8A6", "26 bit · FC 113 · Card 25939"),
            (.hid, 0x020B, "TAG ID: \(awid) (77)", awid.uppercased(), nil),
            (.awid, 0x0221, "AWID Found - Bit length: 26, FC: 8, Card: 456 - Wiegand: aa, Raw: \(awid)", awid.uppercased(), "26 bit · FC 8 · Card 456"),
            (.awid, 0x0221, "AWID Found - Bit length: 36 -unknown bit length- (321) - Wiegand: abc, Raw: \(awid)", awid.uppercased(), "36 bit"),
            (.ioProx, 0x021A, "IO Prox XSF(03)bf:00345 (\(ioCode)) (ok)", ioCode.uppercased(), "XSF(03)BF:00345")
        ]
        for (format, command, line, expected, detail) in examples {
            let tag = try XCTUnwrap(PM5LFTagParser.tag(line, format: format))
            XCTAssertEqual(format.command, command)
            XCTAssertEqual(tag.format, format)
            XCTAssertTrue(tag.id == expected)
            XCTAssertTrue(tag.detail == detail)
            for other in PM5LFFormat.allCases where other != format {
                XCTAssertTrue(PM5LFTagParser.tag(line, format: other) == nil)
            }
        }
        XCTAssertTrue(PM5LFTagParser.tag("TAG ID: \(awid)0 (35)", format: .hid) == nil)
        XCTAssertTrue(PM5LFTagParser.tag("IO Prox XSF(03)bf:00345 (abc)", format: .ioProx) == nil)
    }

    func testIOProxWatchAcceptsCanonicalByteVersions() {
        let code = String(repeating: "bc", count: 8)
        func parse(_ version: String) -> PM5LFTag? {
            PM5LFTagParser.tag("IO Prox XSF(\(version))bf:00345 (\(code)) (ok)", format: .ioProx)
        }
        for version in ["00", "09", "99", "100", "255"] {
            let tag = parse(version)
            XCTAssertTrue(tag?.id == code.uppercased(), "Missing IO Prox tag for version \(version)")
            XCTAssertTrue(tag?.detail == "XSF(\(version))BF:00345", "Incorrect detail for version \(version)")
        }
        for version in ["0", "000", "099", "256", "1000", "+100", "1a0", "١٠٠"] {
            XCTAssertTrue(parse(version) == nil, "Accepted malformed or out-of-range version \(version)")
        }
    }

    func testLFRedactionRemovesShortIDsAndDecimalAliases() {
        let original = "TAG ID: \u{1B}[32m12a\u{1B}[0m (91452) - Format Len: 26 bit - FC: 711 - Card: 902\n"
            + "AWID Found - Bit length: 38 -unknown bit length- (47590) - Wiegand: dead, Raw: " + String(repeating: "ab", count: 12)
            + "\nIO Prox XSF(02)ef:32456 (" + String(repeating: "cd", count: 8) + ") (test)\n"
            + "IO Prox XSF(255)bc:13456 (" + String(repeating: "ef", count: 8) + ") (test)\n"
            + "FC: 579, Card: 783, Wiegand: ace, XSF(01)ab:95376, XSF(100)ab:12345 · voltage OK"
        let clean = PM5LogRedactor.sanitize(original)
        for value in ["12a", "91452", "711", "902", "47590", "dead", "abab", "32456", "cdcd", "13456", "efef", "579", "783", "ace", "95376", "12345"] {
            XCTAssertFalse(clean.contains(value))
        }
        XCTAssertTrue(clean.contains("voltage OK"))
    }

    func testClassicSectorPayloadGeometryAndResponseValidation() throws {
        let key = Data((0..<6).map(UInt8.init))
        let payload = try PM5MifareClassic.readSectorPayload(sector: 3, keyType: .b, key: key)
        XCTAssertTrue(payload == Data([3, 1]) + key)
        XCTAssertThrowsError(try PM5MifareClassic.readSectorPayload(sector: 3, keyType: .a, key: key.dropFirst()))
        let rejected = PM5Reply(command: 0x0621, status: -1, reason: 0, payload: Data(repeating: 1, count: 64))
        XCTAssertNil(try PM5MifareClassic.sectorData(reply: rejected, size: .oneK, sector: 3))
        XCTAssertThrowsError(try PM5MifareClassic.sectorData(reply: reply(0x0621, Data(count: 48)), size: .oneK, sector: 3))
        XCTAssertThrowsError(try PM5MifareClassic.sectorData(reply: reply(0x0620, Data(count: 64)), size: .oneK, sector: 3))
        XCTAssertEqual(try PM5MifareClassic.sectorData(reply: reply(0x0621, Data(count: 256)), size: .fourK, sector: 32)?.count, 256)
        XCTAssertEqual(PM5MifareClassic.Size(sak: 0x09)?.totalBytes, 320)
        XCTAssertEqual(PM5MifareClassic.Size(sak: 0x18)?.totalBytes, 4096)
        XCTAssertNil(PM5MifareClassic.Size(sak: 0x20))
    }

    func testCapabilityGatingAllowsEveryAppSentCommandAndRejectsUnknownOnes() throws {
        let bytes = try PM5Hex.decode("0d00c201000000010081500110e00f001002")
        let caps = try PM5Capabilities(reply: PM5Reply(command: PM5Command.capabilities, status: 0, reason: 0, payload: bytes))
        // Every command the view model sends (request(/sendControl( inventory).
        for command: UInt16 in [
            PM5Wire.Command.ping, PM5Wire.Command.version, PM5Wire.Command.status,
            PM5Wire.Command.debugPrintString, PM5Wire.Command.debugPrintIntegers, PM5Wire.Command.debugPrintBytes,
            PM5Command.capabilities, PM5Command.breakLoop, PM5Command.hfDropField,
            PM5Command.battery, PM5Command.bleSecurity,
            PM5BWMNetwork.command, PM5BWMFirmware.command,
            PM5BWMAutoOff.command,
            PM5Command.downloadBigBuf, PM5Command.downloadedBigBuf,
            PM5TypeA.reader, PM5Command.hf15Command, PM5MifareClassic.readSector,
            PM5EmulatorImage.memset, PM5EmulatorImage.memget,
            PM5Command.lfEM410xWatch, PM5Command.hf14aSniff, PM5Command.hf14aSimulate,
            PM5LFFormat.hid.command, PM5LFFormat.awid.command, PM5LFFormat.ioProx.command,
            0x011A, 0x0004
        ] {
            XCTAssertTrue(caps.supports(command), String(format: "App-sent command 0x%04X must be allowed", command))
        }
        XCTAssertFalse(caps.supports(0x0999), "Unknown commands must fail closed")
    }

    func testHexValidation() throws {
        XCTAssertEqual(try PM5Hex.decode("01:AB 22"), Data([1,0xAB,0x22]))
        XCTAssertThrowsError(try PM5Hex.decode("xyz"))
        XCTAssertThrowsError(try PM5Hex.decode("123"))
    }
}

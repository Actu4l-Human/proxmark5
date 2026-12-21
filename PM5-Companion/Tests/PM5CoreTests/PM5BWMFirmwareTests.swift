import Foundation
import Testing
@testable import PM5Wire

struct PM5BWMFirmwareTests {
    private func fixture(count: Int = 701) -> Data {
        var data = Data(repeating: 0, count: count)
        data[0] = 0xE9
        data[1] = 1
        data[12] = 0x0C
        data.replaceSubrange(32..<36, with: [0x32, 0x54, 0xCD, 0xAB])
        data.replaceSubrange(48..<53, with: Array("1.2.3".utf8))
        return data
    }

    @Test func validatesImageHeadersAndBounds() throws {
        let bytes = fixture()
        #expect(try PM5BWMFirmware.Image(bytes: bytes).version == "1.2.3")
        for length in [0, 16, 32, 35, 287] {
            #expect(throws: (any Error).self) { try PM5BWMFirmware.Image(bytes: Data(bytes.prefix(length))) }
        }
        for offset in [0, 1, 12, 13, 32, 35] {
            var wrong = bytes
            wrong[offset] = 0xFF
            #expect(throws: (any Error).self) { try PM5BWMFirmware.Image(bytes: wrong) }
        }
        #expect(throws: (any Error).self) {
            try PM5BWMFirmware.Image(bytes: fixture(count: PM5BWMFirmware.maximumImageBytes + 1))
        }
    }

    @Test @MainActor func uploadsEveryByteOnceWithBoundedChunksAndDeadlines() async throws {
        let image = try PM5BWMFirmware.Image(bytes: fixture())
        var packets: [Data] = []
        var deadlines: [TimeInterval] = []
        var progress: [Int] = []
        var finalizing = false
        try await PM5BWMFirmware.upload(image, maximumPayload: 128, request: { bytes, timeout in
            packets.append(bytes)
            deadlines.append(timeout)
            if bytes[0] == 2 { #expect(finalizing) }
            return PM5Reply(command: 0x017E, status: 0, reason: 0, payload: Data())
        }, progress: { progress.append($0) }, finalizing: { finalizing = true })
        #expect(packets.first == Data([0, 0xBD, 0x02, 0, 0]))
        #expect(packets.last == Data([2]))
        let chunks = packets.dropFirst().dropLast()
        #expect(chunks.allSatisfy { $0[0] == 1 && $0.count <= 128 })
        #expect(Data(chunks.flatMap { $0.dropFirst() }) == image.bytes)
        #expect(progress == [127, 254, 381, 508, 635, 701])
        #expect(deadlines == [75, 25, 25, 25, 25, 25, 25, 30])
        #expect(try PM5BWMFirmware.chunk(image, offset: 0, maximumPayload: 512).count == 512)
    }

    @Test @MainActor func onlyFirstOverflowFallsBackToLegacyWrites() async throws {
        let image = try PM5BWMFirmware.Image(bytes: fixture(count: 4301))
        var writes: [Data] = []
        try await PM5BWMFirmware.upload(image, maximumPayload: 4064, request: { data, _ in
            if data.first == 1 { writes.append(data) }
            let overflow = data.first == 1 && data.count > 241
            return PM5Reply(command: 0x017E, status: overflow ? -9 : 0, reason: 0, payload: Data())
        }, progress: { _ in }, finalizing: {})
        #expect(writes.first?.count == 2049)
        #expect(writes[1] == Data([1]) + image.bytes.prefix(240))
        #expect(writes.count - 1 == (4301 + 239) / 240)
        #expect(Data(writes.dropFirst().flatMap { $0.dropFirst() }) == image.bytes)
    }

    @Test(arguments: [false, true]) @MainActor
    func laterOrRepeatedOverflowAborts(repeated: Bool) async throws {
        let image = try PM5BWMFirmware.Image(bytes: fixture(count: 4301))
        var writes: [Int] = []
        do {
            try await PM5BWMFirmware.upload(image, maximumPayload: 2048, request: { data, _ in
                if data.first == 1 { writes.append(data.count - 1) }
                let overflow = data.first == 1 && (repeated || writes.count > 1)
                return PM5Reply(command: 0x017E, status: overflow ? -9 : 0, reason: 0, payload: Data())
            }, progress: { _ in }, finalizing: { Issue.record("Finalized rejected write") })
            Issue.record("Ignored overflow")
        } catch {
            #expect(writes == [2047, repeated ? 240 : 2047])
        }
    }

    @Test(arguments: [0, 1, 3]) @MainActor
    func rejectionStopsWithoutRetryingOrFinalizingEarly(failureIndex: Int) async throws {
        let image = try PM5BWMFirmware.Image(bytes: fixture())
        var calls = 0
        var reachedFinalization = false
        do {
            try await PM5BWMFirmware.upload(image, maximumPayload: 512, request: { _, _ in
                let status: Int8 = calls == failureIndex ? -1 : 0
                calls += 1
                return PM5Reply(command: 0x017E, status: status, reason: 0, payload: Data())
            }, progress: { _ in }, finalizing: { reachedFinalization = true })
            Issue.record("Rejected update unexpectedly succeeded")
        } catch {
            #expect(calls == failureIndex + 1)
            #expect(reachedFinalization == (failureIndex == 3))
        }
    }

    @Test @MainActor func lostWriteAcknowledgementIsNeverRetried() async throws {
        let image = try PM5BWMFirmware.Image(bytes: fixture())
        var calls = 0
        var acknowledgedBytes = 0
        do {
            try await PM5BWMFirmware.upload(image, maximumPayload: 512, request: { _, _ in
                calls += 1
                if calls == 2 { throw PM5CommandSession.SessionError.timedOut }
                return PM5Reply(command: 0x017E, status: 0, reason: 0, payload: Data())
            }, progress: { acknowledgedBytes = $0 }, finalizing: { Issue.record("Finalized after lost chunk") })
            Issue.record("Lost acknowledgement unexpectedly succeeded")
        } catch {
            #expect(calls == 2)
            #expect(acknowledgedBytes == 0)
        }
    }

    @Test func validatesRunningVersionReply() throws {
        #expect(try PM5BWMFirmware.runningVersion(PM5Reply(command: 0x017E, status: 0, reason: 0,
                                                          payload: Data("1.2.3\0".utf8))) == "1.2.3")
        for bytes in [Data(), Data([0]), Data([0xFF]), Data(repeating: 65, count: 65)] {
            #expect(throws: (any Error).self) {
                try PM5BWMFirmware.runningVersion(PM5Reply(command: 0x017E, status: 0, reason: 0, payload: bytes))
            }
        }
    }
}

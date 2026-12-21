import Foundation
import Testing
@testable import PM5Wire

struct PM5ProtocolCompatibilityTests {
    // User-supplied USB diagnostic, 2026-10-23; not an RF validation capture.
    private let captured = Data([0x0d, 0, 0, 0, 0, 0x04, 0x32, 0x06, 0,
                                 0x86, 0xff, 0xbf, 0x3c, 0xe0, 0x0f, 0, 0x20, 6])

    private func decode(_ payload: Data) throws -> PM5Capabilities {
        try PM5Capabilities(reply: PM5Reply(command: PM5Command.capabilities,
                                           status: 0, reason: 0, payload: payload))
    }

    @Test func capturedDeviceSupportsRFProtocol() throws {
        let capabilities = try decode(captured)
        #expect(capabilities.supportsRFProtocol)
        #expect(capabilities.maximumPayload == 4064)
        #expect(capabilities.hasBWM)
        #expect(capabilities.supports(PM5TypeA.reader))
        #expect(capabilities.supports(PM5Command.hf15Command))
        #expect(capabilities.supports(PM5Command.lfEM410xWatch))
    }

    @Test func wirelessPM5RetainsItsAdvertisedPayloadLimit() throws {
        // Synthetic v13 from pm3_cmd.h/appmain.c at 85287c5ae: FPC, 1.5 Mbaud, 2048 bytes.
        let wireless = Data([0x0d, 0x60, 0xe3, 0x16, 0, 0x04, 0x32, 0x06, 0,
                             0x85, 0xff, 0xbf, 0x3c, 0, 0x08, 0, 0x20, 6])
        let capabilities = try decode(wireless)
        #expect(capabilities.supportsRFProtocol)
        #expect(capabilities.hasBWM)
        #expect(capabilities.baudrate == 1_500_000)
        #expect(capabilities.maximumPayload == 2048)
    }

    @Test(arguments: [UInt8(12), 14, 255])
    func unknownProtocolIsRejected(_ version: UInt8) {
        var payload = captured
        payload[0] = version
        #expect(throws: (any Error).self) { try decode(payload) }
    }

    @Test func nonPM5DoesNotEnableRF() throws {
        var payload = captured
        payload[12] &= ~0x10
        #expect(try !decode(payload).supportsRFProtocol)
    }

    @Test func missingFeaturesRemainDisabled() throws {
        var payload = captured
        payload[9] &= ~0x80
        payload[10] &= ~0x40
        payload[11] &= ~0x01
        let capabilities = try decode(payload)
        #expect(capabilities.supportsRFProtocol)
        #expect(!capabilities.supports(PM5TypeA.reader))
        #expect(!capabilities.supports(PM5Command.hf15Command))
        #expect(!capabilities.supports(PM5Command.lfEM410xWatch))
    }
}

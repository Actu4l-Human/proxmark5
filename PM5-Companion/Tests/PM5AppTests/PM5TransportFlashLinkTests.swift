import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor final class PM5TransportFlashLinkTests: XCTestCase {
    func testOpenWithImmediateCallbacksAndReopenWithoutStaleFrames() async throws {
        var link: PM5TransportFlashLink!
        var closes = 0
        link = PM5TransportFlashLink(isOpen: false, openTransport: { link.transportReady(); return true },
            closeTransport: { closes += 1; link.transportDisconnected(nil) }, sendBytes: { data, done in
                link.transportBytes(data.prefix(20))
                link.transportBytes(data.dropFirst(20))
                done(.success(()))
            })
        defer { link = nil }
        try await link.open(timeout: 1)
        try await link.send(PM5Flash.frame(0, 1))
        try await link.send(PM5Flash.frame(0, 2))
        let first = try await link.next(timeout: 1)
        XCTAssertEqual(first.arg0, 1)
        link.discardPending()
        link.transportBytes(PM5Flash.frame(0, 3).prefix(100))
        link.close()
        link.close()
        XCTAssertEqual(closes, 1)
        try await link.open(timeout: 1)
        try await link.send(PM5Flash.frame(0, 4))
        let next = try await link.next(timeout: 1)
        XCTAssertEqual(next.arg0, 4)
    }

    func testRefusalDeadlineAndDisconnectResolveWaiters() async throws {
        var accepted = false
        let link = PM5TransportFlashLink(isOpen: false, openTransport: { accepted },
                                         closeTransport: {}, sendBytes: { _, done in done(.success(())) })
        do { try await link.open(timeout: 1); XCTFail("Opened refused transport") }
        catch PM5OSFlasher.FlashError.linkLost {}
        accepted = true
        do { try await link.open(timeout: 0.01); XCTFail("Missing ready callback") }
        catch PM5OSFlasher.FlashError.timeout {}
        link.close()
        Task { link.transportReady() }
        try await link.open(timeout: 1)
        do { _ = try await link.next(timeout: 0.01); XCTFail("Missing reply") }
        catch PM5OSFlasher.FlashError.timeout {}
        Task { link.transportDisconnected("lost") }
        do { _ = try await link.next(timeout: 1); XCTFail("Expected disconnect") }
        catch PM5OSFlasher.FlashError.linkLost(let reason) { XCTAssertEqual(reason, "lost") }
    }
}

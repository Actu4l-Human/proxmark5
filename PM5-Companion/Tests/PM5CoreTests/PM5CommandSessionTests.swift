import XCTest
import Foundation
@testable import PM5Wire

@MainActor
final class PM5CommandSessionTests: XCTestCase {
    func testReplyCanArriveBeforeWriteCallback() async throws {
        var session: PM5CommandSession!
        let expected = PM5Reply(command: 0x109, status: 0, reason: 0, payload: Data([42]))
        session = PM5CommandSession { _, complete in
            XCTAssertTrue(session.receive(expected))
            XCTAssertTrue(session.hasPending, "Do not release serialization before the final transport acknowledgment")
            complete(.success(()))
        }
        let result = try await session.request(0x109)
        XCTAssertEqual(result, expected)
        XCTAssertFalse(session.hasPending)
    }

    func testPingChallengeRejectsAnOldPong() async throws {
        var session: PM5CommandSession!
        session = PM5CommandSession { _, complete in
            XCTAssertFalse(session.receive(PM5Reply(command: 0x109, status: 0, reason: 0, payload: Data([1]))))
            XCTAssertTrue(session.hasPending)
            XCTAssertTrue(session.receive(PM5Reply(command: 0x109, status: 0, reason: 0, payload: Data([2]))))
            complete(.success(()))
        }
        let result = try await session.request(0x109, payload: Data([2]), matches: { $0.payload == Data([2]) })
        XCTAssertEqual(result.payload, Data([2]))
    }

    func testTimeoutBlocksFurtherTrafficUntilNewConnection() async {
        var transmissions = 0
        let session = PM5CommandSession { _, complete in transmissions += 1; complete(.success(())) }
        do { _ = try await session.request(0x107, timeout: 0.01); XCTFail("Expected timeout") }
        catch { XCTAssertEqual(error as? PM5CommandSession.SessionError, .timedOut) }
        do { _ = try await session.request(0x107); XCTFail("Expected unsynchronized") }
        catch { XCTAssertEqual(error as? PM5CommandSession.SessionError, .unsynchronized) }
        XCTAssertEqual(transmissions, 1)
        XCTAssertFalse(session.receive(PM5Reply(command: 0x107, status: 0, reason: 0, payload: Data())))
    }

    func testCancellationUnblocksWaiterAndInvalidatesStream() async {
        let sent = expectation(description: "Sent")
        let session = PM5CommandSession { _, complete in complete(.success(())); sent.fulfill() }
        let task = Task { try await session.request(0x107) }
        await fulfillment(of: [sent], timeout: 1)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancel") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(session.hasPending)
        XCTAssertFalse(session.isSynchronized)
    }

    func testResetCompletesPendingExactlyOnceAndIgnoresOldWriteFailure() async throws {
        let sent = expectation(description: "First send")
        var callback: ((Result<Void, Error>) -> Void)?
        var session: PM5CommandSession!
        var sends = 0
        session = PM5CommandSession { _, complete in
            sends += 1
            if sends == 1 { callback = complete; sent.fulfill() }
            else {
                callback?(.failure(PM5CommandSession.SessionError.disconnected))
                XCTAssertTrue(session.receive(PM5Reply(command: 0x109, status: 0, reason: 0, payload: Data())))
                complete(.success(()))
            }
        }
        let first = Task { try await session.request(0x107) }
        await fulfillment(of: [sent], timeout: 1)
        session.reset()
        do { _ = try await first.value; XCTFail("Expected disconnected") }
        catch { XCTAssertEqual(error as? PM5CommandSession.SessionError, .disconnected) }
        let second = try await session.request(0x109)
        XCTAssertEqual(second.command, 0x109)
        XCTAssertTrue(session.isSynchronized)
    }

    func testWriteFailureInvalidatesFraming() async {
        let session = PM5CommandSession { _, complete in complete(.failure(PM5CommandSession.SessionError.disconnected)) }
        do { _ = try await session.request(0x109); XCTFail("Expected failure") } catch { }
        XCTAssertFalse(session.isSynchronized)
        XCTAssertFalse(session.hasPending)
    }

    func testBusyRejectsSecondRequestWithoutSendingIt() async {
        let sent = expectation(description: "First send")
        var transmissions = 0
        let session = PM5CommandSession { _, complete in transmissions += 1; complete(.success(())); sent.fulfill() }
        let first = Task { try await session.request(0x107) }
        await fulfillment(of: [sent], timeout: 1)
        do { _ = try await session.request(0x109); XCTFail("Expected busy") }
        catch { XCTAssertEqual(error as? PM5CommandSession.SessionError, .busy) }
        XCTAssertEqual(transmissions, 1)
        session.reset()
        _ = try? await first.value
    }

    func testPreWriteFailureKeepsSynchronizationForSubsequentRequest() async throws {
        var session: PM5CommandSession!
        let expected = PM5Reply(command: 0x109, status: 0, reason: 0, payload: Data([7]))
        var sends = 0
        session = PM5CommandSession { _, complete in
            sends += 1
            if sends == 1 { complete(.failure(StubPreWriteError())) }
            else {
                _ = session.receive(expected)
                complete(.success(()))
            }
        }
        do { _ = try await session.request(0x109); XCTFail("Expected pre-write failure") }
        catch { XCTAssertTrue(error is StubPreWriteError) }
        XCTAssertTrue(session.isSynchronized, "A pre-write failure must not desynchronize framing")
        XCTAssertFalse(session.hasPending)
        let second = try await session.request(0x109)
        XCTAssertEqual(second, expected)
        XCTAssertTrue(session.isSynchronized)
    }
}

private struct StubPreWriteError: Error, PM5PreWriteError {}

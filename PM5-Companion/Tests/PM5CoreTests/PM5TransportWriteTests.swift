import XCTest
@testable import PM5Wire

final class PM5TransportWriteTests: XCTestCase {
    private enum Failure: Error { case disconnected }

    func testAcknowledgedWriteWaitsForEachChunkAndFinalAcknowledgment() throws {
        let write = PM5TransportWrite()
        let id = try XCTUnwrap(write.begin(Data([1, 2, 3, 4, 5]), maximumChunkLength: 2,
                                          requiresAcknowledgment: true) { _ in })
        XCTAssertEqual(write.nextChunk(for: id), Data([1, 2]))
        XCTAssertNil(write.nextChunk(for: id))
        XCTAssertFalse(write.isComplete)
        XCTAssertTrue(write.acknowledge(for: id))
        XCTAssertEqual(write.nextChunk(for: id), Data([3, 4]))
        XCTAssertTrue(write.acknowledge(for: id))
        XCTAssertEqual(write.nextChunk(for: id), Data([5]))
        XCTAssertFalse(write.isComplete, "Queued bytes are not an acknowledged write")
        XCTAssertTrue(write.acknowledge(for: id))
        XCTAssertTrue(write.isComplete)
        XCTAssertFalse(write.acknowledge(for: id))
    }

    func testBackpressurePreservesUnsentBytes() throws {
        let write = PM5TransportWrite()
        let id = try XCTUnwrap(write.begin(Data([1, 2, 3]), maximumChunkLength: 2,
                                          requiresAcknowledgment: false) { _ in })
        XCTAssertNil(write.nextChunk(for: id, canSend: false))
        XCTAssertFalse(write.isComplete)
        XCTAssertEqual(write.nextChunk(for: id), Data([1, 2]))
        XCTAssertNil(write.nextChunk(for: id, canSend: false))
        XCTAssertEqual(write.nextChunk(for: id), Data([3]))
        XCTAssertTrue(write.isComplete)
    }

    func testNonZeroIndexDataSliceIsSentWithoutDroppingOrRepeatingBytes() throws {
        let original = Data([0, 1, 2, 3, 4, 5])
        let slice = original[2..<6]
        XCTAssertNotEqual(slice.startIndex, 0)
        let write = PM5TransportWrite()
        let id = try XCTUnwrap(write.begin(slice, maximumChunkLength: 3,
                                          requiresAcknowledgment: false) { _ in })
        XCTAssertEqual(write.nextChunk(for: id), Data([2, 3, 4]))
        XCTAssertEqual(write.nextChunk(for: id), Data([5]))
        XCTAssertTrue(write.isComplete)
    }

    func testCancellationCompletesExactlyOnceAndIgnoresLateCallbacks() throws {
        let write = PM5TransportWrite()
        var failed = 0
        var succeeded = 0
        let first = try XCTUnwrap(write.begin(Data([1]), maximumChunkLength: 1,
                                             requiresAcknowledgment: true) { result in
            if case .failure = result { failed += 1 }
            if case .success = result { succeeded += 1 }
        })
        XCTAssertNotNil(write.nextChunk(for: first))
        write.cancel(with: Failure.disconnected)
        XCTAssertEqual(failed, 1)
        XCTAssertNil(write.id)

        let second = try XCTUnwrap(write.begin(Data([2]), maximumChunkLength: 1,
                                              requiresAcknowledgment: true) { result in
            if case .success = result { succeeded += 1 }
        })
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(write.acknowledge(for: first))
        write.finish(first, with: .success(()))
        XCTAssertEqual(write.id, second)
        XCTAssertEqual(write.nextChunk(for: second), Data([2]))
        XCTAssertTrue(write.acknowledge(for: second))
        write.finish(second, with: .success(()))
        write.finish(second, with: .success(()))
        XCTAssertEqual(failed, 1)
        XCTAssertEqual(succeeded, 1)
    }

    func testBusyWriteCannotReplacePendingCompletion() throws {
        let write = PM5TransportWrite()
        var completions = 0
        let first = try XCTUnwrap(write.begin(Data([1]), maximumChunkLength: 1,
                                             requiresAcknowledgment: false) { _ in completions += 1 })
        XCTAssertNil(write.begin(Data([2]), maximumChunkLength: 1,
                                 requiresAcknowledgment: false) { _ in XCTFail("Unaccepted write completed") })
        XCTAssertEqual(write.id, first)
        write.cancel(with: Failure.disconnected)
        write.cancel(with: Failure.disconnected)
        XCTAssertEqual(completions, 1)
    }

    func testCompletionCanBeginNextWriteWithoutLosingIt() throws {
        let write = PM5TransportWrite()
        var next: UUID?
        let first = try XCTUnwrap(write.begin(Data(), maximumChunkLength: 1,
                                             requiresAcknowledgment: true) { _ in
            next = write.begin(Data([8]), maximumChunkLength: 1,
                               requiresAcknowledgment: false) { _ in }
        })
        XCTAssertTrue(write.isComplete)
        XCTAssertNil(write.nextChunk(for: first))
        write.finish(first, with: .success(()))
        let second = try XCTUnwrap(next)
        XCTAssertEqual(write.id, second)
        XCTAssertEqual(write.nextChunk(for: second), Data([8]))
    }
}

import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

final class PM5TraceProcessorTests: XCTestCase {
    private var capture: Data {
        Data([1, 0, 0, 0, 8, 0, 1, 0, 0x26, 0x80,
              20, 0, 0, 0, 16, 0, 2, 0x80, 0x04, 0x00, 0x40])
    }

    @MainActor
    func testProcessingLeavesMainActorAndUIContinuesWhileWorkerIsPaused() async throws {
        let entered = expectation(description: "Trace worker entered")
        let gate = DispatchSemaphore(value: 0)
        let processor = PM5TraceProcessor(beforeProcessing: {
            XCTAssertFalse(Thread.isMainThread)
            entered.fulfill()
            XCTAssertEqual(gate.wait(timeout: .now() + 3), .success)
        })
        let bytes = capture
        let task = Task { try await processor.process(bytes, asHFA: true) }
        await fulfillment(of: [entered], timeout: 1)
        XCTAssertTrue(Thread.isMainThread)
        gate.signal()
        let result = try await task.value
        XCTAssertEqual(result.records.count, 2)
    }

    func testPreservesBytesAndMatchesExistingAnalysis() async throws {
        let result = try await PM5TraceProcessor().process(capture, asHFA: true)
        XCTAssertEqual(result.records, try PM5Trace.decode(capture))
        XCTAssertEqual(result.analysis, PM5TraceAnalysis.hf14a(result.records))
        XCTAssertEqual(result.records[0].frame, Data([0x26]))
        XCTAssertEqual(result.records[0].parity, Data([0x80]))
        XCTAssertTrue(result.isHFA)
        let generic = try await PM5TraceProcessor().process(capture, asHFA: false)
        XCTAssertEqual(generic.records, result.records)
        XCTAssertTrue(generic.analysis.isEmpty)
        XCTAssertFalse(generic.isHFA)
    }

    func testRejectsMalformedAndOversizedCaptures() async {
        for bytes in [Data([1]), Data(repeating: 1, count: PM5Trace.maximumCaptureBytes + 1)] {
            do {
                _ = try await PM5TraceProcessor().process(bytes, asHFA: true)
                XCTFail("Expected invalid capture rejection")
            } catch { XCTAssertFalse(error is CancellationError) }
        }
    }

    func testCancelledTaskDoesNotReturnProcessedCapture() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await PM5TraceProcessor().process(capture, asHFA: true)
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testDecodeAndAnalysisCheckCancellationDuringIteration() throws {
        struct Stop: Error {}
        var checks = 0
        XCTAssertThrowsError(try PM5Trace.decode(capture, checkCancellation: {
            checks += 1
            if checks == 3 { throw Stop() }
        })) { XCTAssertTrue($0 is Stop) }
        XCTAssertEqual(checks, 3)
        let records = try PM5Trace.decode(capture)
        checks = 0
        XCTAssertThrowsError(try PM5TraceAnalysis.hf14a(records, checkCancellation: {
            checks += 1
            if checks == 3 { throw Stop() }
        })) { XCTAssertTrue($0 is Stop) }
        XCTAssertEqual(checks, 3)
    }
}

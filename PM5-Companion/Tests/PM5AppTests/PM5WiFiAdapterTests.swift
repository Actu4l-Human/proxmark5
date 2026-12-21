import XCTest
import Network
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5WiFiAdapterTests: XCTestCase {
    private final class Socket: PM5WiFiSocket {
        var stateUpdateHandler: ((NWConnection.State) -> Void)?
        var receives: [(Data?, Bool, NWError?) -> Void] = []
        var sends: [(NWError?) -> Void] = []
        var cancelled = false
        func start(queue: DispatchQueue) {}
        func cancel() { cancelled = true }
        func receive(completion: @escaping (Data?, Bool, NWError?) -> Void) { receives.append(completion) }
        func send(content: Data, completion: @escaping (NWError?) -> Void) { sends.append(completion) }
    }
    private func drain() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }
    private var target: PM5NetworkTarget { try! PM5NetworkTarget(address: "192.168.1.50") }

    func testReadyOnceAndReadyCallbackCanClose() async {
        let socket = Socket()
        let transport = PM5WiFiTransport(socketFactory: { _ in socket })
        var ready = 0
        transport.onReady = { ready += 1; transport.disconnect() }
        transport.connect(to: target)
        let callback = socket.stateUpdateHandler
        callback?(.ready); callback?(.ready)
        await drain()
        XCTAssertEqual(ready, 1)
        XCTAssertTrue(socket.cancelled)
        XCTAssertTrue(socket.receives.isEmpty)
    }

    func testFinalBytesPrecedeEOFAndError() async {
        for error: NWError? in [nil, .posix(.ECONNRESET)] {
            let socket = Socket()
            let transport = PM5WiFiTransport(socketFactory: { _ in socket })
            var events: [String] = []
            transport.onBytes = { _ in events.append("bytes") }
            transport.onDisconnect = { _ in events.append("closed") }
            transport.connect(to: target); socket.stateUpdateHandler?(.ready); await drain()
            socket.receives[0](Data([1]), true, error); await drain()
            XCTAssertEqual(events, ["bytes", "closed"])
        }
    }

    func testOnBytesReplacementSurvivesOldEOFAndLateSend() async {
        let old = Socket(), replacement = Socket()
        var sockets = [old, replacement]
        let transport = PM5WiFiTransport(socketFactory: { _ in sockets.removeFirst() })
        var results = 0
        transport.connect(to: target); old.stateUpdateHandler?(.ready); await drain()
        transport.send(Data([1])) { _ in results += 1 }
        transport.onBytes = { _ in transport.connect(to: self.target) }
        old.receives[0](Data([2]), true, nil); await drain()
        XCTAssertEqual(results, 1)
        XCTAssertEqual(transport.state, .connecting)
        replacement.stateUpdateHandler?(.ready); await drain()
        transport.send(Data([3])) { _ in results += 1 }
        old.sends[0](nil); await drain()
        XCTAssertEqual(results, 1)
        XCTAssertEqual(transport.state, .ready)
        replacement.sends.first?(nil); await drain()
        XCTAssertEqual(results, 2)
        XCTAssertFalse(replacement.cancelled)
    }

    func testReplacementConnectIgnoresOldStateAndReceiveCallbacks() async {
        let old = Socket(), replacement = Socket()
        var sockets = [old, replacement]
        let transport = PM5WiFiTransport(socketFactory: { _ in sockets.removeFirst() })
        var bytes = 0, closed = 0
        transport.onBytes = { _ in bytes += 1 }
        transport.onDisconnect = { _ in closed += 1 }
        transport.connect(to: target); old.stateUpdateHandler?(.ready); await drain()
        let oldState = old.stateUpdateHandler
        transport.connect(to: target)
        replacement.stateUpdateHandler?(.ready)
        oldState?(.failed(.posix(.ECONNRESET)))
        old.receives[0](Data([1]), true, nil)
        await drain()
        XCTAssertEqual(transport.state, .ready)
        XCTAssertEqual(bytes, 0); XCTAssertEqual(closed, 0)
        XCTAssertTrue(old.cancelled); XCTAssertFalse(replacement.cancelled)
        XCTAssertEqual(replacement.receives.count, 1)
    }

    func testDisconnectResolvesPendingSendExactlyOnce() async {
        let socket = Socket()
        let transport = PM5WiFiTransport(socketFactory: { _ in socket })
        transport.connect(to: target); socket.stateUpdateHandler?(.ready); await drain()
        var results = 0
        transport.send(Data([1])) { result in
            results += 1
            if case .success = result { XCTFail("Cancelled send succeeded") }
        }
        transport.disconnect(); transport.disconnect()
        socket.sends[0](nil); await drain()
        XCTAssertEqual(results, 1)
    }

    func testDisconnectDuringPendingWritePreservesReason() async {
        let socket = Socket()
        let transport = PM5WiFiTransport(socketFactory: { _ in socket })
        transport.connect(to: target); socket.stateUpdateHandler?(.ready); await drain()
        var observed: [String?] = []
        transport.onDisconnect = { observed.append($0) }
        transport.send(Data([1])) { _ in
            // Mirrors the command session tearing the link down from the
            // write-completion path while an outer disconnect is in progress.
            transport.disconnect()
        }
        transport.disconnect(reason: "device closed the link")
        socket.sends[0](nil); await drain()
        guard case .disconnected(let reason) = transport.state else {
            return XCTFail("Expected terminal disconnected state")
        }
        XCTAssertEqual(reason, "device closed the link")
        XCTAssertEqual(observed, ["device closed the link"])
    }

    func testDuplicateReadyDoesNotStartSecondReadAndWaitingCloses() async {
        let socket = Socket()
        let transport = PM5WiFiTransport(socketFactory: { _ in socket })
        var ready = 0, closed = 0
        transport.onReady = { ready += 1 }; transport.onDisconnect = { _ in closed += 1 }
        transport.connect(to: target)
        socket.stateUpdateHandler?(.ready); socket.stateUpdateHandler?(.ready); await drain()
        XCTAssertEqual(ready, 1); XCTAssertEqual(socket.receives.count, 1)
        socket.stateUpdateHandler?(.waiting(.posix(.ENETDOWN))); await drain()
        XCTAssertEqual(closed, 1); XCTAssertTrue(socket.cancelled)
    }

    func testConnectAndWriteTimeouts() async {
        let connecting = Socket()
        let connectTransport = PM5WiFiTransport(connectionTimeoutNanoseconds: 1_000_000, socketFactory: { _ in connecting })
        let connectClosed = expectation(description: "connect deadline")
        connectTransport.onDisconnect = { _ in connectClosed.fulfill() }
        connectTransport.connect(to: target)
        await fulfillment(of: [connectClosed], timeout: 1)
        XCTAssertTrue(connecting.cancelled)

        let writing = Socket()
        let writeTransport = PM5WiFiTransport(writeTimeoutNanoseconds: 1_000_000, socketFactory: { _ in writing })
        writeTransport.connect(to: target); writing.stateUpdateHandler?(.ready); await drain()
        let writeClosed = expectation(description: "write deadline")
        var results = 0
        writeTransport.send(Data([1])) { result in
            results += 1
            if case .failure(let error) = result { XCTAssertTrue(error is PM5WiFiTransport.SocketError) }
            else { XCTFail("Write should time out") }
            writeClosed.fulfill()
        }
        await fulfillment(of: [writeClosed], timeout: 1)
        writing.sends[0](nil); await drain()
        XCTAssertEqual(results, 1); XCTAssertTrue(writing.cancelled)
    }
}

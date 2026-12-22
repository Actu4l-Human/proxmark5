import Darwin
import Foundation
import XCTest
@testable import PM5DesktopCore

/// Uses a pseudo-terminal as the USB serial port.
@MainActor
final class USBSerialTransportTests: XCTestCase {
    private func terminal() throws -> (device: FileHandle, path: String) {
        let descriptor = posix_openpt(O_RDWR | O_NOCTTY)
        guard descriptor >= 0, grantpt(descriptor) == 0, unlockpt(descriptor) == 0, let name = ptsname(descriptor) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return (FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), String(cString: name))
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testBytesPassUnchangedAndThePortIsExclusiveUntilClosed() async throws {
        let (device, path) = try terminal()
        let transport = USBSerialTransport(path: path)
        var received = Data()
        transport.onBytes = { received += $0 }
        try transport.open()
        // Includes every byte a terminal would normally translate or treat as a control character.
        let bytes = Data((0...255).map(UInt8.init))
        try await withCheckedThrowingContinuation { (sent: CheckedContinuation<Void, Error>) in
            transport.send(bytes) { sent.resume(with: $0) }
        }
        var arrived = Data()
        while arrived.count < bytes.count, let chunk = try device.read(upToCount: bytes.count - arrived.count) { arrived += chunk }
        XCTAssertEqual(arrived, bytes)
        try device.write(contentsOf: bytes)
        try await until { received.count >= bytes.count }
        XCTAssertEqual(received, bytes)

        XCTAssertFalse(try otherProgramCanClaim(path))
        transport.close()
        try await until { (try? otherProgramCanClaim(path)) == true }
    }

    func testAPortClaimedByAnotherProgramIsRefused() async throws {
        let (device, path) = try terminal()
        defer { try? device.close() }
        let ready = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: ready) }
        let other = try python("""
        import fcntl, os, pathlib, sys, time
        port = os.open(sys.argv[1], os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        fcntl.lockf(port, fcntl.LOCK_EX | fcntl.LOCK_NB)
        pathlib.Path(sys.argv[2]).touch()
        time.sleep(30)
        """, path, ready.path)
        defer { other.terminate() }
        try await until { FileManager.default.fileExists(atPath: ready.path) }
        XCTAssertThrowsError(try USBSerialTransport(path: path).open()) {
            XCTAssertEqual($0.localizedDescription, "Another program is using this PM5. Close it and try again.")
        }
    }

    /// Claims the port the way the official Proxmark client does.
    private func otherProgramCanClaim(_ path: String) throws -> Bool {
        let other = try python("""
        import fcntl, os, sys
        port = os.open(sys.argv[1], os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        try: fcntl.lockf(port, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError: sys.exit(1)
        """, path)
        other.waitUntilExit()
        return other.terminationStatus == 0
    }

    private func python(_ script: String, _ arguments: String...) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-c", script] + arguments
        try process.run()
        return process
    }

    func testUnpluggingIsReportedOnceAndLaterWritesFail() async throws {
        let (device, path) = try terminal()
        let transport = USBSerialTransport(path: path)
        var reasons: [String] = []
        transport.onDisconnect = { reasons.append($0) }
        try transport.open()
        try device.close()
        try await until { !reasons.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(reasons, ["The PM5 was disconnected."])
        var failure: Error?
        transport.send(Data([1])) { if case .failure(let error) = $0 { failure = error } }
        XCTAssertNotNil(failure)
    }
}

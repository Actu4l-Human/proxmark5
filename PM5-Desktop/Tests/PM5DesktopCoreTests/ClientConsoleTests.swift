import CryptoKit
import Foundation
import XCTest
@testable import PM5Desktop
@testable import PM5DesktopCore

final class ClientConsoleTests: XCTestCase {
    @MainActor
    func testDemoHasResultsWithoutAClientOrTrustedFolder() {
        let model = DesktopModel(demo: true)
        model.runConsole(.antennaCheck)
        XCTAssertTrue(model.console.transcript.lines.contains("LF antenna: 24.8 V at 125 kHz"))
        XCTAssertNil(model.checkout)
        XCTAssertNil(model.activity)
        XCTAssertEqual(model.session.state, .disconnected)
    }

    func testArgumentPassingAndClosedStdin() async throws {
        let checkout = try fixture(script: #"""
        import json, sys
        print(json.dumps(sys.argv[1:]), flush=True)
        print('stdin closed' if not sys.stdin.read() else 'stdin supplied')
        """#)
        let port = try port()
        let argument = #"test 'single' "double"; inert"#
        let lines = Output()
        try await ConsoleProcess.run(executable: binary(in: checkout),
                                     arguments: ["--port", port.rawValue, "--incognito", "-c", argument],
                                     directory: checkout.root) { lines.append($0) }
        let json = try XCTUnwrap(lines.lines.first)
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(json.utf8)),
                       ["--port", "/dev/cu.usbmodemFixture", "--incognito", "-c", argument])
        XCTAssertEqual(lines.lines.last, "stdin closed")
    }

    func testNoNFCTagIsAnAnswerNotAClientFailure() async throws {
        // The real client echoes the command once its port is open, then exits with its "nothing found" status.
        let checkout = try fixture(script: #"""
        import sys
        print('[=] --> hf 14a reader --skip', flush=True)
        raise SystemExit(252)
        """#)
        let lines = Output()
        try await ClientConsole.run(.identifyNFC, port: try port(), in: checkout) { lines.append($0) }
        XCTAssertEqual(lines.lines, ["No ISO 14443-A tag was reported."])
    }

    func testAFailureBeforeThePortOpensIsStillAFailure() async throws {
        let checkout = try fixture(script: "raise SystemExit(252)")
        do {
            try await ClientConsole.run(.identifyNFC, port: try port(), in: checkout) { _ in }
            XCTFail("A client that never reached the PM5 must not be reported as an answer")
        } catch DesktopError.updaterFailure {}
        let other = try fixture(script: "raise SystemExit(1)")
        do {
            try await ClientConsole.run(.identifyNFC, port: try port(), in: other) { _ in }
            XCTFail("Only the client's no-tag status is an answer")
        } catch DesktopError.updaterFailure {}
    }

    func testModifiedClientAndChangedTrustAreRefusedBeforeLaunch() async throws {
        let checkout = try fixture(script: "print('verified client')")
        let port = try port()
        try Data("\nfrom pathlib import Path\nPath.cwd().joinpath('launched').touch()\n".utf8)
            .append(to: binary(in: checkout))
        let launchMarker = checkout.root.appendingPathComponent("PM5-Client/launched")
        do {
            try await ClientConsole.run(.versions, port: port, in: checkout) { _ in }
            XCTFail("Launched a binary with the wrong digest")
        } catch ClientConsole.Error.clientChanged {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: launchMarker.path))

        try recordDigest(in: checkout.directory, binary: binary(in: checkout))
        try Data("# changed after trust".utf8).write(to: checkout.directory.appendingPathComponent("update.py"))
        do {
            try await ClientConsole.run(.versions, port: port, in: checkout) { _ in }
            XCTFail("Launched after checkout trust changed")
        } catch DesktopError.checkoutChanged {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: launchMarker.path))
    }

    func testStreamsAndRemovesColorBeforeProcessExits() async throws {
        let checkout = try fixture(script: #"""
        import os, sys, time
        from pathlib import Path
        assert sys.argv[1:] == ['--port', '/dev/cu.usbmodemFixture', '--incognito', '-c', 'hw version']
        assert Path.cwd().name == 'PM5-Client'
        os.write(1, b'\x1b[3')
        time.sleep(0.05)
        os.write(1, b'1mfirst\x1b[0m\r')
        marker = Path.cwd() / 'continue'
        for _ in range(100):
            if marker.exists(): break
            time.sleep(0.02)
        else:
            raise SystemExit(1)
        os.write(2, b'last without newline')
        """#)
        let port = try port()
        let marker = checkout.root.appendingPathComponent("PM5-Client/continue")
        let output = Output()
        try await ClientConsole.run(.versions, port: port, in: checkout) { lines in
            output.append(lines)
            if lines.contains("first") { _ = FileManager.default.createFile(atPath: marker.path, contents: nil) }
        }
        XCTAssertEqual(output.lines, ["first", "last without newline"])
    }

    func testNFCOutputKeepsSelectionMetadataButNeverTheTagIdentifier() async throws {
        let checkout = try fixture(script: #"""
        import sys
        assert sys.argv[-1] == 'hf 14a reader --skip'
        print('[+] UID: 00 11 22 33')
        print('[+] ATQA: 00 44')
        print('[+] SAK: 00 [2]')
        print('[+] ATR: 00 11 22 33')
        """#)
        let output = Output()
        try await ClientConsole.run(.identifyNFC, port: port(), in: checkout) { output.append($0) }
        XCTAssertEqual(output.lines, ["ISO 14443-A tag detected (identifier hidden)", "ATQA: 00 44", "SAK: 00 [2]"])
    }

    func testLFOutputReportsANonMatchWithoutInventingAnIdentifier() async throws {
        let checkout = try fixture(script: "print('unrecognized sample')")
        let output = Output()
        try await ClientConsole.run(.identifyFob, port: port(), in: checkout) { output.append($0) }
        XCTAssertEqual(output.lines, ["No EM410x fob was reported."])
    }

    func testPortFailureKeepsLastOutputAndReturnsFailure() async throws {
        let checkout = try fixture(script: #"""
        import sys
        sys.stderr.write('USB connection lost')
        sys.exit(7)
        """#)
        let output = Output()
        do {
            try await ClientConsole.run(.deviceStatus, port: port(), in: checkout) { output.append($0) }
            XCTFail("Reported success after losing USB")
        } catch DesktopError.updaterFailure(let message) {
            XCTAssertTrue(message.contains("exit 7"))
        }
        XCTAssertEqual(output.lines, ["USB connection lost"])
    }

    func testTranscriptEvictsOldestLinesAcrossBatches() {
        var transcript = ClientConsole.Transcript()
        transcript.append((0..<4_999).map { "Line \($0)" })
        transcript.append((4_999..<5_003).map { "Line \($0)" })
        XCTAssertEqual(transcript.lines.count, 5_000)
        XCTAssertEqual(transcript.lines.first, "Line 3")
        XCTAssertEqual(transcript.lines.last, "Line 5002")
        transcript.clear()
        transcript.append(["First after Clear"])
        XCTAssertEqual(transcript.lines, ["First after Clear"])
    }

    func testStopKillsWholeGroupThatIgnoresInterrupt() async throws {
        let checkout = try fixture(script: #"""
        import os, signal, time
        def interrupt(*_):
            os.write(1, b'interrupted\n')
        signal.signal(signal.SIGINT, interrupt)
        if os.fork() == 0:
            os.write(1, b'ready\n')
            time.sleep(1.5)
            os.write(1, b'survived\n')
        else:
            time.sleep(1.5)
        """#)
        let port = try port()
        let output = Output()
        let ready = expectation(description: "child process started")
        let child = Task {
            try await ClientConsole.run(.versions, port: port, in: checkout) { lines in
                output.append(lines)
                if lines.contains("ready") { ready.fulfill() }
            }
        }
        await fulfillment(of: [ready], timeout: 2)
        let stoppedAt = ContinuousClock.now
        child.cancel()
        do {
            try await child.value
            XCTFail("Did not report interruption")
        } catch is CancellationError {}
        XCTAssertLessThan(stoppedAt.duration(to: .now), .seconds(1.4))
        XCTAssertEqual(output.lines.filter { $0 == "interrupted" }.count, 2)
        XCTAssertFalse(output.lines.contains("survived"))
    }

    func testOnlyPresetCommandsCanBeSelected() {
        let commands = ["", "hw version\nhw status", "hw version; hw status", "\u{001B}hw version",
                        String(repeating: "x", count: 4096)]
        for invalid in commands {
            XCTAssertNil(ClientConsole.Preset(rawValue: invalid))
        }
    }

    private func fixture(script: String) throws -> UpdaterCheckout {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let updates = root.appendingPathComponent("PM5-Updates", isDirectory: true)
        let client = updates.appendingPathComponent("sources/pm5/client/proxmark3")
        let clientFolder = root.appendingPathComponent("PM5-Client")
        let binaryFolder = client.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: binaryFolder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: clientFolder, withIntermediateDirectories: true)
        for name in ["update.py", "pm5usb.py", "upstream.json"] {
            try Data("fixture".utf8).write(to: updates.appendingPathComponent(name))
        }
        try Data(("#!/usr/bin/env python3\n" + script + "\n").utf8).write(to: client)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: client.path)
        try recordDigest(in: updates, binary: client)
        return try UpdaterCheckout.validate(root)
    }

    private func recordDigest(in updates: URL, binary: URL) throws {
        let state = updates.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let digest = SHA256.hash(data: try Data(contentsOf: binary)).map { String(format: "%02x", $0) }.joined()
        let record = try JSONEncoder().encode(["client_sha256": digest])
        try record.write(to: state.appendingPathComponent("pm5.json"))
    }

    private func binary(in checkout: UpdaterCheckout) -> URL {
        checkout.directory.appendingPathComponent("sources/pm5/client/proxmark3")
    }

    private func port() throws -> USBPort {
        try XCTUnwrap(USBPort(rawValue: "/dev/cu.usbmodemFixture"))
    }
}

private extension Data {
    func append(to url: URL) throws {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        _ = try file.seekToEnd()
        try file.write(contentsOf: self)
    }
}

private final class Output: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    var lines: [String] { lock.withLock { entries } }
    func append(_ lines: [String]) { lock.withLock { entries.append(contentsOf: lines) } }
}

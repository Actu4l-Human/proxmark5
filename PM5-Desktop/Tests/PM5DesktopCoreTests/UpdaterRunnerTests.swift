import Foundation
import XCTest
@testable import PM5DesktopCore

final class UpdaterRunnerTests: XCTestCase {
    func testUnapprovedActualHeaderNeverReceivesFlashConfirmation() async throws {
        let fixture = try checkout(script: """
        print('PM5 image: changed after preview')
        if input('Type FLASH to proceed: ') == 'FLASH':
            from pathlib import Path
            Path('unexpected-write').write_text('unsafe')
        """)
        let device = try DesktopFixtures.device()
        let plan = try USBApplyPlan.make(port: device.port, discovered: [device.port], device: device,
                                         status: DesktopFixtures.status(), preview: DesktopFixtures.preview())
        let command = try XCTUnwrap(plan.confirm(acknowledgedExclusiveAccess: true))
        do {
            _ = try await UpdaterRunner.run(command, in: fixture)
            XCTFail("A changed header must not be approved")
        } catch DesktopError.stalePlan {
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("unexpected-write").path))
        }
    }

    func testCancellingAReadOnlyCommandStopsTheChildAndReportsCancellation() async throws {
        let fixture = try checkout(script: "import time; print('started', flush=True); time.sleep(30)")
        let task = Task { try await UpdaterRunner.run(.status, in: fixture) }
        try await Task.sleep(for: .milliseconds(500))
        let start = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Read continued after cancellation")
        } catch DesktopError.cancelled(let name) {
            XCTAssertEqual(name, UpdaterCommand.status.name)
            XCTAssertLessThan(start.duration(to: .now), .seconds(5))
        }
    }

    func testCancellationDoesNotInterruptAnApprovedWrite() async throws {
        let preview = try DesktopFixtures.preview()
        let header = try XCTUnwrap(preview.components(separatedBy: "\nDry run: would execute: ").first) + "\n"
        let literal = String(decoding: try JSONEncoder().encode(header), as: UTF8.self)
        let fixture = try checkout(script: """
        import json, time
        print(json.loads(\(String(reflecting: literal))), end='')
        if input('Type FLASH to proceed: ') != 'FLASH':
            raise SystemExit(3)
        time.sleep(1)
        print('write completed')
        """)
        let device = try DesktopFixtures.device()
        let plan = try USBApplyPlan.make(port: device.port, discovered: [device.port], device: device,
                                         status: DesktopFixtures.status(), preview: preview)
        let command = try XCTUnwrap(plan.confirm(acknowledgedExclusiveAccess: true))
        let task = Task { try await UpdaterRunner.run(command, in: fixture) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let result = try await task.value
        XCTAssertTrue(result.output.hasSuffix("write completed\n"))
    }

    func testApprovedHeaderSendsExactlyOneConfirmation() async throws {
        let fixturePreview = try DesktopFixtures.preview()
        let header = try XCTUnwrap(fixturePreview.components(separatedBy: "\nDry run: would execute: ").first) + "\n"
        let literal = String(decoding: try JSONEncoder().encode(header), as: UTF8.self)
        let fixture = try checkout(script: """
        import json, sys
        print(json.loads(\(String(reflecting: literal))), end='')
        if input('Type FLASH to proceed: ') != 'FLASH' or sys.stdin.read():
            raise SystemExit(3)
        print('one approved confirmation')
        """)
        let device = try DesktopFixtures.device()
        let plan = try USBApplyPlan.make(port: device.port, discovered: [device.port], device: device,
                                         status: DesktopFixtures.status(), preview: fixturePreview)
        let command = try XCTUnwrap(plan.confirm(acknowledgedExclusiveAccess: true))
        let result = try await UpdaterRunner.run(command, in: fixture)
        XCTAssertTrue(result.output.hasSuffix("one approved confirmation\n"))
    }

    func testOversizedStatusOutputIsRejectedRatherThanDecodedInPart() async throws {
        let fixture = try checkout(script: "print('x' * 300000)")
        do {
            _ = try await UpdaterRunner.run(.status, in: fixture)
            XCTFail("Oversized stdout was accepted")
        } catch DesktopError.outputLimit {
            // Success: a partial machine-readable response was never returned.
        }
    }

    func testReadOnlyCommandDoesNotFeedUpdaterAConfirmation() async throws {
        let fixture = try checkout(script: """
        import sys
        print('stdin closed' if not sys.stdin.read(32) else 'unsafe input')
        """)
        let result = try await UpdaterRunner.run(.status, in: fixture)
        XCTAssertEqual(result.output, "stdin closed\n")
    }

    func testReportReturnsUpdaterOutputAndRejectsOtherCommands() async throws {
        let fixture = try checkout(script: "print('make: /usr/bin/make')")
        for command in [UpdaterCommand.doctor, .drift] {
            let report = try await UpdaterService.shared.report(command, in: fixture)
            XCTAssertEqual(report, "make: /usr/bin/make\n")
        }
        do {
            _ = try await UpdaterService.shared.report(.build, in: fixture)
            XCTFail("A build must not run as a read-only report")
        } catch DesktopError.updaterFailure(let reason) {
            XCTAssertEqual(reason, "This command is not a read-only report.")
        }
    }

    func testDoctorFailureKeepsTheEarlyMissingToolAndStderr() async throws {
        let fixture = try checkout(script: #"""
        import sys
        print('\x1b[31marm-none-eabi-gcc: MISSING\x1b[0m\x07')
        print('make: /usr/bin/make\n' * 400)
        print('Error: Install missing tools using the README before preparing firmware.', file=sys.stderr)
        raise SystemExit(1)
        """#)
        do {
            _ = try await UpdaterService.shared.report(.doctor, in: fixture)
            XCTFail("A failed toolchain check must not return a successful report")
        } catch DesktopError.updaterFailure(let reason) {
            XCTAssertTrue(reason.contains("arm-none-eabi-gcc: MISSING"))
            XCTAssertTrue(reason.contains("Install missing tools using the README"))
            XCTAssertFalse(reason.contains("[31m"))
            XCTAssertFalse(reason.contains("\u{07}"))
        }
    }

    func testDriftFailureKeepsTheEarlyChangedFileAndStderrWithOversizedOutput() async throws {
        let fixture = try checkout(script: #"""
        import sys
        print('  changed   armsrc/example.c (+2 -1)')
        print('  unchanged include/example.h\n' * 12000)
        print('diagnostic context\n' * 18000, file=sys.stderr)
        print('\x1b[31mError: Audited upstream files changed.\x1b[0m\x07', file=sys.stderr)
        raise SystemExit(1)
        """#)
        do {
            _ = try await UpdaterService.shared.report(.drift, in: fixture)
            XCTFail("A failed drift check must not return a successful report")
        } catch DesktopError.updaterFailure(let reason) {
            XCTAssertTrue(reason.contains("changed   armsrc/example.c (+2 -1)"))
            XCTAssertTrue(reason.contains("Audited upstream files changed."))
            XCTAssertFalse(reason.contains("[31m"))
            XCTAssertFalse(reason.contains("\u{07}"))
            XCTAssertLessThan(reason.utf8.count, 5_000)
        }
    }

    private func checkout(script: String) throws -> UpdaterCheckout {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let updater = root.appendingPathComponent("PM5-Updates", isDirectory: true)
        try FileManager.default.createDirectory(at: updater, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try Data(script.utf8).write(to: updater.appendingPathComponent("update.py"))
        try Data("# USB fixture".utf8).write(to: updater.appendingPathComponent("pm5usb.py"))
        try Data("{}".utf8).write(to: updater.appendingPathComponent("upstream.json"))
        return try UpdaterCheckout.validate(root)
    }
}

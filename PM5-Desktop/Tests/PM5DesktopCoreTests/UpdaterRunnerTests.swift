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
        let plan = try XCTUnwrap(USBApplyPlan.make(port: device.port, discovered: [device.port], device: device,
                                                   status: DesktopFixtures.status(), preview: DesktopFixtures.preview()))
        let command = try XCTUnwrap(plan.confirm(acknowledgedExclusiveAccess: true))
        do {
            _ = try await UpdaterRunner.run(command, in: fixture)
            XCTFail("A changed header must not be approved")
        } catch DesktopError.stalePlan {
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("unexpected-write").path))
        }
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
        let plan = try XCTUnwrap(USBApplyPlan.make(port: device.port, discovered: [device.port], device: device,
                                                   status: DesktopFixtures.status(), preview: fixturePreview))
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

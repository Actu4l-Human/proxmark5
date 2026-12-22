import Foundation
import XCTest
@testable import PM5Desktop
@testable import PM5DesktopCore

/// Runs the app model against a stand-in updater that prints what update.py prints and touches no USB port.
@MainActor
final class UpdateFlowTests: XCTestCase {
    private static let updater = #"""
        import hashlib, json, pathlib, sys, time
        HERE = pathlib.Path(__file__).resolve().parent
        PORT = '/dev/cu.usbmodemTest01'
        OS, MODULE, FPGA = HERE / 'os.elf', HERE / 'module.bin', HERE / 'sources/pm5/client/resources/fpga_pm5.bin'
        COMMIT = 'c1dc5df9eac4fdaccd33ff6cf7d446d8097d3cf9'
        NEW = 'Iceman/master/v4.21611-900-gc1dc5df9e-suspect 2026-12-20 09:23:17 9f8e7d6c5b'
        OLD = 'Iceman/master/v4.21611-878-gc966a5475-suspect 2026-11-20 18:02:44 1a2b3c4d5e'
        updated = (HERE / 'updated').exists()
        stale = {'state': 'stale-source'} if (HERE / 'stale').exists() else {}
        sha = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
        image = lambda path, **more: {'state': 'ready', 'recorded_commit': COMMIT, 'source_commit': COMMIT,
                                      'image': str(path), 'sha256': sha(path), **more}
        HEADER = (f'PM5 image: {OS}\nSHA-256: {sha(OS)}\nFPGA image: {FPGA} (0x00001234); upgrade if different or unknown '
                  f'(--no-fpga skips it).\nBWM image: {MODULE} (V10)\n')
        VERIFIED = f'PASS ping: nonce echoed\nPASS pm5-os: device "{NEW}", prepared "{NEW}"\nPASS capabilities: v13'
        command = sys.argv[1]
        if command == 'ports': print(PORT)
        elif command == 'status':
            print(json.dumps({'pm5': image(OS, os_line=NEW, bwm_enabled=True, app_reviewed=True, **stale),
                              'bwm': image(MODULE, image_version='V10')}))
        elif command == 'device':
            print(json.dumps({'port': PORT, 'nonce_ping_verified': True, 'os_line': NEW if updated else OLD,
                'version_text': f'  Usercode... 0x0000{"1234" if updated else "1200"}\n', 'bootrom_line': 'v4.21611-900-gc1dc5df9e',
                'capabilities_version': 13, 'capabilities_v13': {'is_pm5': True, 'has_bwm': True, 'has_hf_a': True,
                'has_iso15693': True, 'has_lf': True, 'maximum_payload': 2048}, 'bwm_version': 'V10' if updated else 'V9',
                'battery': {'present': True, 'gauge_ok': True, 'charge_percent': 80, 'voltage_mv': 4000, 'current_ma': 0,
                'temperature_c': 25.0, 'charge_status': 0, 'health_percent': 90}}))
        elif command == 'fetch': (HERE / 'stale').touch()
        elif command == 'verify':
            print(f'PASS ping: nonce echoed\nFAIL pm5-os: device "{OLD}", prepared "{NEW}"\nINFO battery: 80%')
            sys.exit('Error: Device does not match the prepared firmware.')
        elif '--dry-run' in sys.argv: print(f'{HEADER}Dry run: would execute: proxmark3 --port {PORT} --flash')
        else:
            print(HEADER, end='')
            if input('Type FLASH to proceed: ') != 'FLASH': sys.exit(1)
            time.sleep(1)
            print(VERIFIED)
            if (HERE / 'fails').exists(): sys.exit('Error: FPGA usercode does not match 0x00001234 after upgrade.')
            print('PASS FPGA usercode: 0x00001234')
            (HERE / 'updated').touch()
            print(f'{VERIFIED}\nPASS bwm-version: running V10, image V10')
        """#

    private var root: URL!
    private var updates: URL { root.appendingPathComponent("PM5-Updates", isDirectory: true) }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let resources = updates.appendingPathComponent("sources/pm5/client/resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        for (name, contents) in ["update.py": Self.updater, "pm5usb.py": "#", "upstream.json": "{}", "os.elf": "os", "module.bin": "module",
                                 "sources/pm5/client/resources/fpga_pm5.bin": "fpga"] {
            try Data(contents.utf8).write(to: updates.appendingPathComponent(name))
        }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func checkedModel() async throws -> DesktopModel {
        let model = DesktopModel(demo: false, defaults: try XCTUnwrap(UserDefaults(suiteName: "PM5DesktopTests-" + UUID().uuidString)))
        model.selectCheckout(root)
        model.approveCheckout()
        try await finish(model)
        model.portsChanged([try XCTUnwrap(USBPort(rawValue: "/dev/cu.usbmodemTest01"))])
        model.checkForUpdate()
        try await finish(model)
        XCTAssertNil(model.outcome, model.outcome?.detail ?? "")
        return model
    }

    private func finish(_ model: DesktopModel) async throws {
        for _ in 0..<400 where model.activity != nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertNil(model.activity)
    }

    func testUpdateRefusesToCloseWhileWritingThenShowsTheNewVersions() async throws {
        let model = try await checkedModel()
        guard case .update(let plan) = model.deviceState else { return XCTFail("Expected an available update") }

        model.apply(plan, acknowledged: false)
        XCTAssertNil(model.activity, "Nothing starts without the confirmation")

        model.apply(plan, acknowledged: true)
        XCTAssertFalse(model.canClose)
        XCTAssertTrue(model.needsShutdown)
        model.cancel()
        // The PM5 restarts mid-update and its port comes and goes.
        model.portsChanged([])
        XCTAssertNotNil(model.activity)
        model.portsChanged([plan.port])
        try await finish(model)

        XCTAssertEqual(model.outcome?.kind, .success, model.outcome?.detail ?? "")
        XCTAssertEqual(model.outcome?.log.contains("PASS FPGA usercode: 0x00001234"), true)
        XCTAssertTrue(model.canClose)
        guard case .current = model.deviceState else { return XCTFail("Expected the updated PM5 to be current") }
    }

    func testFailedUpdateStaysOnScreenWithItsLog() async throws {
        try Data().write(to: updates.appendingPathComponent("fails"))
        let model = try await checkedModel()
        model.apply(try XCTUnwrap(model.check?.plan), acknowledged: true)
        try await finish(model)
        XCTAssertEqual(model.outcome?.kind, .failure)
        XCTAssertEqual(model.outcome?.detail?.contains("FPGA usercode does not match"), true)
        XCTAssertEqual(model.outcome?.detail?.contains("check USB before retrying"), true)
        XCTAssertEqual(model.outcome?.log.contains { $0.hasPrefix("PASS pm5-os") }, true)
        guard case .unchecked = model.deviceState else { return XCTFail("A failed update must be checked again") }
    }

    func testVerifyReportsAMismatchAsAResult() async throws {
        let model = try await checkedModel()
        model.verify()
        try await finish(model)
        XCTAssertNil(model.outcome)
        XCTAssertEqual(model.verification.map(\.state), [.pass, .fail, .info])
        XCTAssertEqual(model.verification[1].name, "PM5 OS")
    }

    func testUpdatingSourcesDoesNotClaimTheFirmwareIsReady() async throws {
        let model = try await checkedModel()
        model.prepare([.fetchReviewed])
        try await finish(model)
        XCTAssertEqual(model.outcome?.kind, .success)
        XCTAssertNotEqual(model.outcome?.title, "Firmware is ready")
        XCTAssertEqual(model.missingSteps?.map(\.arguments), [UpdaterCommand.build.arguments])
    }

    func testResultsDoNotOutliveTheConnectedPM5() async throws {
        let model = try await checkedModel()
        let plan = try XCTUnwrap(model.check?.plan)
        model.verify()
        try await finish(model)
        XCTAssertFalse(model.verification.isEmpty)
        model.refreshStatus()
        XCTAssertNotNil(model.activity, "The PM5 can be swapped while other work runs")
        model.portsChanged([])
        XCTAssertNil(model.check)
        XCTAssertTrue(model.verification.isEmpty)
        try await finish(model)
        model.apply(plan, acknowledged: true)
        XCTAssertNil(model.activity)
        XCTAssertEqual(model.outcome?.title, "Nothing was installed")
    }

    func testChangedFirmwareAfterReviewIsNotWritten() async throws {
        let model = try await checkedModel()
        let plan = try XCTUnwrap(model.check?.plan)
        try Data("different".utf8).write(to: updates.appendingPathComponent("os.elf"))
        model.apply(plan, acknowledged: true)
        try await finish(model)
        XCTAssertEqual(model.outcome?.kind, .failure)
        XCTAssertFalse(FileManager.default.fileExists(atPath: updates.appendingPathComponent("updated").path))
    }
}

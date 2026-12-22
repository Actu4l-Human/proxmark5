import Foundation
import XCTest
@testable import PM5Desktop
@testable import PM5DesktopCore

final class ReviewRegressionTests: XCTestCase {
    private func device(_ edits: [String: String]) throws -> DeviceSnapshot {
        let record = edits.reduce(String(decoding: try DesktopFixtures.data("device", "json"), as: UTF8.self)) {
            $0.replacingOccurrences(of: $1.key, with: $1.value)
        }
        return try JSONDecoder().decode(DeviceSnapshot.self, from: Data(record.utf8))
    }

    private func check(_ device: DeviceSnapshot) throws -> DeviceCheck {
        let status = try DesktopFixtures.status()
        let plan = try USBApplyPlan.make(port: device.port, discovered: [device.port], device: device,
                                         status: status, preview: DesktopFixtures.preview())
        return DeviceCheck(device: device, status: status, plan: plan, blocker: nil)
    }

    private func result(_ part: String, _ check: DeviceCheck) -> DeviceCheck.Part.Result? {
        check.parts.first { $0.name == part }?.result
    }

    func testCurrentModuleDoesNotNeedAChargedBattery() throws {
        let current = try device(["\"bwm_version\": \"V9\"": "\"bwm_version\": \"V10\"",
                                  "\"charge_percent\": 87": "\"charge_percent\": 30"])
        XCTAssertEqual(result("Bluetooth/Wi-Fi module", try check(current)), .current)
    }

    func testRunningOSWithoutModuleSupportCanStillBeUpdated() throws {
        let baseOnly = try device(["\"has_bwm\": true": "\"has_bwm\": false",
                                   "\"bwm_version\": \"V9\"": "\"bwm_version\": null"])
        XCTAssertEqual(result("Bluetooth/Wi-Fi module", try check(baseOnly)), .afterOS)
    }

    func testCheckTellsCurrentOlderAndOutdatedDevicesApart() throws {
        let running = "Iceman/master/v4.21611-878-gc966a5475-suspect 2026-11-20 18:02:44 1a2b3c4d5e"
        let prepared = "Iceman/master/v4.21611-900-gc1dc5df9e-suspect 2026-12-20 09:23:17 9f8e7d6c5b"
        let outdated = try check(device([:]))
        XCTAssertEqual(outdated.parts.map(\.result), [.update, .update, .update, .neverWritten])
        XCTAssertFalse(outdated.isCurrent)
        XCTAssertFalse(outdated.wouldDowngrade)

        let current = try check(device([running: prepared, "0x00001200": "0x00001234", "\"V9\"": "\"V10\""]))
        XCTAssertTrue(current.isCurrent)

        let rebuilt = try check(device([running: prepared.replacingOccurrences(of: "09:23:17", with: "10:00:00")]))
        XCTAssertEqual(result("PM5 OS", rebuilt), .rebuild)

        let newer = try check(device([running: "Iceman/master/v4.21611-912-g0123456789-suspect 2026-12-21 00:00:00 aa"]))
        XCTAssertEqual(result("PM5 OS", newer), .older)
        XCTAssertTrue(newer.wouldDowngrade)
    }

    func testWirelessReadinessFollowsTheIPhoneAppsBootromList() throws {
        XCTAssertNil(try device([:]).wirelessUpdateBlocker)
        let oldBootrom = try device(["\"bootrom_line\": \"v4.21611-900-gc1dc5df9e-suspect\"":
                                     "\"bootrom_line\": \"v4.21611-878-gc966a5475-suspect\""])
        XCTAssertEqual(oldBootrom.wirelessUpdateBlocker?.contains("878 · c966a5475"), true)
        XCTAssertNotNil(try device(["\"has_bwm\": true": "\"has_bwm\": false"]).wirelessUpdateBlocker)
    }

    func testUpdateProgressFollowsTheUpdatersMilestones() {
        var progress = UpdateProgress(includesModule: true)
        let verified = ["PASS ping: nonce echoed", "PASS pm5-os: device \"a\", prepared \"a\"", "PASS capabilities: v13"]
        for line in verified + ["SKIP bwm-version: running V9, image V10; not the prepared image"] { progress.read(line) }
        XCTAssertEqual(progress.state(of: .checkOS), .done)
        XCTAssertEqual(progress.state(of: .fpga), .active)
        progress.read("PASS FPGA usercode: 0x00001234")
        XCTAssertEqual(progress.state(of: .module), .active)
        for line in verified { progress.read(line) }
        XCTAssertEqual(progress.state(of: .checkModule), .active)
        progress.read("PASS bwm-version: running V10, image V10")
        XCTAssertEqual(progress.state(of: .checkModule), .done)

        var unchanged = UpdateProgress(includesModule: true)
        for line in verified + ["PASS FPGA usercode: 0x00001234", "BWM already runs V10; not flashed."] { unchanged.read(line) }
        XCTAssertEqual(unchanged.state(of: .module), .skipped)
        XCTAssertEqual(unchanged.state(of: .fpga), .done)
    }

    private func card(_ bytes: Data, notes: String) throws -> MemoryFile {
        let json: [String: Any] = ["id": UUID().uuidString, "name": "Card", "family": "MIFARE Classic", "uid": "01020304",
                                   "bytes": bytes.base64EncodedString(), "createdAt": 0, "notes": notes]
        return try MemoryFile.decode(JSONSerialization.data(withJSONObject: json))
    }

    func testReportNamesSectorsThatOnlyTheLargerCardHas() throws {
        let small = try card(Data(repeating: 1, count: 1024), notes: ""), large = try card(Data(repeating: 1, count: 4096), notes: "")
        for report in [small.comparisonReport(against: large), large.comparisonReport(against: small)] {
            XCTAssertTrue(report.contains("Sectors 16–39 · blocks 64–255"), report)
            XCTAssertFalse(report.contains("Sector 0"))
        }
    }

    func testUnreadClassicSectorsAreNotReportedAsChanges() throws {
        let full = Data((0..<1024).map { UInt8($0 % 251 + 1) })
        var partial = full
        partial.resetBytes(in: 192..<256) // Sector 3 was not opened; Companion stores zeros.
        let difference = try card(full, notes: "16/16 sectors read").compare(
            to: card(partial, notes: "15/16 sectors read · unread sectors: 3 · trailer keys omitted"))
        XCTAssertEqual(difference.ranges, [])
        XCTAssertEqual(difference.differentBytes, 0)
        XCTAssertEqual(difference.uncomparedSectors, [3])
        XCTAssertFalse(difference.isIdentical, "An unread sector is unknown, not equal")
    }

    @MainActor
    func testCancelledBuildShowsWhatIsActuallyPrepared() async throws {
        let status = String(decoding: try DesktopFixtures.data("status", "json"), as: UTF8.self)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let updater = root.appendingPathComponent("PM5-Updates", isDirectory: true)
        try FileManager.default.createDirectory(at: updater, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let script = """
        import sys, time
        if sys.argv[1] == 'status':
            print(\(String(reflecting: status)))
        else:
            print('compiling one.c\\ncompiling two.c', flush=True)
            time.sleep(30)
        """
        try Data(script.utf8).write(to: updater.appendingPathComponent("update.py"))
        try Data("#".utf8).write(to: updater.appendingPathComponent("pm5usb.py"))
        try Data("{}".utf8).write(to: updater.appendingPathComponent("upstream.json"))

        let defaults = try XCTUnwrap(UserDefaults(suiteName: "PM5DesktopTests-" + UUID().uuidString))
        let model = DesktopModel(demo: false, defaults: defaults)
        model.selectCheckout(root)
        model.approveCheckout()
        try await until { model.activity == nil }
        XCTAssertEqual(model.status?.pm5.isPrepared, true)
        model.prepare([.build])
        try await until { model.activity?.log.count == 2 }
        XCTAssertEqual(model.activity?.log, ["compiling one.c", "compiling two.c"])
        XCTAssertTrue(model.canClose)
        model.cancel()
        try await until { model.activity == nil }
        XCTAssertEqual(model.outcome?.kind, .cancelled)
        XCTAssertEqual(model.outcome?.log.count, 2, "What ran before cancelling stays readable")
        XCTAssertEqual(model.status?.pm5.isPrepared, true)

        // The folder is offered next time, but never trusted without asking.
        let relaunched = DesktopModel(demo: false, defaults: defaults)
        XCTAssertNil(relaunched.checkout)
        XCTAssertEqual(relaunched.rememberedFolder?.lastPathComponent, root.lastPathComponent)
    }

    @MainActor
    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition(), "Timed out")
    }
}

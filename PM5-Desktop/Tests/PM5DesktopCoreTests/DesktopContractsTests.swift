import Foundation
import XCTest
@testable import PM5DesktopCore

final class DesktopContractsTests: XCTestCase {
    func testStatusDistinguishesPreparedBWMAndWirelessEligibility() throws {
        let status = try DesktopFixtures.status()
        XCTAssertTrue(status.pm5.isPrepared)
        XCTAssertTrue(status.wirelessEligible)
        XCTAssertTrue(status.includesBWM)
        XCTAssertEqual(status.bwm.imageVersion, "V10")

        let incomplete = Data(#"{"pm5":{"state":"ready","bwm_enabled":true,"app_reviewed":true},"bwm":{"state":"not-prepared"}}"#.utf8)
        let missing = try JSONDecoder().decode(BuildStatus.self, from: incomplete)
        XCTAssertFalse(missing.pm5.isPrepared)
        XCTAssertFalse(missing.wirelessEligible)
        XCTAssertFalse(missing.includesBWM)

        let original = String(decoding: try DesktopFixtures.data("status", "json"), as: UTF8.self)
        let dirty = original.replacingOccurrences(of: "-suspect", with: "-unclean")
        XCTAssertFalse(try JSONDecoder().decode(BuildStatus.self, from: Data(dirty.utf8)).wirelessEligible)
    }

    func testPortsRejectNonDeviceArgumentsAndMalformedOutput() throws {
        let expected = try XCTUnwrap(USBPort(rawValue: "/dev/cu.usbmodemFixture01"))
        XCTAssertEqual(try USBPort.decodeList(Data("\(expected.rawValue)\n\(expected.rawValue)\n".utf8)), [expected])
        XCTAssertEqual(try USBPort.decodeList(Data("No Proxmark USB serial ports detected.\n".utf8)), [])
        for invalid in ["auto", "--yes", "/dev/cu.usbmodem/../disk1", "/dev/cu.usbmodem fixture", "/dev/cu.usbmodemÉ", "/dev/ttyACM0"] {
            XCTAssertThrowsError(try USBPort.decodeList(Data(invalid.utf8)), invalid)
        }
    }

    func testConfirmationBindsOneLivePortAndTheUnmodifiedDryRun() throws {
        let status = try DesktopFixtures.status()
        let device = try DesktopFixtures.device()
        let preview = try DesktopFixtures.preview()
        let port = device.port
        let second = try XCTUnwrap(USBPort(rawValue: "/dev/cu.usbmodemFixture02"))
        XCTAssertThrowsError(try USBApplyPlan.make(port: port, discovered: [port, second], device: device, status: status, preview: preview))
        XCTAssertThrowsError(try USBApplyPlan.make(port: second, discovered: [second], device: device, status: status, preview: preview))
        XCTAssertThrowsError(try USBApplyPlan.make(port: port, discovered: [port], device: device, status: status, preview: "Dry run: fake"))

        let plan = try USBApplyPlan.make(port: port, discovered: [port], device: device, status: status, preview: preview)
        XCTAssertEqual(plan.fpgaUsercode, "00001234")
        XCTAssertNil(plan.confirm(acknowledgedExclusiveAccess: false))
        let operation = try XCTUnwrap(plan.confirm(acknowledgedExclusiveAccess: true))
        XCTAssertEqual(operation.arguments, ["apply", "--port", port.rawValue])
        XCTAssertEqual(operation.standardInput, Data("FLASH\n".utf8))
        XCTAssertEqual(UpdaterCommand.preview(port).arguments, ["apply", "--port", port.rawValue, "--dry-run"])
        let revalidated = try USBApplyPlan.make(port: port, discovered: [port], device: device, status: status, preview: preview + "\nchanged")
        XCTAssertNotEqual(plan, revalidated)
    }

    func testApplyRequiresAdequateGaugeAndAResponsiveModuleWhenBWMCanBeWritten() throws {
        let status = try DesktopFixtures.status()
        let record = String(decoding: try DesktopFixtures.data("device", "json"), as: UTF8.self)
        for (field, value, reason) in [("\"charge_percent\": 87", "\"charge_percent\": 49", "49%"),
                                       ("\"gauge_ok\": true", "\"gauge_ok\": false", "battery level can’t be read"),
                                       ("\"bwm_version\": \"V9\"", "\"bwm_version\": null", "isn’t answering")] {
            let edited = record.replacingOccurrences(of: field, with: value)
            let changed = try JSONDecoder().decode(DeviceSnapshot.self, from: Data(edited.utf8))
            let blocker = try XCTUnwrap(USBApplyPlan.blocker(device: changed, status: status), value)
            XCTAssertTrue(blocker.contains(reason), blocker)
            XCTAssertThrowsError(try USBApplyPlan.make(port: changed.port, discovered: [changed.port], device: changed,
                                                       status: status, preview: DesktopFixtures.preview()))
        }
    }

    func testReportExcludesPortPathsRawCliTextAndUnvalidatedVersionStrings() throws {
        let original = String(decoding: try DesktopFixtures.data("device", "json"), as: UTF8.self)
        let modified = original.replacingOccurrences(of: "\"bwm_version\": \"V9\"", with: "\"bwm_version\": \"/Users/private-device\"")
        let device = try JSONDecoder().decode(DeviceSnapshot.self, from: Data(modified.utf8))
        let report = device.redactedReport
        XCTAssertTrue(report.contains("Battery charge: 87%"))
        XCTAssertTrue(report.contains("OS revision: c966a5475"))
        XCTAssertFalse(report.contains("usbmodem"))
        XCTAssertFalse(report.contains("private-device"))
        XCTAssertFalse(report.contains("private serial"))
    }
}

import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5MifareClassicTests: XCTestCase {
    private func storageDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func connected(in directory: URL? = nil, device: UUID? = nil) async throws -> (PM5ViewModel, BackupBLE) {
        let root = try directory ?? storageDirectory()
        let ble = BackupBLE()
        ble.selectionSAK = 0x08
        let model = PM5ViewModel(ble: ble, wifi: BackupWiFi(), vault: PM5VaultStorage(
            tagLocation: { root.appendingPathComponent("tags.json") },
            dumpLocation: { root.appendingPathComponent("dumps.json") }))
        await model.waitForVaultOperations()
        if let device { model.connect(to: device) }
        ble.onReady?()
        await model.waitForDeviceOperation()
        XCTAssertTrue(model.canUseRF)
        return (model, ble)
    }

    func testKnownKeyBPartialReadExcludesBothTrailerKeysAndLogsNoCredentials() async throws {
        let (model, ble) = try await connected()
        let credential = Data((0..<6).map { UInt8(0xA0 + $0) })
        let text = PM5Hex.encode(credential)
        ble.sectorResponse = { payload in
            guard payload == Data([1, 1]) + credential else { return nil }
            var block = Data(repeating: 0x45, count: 64)
            block.replaceSubrange(58..<64, with: credential)
            return block
        }
        model.readMifareClassic(customKey: text, keyType: .b)
        await model.waitForDeviceOperation()
        XCTAssertNil(model.errorText)
        let dump = try XCTUnwrap(model.savedDumps.first)
        XCTAssertEqual(dump.bytes.count, 1024)
        XCTAssertEqual(dump.bytes[64], 0x45)
        XCTAssertEqual(dump.bytes[118], 0x45)
        XCTAssertTrue(dump.bytes[112..<118].allSatisfy { $0 == 0 })
        XCTAssertTrue(dump.bytes[122..<128].allSatisfy { $0 == 0 })
        XCTAssertTrue(dump.notes.contains("1/16 sectors read"))
        XCTAssertEqual(dump.unreadSectors, [0] + Array(2...15))
        let imported = try PM5ArchiveStore().importFile(JSONEncoder().encode(dump), filename: "card.json")
        XCTAssertEqual(imported.unreadSectors, dump.unreadSectors)
        var invalid = dump
        invalid.unreadSectors = [40]
        XCTAssertThrowsError(try PM5ArchiveStore().importFile(JSONEncoder().encode(invalid), filename: "card.json"))
        XCTAssertTrue(dump.notes.contains("not bound"))
        XCTAssertFalse(ble.hasPrivateTrace)
        XCTAssertFalse(model.logs.contains { $0.localizedCaseInsensitiveContains(text) })
        XCTAssertEqual(ble.sectorRequests, 16)
    }

    func testChangedOrMissingCardAbortsWithoutPublishingAnySectors() async throws {
        for change in ["different UID", "different SAK", "removed on last sector"] {
            let (model, ble) = try await connected()
            ble.sectorResponse = { [weak ble] payload in
                if payload[0] == 3, change == "different UID" { ble?.selectionUID = Data([1, 2, 3, 4]) }
                if payload[0] == 3, change == "different SAK" { ble?.selectionSAK = 0x18 }
                if payload[0] == 15, change == "removed on last sector" { ble?.selectionUID = nil }
                return payload[0] == 3 ? nil : Data(repeating: 0x45, count: 64)
            }
            model.readMifareClassic(customKey: String(repeating: "12", count: 6), keyType: .a)
            await model.waitForDeviceOperation()
            XCTAssertEqual(ble.sectorRequests, change == "removed on last sector" ? 16 : 4, change)
            XCTAssertNotNil(model.errorText, change)
            XCTAssertNil(model.latestDump, change)
            XCTAssertTrue(model.savedDumps.isEmpty, change)
            XCTAssertFalse(ble.hasPrivateTrace, change)
        }
    }

    func testClassicTraceCannotBeDownloadedUntilNewCaptureEvenAfterReconnect() async throws {
        let (model, ble) = try await connected()
        ble.sectorResponse = { _ in Data(repeating: 0x45, count: 64) }
        model.readMifareClassic(customKey: String(repeating: "12", count: 6), keyType: .a)
        await model.waitForDeviceOperation()
        XCTAssertNil(model.errorText)
        ble.disconnect()
        ble.onReady?()
        await model.waitForDeviceOperation()
        model.readStatus()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.traceLength, 0)
        model.downloadTrace()
        await model.waitForDeviceOperation()
        XCTAssertEqual(ble.traceDownloads, 0)
        XCTAssertFalse(model.savedDumps.contains { $0.family == "RF trace" })
        model.startHFSniff()
        await model.waitForDeviceOperation()
        model.stopLongOperation()
        await model.waitForDeviceOperation()
        model.readStatus()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.traceLength, 10)
    }

    func testInterruptedClassicTraceStaysBlockedAfterRecoveryAndRelaunch() async throws {
        let root = try storageDirectory()
        let originalDevice = UUID()
        let (first, ble) = try await connected(in: root, device: originalDevice)
        ble.sectorResponse = { [weak ble] _ in
            ble?.disconnect() // Lose the reply before reselect can clear the device trace.
            return nil
        }
        first.readMifareClassic(customKey: String(repeating: "12", count: 6), keyType: .a)
        await first.waitForDeviceOperation()
        XCTAssertTrue(ble.hasPrivateTrace)
        XCTAssertFalse(first.isConnected)
        XCTAssertFalse(first.pendingRFRecoveries.isEmpty)
        first.connect(to: originalDevice)
        ble.onReady?()
        await first.waitForDeviceOperation()
        XCTAssertTrue(first.canUseRF)
        XCTAssertTrue(first.pendingRFRecoveries.isEmpty)
        ble.disconnect()

        let (fresh, later) = try await connected(in: root, device: originalDevice)
        fresh.readStatus()
        await fresh.waitForDeviceOperation()
        XCTAssertEqual(fresh.traceLength, 0)
        fresh.downloadTrace()
        await fresh.waitForDeviceOperation()
        XCTAssertEqual(later.traceDownloads, 0)
        XCTAssertTrue(fresh.savedDumps.isEmpty)

        fresh.startHFSniff()
        await fresh.waitForDeviceOperation()
        fresh.stopLongOperation()
        await fresh.waitForDeviceOperation()
        fresh.readStatus()
        await fresh.waitForDeviceOperation()
        XCTAssertEqual(fresh.traceLength, 10)
        later.disconnect()

        // A capture on one connection does not authorize a different device's buffer.
        let (next, _) = try await connected(in: root, device: UUID())
        next.readStatus()
        await next.waitForDeviceOperation()
        XCTAssertEqual(next.traceLength, 0)
    }

    func testRejectedKeySavesNothingAndDoesNotProbeOtherCredentials() async throws {
        let (model, ble) = try await connected()
        model.readMifareClassic(customKey: String(repeating: "12", count: 6), keyType: .a)
        await model.waitForDeviceOperation()
        XCTAssertNotNil(model.errorText)
        XCTAssertTrue(model.savedDumps.isEmpty)
        XCTAssertFalse(ble.hasPrivateTrace)
        XCTAssertEqual(ble.sectorRequests, 16)
        model.readMifareClassic(customKey: "", keyType: .b)
        await model.waitForDeviceOperation()
        XCTAssertEqual(ble.sectorRequests, 16)
        XCTAssertTrue(model.savedDumps.isEmpty)
    }
}

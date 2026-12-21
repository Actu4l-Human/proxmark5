import Foundation
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5WiFiSetupTests: XCTestCase {
    private func fixture() async throws -> (PM5ViewModel, SetupBLE) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let ble = SetupBLE()
        let model = PM5ViewModel(ble: ble, wifi: SetupWiFi(),
            vault: PM5VaultStorage(tagLocation: { root.appendingPathComponent("tags.json") },
                                   dumpLocation: { root.appendingPathComponent("dumps.json") }))
        await model.waitForVaultOperations()
        ble.onReady?()
        await model.waitForDeviceOperation()
        model.refreshWiFiStatus()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.wifiSettings?.address, "192.168.1.50")
        XCTAssertNil(model.errorText)
        return (model, ble)
    }

    func testReconfigurationInvalidatesPreviousLeaseBeforeSetupReply() async throws {
        let (model, ble) = try await fixture()
        let sent = expectation(description: "Setup sent")
        ble.holdSetup = true
        ble.didSendSetup = { sent.fulfill() }
        model.configureWiFi(ssid: "new-network", password: "temporary", port: "18888")
        await fulfillment(of: [sent], timeout: 2)
        XCTAssertTrue(model.isBusy)
        XCTAssertNil(model.wifiSettings, "The previous lease is no longer current during reconfiguration")
        ble.statusPayload = Data([2, 192, 168, 2, 99])
        ble.completeSetup()
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.wifiSettings?.address, "192.168.2.99")
        XCTAssertNil(model.errorText)
    }

    func testRejectedSetupRefreshesStatusWithoutLosingSetupFailure() async throws {
        let (model, ble) = try await fixture()
        ble.setupStatus = -21
        ble.statusPayload = Data([3, 0, 0, 0, 0])
        model.configureWiFi(ssid: "new-network", password: "temporary", port: "18888")
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.wifiSettings?.stateDescription, "Reconnecting")
        XCTAssertNil(model.wifiSettings?.address)
        XCTAssertTrue(model.errorText?.contains("-21") == true)
        XCTAssertEqual(ble.statusRequests, 2, "A setup error response still leaves a synchronized stream for status")
        XCTAssertTrue(model.isConnected)
    }

    func testFailedStatusAfterAcceptedSetupCannotExposePreviousAddress() async throws {
        let (model, ble) = try await fixture()
        ble.statusPayload = Data([2]) // malformed current observation
        model.configureWiFi(ssid: "new-network", password: "temporary", port: "18888")
        await model.waitForDeviceOperation()
        XCTAssertNil(model.wifiSettings)
        XCTAssertNotNil(model.errorText)
    }

    func testSetupAndStatusRejectionRetainsOriginalSetupError() async throws {
        let (model, ble) = try await fixture()
        ble.setupStatus = -21
        ble.statusPayload = Data([2])
        model.configureWiFi(ssid: "new-network", password: "temporary", port: "18888")
        await model.waitForDeviceOperation()
        XCTAssertNil(model.wifiSettings)
        XCTAssertTrue(model.errorText?.contains("-21") == true)
    }

    func testInvalidFormDoesNotInvalidateUnchangedNetworkObservation() async throws {
        let (model, ble) = try await fixture()
        model.configureWiFi(ssid: "", password: "", port: "18888")
        await model.waitForDeviceOperation()
        XCTAssertEqual(model.wifiSettings?.address, "192.168.1.50")
        XCTAssertEqual(ble.statusRequests, 1)
        XCTAssertNotNil(model.errorText)
    }

    func testDisconnectDuringSetupDiscardsOldLeaseWithoutIssuingStatus() async throws {
        let (model, ble) = try await fixture()
        let sent = expectation(description: "Setup sent")
        ble.holdSetup = true
        ble.didSendSetup = { sent.fulfill() }
        model.configureWiFi(ssid: "new-network", password: "temporary", port: "18888")
        await fulfillment(of: [sent], timeout: 2)
        ble.onDisconnect?("link lost")
        ble.completeSetup()
        await Task.yield()
        XCTAssertNil(model.wifiSettings)
        XCTAssertEqual(ble.statusRequests, 1)
        XCTAssertFalse(model.isConnected)
    }
}

@MainActor
private final class SetupBLE: PM5BLETransport {
    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)?
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    var setupStatus: Int8 = 0
    var statusPayload = Data([2, 192, 168, 1, 50])
    var statusRequests = 0
    var holdSetup = false
    var didSendSetup: (() -> Void)?
    private var pendingSetup: (() -> Void)?
    func scan() {}
    func stopScan() {}
    func connect(to id: UUID) {}
    func disconnect() { onDisconnect?(nil) }
    func completeSetup() { let reply = pendingSetup; pendingSetup = nil; reply?() }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        let command = PM5Wire.word16(data, at: 6)!
        let body = Data(data.dropFirst(8).dropLast(2))
        var payload = Data()
        var status: Int8 = 0
        switch command {
        case PM5Wire.Command.ping: payload = body
        case PM5Wire.Command.version:
            payload = Data(PM5Wire.le32(1) + PM5Wire.le32(1) + PM5Wire.le32(4)) + Data("test".utf8)
        case PM5Command.capabilities:
            payload = Data([13, 0, 0, 0, 0, 4, 0x32, 6, 0, 0x86, 0xff, 0xbf, 0x3c, 0xe0, 0x0f, 0, 0x20, 2])
        case PM5Command.battery: payload = Data(repeating: 0, count: 19)
        case PM5BWMNetwork.command:
            if body.first == 2 { statusRequests += 1; payload = statusPayload }
            else { status = setupStatus }
        default: break
        }
        let reply = Data(PM5Wire.responseMagic + PM5Wire.le16(UInt16(payload.count) | 0x8000)
            + [UInt8(bitPattern: status), 0] + PM5Wire.le16(command)) + payload + Data(PM5Wire.le16(PM5Wire.noResponseCRC))
        let deliver = { completion(.success(())); self.onBytes?(reply) }
        if command == PM5BWMNetwork.command, body.first == 0, holdSetup {
            pendingSetup = deliver
            didSendSetup?()
        } else { deliver() }
    }
}

@MainActor
private final class SetupWiFi: PM5WiFiTransporting {
    var onStateChange: ((PM5WiFiTransport.State) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onBytes: ((Data) -> Void)?
    func connect(to target: PM5NetworkTarget) {}
    func disconnect(notify: Bool) { if notify { onDisconnect?(nil) } }
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) { completion(.success(())) }
}

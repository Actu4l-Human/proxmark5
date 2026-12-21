import Foundation
import XCTest
@testable import PM5Wire

final class PM5BWMNetworkTests: XCTestCase {
    func testStartUsesDocumentedActionAndPackedPort() throws {
        let payload = try PM5BWMNetwork.start(ssid: "Home", password: "s3cret12")
        var expected: [UInt8] = [0, 0xC8, 0x49]
        expected.append(contentsOf: "Home".utf8)
        expected.append(0)
        expected.append(contentsOf: "s3cret12".utf8)
        expected.append(0)
        expected.append(contentsOf: "Proxmark5".utf8)
        expected.append(0)
        XCTAssertEqual(Array(payload), expected)
        XCTAssertEqual(PM5BWMNetwork.status(), Data([2]))
    }

    func testSupportsOpenNetworksAndRejectsInvalidInputs() throws {
        let open = try PM5BWMNetwork.start(ssid: "Lab", password: "", port: 7777, hostname: "pm5-lab")
        XCTAssertNotNil(open.range(of: Data(Array("Lab".utf8) + [0, 0])))
        XCTAssertThrowsError(try PM5BWMNetwork.start(ssid: "", password: ""))
        XCTAssertThrowsError(try PM5BWMNetwork.start(ssid: "a\u{0}b", password: ""))
        XCTAssertThrowsError(try PM5BWMNetwork.start(ssid: "Lab", password: String(repeating: "x", count: 64)))
        XCTAssertThrowsError(try PM5BWMNetwork.start(ssid: "Lab", password: "", hostname: "bad host"))
        XCTAssertThrowsError(try PM5BWMNetwork.start(ssid: "Lab", password: "", port: 0))
        XCTAssertThrowsError(try PM5BWMNetwork.start(ssid: "Lab", password: "short", hostname: "ok"))
        XCTAssertThrowsError(try PM5BWMNetwork.start(ssid: "Lab", password: "nul\u{0}pass", hostname: "ok"))
    }

    func testWifiStatusDecodingAndMalformedFrames() throws {
        let ok = PM5Reply(command: 0x017C, status: 0, reason: 0, payload: Data([2, 192, 168, 1, 77]))
        let status = try PM5BWMNetworkStatus(reply: ok)
        XCTAssertEqual(status.stateDescription, "Connected")
        XCTAssertEqual(status.address, "192.168.1.77")
        XCTAssertNil(status.isUDP)
        for flag: UInt8 in [0, 1] {
            let reply = PM5Reply(command: 0x017C, status: 0, reason: 0, payload: Data([2, 192, 168, 1, 100, flag]))
            let settings = try PM5BWMNetworkStatus(reply: reply)
            XCTAssertEqual(settings.state, 2)
            XCTAssertEqual(settings.address, "192.168.1.100")
            XCTAssertEqual(settings.isUDP, flag == 1)
        }
        for count in [4, 7] {
            let reply = PM5Reply(command: 0x017C, status: 0, reason: 0, payload: Data(repeating: 0, count: count))
            XCTAssertThrowsError(try PM5BWMNetworkStatus(reply: reply)) { error in
                guard case PM5BWMNetwork.NetworkError.malformedResponse = error else { return XCTFail("\(error)") }
            }
        }
        XCTAssertEqual(try PM5BWMNetworkStatus(reply: PM5Reply(command: 0x017C, status: 0, reason: 0, payload: Data([1, 0, 0, 0, 0]))).address, nil)
        XCTAssertThrowsError(try PM5BWMNetworkStatus(reply: PM5Reply(command: 0x017C, status: 0, reason: 0, payload: Data([2, 0]))))
        XCTAssertThrowsError(try PM5BWMNetworkStatus(reply: PM5Reply(command: 0x017C, status: -1, reason: 0, payload: Data([2, 192, 168, 1, 77]))))
    }
}

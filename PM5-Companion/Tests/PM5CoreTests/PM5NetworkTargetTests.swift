import XCTest
@testable import PM5Wire

final class PM5NetworkTargetTests: XCTestCase {
    func testPrivateNetworksAndBWMDefaults() throws {
        for addr in ["192.168.1.2", "10.0.0.12", "172.20.10.6", "172.31.255.254", "169.254.1.12"] {
            let result = try PM5NetworkTarget(address: addr)
            XCTAssertEqual(result.address, addr)
            XCTAssertEqual(result.port, 18888)
        }
        XCTAssertEqual(try PM5NetworkTarget(address: "192.168.0.5", port: " 5000 ").port, 5000)
    }
    func testUnsafeTargetsRejected() throws {
        for addr in ["8.8.8.8", "169.1.1.1", "172.15.1.1", "172.32.0.1",
                     "localhost", "127.0.0.1", "192.168.1.2.evil.com",
                     "192.168.001.2", "192.168.1.256", "", "192.168.1."] {
            XCTAssertThrowsError(try PM5NetworkTarget(address: addr), addr)
        }
        XCTAssertThrowsError(try PM5NetworkTarget(address: "192.168.1.1", port: "0"))
        XCTAssertThrowsError(try PM5NetworkTarget(address: "192.168.1.1", port: "65536"))
        XCTAssertThrowsError(try PM5NetworkTarget(address: "192.168.1.1", port: "+18888"))
    }
}

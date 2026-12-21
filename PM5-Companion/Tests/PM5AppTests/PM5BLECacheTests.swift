import XCTest
import CoreBluetooth
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

final class PM5BLECacheTests: XCTestCase {
    private final class Wrapper {
        let native: NSObject
        init(_ native: NSObject) { self.native = native }
    }

    func testWeakIdentityCachePreservesLiveWrappersAndPrunesDeadKeys() {
        let cache = PM5BLEWeakIdentityCache<Wrapper>()
        let native = NSObject()
        let protected = cache.value(for: native) { Wrapper(native) }
        XCTAssertTrue(cache.value(for: native) { Wrapper(native) } === protected)
        for _ in 0..<1000 {
            autoreleasepool {
                let temporary = NSObject()
                _ = cache.value(for: temporary) { Wrapper(temporary) }
            }
        }
        XCTAssertEqual(cache.count, 1)
        XCTAssertTrue(cache.value(for: native) { Wrapper(native) } === protected)
    }

    func testCacheDoesNotOwnWrapperOrNativeObject() {
        let cache = PM5BLEWeakIdentityCache<Wrapper>()
        weak var observedNative: NSObject?
        weak var observedWrapper: Wrapper?
        autoreleasepool {
            let native = NSObject()
            let wrapper = cache.value(for: native) { Wrapper(native) }
            observedNative = native
            observedWrapper = wrapper
        }
        XCTAssertNil(observedWrapper)
        XCTAssertNil(observedNative)
        XCTAssertEqual(cache.count, 0)
    }

    func testMissingCancellationCallbacksCannotAccumulateRetiredPeripherals() {
        final class WeakPeripheral {
            weak var value: PM5BLEPeripheral?
            init(_ value: PM5BLEPeripheral) { self.value = value }
        }
        let driver = PM5BLEDriver(); driver.powerState = .poweredOn
        let central = PM5BLECentral(driver: driver, schedule: { _, _ in })
        var observed: [WeakPeripheral] = []
        var failure: String?
        central.onDisconnect = { if let reason = $0 { failure = reason } }
        for _ in 0..<200 {
            central.scan()
            let peripheral = PM5BLEPeripheral(name: "Proxmark5")
            observed.append(WeakPeripheral(peripheral))
            central.centralManager(driver, didDiscover: peripheral, advertisementData: [:], rssi: -20)
            central.connect(to: peripheral.identifier)
            central.disconnect()
        }
        central.scan()
        XCTAssertLessThanOrEqual(observed.filter { $0.value != nil }.count, 8)
        XCTAssertNotNil(failure)
        driver.powerState = .poweredOff; central.centralManagerDidUpdateState(driver)
        XCTAssertTrue(observed.allSatisfy { $0.value == nil })
    }

    func testDiscoveryListBoundsRepeatedAndUniqueAdvertisements() {
        let driver = PM5BLEDriver()
        driver.powerState = .poweredOn
        let central = PM5BLECentral(driver: driver)
        central.scan()
        let repeated = PM5BLEPeripheral(name: "Proxmark5")
        for _ in 0..<1000 {
            central.centralManager(driver, didDiscover: repeated, advertisementData: [:], rssi: -20)
        }
        XCTAssertEqual(central.devices.count, 1)
        final class WeakPeripheral {
            weak var value: PM5BLEPeripheral?
            init(_ value: PM5BLEPeripheral) { self.value = value }
        }
        var observed: [WeakPeripheral] = []
        for _ in 0..<1000 {
            let peripheral = PM5BLEPeripheral(name: "Proxmark5")
            observed.append(WeakPeripheral(peripheral))
            central.centralManager(driver, didDiscover: peripheral, advertisementData: [:], rssi: -60)
        }
        XCTAssertLessThanOrEqual(central.devices.count, 128)
        XCTAssertLessThanOrEqual(observed.filter { $0.value != nil }.count, 127)
        central.scan()
        XCTAssertTrue(observed.allSatisfy { $0.value == nil })
    }
}

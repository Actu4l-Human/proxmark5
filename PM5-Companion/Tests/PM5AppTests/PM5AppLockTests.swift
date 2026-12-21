import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

@MainActor
final class PM5AppLockTests: XCTestCase {
    private func isolatedDefaults() throws -> UserDefaults {
        let name = "PM5AppLockTests-" + UUID().uuidString
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    func testChangingProtectionRequiresSuccessfulOwnerAuthentication() async throws {
        let defaults = try isolatedDefaults()
        var allow = false
        let lock = PM5AppLock(defaults: defaults) { _, _ in allow }
        await lock.setEnabled(true)
        XCTAssertFalse(lock.isEnabled)
        XCTAssertNotNil(lock.message)
        allow = true
        await lock.setEnabled(true)
        XCTAssertTrue(lock.isEnabled)
        XCTAssertFalse(lock.isLocked)
        let relaunched = PM5AppLock(defaults: defaults) { _, _ in allow }
        XCTAssertTrue(relaunched.isLocked)
        allow = false
        await relaunched.unlock()
        XCTAssertTrue(relaunched.isLocked)
        allow = true
        await relaunched.unlock()
        XCTAssertFalse(relaunched.isLocked)
        allow = false
        await relaunched.setEnabled(false)
        XCTAssertTrue(relaunched.isEnabled)
        relaunched.lock()
        XCTAssertTrue(relaunched.isLocked)
        allow = true
        await relaunched.setEnabled(false)
        XCTAssertTrue(relaunched.isLocked, "Settings are inaccessible while locked")
        await relaunched.unlock()
        await relaunched.setEnabled(false)
        XCTAssertFalse(PM5AppLock(defaults: defaults).isLocked)
    }

    func testLateAuthenticationCannotUnlockAcrossBackgroundTransition() async throws {
        let defaults = try isolatedDefaults()
        let first = PM5AppLock(defaults: defaults) { _, _ in true }
        await first.setEnabled(true)
        var resume: CheckedContinuation<Bool, Never>?
        let displayed = expectation(description: "Owner authentication is in progress")
        let lock = PM5AppLock(defaults: defaults) { _, _ in
            await withCheckedContinuation { continuation in resume = continuation; displayed.fulfill() }
        }
        let attempt = Task { await lock.unlock() }
        await fulfillment(of: [displayed], timeout: 2)
        lock.lock()
        try XCTUnwrap(resume).resume(returning: true)
        await attempt.value
        XCTAssertTrue(lock.isLocked)
        XCTAssertFalse(lock.isAuthenticating)
    }
}

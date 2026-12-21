import XCTest

final class RecoveryUITests: XCTestCase {
    private func launch(_ fixture: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--pm5-ui-testing"]
        app.launchEnvironment["PM5_UI_FIXTURE"] = fixture
        app.launch()
        let startupError = app.alerts["PM5 Companion"]
        XCTAssertTrue(startupError.waitForExistence(timeout: 10))
        startupError.buttons["OK"].tap()
        return app
    }

    func testVaultFailureRequiresAcknowledgementBeforeRecovery() {
        let app = launch("damaged-vault")
        app.tabBars.buttons["Vault"].tap()
        XCTAssertTrue(app.staticTexts["vault.error"].waitForExistence(timeout: 10))
        app.buttons["vault.recover"].tap()
        let reset = app.buttons["vault.recovery.reset"]
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        XCTAssertFalse(reset.isEnabled)
        app.switches["vault.recovery.acknowledge"].coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(reset.waitForEnabled())
        reset.tap()
        XCTAssertTrue(app.staticTexts["Original preserved. The selected vault is now empty and ready for use."].waitForExistence(timeout: 10))
        app.buttons["Close"].tap()
        XCTAssertFalse(app.staticTexts["vault.error"].exists)
    }

    func testVaultFailureRemainsBlockedAfterBackgroundAndReactivation() {
        let app = launch("damaged-vault")
        app.tabBars.buttons["Vault"].tap()
        XCTAssertTrue(app.staticTexts["vault.error"].waitForExistence(timeout: 10))
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
        app.activate()
        XCTAssertTrue(app.staticTexts["vault.error"].waitForExistence(timeout: 10))
        app.buttons["vault.recover"].tap()
        let reset = app.buttons["vault.recovery.reset"]
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        XCTAssertFalse(reset.isEnabled)
    }

    func testJournalFailureRequiresPhysicalStopAndPresentsEvidenceExport() {
        let app = launch("damaged-journal")
        let recover = app.buttons["Recover damaged journal…"]
        if !recover.isHittable { app.swipeUp() }
        XCTAssertTrue(recover.waitForExistence(timeout: 10))
        recover.tap()
        let reset = app.buttons["Quarantine original and create recovery journal"]
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        XCTAssertFalse(reset.isEnabled)
        app.switches["I have stopped or powered off all affected PM5 devices"].coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(reset.waitForEnabled())
        // A successful recovery clears the error that hosts the trigger, but
        // the mounted sheet must survive to show the outcome text.
        reset.tap()
        let outcome = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Original preserved as")).firstMatch
        XCTAssertTrue(outcome.waitForExistence(timeout: 10), "Sheet must stay presented after successful journal recovery")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Journal recovery sheet after success"
        attachment.lifetime = .keepAlways
        add(attachment)
        app.buttons["Export original evidence"].tap()
        XCTAssertTrue(app.buttons["Save"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.textFields.containing(NSPredicate(format: "value CONTAINS %@", "pm5-recovery-evidence")).firstMatch.exists)
    }
}

private extension XCUIElement {
    func waitForEnabled() -> Bool {
        XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: self)], timeout: 5) == .completed
    }
}

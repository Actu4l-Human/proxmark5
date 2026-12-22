import XCTest

final class SessionStatusUITests: XCTestCase {
    private func launchSession(dropOnStop: Bool = false, largeText: Bool = false, bwm: Bool = false, locked: Bool = false,
                               otherCard: String? = nil) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--pm5-ui-testing"]
        app.launchEnvironment["PM5_UI_FIXTURE"] = "session"
        if dropOnStop { app.launchEnvironment["PM5_UI_DROP_ON_STOP"] = "1" }
        if bwm { app.launchEnvironment["PM5_UI_BWM"] = "1" }
        if locked { app.launchEnvironment["PM5_UI_LOCKED"] = "1" }
        if let otherCard { app.launchEnvironment["PM5_UI_OTHER_CARD"] = otherCard }
        if largeText { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()
        return app
    }

    private func contentViewport(_ app: XCUIApplication) -> CGRect {
        let top = max(app.otherElements["session.strip"].frame.maxY, app.navigationBars.firstMatch.frame.maxY) + 8
        let bottom = app.tabBars.firstMatch.frame.minY - 12
        XCTAssertGreaterThan(bottom, top + 30, "Status must leave a usable content viewport")
        return CGRect(x: 0, y: top, width: app.frame.width, height: bottom - top)
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<15 {
            let viewport = contentViewport(app)
            // Lazy List rows have no frame until they enter the rendered range.
            guard element.exists else { scrollContent(app); continue }
            let frame = element.frame
            if element.isHittable && frame.intersection(viewport).height >= min(30, frame.height) { return }
            scrollContent(app, down: frame.midY < viewport.midY)
        }
        screenshot(app, name: "Unreachable control")
        XCTFail("Control could not be revealed between the pinned controls and the tab bar: \(element)")
    }

    private func scrollContent(_ app: XCUIApplication, down: Bool = false) {
        // Overlap successive viewports so a small button cannot be skipped in both directions.
        let viewport = contentViewport(app)
        let travel = viewport.height * 0.3 * (down ? 1 : -1)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: viewport.midX, dy: viewport.midY - travel))
        let end = origin.withOffset(CGVector(dx: viewport.midX, dy: viewport.midY + travel))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.2)
    }

    private func tapContent(_ element: XCUIElement, in app: XCUIApplication) {
        reveal(element, in: app)
        let visible = element.frame.intersection(contentViewport(app))
        XCTAssertFalse(visible.isNull)
        // XCTest can mark a partially visible button hittable but tap its covered centre.
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: visible.midX, dy: visible.midY)).tap()
    }

    private func connect(_ app: XCUIApplication) {
        let find = app.buttons["Find PM5"]
        tapContent(find, in: app)
        let connect = app.buttons["Connect"]
        tapContent(connect, in: app)
        XCTAssertTrue(app.staticTexts["Ready for RF"].waitForExistence(timeout: 10))
    }

    private func startLF(_ app: XCUIApplication) {
        app.tabBars.buttons["Scan"].tap()
        let start = app.buttons["Watch for EM410x tags"]
        tapContent(start, in: app)
        XCTAssertTrue(app.buttons["session.stop"].waitForExistence(timeout: 5))
    }

    private func screenshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testAppLockHidesTheWorkspaceBeforeAnyAuthentication() {
        let app = launchSession(locked: true)
        XCTAssertTrue(app.buttons["privacy.unlock"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        XCTAssertFalse(app.buttons["Find PM5"].exists)
        XCTAssertFalse(app.staticTexts["Morning"].exists)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"),
                                             object: app.buttons["privacy.unlock"])
        wait(for: [ready], timeout: 5)
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        screenshot(app, name: "Protected workspace before device authentication")
    }

    func testScanShowsEachAdditionalCardFamilyWithItsIdentifierAndNote() {
        let cards = [
            ("ISO 14443-B", "01020304", "Used by some ID, bank and transit cards. Its ID may change each time it is read."),
            ("ST25TB or SRx", "D002030405060708", "Used by some transit tickets and toys."),
            ("FeliCa", "012E030405060708", "Used by transit and payment cards, mostly in Japan."),
            ("iCLASS or PicoPass", "09080706F9FF12E0", "Used by HID access cards.")
        ]
        for (name, id, note) in cards {
            let app = launchSession(otherCard: name)
            connect(app)
            app.tabBars.buttons["Scan"].tap()
            tapContent(app.buttons["Identify until a tag is found"], in: app)
            let result = app.staticTexts[name]
            XCTAssertTrue(result.waitForExistence(timeout: 5))
            reveal(result, in: app)
            XCTAssertTrue(app.staticTexts[id].exists)
            XCTAssertTrue(app.staticTexts[note].exists)
            app.terminate()
        }
    }

    func testInventoryRemainsStoppableOnAPushedScreenAndAcrossTabs() {
        let app = launchSession()
        connect(app)
        app.tabBars.buttons["Scan"].tap()
        tapContent(app.buttons["inventory.open"], in: app)
        let start = app.buttons["inventory.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        tapContent(start, in: app)
        let stop = app.buttons["session.stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        XCTAssertTrue(stop.isHittable)
        screenshot(app, name: "Field inventory with persistent Stop")
        app.tabBars.buttons["Vault"].tap()
        stop.tap()
        XCTAssertTrue(app.staticTexts["Ready for RF"].waitForExistence(timeout: 10))
    }

    func testAntennaSweepSupportsBaselineComparisonOnTheSameConnection() {
        let app = launchSession()
        connect(app)
        tapContent(app.buttons["tuning.open"], in: app)
        let measure = app.buttons["tuning.sweep"]
        XCTAssertTrue(measure.waitForExistence(timeout: 5))
        tapContent(measure, in: app)
        let baseline = app.buttons["tuning.baseline"]
        XCTAssertTrue(baseline.waitForExistence(timeout: 5))
        tapContent(baseline, in: app)
        XCTAssertTrue(app.buttons["Clear sweep baseline"].waitForExistence(timeout: 5))
        tapContent(measure, in: app)
        XCTAssertTrue(app.staticTexts["Solid line: latest sweep. Dashed line: baseline."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        screenshot(app, name: "Antenna sweep with a saved baseline")
    }

    func testLiveTuningUsesPersistentStopAndReleasesTheSession() {
        let app = launchSession()
        connect(app)
        tapContent(app.buttons["tuning.open"], in: app)
        let start = app.buttons["tuning.live.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        tapContent(start, in: app)
        let stop = app.buttons["session.stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        XCTAssertTrue(stop.isHittable)
        screenshot(app, name: "Live tuning with persistent Stop")
        stop.tap()
        XCTAssertTrue(app.staticTexts["Ready for RF"].waitForExistence(timeout: 10))
        XCTAssertTrue(start.isEnabled)
    }

    func testDashboardRefreshReadsTheConnectedModule() {
        let app = launchSession(bwm: true)
        connect(app)
        screenshot(app, name: "Connected device tools")
        tapContent(app.buttons["dashboard.open"], in: app)
        let refresh = app.buttons["dashboard.refresh"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 5))
        tapContent(refresh, in: app)
        let version = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "V10")).firstMatch
        XCTAssertTrue(version.waitForExistence(timeout: 5))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        screenshot(app, name: "Device health and component versions")
    }

    func testVaultInspectorAndProtectionAreReachableOffline() {
        let app = launchSession()
        app.tabBars.buttons["Vault"].tap()
        let inspect = app.buttons.matching(identifier: "vault.inspect").firstMatch
        XCTAssertTrue(inspect.waitForExistence(timeout: 5))
        tapContent(inspect, in: app)
        XCTAssertTrue(app.descendants(matching: .any)["memory.inspect.compare"].waitForExistence(timeout: 5))
        screenshot(app, name: "Offline memory inspection")
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.isHittable)
        XCTAssertFalse(app.otherElements["session.strip"].frame.intersects(back.frame))
        back.tap()
        XCTAssertTrue(app.navigationBars["Vault"].waitForExistence(timeout: 5))
        let protection = app.switches["privacy.enabled"].firstMatch
        reveal(protection, in: app)
        XCTAssertTrue(protection.isEnabled)
        XCTAssertEqual(protection.value as? String, "0")
    }

    func testDisconnectedStatusRemainsVisibleAcrossAllTabs() {
        let app = launchSession()
        for tab in ["Device", "Scan", "Memory", "Advanced", "Vault"] {
            app.tabBars.buttons[tab].tap()
            let connection = app.staticTexts["session.connection"]
            XCTAssertTrue(connection.waitForExistence(timeout: 5))
            XCTAssertEqual(connection.label, "Bluetooth · Disconnected")
            scrollContent(app)
            XCTAssertTrue(connection.isHittable, "Status must stay visible while scrolling \(tab)")
            XCTAssertFalse(app.buttons["session.stop"].exists)
        }
    }

    func testOSUpdateAllowsSelectionButNotWritesBeforeConnection() {
        let app = launchSession()
        let choose = app.buttons["osflash.choose"]
        reveal(choose, in: app)
        XCTAssertTrue(choose.isEnabled)
        let start = app.buttons["osflash.start"]
        XCTAssertTrue(start.exists)
        XCTAssertFalse(start.isEnabled)
        XCTAssertFalse(app.buttons["osflash.retry"].exists)
        XCTAssertTrue(app.staticTexts["osflash.message"].label.contains("./update.py export-os"))
        screenshot(app, name: "PM5 OS update before connection")
    }

    func testBWMSettingsCardReadsAutoOff() {
        let app = launchSession(bwm: true)
        connect(app)
        tapContent(app.buttons["bwm.read"], in: app)
        let idle = app.staticTexts["bwm.autooff.idle"]
        XCTAssertTrue(idle.waitForExistence(timeout: 5))
        XCTAssertEqual(idle.label, "Idle power-off: 5 min")
    }

    func testManualEmulationRequiresConsentToReplaceMemoryAndCanBeStopped() {
        let app = launchSession()
        connect(app)
        app.tabBars.buttons["Advanced"].tap()
        let start = app.buttons["emulation.manual"]
        reveal(start, in: app)
        XCTAssertFalse(start.isEnabled)
        let consent = app.switches["emulation.authorized"].firstMatch
        reveal(consent, in: app)
        consent.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(start.isEnabled)
        tapContent(start, in: app)
        let confirm = app.buttons["Clear memory and start"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        screenshot(app, name: "Manual emulation memory warning")
        // A popover presents a dismiss region instead of a Cancel button.
        let dismiss = app.otherElements["PopoverDismissRegion"]
        if dismiss.exists {
            dismiss.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.15)).tap()
        } else {
            app.buttons["Cancel"].tap()
        }
        XCTAssertFalse(confirm.exists)
        XCTAssertFalse(app.buttons["session.stop"].exists)
        tapContent(start, in: app)
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let stop = app.buttons["session.stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        stop.tap()
        XCTAssertTrue(app.staticTexts["Ready for RF"].waitForExistence(timeout: 5))
    }

    func testLocalAndSharedDiagnosticsDiscloseRedaction() {
        let app = launchSession()
        let caption = app.staticTexts["diagnostics.privacy"]
        reveal(caption, in: app)
        XCTAssertTrue(caption.label.localizedCaseInsensitiveContains("local"))
        XCTAssertTrue(caption.label.localizedCaseInsensitiveContains("shared"))
        XCTAssertTrue(caption.label.localizedCaseInsensitiveContains("redact"))
        screenshot(app, name: "Local and shared diagnostics")
    }

    func testStopWorksAfterScrollingEveryTab() {
        let app = launchSession()
        // The persistent shortcut must take the user to the real connection screen.
        app.tabBars.buttons["Memory"].tap()
        app.buttons["session.device"].tap()
        XCTAssertTrue(app.tabBars.buttons["Device"].isSelected)
        connect(app)
        for tab in ["Device", "Scan", "Memory", "Advanced", "Vault"] {
            startLF(app)
            app.tabBars.buttons[tab].tap()
            scrollContent(app)
            let stop = app.buttons["session.stop"]
            XCTAssertTrue(stop.isHittable, "STOP must stay visible in \(tab)")
            XCTAssertTrue(stop.isEnabled)
            XCTAssertGreaterThanOrEqual(stop.frame.height, 44)
            screenshot(app, name: "Active RF in \(tab)")
            stop.tap()
            XCTAssertTrue(app.staticTexts["Ready for RF"].waitForExistence(timeout: 10))
            XCTAssertFalse(stop.exists)
        }
    }

    func testUnconfirmedShutdownPersistsAcrossTabs() {
        let app = launchSession(dropOnStop: true)
        connect(app)
        startLF(app)
        app.buttons["session.stop"].tap()
        XCTAssertTrue(app.staticTexts["RF shutdown unconfirmed"].waitForExistence(timeout: 10))
        for tab in ["Device", "Scan", "Memory", "Advanced", "Vault"] {
            app.tabBars.buttons[tab].tap()
            let status = app.staticTexts["session.status"]
            XCTAssertEqual(status.label, "RF shutdown unconfirmed")
            XCTAssertTrue(status.isHittable)
            XCTAssertEqual(app.staticTexts["session.connection"].label, "Bluetooth · Disconnected")
            XCTAssertFalse(app.buttons["session.stop"].exists)
        }
        screenshot(app, name: "Unconfirmed shutdown in Vault")
        app.buttons["session.device"].tap()
        XCTAssertTrue(app.tabBars.buttons["Device"].isSelected)
    }

    func testStopRemainsReachableWithLargestAccessibilityText() {
        let app = launchSession(largeText: true)
        connect(app)
        startLF(app)
        app.tabBars.buttons["Vault"].tap()
        let stop = app.buttons["session.stop"]
        XCTAssertTrue(stop.isHittable)
        XCTAssertGreaterThanOrEqual(stop.frame.height, 44)
        scrollContent(app)
        screenshot(app, name: "RF controls with largest accessibility text")
        stop.tap()
        XCTAssertTrue(app.staticTexts["Ready for RF"].waitForExistence(timeout: 10))
    }

    func testRecoveryRemainsReachableWithLargestAccessibilityText() throws {
        let app = launchSession(dropOnStop: true, largeText: true)
        connect(app)
        startLF(app)
        app.tabBars.buttons["Memory"].tap()
        app.buttons["session.stop"].tap()
        XCTAssertTrue(app.staticTexts["RF shutdown unconfirmed"].waitForExistence(timeout: 10))
        let device = app.buttons["session.device"]
        XCTAssertTrue(device.isHittable)
        scrollContent(app)
        screenshot(app, name: "RF recovery with largest accessibility text")
        // VoiceOver still exposes the full warning when the visible text is truncated.
        let strip = app.otherElements["session.strip"].frame
        let warning = app.staticTexts["session.status"]
        XCTAssertTrue(warning.isHittable)
        XCTAssertTrue(strip.contains(warning.frame))
        try app.performAccessibilityAudit(for: .textClipped) { issue in
            guard let element = issue.element else { return false }
            return !strip.intersects(element.frame)
        }
        device.tap()
        XCTAssertTrue(app.tabBars.buttons["Device"].isSelected)
    }
}

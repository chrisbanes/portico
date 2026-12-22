import AppKit
import XCTest

/// Only what needs a real window server: activation, scenes, keyboard, focus
/// and native dialogs. State matrices are in PorticoTests and the Go tests.
final class PorticoUITests: XCTestCase {
    func testNativeLaunchWindowAndMenuRouting() {
        var app = launch(scenario: "first-run")
        XCTAssertTrue(app.descendants(matching: .any)["management-overview"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.descendants(matching: .any)["overview-first-portal-guidance"].exists)
        XCTAssertFalse(app.buttons["overview-add-portal"].isEnabled)
        app.buttons["overview-logging-enabled"].click()
        XCTAssertTrue(app.staticTexts["Connect Your Tailnet"].waitForExistence(timeout: 3), app.debugDescription)
        XCTAssertTrue(app.buttons["overview-add-portal"].isEnabled)

        app = launch(scenario: "service-unavailable")
        XCTAssertFalse(app.descendants(matching: .any)["management-overview"].waitForExistence(timeout: 2))
        openMenuBarExtra(app)
        let attention = app.buttons["compact-attention"]
        XCTAssertTrue(attention.waitForExistence(timeout: 5), app.debugDescription)
        attention.click()
        let serviceState = app.staticTexts["overview-service-state"]
        XCTAssertTrue(waitForValue("Service unavailable", element: serviceState, timeout: 3), app.debugDescription)
        app.buttons["overview-retry-service"].click()
        XCTAssertTrue(app.buttons["overview-retry-service"].waitForNonExistence(timeout: 3), app.debugDescription)

        app = launch(scenario: "online")
        openMenuBarExtra(app)
        app.buttons["open-portico"].click()
        let overview = app.descendants(matching: .any)["management-overview"]
        XCTAssertTrue(overview.waitForExistence(timeout: 3), app.debugDescription)
        assertOneFocusedManagementWindow(app)
        app.descendants(matching: .any)["management-sidebar-settings"].click()
        XCTAssertTrue(app.staticTexts["settings-heading"].waitForExistence(timeout: 3))
        app.descendants(matching: .any)["management-sidebar-overview"].click()
        XCTAssertTrue(app.buttons["overview-add-portal"].waitForExistence(timeout: 3))

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(overview.waitForNonExistence(timeout: 3), app.debugDescription)
        openMenuBarExtra(app)
        let settings = app.buttons["settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3), app.debugDescription)
        settings.click()
        XCTAssertTrue(app.staticTexts["settings-heading"].waitForExistence(timeout: 3))
        assertOneFocusedManagementWindow(app)
        app.typeKey("d", modifierFlags: [.command, .shift])
        XCTAssertTrue(app.staticTexts["diagnostics-heading"].waitForExistence(timeout: 3))
        // Diagnostics has the focus now, so the shortcut has something to change.
        XCTAssertTrue(waitForManagementFocus(false, app), focusSummary(app))
        app.typeKey("o", modifierFlags: [.command, .shift])
        assertOneFocusedManagementWindow(app)
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 5))
    }

    func testNativeCreationSheetKeyboardAndDraftLifecycle() {
        let app = launch(scenario: "creation")
        app.typeKey("o", modifierFlags: [.command, .shift])
        let emptyStateAdd = app.buttons["overview-empty-add-portal"]
        XCTAssertTrue(emptyStateAdd.waitForExistence(timeout: 3), app.debugDescription)
        emptyStateAdd.click()
        let sheet = app.descendants(matching: .any)["add-portal-sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        app.buttons["add-portal-cancel"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 3))

        app.buttons["overview-add-portal"].click()
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        app.buttons["refresh-local-apps"].click()
        let candidate = app.buttons["local-app-9342"]
        XCTAssertTrue(candidate.waitForExistence(timeout: 3), app.debugDescription)
        candidate.click()
        let portalName = app.textFields["portal-name-field"]
        let localPort = app.textFields["local-app-port-field"]
        XCTAssertTrue(waitForValue("detected-portal", element: portalName, timeout: 3))
        XCTAssertTrue(waitForValue("9342", element: localPort, timeout: 3))

        replaceText(in: portalName, with: "Invalid Name")
        portalName.typeKey(.return, modifierFlags: [])
        XCTAssertEqual(portalName.value(forKey: "hasKeyboardFocus") as? Bool, true)
        replaceText(in: localPort, with: "0")
        // A valid name moves on, so staying put above was the validator's choice.
        replaceText(in: portalName, with: "manual-portal")
        portalName.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(wait(NSPredicate(format: "hasKeyboardFocus == true"), localPort, 3), app.debugDescription)
        let error = app.descendants(matching: .any)["add-portal-error"]
        XCTAssertFalse(error.exists)
        localPort.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(error.waitForExistence(timeout: 3), app.debugDescription)
        XCTAssertEqual(localPort.value(forKey: "hasKeyboardFocus") as? Bool, true)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 3))

        app.buttons["overview-add-portal"].click()
        app.buttons["add-portal-next"].click()
        XCTAssertTrue(waitForValue("", element: portalName, timeout: 3))
        XCTAssertEqual(localPort.value as? String, "")
        app.buttons["add-portal-back"].click()
        // Escape discarded the candidates with the rest of the draft.
        app.buttons["refresh-local-apps"].click()
        XCTAssertTrue(candidate.waitForExistence(timeout: 3))
        candidate.click()
        replaceText(in: portalName, with: "manual-portal")
        replaceText(in: localPort, with: "4321")
        app.buttons["add-portal"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 3))
        XCTAssertTrue(waitForValue("manual-portal", element: app.staticTexts["selected-portal-name"], timeout: 3))
    }

    func testNativePortalActionsAndOneTimeFocus() {
        var app = launch(scenario: "management")
        app.typeKey("o", modifierFlags: [.command, .shift])
        let first = app.buttons["management-sidebar-portal-first-portal"]
        XCTAssertTrue(first.waitForExistence(timeout: 3), app.debugDescription)
        first.click()
        let desiredState = app.staticTexts["selected-desired-state"]
        XCTAssertTrue(waitForValue("Enabled", element: desiredState, timeout: 3))
        app.buttons["selected-start-stop"].click()
        XCTAssertTrue(waitForValue("Stopped", element: desiredState, timeout: 3))
        XCTAssertTrue(focused(app, "selected-start-stop").waitForExistence(timeout: 3), app.debugDescription)
        app.typeKey(.space, modifierFlags: [])
        XCTAssertTrue(waitForValue("Enabled", element: desiredState, timeout: 3))

        let port = app.textFields["selected-edit-local-app-port"]
        replaceText(in: port, with: "8081")
        app.buttons["selected-update-destination"].click()
        let selectedName = app.staticTexts["selected-portal-name"]
        app.buttons["management-sidebar-portal-second-portal"].click()
        XCTAssertTrue(waitForValue("second-portal", element: selectedName, timeout: 3))
        XCTAssertTrue(waitForValue("8080", element: port, timeout: 3), app.debugDescription)

        // Selecting again rebuilds the field from the snapshot, not from what was typed.
        first.click()
        XCTAssertTrue(waitForValue("first-portal", element: selectedName, timeout: 3))
        XCTAssertTrue(waitForValue("8081", element: port, timeout: 3), app.debugDescription)
        app.buttons["selected-start-stop"].click()
        XCTAssertTrue(waitForValue("Stopped", element: desiredState, timeout: 3))
        openMenuBarExtra(app)
        let start = app.buttons["compact-start"]
        XCTAssertTrue(start.waitForExistence(timeout: 3), app.debugDescription)
        let row = app.descendants(matching: .any)["compact-portal-first-portal"]
        XCTAssertLessThan(abs(start.frame.midY - row.frame.midY), 8)
        XCTAssertTrue(start.isHittable)
        start.click()
        XCTAssertTrue(waitForValue("Enabled", element: desiredState, timeout: 3), app.debugDescription)

        app = launch(scenario: "creation")
        app.typeKey("o", modifierFlags: [.command, .shift])
        XCTAssertTrue(app.buttons["overview-add-portal"].waitForExistence(timeout: 3))
        app.buttons["overview-add-portal"].click()
        app.buttons["add-portal-next"].click()
        replaceText(in: app.textFields["portal-name-field"], with: "new-portal")
        replaceText(in: app.textFields["local-app-port-field"], with: "4321")
        app.buttons["add-portal"].click()
        let authenticate = focused(app, "selected-authenticate")
        XCTAssertTrue(authenticate.waitForExistence(timeout: 3), app.debugDescription)
        XCTAssertTrue(app.buttons["selected-authenticate"].isHittable, app.debugDescription)
        app.descendants(matching: .any)["management-sidebar-overview"].click()
        app.buttons["management-sidebar-portal-new-portal"].click()
        XCTAssertTrue(app.buttons["selected-authenticate"].waitForExistence(timeout: 3))
        XCTAssertFalse(authenticate.waitForExistence(timeout: 1), app.debugDescription)
    }

    func testNativeDestructiveConfirmationAndRecoveryFocus() {
        var app = launch(scenario: "online")
        app.typeKey("o", modifierFlags: [.command, .shift])
        let portal = app.buttons["management-sidebar-portal-portal-one"]
        XCTAssertTrue(portal.waitForExistence(timeout: 3), app.debugDescription)
        portal.click()
        app.buttons["selected-remove-portal"].click()
        let heading = app.staticTexts["remove-confirmation-heading"]
        XCTAssertTrue(heading.waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["remove-warning"].exists)
        XCTAssertTrue(app.links["How to remove a Tailscale device"].exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(heading.waitForNonExistence(timeout: 3))
        XCTAssertTrue(focused(app, "selected-remove-portal").waitForExistence(timeout: 3), app.debugDescription)
        app.typeKey(.space, modifierFlags: [])
        XCTAssertTrue(heading.waitForExistence(timeout: 3))
        app.typeKey(.return, modifierFlags: [])
        let removalComplete = app.descendants(matching: .any)["removal-complete"]
        XCTAssertTrue(removalComplete.waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["removal-complete-dismiss"].click()
        XCTAssertTrue(removalComplete.waitForNonExistence(timeout: 3), app.debugDescription)

        app = launch(scenario: "reset-eligible")
        app.typeKey("o", modifierFlags: [.command, .shift])
        let reset = app.buttons["overview-reset-tailnet"]
        XCTAssertTrue(reset.waitForExistence(timeout: 3), app.debugDescription)
        reset.click()
        let confirm = app.buttons["overview-confirm-reset-tailnet"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 3))
        XCTAssertTrue(reset.exists)
        reset.click()
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        confirm.click()
        XCTAssertTrue(reset.waitForNonExistence(timeout: 3), app.debugDescription)
    }

    func testNativeSettingsAccessibilityAndVariantIdentity() {
        let app = launch(scenario: "online")
        openMenuBarExtra(app)
        XCTAssertEqual(app.buttons["open-portico"].label, "Open Portico Dev")
        XCTAssertEqual(app.buttons["quit"].label, "Quit Portico Dev")
        app.typeKey(",", modifierFlags: .command)
        // XCUITest cannot see accessibility focus, only that its target is there.
        XCTAssertTrue(waitForText("Portico Dev Settings", element: app.staticTexts["settings-heading"], timeout: 3))
        assertOneFocusedManagementWindow(app)
        XCTAssertTrue(app.radioButtons["Allow operational-support logging"].exists)
        for identifier in [
            "launch-at-login-status", "enable-launch-at-login", "disable-launch-at-login",
            "retry-launch-at-login", "launch-at-login-error", "launch-at-login-unavailable",
        ] {
            XCTAssertFalse(app.descendants(matching: .any)[identifier].exists, identifier)
        }
    }

    private func launch(scenario: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.terminate()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 5))
        app.launchArguments = ["--ui-testing"]
        app.launchEnvironment = [
            "PORTICO_UI_TEST_SCENARIO": scenario,
            "PORTICO_UI_TEST_ROOT": "/private/tmp/PorticoUITests-\(UUID().uuidString)",
        ]
        app.launch()
        return app
    }

    private func openMenuBarExtra(_ app: XCUIApplication) {
        let item = app.statusItems.firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.click()
    }

    private func assertOneFocusedManagementWindow(_ app: XCUIApplication, line: UInt = #line) {
        let windows = app.windows.matching(NSPredicate(format: "identifier == %@", "management"))
        XCTAssertTrue(waitForManagementFocus(true, app), focusSummary(app), line: line)
        XCTAssertEqual(windows.count, 1, focusSummary(app), line: line)
    }

    /// One line, because the CI log keeps only the first line of a failure.
    private func focusSummary(_ app: XCUIApplication) -> String {
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true"))
        func names(_ query: XCUIElementQuery) -> String {
            query.allElementsBoundByIndex.map { "\($0.elementType.rawValue):\($0.identifier)" }.joined(separator: ", ")
        }
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"
        return "app state \(app.state.rawValue), frontmost \(frontmost), windows [\(names(app.windows))], focused [\(names(focused))]"
    }

    /// Whether the keyboard focus is on the window or on something in it, which is
    /// only so while it is key. A reopened window gives it to the sidebar list.
    /// Cells do not count: AppKit calls all cells of an enabled list focused.
    private func waitForManagementFocus(_ expected: Bool, _ app: XCUIApplication) -> Bool {
        let windows = app.windows.matching(NSPredicate(format: "identifier == %@", "management"))
        let focus = NSPredicate(
            format: "hasKeyboardFocus == true AND elementType != %lu", XCUIElement.ElementType.cell.rawValue
        )
        return wait(NSPredicate { _, _ in
            expected == (windows.matching(focus).firstMatch.exists
                || windows.descendants(matching: .any).matching(focus).firstMatch.exists)
        }, app, 3)
    }

    private func focused(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.buttons.matching(
            NSPredicate(format: "identifier == %@ AND hasKeyboardFocus == true", identifier)
        ).firstMatch
    }

    private func replaceText(in field: XCUIElement, with text: String) {
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(text)
    }

    private func waitForValue(_ value: String, element: XCUIElement, timeout: TimeInterval) -> Bool {
        wait(NSPredicate(format: "value == %@", value), element, timeout)
    }

    private func waitForText(_ text: String, element: XCUIElement, timeout: TimeInterval) -> Bool {
        wait(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text), element, timeout)
    }

    private func wait(_ predicate: NSPredicate, _ element: XCUIElement, _ timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}

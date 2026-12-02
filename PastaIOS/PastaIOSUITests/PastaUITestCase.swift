import XCTest

/// Shared launch helpers for the PastaIOS end-to-end suite.
///
/// Every launch passes `-uiTesting` plus `PASTA_UI_TEST_RESET=1`, so the app
/// starts from an empty database and cleared UserDefaults. Tests opt in to the
/// other hooks (`skipOnboarding`, `pasteboard`) per launch. The hooks are
/// documented in `PastaIOS/TESTING.md` and implemented in
/// `PastaIOS/PastaIOS/Services/UITestConfiguration.swift`.
class PastaUITestCase: XCTestCase {
    /// How long the root UI may take to appear after launch. Generous because a
    /// cold simulator on a CI runner is slow; a crash fails much sooner.
    static let launchTimeout: TimeInterval = 15
    static let uiTimeout: TimeInterval = 8

    var app: XCUIApplication!

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        app = XCUIApplication()
    }

    override func tearDownWithError() throws {
        if let app, app.state != .notRunning {
            app.terminate()
        }
        app = nil
        try super.tearDownWithError()
    }

    // MARK: - Launching

    /// Launches the app with the UI-test hooks applied.
    /// - Parameters:
    ///   - skipOnboarding: land directly on the main tab UI (default) or on
    ///     the first-run onboarding screen.
    ///   - pasteboard: string the app writes to `UIPasteboard.general` before
    ///     its activation-time clipboard capture runs.
    ///   - resetState: erase storage (default), or preserve it for relaunch assertions.
    @discardableResult
    func launchApp(skipOnboarding: Bool = true, pasteboard: String? = nil, resetState: Bool = true) -> XCUIApplication {
        app.launchArguments = ["-uiTesting"]
        app.launchEnvironment["PASTA_UI_TEST_RESET"] = resetState ? "1" : "0"
        app.launchEnvironment["PASTA_UI_TEST_SKIP_ONBOARDING"] = skipOnboarding ? "1" : "0"
        app.launchEnvironment["PASTA_UI_TEST_PASTEBOARD"] = pasteboard
        app.launch()
        return app
    }

    // MARK: - Queries

    /// Any element carrying the given accessibility identifier, regardless of
    /// the element type SwiftUI chose for it on this OS version.
    func element(_ identifier: String) -> XCUIElement {
        let buttons = app.buttons.matching(identifier: identifier)
        if buttons.count > 0 { return buttons.firstMatch }
        return app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    func tabButton(_ title: String) -> XCUIElement {
        let tab = app.tabBars.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch
        if tab.exists { return tab }

        // iPhone Duo exposes the same system destinations in a vertical toolbar.
        return app.toolbars.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    private var historyDestination: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", "History")).firstMatch
    }

    var mainDestinationVisible: Bool { historyDestination.exists }

    func waitForMainDestination(timeout: TimeInterval) -> Bool {
        historyDestination.waitForExistence(timeout: timeout)
    }

    func reactivateAfterBackgrounding(file: StaticString = #filePath, line: UInt = #line) {
        var systemSettings: XCUIApplication?
        if app.tabBars.firstMatch.exists {
            XCUIDevice.shared.press(.home)
        } else {
            // The outer display uses the edge gesture for Home.
            let window = app.windows.firstMatch
            let bottom = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.999))
            let center = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            bottom.press(forDuration: 0.03, thenDragTo: center)
        }
        if !waitForBackground(timeout: 2), app.state == .runningForeground {
            let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
            settings.activate()
            systemSettings = settings
        }
        defer { systemSettings?.terminate() }
        let didBackground = waitForBackground(timeout: Self.uiTimeout)
        XCTAssertTrue(didBackground, "Pasta did not move to the background (state: \(app.state.rawValue))",
                      file: file, line: line)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: Self.uiTimeout),
                      "Pasta did not return to the foreground", file: file, line: line)
    }

    private func waitForBackground(timeout: TimeInterval) -> Bool {
        let background = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in
                let state = (object as? XCUIApplication)?.state
                return state == .runningBackground || state == .runningBackgroundSuspended
            },
            object: app
        )
        return XCTWaiter().wait(for: [background], timeout: timeout) == .completed
    }

    // MARK: - Assertions

    /// Waits for the main tab UI to appear and asserts the process is still in
    /// the foreground. Fails fast with the app's state if it terminated.
    func waitForMainUI(file: StaticString = #filePath, line: UInt = #line) {
        let appeared = waitForMainDestination(timeout: Self.launchTimeout)
        XCTAssertTrue(
            appeared,
            "History destination did not appear within \(Self.launchTimeout)s (app state: \(app.state.rawValue))",
            file: file,
            line: line
        )
        XCTAssertEqual(
            app.state,
            .runningForeground,
            "App is not running in the foreground after launch (state: \(app.state.rawValue))",
            file: file,
            line: line
        )
    }

    /// Selects a tab and waits for the element that proves it rendered.
    func openTab(_ title: String, expecting identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = tabButton(title)
        XCTAssertTrue(button.waitForExistence(timeout: Self.uiTimeout), "Tab '\(title)' not found", file: file, line: line)
        // Re-selecting the current iOS tab starts its scroll-to-top interaction.
        // Opening an already selected tab should only verify its content.
        if !button.isSelected { button.tap() }
        XCTAssertTrue(
            element(identifier).waitForExistence(timeout: Self.uiTimeout),
            "Tab '\(title)' did not show '\(identifier)'",
            file: file,
            line: line
        )
        XCTAssertTrue(button.isSelected, "Tab '\(title)' is not selected after tapping it", file: file, line: line)
    }

    /// Polls until the element disappears (or the timeout elapses).
    func waitForDisappearance(of element: XCUIElement, timeout: TimeInterval = uiTimeout) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }
}

import XCTest

final class LiveSyncReliabilityUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testReaderCanScrollUpAndBackgroundTerminalsShowInStatusPanel() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "--uitesting-seed-workspace"]
        app.launch()

        let row = app.buttons["sessionRow_task-rpc-refactor"]
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.tap()

        // Scrolling up leaves the newest row and offers a way back down.
        let jump = app.buttons["chatJumpToLatest"]
        XCTAssertFalse(jump.exists, "parked at the bottom there is nothing to jump to")
        let transcript = app.scrollViews.firstMatch
        transcript.swipeDown()
        transcript.swipeDown()
        XCTAssertTrue(jump.waitForExistence(timeout: 3), "scrolling up must show the jump-to-latest button")
        shot("scrolled-up-with-jump-button")
        jump.tap()
        XCTAssertTrue(waitForNonExistence(jump, timeout: 3), "jumping to the latest row hides the button")

        // Background terminals count toward the composer badge and list under Terminals.
        let badge = app.buttons["composerBackgroundWorksButton"]
        XCTAssertTrue(badge.waitForExistence(timeout: 4))
        XCTAssertTrue(badge.label.hasSuffix("4"), "three subagents plus one terminal, got \(badge.label)")
        badge.tap()
        let terminal = app.buttons["statusTerminalRow_work-dev-server"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 4), "running background terminal must be listed")
        XCTAssertTrue(app.staticTexts["Terminals"].exists)
        XCTAssertTrue(app.buttons["statusTerminalStop_work-dev-server"].exists)
        shot("status-panel-terminals")
        terminal.tap()
        XCTAssertTrue(app.otherElements["backgroundTerminalOutput"].waitForExistence(timeout: 4)
            || app.scrollViews["backgroundTerminalOutput"].waitForExistence(timeout: 1), "tapping a terminal opens its output")
        shot("terminal-output-sheet")
    }

    private func waitForNonExistence(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

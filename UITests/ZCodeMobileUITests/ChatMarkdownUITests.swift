import XCTest

final class ChatMarkdownUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testTablesHeadingsListsAndMathRender() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "--uitesting-seed-workspace"]
        app.launch()

        let row = app.buttons["sessionRow_task-gateway-epoll"]
        if !row.waitForExistence(timeout: 8) {
            app.swipeUp()
        }
        XCTAssertTrue(row.waitForExistence(timeout: 4))
        row.tap()

        let table = app.descendants(matching: .any)["chatMarkdownTable"]
        XCTAssertTrue(table.waitForExistence(timeout: 6), "GFM table must render as a table")
        XCTAssertTrue(app.textViews.containing(NSPredicate(format: "value CONTAINS %@", "NEON + PMULL fold")).firstMatch.exists
            || app.staticTexts["NEON + PMULL fold"].exists, "table cells hold the row text")
        XCTAssertFalse(app.textViews.containing(NSPredicate(format: "value CONTAINS %@", "|---|")).firstMatch.exists,
                       "the delimiter row must not show as text")
        XCTAssertGreaterThanOrEqual(app.descendants(matching: .any).matching(identifier: "chatMarkdownHeading").count, 2)
        shot("markdown-table-and-headings")

        app.scrollViews.firstMatch.swipeUp()
        let math = app.descendants(matching: .any)["chatMarkdownMath"]
        XCTAssertTrue(math.waitForExistence(timeout: 4), "display math renders as its own block")
        XCTAssertTrue(math.label.contains("∑"), "math is typeset with symbols, got \(math.label)")
        XCTAssertTrue(app.descendants(matching: .any)["chatMarkdownRule"].exists)
        shot("markdown-lists-and-math")
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

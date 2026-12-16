// DemoTests.swift — a person with no computer to pair can still use the app: opens the demo computer from the empty Machines tab, then answers the waiting agent.
//
// App Review gets no Mac that runs meshd, so this path is what review sees (guideline 2.1).
// It runs in the smoke gate because a demo that stopped opening would only be found there.
import XCTest

final class DemoTests: XCTestCase {
    func testDemoComputerOpensAndAnswers() {
        let app = XCUIApplication()
        app.launchArguments += ["-mesh.requireBiometrics.v1", "<false/>"]
        addUIInterruptionMonitor(withDescription: "notification permission") { alert in
            let allow = alert.buttons["Allow"]
            if allow.exists { allow.tap(); return true }
            return false
        }
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        app.tabBars.buttons["Machines"].tap()
        let start = app.buttons["Try the demo computer"].firstMatch
        if start.waitForExistence(timeout: 5) { start.tap() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow"].firstMatch
        if allow.waitForExistence(timeout: 5) { allow.tap() }

        let row = app.staticTexts["demo-mac"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "the demo computer never appeared")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Claude needs your permission' OR label CONTAINS 'checkout'")).firstMatch
            .waitForExistence(timeout: 15), "the demo's waiting agent is not on the Machines tab")
        shoot(app, "demo-machines")

        app.tabBars.buttons["Terminal"].tap()
        let session = app.staticTexts["Fix the checkout total"].firstMatch
        XCTAssertTrue(session.waitForExistence(timeout: 10), "no sample session on the Terminal tab")
        shoot(app, "demo-terminal")
        session.tap(); sleep(4)
        shoot(app, "demo-session")
        // Answering is the product: the tap must reach the demo and its result come back.
        let go = app.buttons["Continue"].firstMatch
        XCTAssertTrue(go.waitForExistence(timeout: 10), "the waiting question offers no Continue")
        go.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '42 tests pass'")).firstMatch
            .waitForExistence(timeout: 20), "answering the demo's question changed nothing")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        app.tabBars.buttons["Machines"].tap(); sleep(1)
        app.staticTexts["sample data on this iPhone"].firstMatch.tap(); sleep(3)
        shoot(app, "demo-machine")
        XCTAssertEqual(app.state, .runningForeground)

        // Leave the simulator as it was found: the other tests expect nothing paired.
        addTeardownBlock { XCUIDevice.shared.press(.home) }
    }

    private func shoot(_ app: XCUIApplication, _ name: String) {
        let att = XCTAttachment(screenshot: app.screenshot())
        att.name = "iphone-\(name).png"
        att.lifetime = .keepAlways
        add(att)
    }
}

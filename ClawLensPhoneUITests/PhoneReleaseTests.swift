import XCTest

@MainActor
final class PhoneReleaseTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func screenshot(_ app: XCUIApplication, _ name: String) {
        settle(app.windows.firstMatch)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "ClawLens-" + name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // During transitions the entire accessibility window can briefly have
    // infinite coordinates. Asking XCTest for a hit point then fails the test.
    private func settle(_ element: XCUIElement) {
        let deadline = Date().addingTimeInterval(15)
        var previous = CGRect.null
        var stableSince = Date()
        while Date() < deadline {
            let frame = element.frame
            if frame != previous || frame.isEmpty || !frame.minX.isFinite || !frame.minY.isFinite {
                previous = frame
                stableSince = Date()
            } else if Date().timeIntervalSince(stableSince) >= 0.6 {
                return
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTFail("Missing stable bounds for \(element)")
    }

    private func tap(_ element: XCUIElement, _ app: XCUIApplication) {
        for _ in 0..<6 {
            if element.waitForExistence(timeout: 5) {
                settle(element)
                if element.isHittable {
                    element.tap()
                    return
                }
            }
            app.swipeUp()
        }
        XCTFail("Cannot reach \(element)")
    }

    private func focus(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 10))
        for _ in 0..<2 {
            settle(element)
            element.tap()
            let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: element)
            if XCTWaiter().wait(for: [focused], timeout: 6) == .completed { return }
        }
        XCTFail("Keyboard focus did not reach the composer")
    }

    func testPhoneEdition() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-ClawLensUITest", "-ClawLensUILight"]
        let port = ProcessInfo.processInfo.environment["CLAWLENS_FIXTURE_PORT"]
        app.launchEnvironment["CLAWLENS_FIXTURE_PORT"] = port ?? "1"
        app.launch()
        tap(app.buttons["onboarding.get-started"], app)
        tap(app.buttons["onboarding.name.next"], app)
        let review = app.buttons["Review sharing & connect"]
        tap(review, app)
        tap(app.buttons["sharing.decline"], app)
        XCTAssertTrue(review.waitForExistence(timeout: 10))
        if port != nil {
            tap(review, app)
            tap(app.buttons["sharing.allow"], app)
            XCTAssertTrue(app.buttons["Connected"].waitForExistence(timeout: 30),
                          "A signed node handshake with the loopback gateway must complete")
        }
        for id in ["onboarding.gateway.next", "onboarding.permissions.next", "onboarding.start"] {
            tap(app.buttons[id], app)
        }
        XCTAssertTrue(app.tabBars.buttons["Settings"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.tabBars.buttons["Glasses"].exists)
        if port != nil {
            XCTAssertTrue(app.staticTexts["YOUR OPENCLAW ASSISTANT"].waitForExistence(timeout: 10))
            screenshot(app, "01-Assistant")
            let field = app.textFields["conversation-composer"]
            let composer = field.waitForExistence(timeout: 5) ? field : app.textViews["conversation-composer"]
            focus(composer)
            composer.typeText("Which platform is my train on?")
            let typed = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", "Which platform is my train on?"), object: composer)
            XCTAssertEqual(XCTWaiter().wait(for: [typed], timeout: 15), .completed)
            tap(app.buttons["conversation-dismiss-keyboard"], app)
            tap(app.buttons["Send"], app)
            let reply = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Platform 3")).firstMatch
            XCTAssertTrue(reply.waitForExistence(timeout: 30), "Expected the local fixture answer")
            screenshot(app, "02-Chat")
        }
        tap(app.tabBars.buttons["Settings"], app)
        tap(app.buttons["settings.category.assistant"], app)
        XCTAssertTrue(app.switches["settings.device-actions"].firstMatch.waitForExistence(timeout: 12))
        XCTAssertFalse(app.switches["settings.voice-photos"].firstMatch.exists)
        screenshot(app, "03-AssistantSettings")
        tap(app.navigationBars.buttons.firstMatch, app)
        tap(app.buttons["settings.category.voice"], app)
        XCTAssertTrue(app.switches["settings.use-elevenlabs"].firstMatch.waitForExistence(timeout: 12))
        screenshot(app, "04-Voice")
        tap(app.navigationBars.buttons.firstMatch, app)
        tap(app.buttons["settings.category.about"], app)
        tap(app.buttons["settings.about.privacy"], app)
        XCTAssertTrue(app.staticTexts["Who handles your information"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.staticTexts["Camera questions"].exists)
        if port != nil {
            tap(app.navigationBars.buttons.firstMatch, app)
            tap(app.navigationBars.buttons.firstMatch, app)
            tap(app.buttons["settings.category.connections"], app)
            tap(app.buttons["settings.stop-sharing"], app)
            XCTAssertTrue(app.buttons["settings.check-connection"].waitForExistence(timeout: 10))
            XCTAssertFalse(app.buttons["settings.stop-sharing"].exists)
        }
    }
}

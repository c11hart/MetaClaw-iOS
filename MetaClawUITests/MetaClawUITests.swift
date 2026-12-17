import XCTest

extension XCTestCase {

    /// The app, launched with the flag that redirects its settings storage.
    ///
    /// A UI test drives the app in a *separate* process. That process inherits
    /// none of the `XCTest…` environment variables the unit-test bundle runs
    /// under, so `AppSettings.isRunningUnderTests` cannot recognise it on those
    /// alone — it also looks for `-MetaClawUITest` in the launch arguments, and
    /// this is the only place that passes it.
    ///
    /// Without the flag the app under test reads and writes the simulator's
    /// real defaults and keychain: a UI run would leave settings behind for the
    /// next one to find, and any test that touched a secret would write it to
    /// the shared keychain rather than the in-memory override. The appearance
    /// flags in `arguments` (`-MetaClawUIDark` and friends, read by
    /// `ContentView`) are honoured only alongside it, for the same reason.
    ///
    /// Every launch starts from empty settings — the scratch suite is cleared
    /// when the app first reads it — so every launch starts at onboarding.
    @MainActor
    func launchAppUnderTest(arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-MetaClawUITest"] + arguments
        app.launch()
        return app
    }
}

/// Launch, onboarding, Settings navigation and appearance coverage.
///
/// These establish rendering and user-interface contracts only. They grant no
/// permission (every prompt is declined), connect no gateway (none is ever
/// configured) and prove nothing about the glasses.
final class MetaClawUITests: XCTestCase {

    override func setUpWithError() throws {
        // A UI test that keeps going after its first failure reports the
        // wreckage of the previous step rather than the step that broke.
        continueAfterFailure = false
    }

    @MainActor
    func testLaunchShowsOnboarding() throws {
        let app = launchAppUnderTest()

        // The app reaching the foreground at all is the assertion here: it
        // exercises the whole launch path, and `AppSettings` builds its store
        // and reads the keychain during it.
        XCTAssertTrue(
            app.wait(for: .runningForeground, timeout: 30),
            "The app did not reach the foreground after launch."
        )
        XCTAssertTrue(app.staticTexts["Welcome to MetaClaw"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["onboarding.get-started"].exists)
    }

    @MainActor
    func testLaunchPerformance() throws {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            let app = XCUIApplication()
            app.launchArguments.append("-MetaClawUITest")
            app.launch()
        }
    }

    /// Start with no gateway typed must not dial one: the only outcome is an
    /// error the user never asked for. The status line reads "Not Connected",
    /// and the Connections page's button checks — and reports — only when
    /// tapped.
    @MainActor
    func testOnboardingFinishesWithoutDialingAnEmptyGateway() throws {
        let app = onboardedApp()
        XCTAssertTrue(app.tabBars.buttons["Nova"].waitForExistence(timeout: 5))
        openSettings(in: app)

        let overview = app.descendants(matching: .any).matching(identifier: "settings.overview").firstMatch
        XCTAssertTrue(overview.waitForExistence(timeout: 5))
        XCTAssertTrue(overview.label.contains("Not Connected"), "Overview read: \(overview.label)")

        openCategory("connections", titled: "Connections", in: app)
        XCTAssertTrue(app.textFields["settings.gateway-address"].exists)
        XCTAssertTrue(app.secureTextFields["settings.gateway-token"].exists)
        let check = app.buttons["settings.check-connection"]
        reveal(check, in: app)
        XCTAssertEqual(check.label, "Check connection")
        check.tap()
        // No address, so the check fails at once and says why — no network.
        waitUntil(check, labelIs: "Retry connection")
        XCTAssertTrue(app.staticTexts["No gateway address configured"].waitForExistence(timeout: 5))
        capture(app, name: "Connections — no gateway")
    }

    @MainActor
    func testSettingsCategoriesAndSearchKeepControlsDiscoverable() throws {
        let app = onboardedApp(arguments: ["-MetaClawUIDark"])
        openSettings(in: app)

        let categories = [
            ("connections", "Connections"), ("voice", "Voice & listening"),
            ("assistant", "Assistant"), ("about", "About")
        ]
        for (id, title) in categories {
            openCategory(id, titled: title, in: app)
            capture(app, name: "Settings — \(title)")
            app.navigationBars.buttons.firstMatch.tap()
            XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        }

        let search = app.searchFields.firstMatch
        reveal(search, in: app, swipingDown: true)
        // This screen has one editable control. The system search field can
        // hand focus to a private text input, leaving hasKeyboardFocus false
        // on its wrapper. Wait for the keyboard and verify the actual query.
        focus(search, searchKeyboard: app.keyboards.firstMatch)

        // A type event can finish while the search bar is still processing
        // a prefix. Verify the complete query before reading its results.
        func enterQuery(_ query: String) {
            app.typeText(query)
            let complete = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value ==[c] %@", query), object: search
            )
            XCTAssertEqual(XCTWaiter().wait(for: [complete], timeout: 15), .completed,
                           "Search did not finish entering \(query)")
        }

        enterQuery("diagnostics")
        for (id, _) in categories {
            XCTAssertTrue(app.buttons["settings.category.\(id)"].waitForNonExistence(timeout: 8),
                          "\(id) matched “diagnostics”")
        }
        app.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "diagnostics".count))
        for (id, _) in categories {
            XCTAssertTrue(app.buttons["settings.category.\(id)"].waitForExistence(timeout: 10),
                          "Clearing search did not restore \(id)")
        }

        enterQuery("ElevenLabs")
        let voice = app.buttons["settings.category.voice"]
        XCTAssertTrue(voice.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["settings.category.connections"].exists)
        capture(app, name: "Settings — Search ElevenLabs")
        reveal(voice, in: app)
        voice.tap()
        XCTAssertTrue(app.navigationBars["Voice & listening"].waitForExistence(timeout: 5))
        let useElevenLabs = app.switches["settings.use-elevenlabs"]
        reveal(useElevenLabs, in: app)
        XCTAssertEqual(useElevenLabs.value as? String, "0", "A fresh install speaks with the iOS voice")
        XCTAssertTrue(app.switches["settings.hands-free"].exists)
    }

    @MainActor
    func testPrivacyOptionsStartOffAndCancelKeepsThemOff() throws {
        let app = onboardedApp()
        openSettings(in: app)
        openCategory("assistant", titled: "Assistant", in: app)

        for (id, question) in [
            ("settings.voice-photos", "Enable photos with voice questions?"),
            ("settings.device-actions", "Enable automatic device actions?")
        ] {
            let toggle = app.switches.matching(identifier: id).firstMatch
            reveal(toggle, in: app)
            XCTAssertEqual(toggle.value as? String, "0", "A fresh install opted into \(id)")
            toggle.tap()

            let alert = app.alerts.matching(identifier: question).firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 5), "Missing confirmation for \(id)")
            XCTAssertTrue(alert.buttons.matching(identifier: "Enable").firstMatch.exists)
            alert.buttons.matching(identifier: "Cancel").firstMatch.tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
            XCTAssertEqual(toggle.value as? String, "0", "Cancel must leave \(id) off")
        }
    }

    /// Typing into the chat composer drafts; only Send submits.
    @MainActor
    func testConversationComposerDraftsWithoutSending() throws {
        let app = onboardedApp()
        let transcript = app.descendants(matching: .any).matching(identifier: "conversation-message")
        XCTAssertEqual(transcript.count, 0)

        let field = app.textFields["conversation-composer"]
        let composer = field.waitForExistence(timeout: 10) ? field : app.textViews["conversation-composer"]
        reveal(composer, in: app)
        focus(composer)
        composer.typeText("Plan my day")
        XCTAssertEqual(composer.value as? String, "Plan my day")
        XCTAssertEqual(transcript.count, 0, "Typing must not submit a user turn")
        capture(app, name: "Conversation — drafted")

        let dismiss = app.buttons["conversation-dismiss-keyboard"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 5))
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "Plan my day")
        XCTAssertEqual(transcript.count, 0, "Dismissing the keyboard must keep the draft unsent")
    }

    @MainActor
    func testSettingsLightDarkAndAccessibleTextLayouts() throws {
        for (name, arguments) in [
            ("Dark", ["-MetaClawUIDark"]),
            ("Light", ["-MetaClawUILight"]),
            ("Accessible text", ["-MetaClawUIDark", "-MetaClawUIAccessibility"])
        ] {
            let app = onboardedApp(arguments: arguments)
            capture(app, name: "Conversation — \(name)")
            openSettings(in: app)
            let connections = app.buttons["settings.category.connections"]
            reveal(connections, in: app)
            capture(app, name: "Settings hub — \(name)")
            connections.tap()
            XCTAssertTrue(app.navigationBars["Connections"].waitForExistence(timeout: 5))
            capture(app, name: "Connections — \(name)")
            app.terminate()
        }
    }

    // MARK: - Helpers

    /// Launched and walked through onboarding with nothing typed but the
    /// defaults: the name page's placeholder name, no gateway, no token.
    @MainActor
    private func onboardedApp(arguments: [String] = []) -> XCUIApplication {
        // The launch matrix also exercises landscape and can leave the
        // simulator rotated. Keep the interactive walkthroughs reproducible.
        XCUIDevice.shared.orientation = .portrait
        // Normally there is no prompt. Handle an SDK or system interruption
        // only when it obstructs an interaction, without granting access.
        let monitor = addUIInterruptionMonitor(withDescription: "Decline permissions") { alert in
            // Some iOS releases expose a button twice in the accessibility
            // tree. A label subscript requires a unique match and can fail.
            let labels = ["Don’t Allow", "Don't Allow", "Not Now"]
            let candidates = alert.buttons.matching(NSPredicate(format: "label IN %@", labels as NSArray))
            guard let button = candidates.allElementsBoundByIndex.first(where: { $0.isHittable }) else {
                return false
            }
            button.tap()
            return true
        }
        defer { removeUIInterruptionMonitor(monitor) }

        let app = launchAppUnderTest(arguments: arguments)
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))

        for step in ["onboarding.get-started", "onboarding.name.next", "onboarding.gateway.next",
                     "onboarding.permissions.next", "onboarding.start"] {
            let button = app.buttons[step]
            XCTAssertTrue(button.waitForExistence(timeout: 10), "Onboarding stalled before \(step)")
            reveal(button, in: app)
            button.tap()
        }
        XCTAssertTrue(app.tabBars.buttons["Settings"].waitForExistence(timeout: 20),
                      "Onboarding finished but the tabs never appeared")
        return app
    }

    /// During a transition the first tap can stop a scroll before the field
    /// gets keyboard focus. Never send keystrokes until that field owns it.
    @MainActor
    private func focus(_ field: XCUIElement, searchKeyboard: XCUIElement? = nil) {
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        for _ in 0..<2 {
            field.tap()
            if let searchKeyboard, searchKeyboard.waitForExistence(timeout: 5) { return }
            let ready = XCTNSPredicateExpectation(predicate: focused, object: field)
            if XCTWaiter().wait(for: [ready], timeout: 5) == .completed { return }
        }
        XCTFail("Keyboard focus did not reach \(field)")
    }

    @MainActor
    private func openSettings(in app: XCUIApplication) {
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
    }

    @MainActor
    private func openCategory(_ id: String, titled title: String, in app: XCUIApplication) {
        let category = app.buttons["settings.category.\(id)"]
        reveal(category, in: app)
        category.tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10), "Missing settings page: \(title)")
    }

    @MainActor
    private func waitUntil(_ element: XCUIElement, labelIs label: String, timeout: TimeInterval = 10) {
        let predicate = NSPredicate(format: "label == %@", label)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: timeout), .completed,
                       "\(element) never read “\(label)”; it reads “\(element.label)”")
    }

    /// Scrolls `element` into view and waits for it to stop moving.
    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, swipingDown: Bool = false) {
        // Lazy stacks may not materialize an off-screen row until scrolling.
        for _ in 0..<10 {
            if element.exists {
                settle(element)
                if element.isHittable { break }
            }
            if swipingDown { app.swipeDown() } else { app.swipeUp() }
        }
        XCTAssertTrue(element.waitForExistence(timeout: 5))
        settle(element)
        XCTAssertTrue(element.isHittable, "\(element) is on screen but cannot be tapped")
    }

    /// Waits until `element` has stopped moving.
    ///
    /// XCUITest calls the app idle while a SwiftUI scroll view is still coasting
    /// from a swipe, or bouncing back from its edge. A tap then only stops the
    /// scroll: the row highlights and nothing opens. The same wait covers a
    /// push, a pop or an onboarding page still sliding in: mid-transition the
    /// element exists but is not hittable, and `reveal` would swipe a page that
    /// needed no scrolling.
    @MainActor
    private func settle(_ element: XCUIElement, timeout: TimeInterval = 6) {
        let deadline = Date().addingTimeInterval(timeout)
        var frame = element.frame
        var unchangedSince = Date()
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
            guard element.exists else { return }
            let now = element.frame
            if now != frame {
                frame = now
                unchangedSince = Date()
            } else if Date().timeIntervalSince(unchangedSince) >= 0.6 {
                return
            }
        }
    }

    @MainActor
    private func capture(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

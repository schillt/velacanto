import UIKit
import XCTest

// Methods retain FoundationDownloadsUITests selectors across source organization.
extension FoundationDownloadsUITests {
    // A focused field can accept typeText before the software keyboard is on screen.
    private func tapSignInKey(_ key: XCUIElement, _ step: String, in app: XCUIApplication) {
        let keyboard = app.keyboards.firstMatch
        let window = mainWindow(in: app)
        @MainActor func sample() -> (ready: Bool, geometry: String) {
            let bounds = window.frame
            let board = keyboard.exists ? keyboard.frame : .zero
            let button = key.exists ? key.frame : .zero
            let hittable = !button.isEmpty && key.isHittable
            let ready =
                hittable && key.isEnabled && !board.isEmpty && bounds.contains(board)
                && board.contains(button) && bounds.contains(button)
            let geometry =
                "window=\(bounds) keyboard=\(board) key=\(button) hittable=\(hittable)"
            return (ready, geometry)
        }
        let visible = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated { sample().ready }
            }, object: nil)
        let result = XCTWaiter.wait(for: [visible], timeout: 5)
        let before = sample()
        capture("Sign-in " + step, in: app)
        let after = sample()
        captureDiagnosticText(
            "Sign-in " + step + " geometry",
            "before screenshot: " + before.geometry + "\nafter screenshot: " + after.geometry)
        guard result == .completed, before.ready, after.ready, before.geometry == after.geometry
        else {
            captureDiagnosticText("Sign-in " + step + " unavailable", app.debugDescription)
            XCTFail("Native keyboard \(step) was not stably hittable in the app window")
            return
        }
        key.tap()
    }

    private func fillSyntheticSignIn(_ app: XCUIApplication, keepKeyboardVisible: Bool = false) {
        let address = app.textFields["Jellyfin HTTPS address"]
        tapVisible(address, in: app)
        address.typeText("https://example.invalid")
        let username = app.textFields["Username"]
        let next = app.keyboards.firstMatch.buttons.matching(
            NSPredicate(format: "label ==[c] %@", "next")
        ).firstMatch
        tapSignInKey(next, "address Next", in: app)
        username.typeText("synthetic-ui")
        let password = app.secureTextFields["Password"]
        tapSignInKey(next, "username Next", in: app)
        password.typeText("synthetic-not-a-password")
        // Use the public native keyboard affordance when this keyboard exposes it.
        if !keepKeyboardVisible {
            for title in ["Hide keyboard", "Hide Keyboard"] {
                let hideKeyboard = app.keyboards.buttons[title].firstMatch
                if hideKeyboard.exists && hideKeyboard.isHittable {
                    hideKeyboard.tap()
                    break
                }
            }
        }
    }

    @objc func testMobileSignInBrandingSecureFieldsAndServerErrorsLightAndDark() {
        continueAfterFailure = false
        for (scheme, failure) in [
            ("light", "-fixtureInvalidServer"), ("dark", "-fixtureUnreachableServer"),
        ] {
            let app = launch(.init(account: true, signInFailure: failure, colorScheme: scheme))
            XCTAssertTrue(app.navigationBars["VelaCanto"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.descendants(matching: .any)["sign-in-introduction"].exists)
            XCTAssertFalse(
                app.staticTexts.matching(
                    NSPredicate(format: "label CONTAINS[c] %@", "Foundation")
                ).firstMatch.exists)
            XCTAssertTrue(app.secureTextFields["Password"].exists)
            XCTAssertFalse(app.textFields["Password"].exists)
            app.collectionViews.firstMatch.swipeUp()
            XCTAssertTrue(app.buttons["Sign in"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["Sign in"].isEnabled)
            capture("Mature mobile sign in " + scheme, in: app)
            fillSyntheticSignIn(app, keepKeyboardVisible: true)
            let submit = app.buttons["Sign in"]
            // Submit through the visible keyboard Go control. The form button
            // can validly remain covered while the password field is focused.
            XCTAssertTrue(submit.exists)
            XCTAssertTrue(submit.isEnabled)
            let go = app.keyboards.firstMatch.buttons.matching(
                NSPredicate(format: "label ==[c] %@", "go")
            ).firstMatch
            if !go.exists || !go.isHittable {
                tapVisible(app.secureTextFields["Password"], in: app)
            }
            tapSignInKey(go, "password Go " + scheme, in: app)
            let error = app.descendants(matching: .any)["sign-in-error"].firstMatch
            reveal(app.buttons["Sign in"], in: app)
            XCTAssertTrue(error.waitForExistence(timeout: 10))
            XCTAssertTrue(
                app.staticTexts["The network request failed. Try again explicitly."].exists)
            XCTAssertTrue(app.buttons["Sign in"].isEnabled)
            reveal(app.textFields["Username"], in: app)
            XCTAssertEqual(app.textFields["Username"].value as? String, "synthetic-ui")
            XCTAssertTrue(app.secureTextFields["Password"].exists)
            XCTAssertFalse(app.buttons["Queue fixture playlist"].exists)
            capture("Actionable synthetic server error " + scheme, in: app)
            app.terminate()
        }
    }

    // Keep native drags within the form, above the separate delayed response control.
    private func revealLargeSignInField(
        _ target: XCUIElement, in app: XCUIApplication, towardTop: Bool = false
    ) {
        let form = app.collectionViews.firstMatch
        let completion = app.buttons["Complete delayed authentication"]
        XCTAssertTrue(completion.waitForExistence(timeout: 5))
        for _ in 0..<12 {
            let window = mainWindow(in: app)
            let viewport = uncoveredViewport(form, in: app)
            let bottom = min(viewport.maxY, completion.frame.minY)
            let height = bottom - viewport.minY
            guard height > 80 else {
                XCTFail("No usable form viewport above the delayed response control")
                return
            }
            let frame = target.exists ? target.frame : .zero
            if !frame.isEmpty, frame.minY >= viewport.minY, frame.maxY <= bottom,
                viewport.contains(CGPoint(x: frame.midX, y: frame.midY)), target.isHittable
            {
                XCTAssertLessThanOrEqual(form.frame.maxY, completion.frame.minY)
                XCTAssertEqual(completion.value as? String, "invocations 0")
                return
            }
            let upward = frame.isEmpty ? !towardTop : frame.midY > viewport.minY + height / 2
            let origin = window.coordinate(withNormalizedOffset: .zero)
            // Start in the form margin, outside editable text and the edge-back gesture.
            let x = viewport.minX + 28 - window.frame.minX
            let high = viewport.minY + height * 0.2 - window.frame.minY
            let low = bottom - height * 0.2 - window.frame.minY
            origin.withOffset(CGVector(dx: x, dy: upward ? low : high)).press(
                forDuration: 0.1,
                thenDragTo: origin.withOffset(CGVector(dx: x, dy: upward ? high : low)),
                withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        capture("Large sign-in field unreachable", in: app)
        captureDiagnosticText("Large sign-in form hierarchy", app.debugDescription)
        XCTFail("Could not reach the form control above the delayed response button")
    }

    @objc func testMobileSignInLargeTextKeyboardFocusAndInProgressCancellation() {
        continueAfterFailure = false
        let app = launch(
            .init(account: true, delayedAuth: true, largeText: true, colorScheme: "dark"))
        let address = app.textFields["Jellyfin HTTPS address"]
        tapVisible(address, in: app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        address.typeText("https://example.invalid")
        let next = app.keyboards.firstMatch.buttons.matching(
            NSPredicate(format: "label ==[c] %@", "next")
        ).firstMatch
        tapSignInKey(next, "address Next", in: app)
        app.textFields["Username"].typeText("synthetic-ui")
        tapSignInKey(next, "username Next", in: app)
        app.secureTextFields["Password"].typeText("synthetic-not-a-password")
        capture("Large text sign in secure keyboard focus", in: app)
        let go = app.keyboards.firstMatch.buttons.matching(
            NSPredicate(format: "label ==[c] %@", "go")
        ).firstMatch
        tapSignInKey(go, "password Go", in: app)
        let cancel = app.buttons["Cancel"]
        revealLargeSignInField(cancel, in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["sign-in-progress"].firstMatch
                .waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Signing in…"].isEnabled)
        capture("Large text connecting state prevents duplicate submission", in: app)
        cancel.tap()
        revealLargeSignInField(app.buttons["Sign in"], in: app)
        XCTAssertTrue(app.buttons["Sign in"].isEnabled)
        revealLargeSignInField(app.textFields["Username"], in: app, towardTop: true)
        XCTAssertEqual(app.textFields["Username"].value as? String, "synthetic-ui")
        XCTAssertTrue(app.secureTextFields["Password"].exists)
        XCTAssertFalse(app.buttons["Queue fixture playlist"].exists)
        capture("Large text cancelled sign in preserves entered state", in: app)
    }

    @objc func testCancelledSyntheticSignInCannotOpenAccount() async {
        continueAfterFailure = false
        let app = launch(.delayedSignIn)
        fillSyntheticSignIn(app)
        app.buttons["Sign in"].tap()
        let cancel = app.buttons["Cancel"]
        reveal(cancel, in: app)
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        reveal(app.buttons["Sign in"], in: app)
        XCTAssertTrue(app.buttons["Sign in"].isEnabled)
        let complete = app.buttons["Complete delayed authentication"]
        XCTAssertTrue(complete.exists && complete.isEnabled)
        XCTAssertLessThanOrEqual(app.collectionViews.firstMatch.frame.maxY, complete.frame.minY)
        XCTAssertEqual(complete.value as? String, "invocations 0")
        tapNativeChrome(complete, in: app)
        XCTAssertTrue(
            app.staticTexts["Delayed authentication response delivered"]
                .waitForExistence(timeout: 5))
        XCTAssertEqual(complete.value as? String, "invocations 1")
        let opened = expectation(
            for: NSPredicate(format: "exists == true"),
            evaluatedWith: app.buttons["Queue fixture playlist"])
        opened.isInverted = true
        await fulfillment(of: [opened], timeout: 4)
        XCTAssertFalse(app.buttons["Queue fixture playlist"].exists)
    }

    @objc func testSyntheticSignInFailureRetryAndRepeatedSignOutWithLocalPlayback() async {
        continueAfterFailure = false
        let app = launch(.signIn)
        fillSyntheticSignIn(app)
        app.buttons["Sign in"].tap()
        XCTAssertTrue(
            app.staticTexts["Sign in again or check your account permissions."]
                .waitForExistence(timeout: 10))
        app.buttons["Sign in"].tap()
        for cycle in 0..<2 {
            let queue = app.buttons["Queue fixture playlist"]
            XCTAssertTrue(queue.waitForExistence(timeout: 10))
            let savePassword = app.sheets["Save Password?"]
            let systemNotNow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons[
                "Not Now"]
            if systemNotNow.waitForExistence(timeout: 5) { systemNotNow.tap() }
            if savePassword.waitForExistence(timeout: 5) {
                savePassword.buttons["Not Now"].tap()
                let dismissed = expectation(
                    for: NSPredicate(format: "exists == false"), evaluatedWith: savePassword)
                await fulfillment(of: [dismissed], timeout: 5)
            }
            let hittable = expectation(
                for: NSPredicate(format: "hittable == true"), evaluatedWith: queue)
            await fulfillment(of: [hittable], timeout: 5)
            queue.tap()
            openDownloads(app)
            XCTAssertTrue(app.staticTexts["Waiting for Wi-Fi"].waitForExistence(timeout: 5))
            enableCellular(app)
            waitForSavedDownload(app)
            openFixturePlaylist(app)
            app.buttons["Play"].tap()
            await returnFromDownloadedPlaylist(app)
            let playing = expectation(
                for: NSPredicate(format: "label == %@", "Fixture playback: playing"),
                evaluatedWith: app.staticTexts["fixture-playback-state"])
            await fulfillment(of: [playing], timeout: 10)
            app.buttons["Sign out fixture"].tap()
            XCTAssertTrue(
                app.staticTexts["Fixture account cleanup complete"]
                    .waitForExistence(timeout: 10))
            // Begin on the reset form’s noneditable introduction, above the account fields.
            if !app.buttons["Sign in"].exists {
                let introduction = app.collectionViews.firstMatch.staticTexts.matching(
                    NSPredicate(
                        format: "identifier == %@ AND label BEGINSWITH %@",
                        "sign-in-introduction", "Connect to your Jellyfin server")
                ).element
                introduction.swipeUp()
            }
            XCTAssertTrue(app.buttons["Sign in"].exists)
            XCTAssertEqual(app.textFields["Username"].value as? String, "Username")
            XCTAssertFalse(app.buttons["Queue fixture playlist"].exists)
            if cycle == 0 {
                fillSyntheticSignIn(app)
                app.buttons["Sign in"].tap()
            }
        }
    }
}

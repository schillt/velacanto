#if os(macOS)
    import AppKit
    import XCTest

    /// External UI driver for the existing isolated Home Scene, never a normal account.
    @MainActor
    final class FoundationMacCompositionUITests: XCTestCase {
        func testMacSongsCompositionRetainsVisiblePosition() {
            runComposition(positionContract: true)
        }

        func testMacSongsCompositionRetainsFarVisiblePosition() {
            runComposition(positionContract: true, far: true)
        }

        func testMacSongsCompositionLocalDetailsManageAndNoHiddenReads() {
            runComposition(positionContract: false)
        }

        func testMacPlaylistIndexAndDetailSearch() {
            runComposition(positionContract: false, playlistSearch: true)
        }

        func testMacSearchLocalFilesOpensDetailsAfterSwitchingSources() {
            runComposition(positionContract: false, localSearch: true)
        }

        private func runComposition(
            positionContract: Bool, far: Bool = false, playlistSearch: Bool = false,
            localSearch: Bool = false
        ) {
            continueAfterFailure = false
            guard
                let path = ProcessInfo.processInfo.environment[
                    "FOUNDATION_MAC_COMPOSITION_EXPECTED_APP_PATH"], !path.isEmpty
            else { return XCTFail("Use a qualified exact-app Mac composition driver") }
            let expected = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
            let app = XCUIApplication()
            app.launchArguments = [
                "-foundationTesting", "-foundationHomePerformance", "-foundationHomeComposition",
            ]
            if playlistSearch { app.launchArguments.append("-foundationHoldPlaylistSearch") }
            app.launchEnvironment["FOUNDATION_UI_RUN_ID"] = UUID().uuidString
            addTeardownBlock { @MainActor in
                if self.testRun?.failureCount ?? 0 > 0 {
                    let hierarchy = XCTAttachment(string: app.debugDescription)
                    hierarchy.name = "Mac composition actual accessibility"
                    hierarchy.lifetime = .keepAlways
                    self.add(hierarchy)
                    let screenshot = XCTAttachment(screenshot: app.screenshot())
                    screenshot.name = "Mac composition actual failure"
                    screenshot.lifetime = .keepAlways
                    self.add(screenshot)
                }
                if app.sheets.count == 1 {
                    let done = app.sheets.firstMatch.buttons["Done"]
                    if done.exists && done.isHittable { done.click() }
                }
                let clean = app.buttons["Clean fixture"]
                if clean.exists && clean.isEnabled && clean.isHittable {
                    clean.click()
                    let phase = app.staticTexts["home-performance-phase"]
                    let cleaned = XCTNSPredicateExpectation(
                        predicate: NSPredicate(format: "value == %@", "cleaned"), object: phase)
                    XCTAssertEqual(XCTWaiter.wait(for: [cleaned], timeout: 30), .completed)
                } else {
                    XCTFail("Owned Mac composition cleanup control is not available")
                }
                app.terminate()
            }
            app.launch()
            let running = NSRunningApplication.runningApplications(
                withBundleIdentifier: "com.chameleonenterprise.velacanto.isolationtesting"
            ).filter { !$0.isTerminated }
            guard running.count == 1, let launched = running.first,
                launched.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == expected,
                launched.executableURL?.resolvingSymlinksInPath().standardizedFileURL
                    == expected.appendingPathComponent("Contents/MacOS/VelacantoIsolation")
            else { return XCTFail("Expected exactly the qualified isolated Mac app") }
            if app.windows.count == 0 {
                app.activate()
                let file = app.menuBars.menuBarItems["File"]
                XCTAssertTrue(file.exists)
                file.click()
                let newWindow = file.menus.menuItems["New Window"]
                XCTAssertTrue(newWindow.exists && newWindow.isEnabled)
                newWindow.click()
            }
            let phase = app.staticTexts["home-performance-phase"]
            let ready = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", "prepared-not-warm"), object: phase)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
            XCTAssertEqual(app.windows.count, 1)
            let window = app.windows.firstMatch
            func hasQualifiedForeground() -> Bool {
                let foreground = NSWorkspace.shared.frontmostApplication
                let matches =
                    foreground?.processIdentifier == launched.processIdentifier
                    && foreground?.bundleURL?.resolvingSymlinksInPath().standardizedFileURL
                        == expected
                return matches && app.state == .runningForeground && window.exists
            }
            func requireUncoveredWindow(_ target: XCUIElement? = nil) -> Bool {
                // AXWindow can report disabled even while its controls accept clicks.
                let probe = target ?? window.buttons["Clean fixture"]
                guard hasQualifiedForeground(), let state = try? probe.snapshot(),
                    state.isEnabled, probe.isHittable, window.frame.contains(state.frame)
                else {
                    let matches = hasQualifiedForeground()
                    let facts = XCTAttachment(
                        string:
                            "frontmostMatches=\(matches);windowEnabled=\(window.isEnabled);state=\(app.state.rawValue);window=\(window.frame)"
                    )
                    facts.name = "Mac composition window admission failed"
                    facts.lifetime = .keepAlways
                    add(facts)
                    let image = XCTAttachment(screenshot: app.screenshot())
                    image.name = "Mac composition obstructed desktop"
                    image.lifetime = .keepAlways
                    add(image)
                    XCTFail(
                        "Requires the qualified foreground Mac window and a usable control")
                    return false
                }
                return true
            }
            guard requireUncoveredWindow() else { return }
            func click(_ control: XCUIElement) {
                XCTAssertTrue(control.waitForExistence(timeout: 5))
                guard requireUncoveredWindow(control) else { return }
                guard let primary = NSScreen.screens.first else {
                    return XCTFail("No desktop screen is available for the native control")
                }
                XCTAssertTrue(
                    NSScreen.screens.contains { screen in
                        let visible = screen.visibleFrame
                        let workArea = CGRect(
                            x: visible.minX, y: primary.frame.maxY - visible.maxY,
                            width: visible.width, height: visible.height)
                        return workArea.contains(control.frame)
                    })
                control.click()
            }
            func capture(_ name: String, _ text: String) {
                let facts = XCTAttachment(string: text)
                facts.name = name
                facts.lifetime = .keepAlways
                add(facts)
                let screenshot = XCTAttachment(screenshot: app.screenshot())
                screenshot.name = name
                screenshot.lifetime = .keepAlways
                add(screenshot)
            }
            func compositionFacts() -> [String: String] {
                let facts = app.staticTexts["home-performance-facts"]
                let previous = facts.value as? String ?? ""
                click(app.buttons["home-composition-inspect"])
                let fresh = XCTNSPredicateExpectation(
                    predicate: NSPredicate(
                        format: "value BEGINSWITH %@ AND value != %@", "compositionSample=",
                        previous), object: facts)
                XCTAssertEqual(XCTWaiter.wait(for: [fresh], timeout: 5), .completed)
                var values: [String: String] = [:]
                for token in (facts.value as? String ?? "").split(separator: ";") {
                    let parts = token.split(separator: "=", maxSplits: 1)
                    if parts.count == 2 { values[String(parts[0])] = String(parts[1]) }
                }
                XCTAssertNotNil(Int(values["requests"] ?? ""))
                XCTAssertEqual(values["localRecords"], "2")
                for key in ["localUpdating", "localWork", "closing", "playerPlaying"] {
                    XCTAssertEqual(values[key], "false", "Unexpected composition fact: \(key)")
                }
                return values
            }

            if playlistSearch {
                click(window.buttons["All Playlists"])
                let grid = window.descendants(matching: .any)["library-cover-grid-playlist"]
                XCTAssertTrue(grid.waitForExistence(timeout: 10))
                let first = window.buttons["View Synthetic Playlist 01"]
                let second = window.buttons["View Synthetic Playlist 02"]
                XCTAssertTrue(second.waitForExistence(timeout: 10))
                capture("Mac All Playlists", grid.debugDescription)
                func replaceQuery(_ value: String) {
                    let field = window.toolbars.searchFields.firstMatch
                    XCTAssertTrue(field.waitForExistence(timeout: 5))
                    XCTAssertEqual(window.toolbars.searchFields.count, 1)
                    click(field)
                    guard requireUncoveredWindow(field) else { return }
                    field.typeKey("a", modifierFlags: .command)
                    guard requireUncoveredWindow(field) else { return }
                    if value.isEmpty {
                        field.typeKey(.delete, modifierFlags: [])
                    } else {
                        field.typeText(value)
                    }
                }
                let viewport = window.descendants(matching: .any)["library-index-playlist"]
                XCTAssertTrue(viewport.waitForExistence(timeout: 5))
                let original = viewport.frame
                let populated = grid.frame
                replaceQuery("zzznomatch")
                let release = window.buttons["release-playlist-search"]
                let held = XCTNSPredicateExpectation(
                    predicate: NSPredicate(format: "enabled == true"), object: release)
                XCTAssertEqual(XCTWaiter.wait(for: [held], timeout: 10), .completed)
                let loading = window.descendants(matching: .any)["loading-placeholder-albumGrid"]
                XCTAssertTrue(loading.waitForExistence(timeout: 5))
                XCTAssertFalse(first.exists || second.exists)
                let frame = loading.frame
                let bounds = viewport.frame
                // The separate UI runner can have a different scroller preference.
                let style = release.value as? String
                XCTAssertTrue(style == "legacy" || style == "overlay")
                let gutter =
                    style == "legacy"
                    ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
                // The library's two 24-point content insets are inside the viewport.
                let expectedWidth = bounds.width - 48 - gutter
                capture(
                    "Mac playlist search loading",
                    "viewport=\(bounds) loading=\(frame) gutter=\(gutter) expected=\(expectedWidth)"
                )
                XCTAssertEqual(original.width, bounds.width, accuracy: 1)
                XCTAssertTrue(bounds.intersects(frame))
                XCTAssertGreaterThan(frame.height, 0)
                XCTAssertEqual(frame.width, expectedWidth, accuracy: 1)
                XCTAssertEqual(frame.width, populated.width, accuracy: 1)
                XCTAssertEqual(frame.minX, populated.minX, accuracy: 1)
                click(release)
                let noResults = window.staticTexts["No results found."]
                XCTAssertTrue(noResults.waitForExistence(timeout: 10))
                XCTAssertFalse(loading.exists)
                XCTAssertFalse(first.exists || second.exists)
                replaceQuery("01")
                XCTAssertTrue(first.waitForExistence(timeout: 10))
                XCTAssertFalse(second.exists || noResults.exists)
                capture("Mac playlist index filtered", grid.debugDescription)
                replaceQuery("")
                XCTAssertTrue(second.waitForExistence(timeout: 10))
                XCTAssertTrue(first.exists)
                replaceQuery("01")
                XCTAssertTrue(second.waitForNonExistence(timeout: 10))
                XCTAssertTrue(first.waitForExistence(timeout: 10))
                XCTAssertFalse(second.exists)
                click(first)
                func track(_ index: Int) -> XCUIElement {
                    window.buttons["collection-track-\(index)"]
                }
                func assertOrder() {
                    XCTAssertTrue(track(1).waitForExistence(timeout: 10))
                    for index in 0..<8 {
                        let row = track(index)
                        XCTAssertTrue(row.exists)
                        let title = String(
                            format: "Synthetic Song %03d", index == 2 ? 1 : index + 1)
                        XCTAssertTrue(
                            row.label == title || row.title == title, row.debugDescription)
                    }
                }
                assertOrder()
                replaceQuery("001")
                XCTAssertTrue(track(1).waitForNonExistence(timeout: 10))
                for index in [0, 2] {
                    let row = track(index)
                    XCTAssertTrue(row.exists && row.isEnabled)
                    XCTAssertTrue(
                        row.label == "Synthetic Song 001" || row.title == "Synthetic Song 001")
                }
                for index in 3..<8 { XCTAssertFalse(track(index).exists) }
                capture("Mac playlist duplicate matches", window.toolbars.debugDescription)
                replaceQuery("zzznomatch")
                let empty = window.staticTexts["No matching tracks."]
                XCTAssertTrue(empty.waitForExistence(timeout: 10))
                XCTAssertFalse(track(0).exists || track(2).exists)
                replaceQuery("")
                assertOrder()
                XCTAssertFalse(empty.exists)
                capture("Mac playlist cleared", window.toolbars.debugDescription)
                return
            }

            click(app.buttons["Songs"])
            let sources = app.descendants(matching: .any)["Catalog sources"]
            XCTAssertTrue(sources.waitForExistence(timeout: 10))
            func selectSource(_ title: String) {
                let matches = sources.descendants(matching: .any).matching(
                    NSPredicate(format: "label == %@", title)
                ).allElementsBoundByIndex.filter {
                    ($0.elementType == .button || $0.elementType == .radioButton) && $0.isHittable
                }
                guard matches.count == 1, let choice = matches.first else {
                    return XCTFail("Need exactly one usable native source choice: \(title)")
                }
                click(choice)
            }
            let native = app.descendants(matching: .any)["library-index-track"]
            XCTAssertTrue(native.waitForExistence(timeout: 10))
            XCTAssertFalse(app.descendants(matching: .any)["composed-catalog-list"].exists)
            XCTAssertTrue(native.buttons["Synthetic Song 001"].waitForExistence(timeout: 10))
            if localSearch {
                selectSource("Local")
                let composed = window.descendants(matching: .any)["composed-catalog-list"]
                let match = NSPredicate(format: "label CONTAINS %@", "Synthetic local metadata 1")
                let local = composed.buttons.matching(match).firstMatch
                XCTAssertTrue(local.waitForExistence(timeout: 5))
                selectSource("All")
                XCTAssertTrue(window.buttons["Manage Local Library"].waitForExistence(timeout: 5))
                let fields = window.searchFields.allElementsBoundByIndex.filter {
                    $0.isHittable && $0.placeholderValue == "Search music"
                }
                guard fields.count == 1, let field = fields.first else {
                    return XCTFail("Expected the native sidebar Search music field")
                }
                click(field)
                guard requireUncoveredWindow(field) else { return }
                field.typeText("local metadata 1")
                let empty = window.staticTexts["No Jellyfin results found."]
                XCTAssertTrue(empty.waitForExistence(timeout: 15))
                capture("Mac local-only search", empty.debugDescription)
                click(window.buttons["Search Local Files"])
                XCTAssertTrue(local.waitForExistence(timeout: 10))
                XCTAssertFalse(
                    composed.buttons.matching(
                        NSPredicate(format: "label CONTAINS %@", "Synthetic local metadata 2")
                    ).firstMatch.exists)
                click(local)
                XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 5))
                XCTAssertFalse(app.sheets.firstMatch.buttons["Play"].exists)
                capture("Mac matching local detail", "window=\(window.frame)")
                click(app.sheets.firstMatch.buttons["Done"])
                XCTAssertTrue(local.waitForExistence(timeout: 5))
                selectSource("All")
                XCTAssertTrue(local.waitForExistence(timeout: 5))
                selectSource("Local")
                XCTAssertTrue(local.waitForExistence(timeout: 5))
                _ = compositionFacts()
                return
            }
            let searchOwners = app.searchFields.allElementsBoundByIndex.filter(\.isHittable).count
            var anchor: (title: String, offset: CGFloat)?
            if positionContract {
                let nativeFrame = native.frame
                let windowFrame = window.frame
                // Use one immutable window snapshot per settled scroll position.
                // Only the live XCUIElement can attest hittability, so each sample
                // still requires a live hit test on the exact measured song.
                func visibleSongs() -> [(title: String, frame: CGRect, enabled: Bool)]? {
                    guard hasQualifiedForeground(), let state = try? window.snapshot(),
                        state.frame == windowFrame
                    else { return nil }
                    var lists: [any XCUIElementSnapshot] = []
                    var songs: [(title: String, frame: CGRect, enabled: Bool)] = []
                    func collect(_ node: any XCUIElementSnapshot, inList: Bool) {
                        let isList = node.identifier == "library-index-track"
                        if isList { lists.append(node) }
                        if inList, node.elementType == .button,
                            node.label.hasPrefix("Synthetic Song ")
                        {
                            songs.append((node.label, node.frame, node.isEnabled))
                        }
                        for child in node.children { collect(child, inList: inList || isList) }
                    }
                    collect(state, inList: false)
                    guard lists.count == 1, lists.first?.frame == nativeFrame else { return nil }
                    return songs
                }
                var selected: (title: String, frame: CGRect)?
                if far {
                    // Offscreen AX frames can be zero. Measure each physical step
                    // against the same realized row before and after the event.
                    guard var rows = visibleSongs() else {
                        return XCTFail("Need one foreground native Songs viewport")
                    }
                    func measuredFrame(_ title: String) -> CGRect? {
                        let matches = rows.filter { $0.title == title }
                        guard matches.count == 1, let row = matches.first, row.enabled else {
                            return nil
                        }
                        return row.frame
                    }
                    let first = native.buttons["Synthetic Song 001"]
                    let second = native.buttons["Synthetic Song 002"]
                    guard let firstFrame = measuredFrame("Synthetic Song 001"),
                        let secondFrame = measuredFrame("Synthetic Song 002")
                    else { return XCTFail("Missing adjacent native song frames") }
                    guard nativeFrame.contains(firstFrame), nativeFrame.contains(secondFrame),
                        firstFrame.width > 0, firstFrame.height > 0,
                        secondFrame.width > 0, secondFrame.height > 0,
                        first.isHittable, second.isHittable
                    else { return XCTFail("Need two actual visible rows before the far workload") }
                    let pitch = secondFrame.minY - firstFrame.minY
                    guard pitch.isFinite, pitch > 0 else {
                        return XCTFail("Need measured adjacent-row spacing for bounded ID lookup")
                    }
                    var reference = (ordinal: 1, frame: firstFrame)
                    var displacement: CGFloat = 0
                    var samples: [String] = []
                    var queries = 2
                    var finalOrdinal = 0
                    for step in 0..<28 {
                        // No input intervenes between the preceding after-sample
                        // and this before-sample. Reuse that same settled geometry.
                        // Spacing predicts only an ID to inspect, never distance.
                        let available =
                            nativeFrame.maxY - 16 - reference.frame.height
                            - reference.frame.minY
                        let ordinal = min(
                            160, max(1, reference.ordinal + Int(floor(available / pitch))))
                        let title = String(format: "Synthetic Song %03d", ordinal)
                        let candidate = native.buttons[title]
                        queries += 1
                        guard let before = measuredFrame(title), before.width > 0,
                            before.height > 0,
                            nativeFrame.contains(before), windowFrame.contains(before),
                            before.minY - nativeFrame.minY > 350, candidate.isHittable,
                            hasQualifiedForeground()
                        else {
                            return XCTFail(
                                "Projected ID must be an actually visible overlapping row")
                        }
                        native.scroll(byDeltaX: 0, deltaY: -350)
                        guard let updated = visibleSongs() else {
                            return XCTFail("Lost the foreground window or native Songs geometry")
                        }
                        rows = updated
                        queries += 1
                        guard let after = measuredFrame(title), after.width > 0, after.height > 0,
                            nativeFrame.contains(after), windowFrame.contains(after),
                            before.size == after.size, candidate.isHittable
                        else { return XCTFail("Physical step must retain the same realized row") }
                        let movement = before.minY - after.minY
                        guard movement.isFinite, movement > 0 else {
                            return XCTFail("Physical far step must make actual forward progress")
                        }
                        displacement += movement
                        samples.append(
                            "step=\(step);ordinal=\(ordinal);before=\(before);after=\(after);movement=\(movement)"
                        )
                        reference = (ordinal, after)
                        finalOrdinal = ordinal
                        selected = (title, after)
                        if displacement >= 8_000, ordinal >= 120 { break }
                    }
                    XCTAssertGreaterThanOrEqual(displacement, 8_000)
                    XCTAssertGreaterThanOrEqual(finalOrdinal, 120)
                    XCTAssertLessThanOrEqual(samples.count, 28)
                    XCTAssertLessThanOrEqual(queries, 58)
                    capture(
                        "Mac composition actual far displacement",
                        "window=\(windowFrame);list=\(nativeFrame);measurement=overlapping-realized-rows;displacement=\(displacement);ordinal=\(finalOrdinal);steps=\(samples.count);queries=\(queries)\n"
                            + samples.joined(separator: "\n"))
                } else {
                    guard requireUncoveredWindow() else { return }
                    native.scroll(byDeltaX: 0, deltaY: -350)
                    guard requireUncoveredWindow() else { return }
                    native.scroll(byDeltaX: 0, deltaY: -350)
                    guard requireUncoveredWindow() else { return }
                    guard let rows = visibleSongs() else {
                        return XCTFail("Lost the foreground window or native Songs geometry")
                    }
                    // Preserve the original 700-point setup and bounded prefix oracle.
                    for row in rows.prefix(32) {
                        let frame = row.frame
                        guard frame.width > 0, frame.height > 0,
                            nativeFrame.contains(frame), windowFrame.contains(frame)
                        else { continue }
                        guard row.enabled, native.buttons[row.title].isHittable else { continue }
                        selected = (row.title, frame)
                        break
                    }
                }
                guard let selected else {
                    return XCTFail(
                        "Must establish an actual fully visible native song within the bounded search"
                    )
                }
                let title = selected.title
                XCTAssertNotEqual(title, "Synthetic Song 001", "Native list must actually scroll")
                let offset = selected.frame.minY - nativeFrame.minY
                capture(
                    "Mac composition original native position",
                    "window=\(windowFrame);list=\(nativeFrame);row=\(title);offset=\(offset)")
                anchor = (title, offset)
            }

            let cycles = positionContract ? (far ? 3 : 2) : 1
            for _ in 0..<cycles {
                let beforeSwitch = positionContract ? compositionFacts() : nil
                selectSource("All")
                let composed = app.descendants(matching: .any)["composed-catalog-list"]
                XCTAssertTrue(composed.waitForExistence(timeout: 5))
                XCTAssertFalse(native.exists)
                XCTAssertEqual(
                    app.searchFields.allElementsBoundByIndex.filter(\.isHittable).count,
                    searchOwners)
                XCTAssertTrue(app.buttons["Manage Local Library"].waitForExistence(timeout: 5))
                selectSource("Local")
                XCTAssertTrue(composed.waitForExistence(timeout: 5))
                XCTAssertFalse(native.exists)
                let local = composed.buttons.matching(
                    NSPredicate(format: "label CONTAINS %@", "Synthetic local metadata 1")
                ).firstMatch
                XCTAssertTrue(local.waitForExistence(timeout: 5))
                if !positionContract {
                    let beforeLocalDetail = compositionFacts()
                    click(local)
                    XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 5))
                    XCTAssertEqual(app.sheets.count, 1)
                    XCTAssertFalse(app.sheets.firstMatch.buttons["Play"].exists)
                    XCTAssertFalse(app.sheets.firstMatch.buttons["Shuffle"].exists)
                    capture("Mac composition metadata-only local detail", "window=\(window.frame)")
                    click(app.sheets.firstMatch.buttons["Done"])
                    XCTAssertTrue(local.waitForExistence(timeout: 5))
                    click(app.buttons["Manage Local Library"])
                    XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 5))
                    XCTAssertTrue(app.sheets.firstMatch.buttons["local-library-refresh"].exists)
                    XCTAssertTrue(app.sheets.firstMatch.staticTexts["local-library-status"].exists)
                    click(app.sheets.firstMatch.buttons["Done"])
                    XCTAssertTrue(local.waitForExistence(timeout: 5))
                    let afterLocalDetail = compositionFacts()
                    XCTAssertEqual(afterLocalDetail["requests"], beforeLocalDetail["requests"])

                } else {
                    _ = compositionFacts()
                }

                selectSource("Jellyfin")
                XCTAssertTrue(native.waitForExistence(timeout: 5))
                XCTAssertFalse(composed.exists)
                XCTAssertEqual(
                    app.searchFields.allElementsBoundByIndex.filter(\.isHittable).count,
                    searchOwners)
                if let (title, offset) = anchor {
                    let restored = native.buttons[title]
                    XCTAssertTrue(restored.waitForExistence(timeout: 5))
                    XCTAssertTrue(
                        restored.isHittable, "Source switching must restore the actual visible row")
                    let restoredOffset = restored.frame.minY - native.frame.minY
                    capture(
                        "Mac composition restored native position",
                        "window=\(window.frame);list=\(native.frame);row=\(title);offset=\(restoredOffset)"
                    )
                    XCTAssertEqual(restoredOffset, offset, accuracy: 2)
                    let afterSwitch = compositionFacts()
                    XCTAssertEqual(
                        afterSwitch["requests"], beforeSwitch?["requests"],
                        "Source round trips must not introduce a hidden adapter read")
                } else {
                    let first = native.buttons["Synthetic Song 001"]
                    XCTAssertTrue(first.waitForExistence(timeout: 5))
                    XCTAssertTrue(first.isHittable)
                }
            }

        }
    }
#endif

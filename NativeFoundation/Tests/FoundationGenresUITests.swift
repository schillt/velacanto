import UIKit
import XCTest

// Methods retain FoundationDownloadsUITests selectors across source organization.
extension FoundationDownloadsUITests {
    struct ArtworkSample {
        let albumTiers: [Int]
        let loads: Set<String>
        let requests: [String]

        func requestsFor(_ kind: String, pixels: Int) -> Int {
            guard let first = loads.first(where: { $0.hasPrefix(kind + " ") }),
                let identity = first.split(separator: " ").dropFirst().first
            else { return 0 }
            return requests.filter { $0 == "\(kind) \(identity) \(pixels)" }.count
        }
    }

    // Compare the actual provider loads by cache identity and rendition. A larger
    // rendition can satisfy a smaller request, while the reverse requires a load.
    func artworkSample(
        _ stage: String, in app: XCUIApplication, albums expectedAlbums: [Int]? = nil,
        artist: Int = 0, playlist: Int = 0, genre: Int = 0
    ) throws -> ArtworkSample {
        openAlphabetFixtureControls(app)
        defer { closeAlphabetFixtureControls(app) }
        let label = app.staticTexts["fixture-artwork-counts"]
        app.buttons["Read artwork counts"].tap()
        let sampled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value BEGINSWITH %@", "sample\n"), object: label)
        XCTAssertEqual(XCTWaiter.wait(for: [sampled], timeout: 6), .completed)
        let detail = try XCTUnwrap(label.value as? String)
        captureDiagnosticText(stage, label.label + "\n" + detail)
        let rows = detail.components(separatedBy: "\n").dropFirst()
        let loads = rows.filter { $0.hasPrefix("load ") }.map { String($0.dropFirst(5)) }
        let requests = rows.filter { $0.hasPrefix("request ") }.map { String($0.dropFirst(8)) }
        // The two Home shelves load independently. A full card already
        // loading at 640 can serve the 160 request. A tile cannot serve 640.
        let firstAlbum = try XCTUnwrap(loads.first { $0.hasPrefix("album ") })
        let albums = expectedAlbums ?? (firstAlbum.hasSuffix(" 640") ? [640] : [160, 640])
        XCTAssertEqual(
            label.label,
            "Album \(albums.count), Artist \(artist), Playlist \(playlist), Genre \(genre)")
        XCTAssertEqual(loads.count, albums.count + artist + playlist + genre)
        XCTAssertEqual(Set(loads).count, loads.count, "Repeated load for the same artwork tier")
        var identities: Set<String> = []
        for kind in ["album", "artist", "playlist", "genre"] {
            let matches = loads.filter { $0.hasPrefix(kind + " ") }
            guard !matches.isEmpty else { continue }
            let keys = Set(matches.compactMap { $0.split(separator: " ").dropFirst().first })
            XCTAssertEqual(keys.count, 1, "All \(kind) loads must share one fixture identity")
            let key = try XCTUnwrap(keys.first)
            XCTAssertTrue(identities.insert(String(key)).inserted, "Distinct sources aliased")
            let sizes = matches.compactMap { $0.split(separator: " ").last.flatMap { Int($0) } }
            XCTAssertTrue(sizes.allSatisfy { [160, 640, 1280, 2048].contains($0) })
            if kind == "album" { XCTAssertEqual(sizes.sorted(), albums) }
            if kind == "artist" { XCTAssertEqual(sizes, [640]) }
        }
        XCTAssertTrue(Set(loads).isSubset(of: Set(requests)), "Unattributed provider load")
        let sample = ArtworkSample(albumTiers: albums, loads: Set(loads), requests: requests)
        XCTAssertGreaterThan(sample.requestsFor("album", pixels: 160), 0)
        XCTAssertGreaterThan(sample.requestsFor("album", pixels: 640), 0)
        return sample
    }

    @objc func testSharedArtistPlaylistAndDistinctGenreArtworkSources() throws {
        continueAfterFailure = false
        let app = launch(
            .init(
                productionShell: true, artworkCache: true, compactFixtureControls: true,
                automaticGenres: true, fixedGenreFreshnessClock: true))
        selectTab("Home", in: app)
        let album = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Fixture Album")
        ).firstMatch
        reveal(album, in: app)
        XCTAssertTrue(album.isHittable)
        let home = try artworkSample("Home album tiers", in: app)
        selectTab("New", in: app)
        let genre = app.buttons["Fixture Genre"]
        reveal(genre, in: app)
        XCTAssertTrue(genre.isHittable)
        // The representative fills the real card, whose width varies by layout.
        let width = try XCTUnwrap(genre.screenshot().image.cgImage).width
        XCTAssertGreaterThan(width, 0)
        let target = [160, 640, 1280, 2048].first { $0 >= width } ?? 2048
        let tiers = target > 640 ? home.albumTiers + [target] : home.albumTiers
        let new = try artworkSample(
            "New genre album tiers", in: app, albums: tiers, artist: 1)
        XCTAssertTrue(home.loads.isSubset(of: new.loads))
        XCTAssertGreaterThan(
            new.requestsFor("album", pixels: target), home.requestsFor("album", pixels: target))
        capture("New genre representative uses album without aliasing genre Primary", in: app)

        selectTab("Library", in: app)
        tapVisibleCenter(app.buttons["library-category-artists"], in: app)
        XCTAssertTrue(app.navigationBars["Artists"].waitForExistence(timeout: 5))
        let artist = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Fixture Artist")
        ).firstMatch
        XCTAssertTrue(artist.waitForExistence(timeout: 5) && artist.isHittable)
        let artists = try artworkSample(
            "Shared artist tiers", in: app, albums: tiers, artist: 1)
        XCTAssertEqual(artists.loads, new.loads)
        XCTAssertGreaterThan(
            artists.requestsFor("artist", pixels: 160), new.requestsFor("artist", pixels: 160))
        capture("Shared artist artwork", in: app)
        tapGenreNavigationButton("BackButton", on: "Artists", in: app)
        tapVisibleCenter(app.buttons["library-category-playlists"], in: app)
        XCTAssertTrue(app.navigationBars["Playlists"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["View Fixture Playlist"].waitForExistence(timeout: 5))
        let playlists = try artworkSample(
            "Shared playlist tiers", in: app, albums: tiers, artist: 1, playlist: 1)
        XCTAssertTrue(artists.loads.isSubset(of: playlists.loads))
        capture("Shared playlist artwork", in: app)
        tapGenreNavigationButton("BackButton", on: "Playlists", in: app)

        selectTab("Search", in: app)
        if app.buttons["search-dismiss-keyboard"].exists {
            app.buttons["search-dismiss-keyboard"].tap()
        }
        XCTAssertFalse(app.buttons["primary-genres-build"].exists)
        XCTAssertTrue(app.buttons["Fixture Genre"].waitForExistence(timeout: 5))
        let search = try artworkSample(
            "Search genre Primary", in: app, albums: tiers, artist: 1, playlist: 1, genre: 1)
        XCTAssertTrue(playlists.loads.isSubset(of: search.loads))
        capture("Search genre Primary shares its identity independently of New", in: app)
    }

    @objc func testGenresPrepareAutomaticallyWithoutManualBuild() {
        continueAfterFailure = false
        let app = launch(
            .init(
                productionShell: true, compactFixtureControls: true,
                primaryGenres: true, automaticGenres: true))
        selectTab("Library", in: app)
        tapVisibleCenter(app.buttons["library-category-genres"], in: app)
        XCTAssertTrue(app.navigationBars["Genres"].waitForExistence(timeout: 5))
        let genre = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Fixture Genre")
        ).firstMatch
        XCTAssertTrue(
            genre.waitForExistence(timeout: 10),
            "First-launch genres must not require the Build button")
        XCTAssertFalse(app.buttons["Rebuild Genres"].exists)
        XCTAssertFalse(app.buttons["Cancel indexing"].exists)
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Indexed "))
                .firstMatch.exists)
        selectTab("Search", in: app)
        if app.buttons["search-dismiss-keyboard"].exists {
            app.buttons["search-dismiss-keyboard"].tap()
        }
        XCTAssertTrue(app.buttons["Fixture Genre"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Rebuild Genres"].exists)
        XCTAssertFalse(app.buttons["Cancel indexing"].exists)
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Indexed "))
                .firstMatch.exists)
        capture("Automatic genres browse without maintenance in Search and Library", in: app)
        openGenreLibrarySettings(in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["settings-genres-last-updated"]
                .waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["settings-rebuild-genres"].exists)
        XCTAssertFalse(app.buttons["settings-refresh-library"].exists)
        capture("Library Settings shows the completed automatic genre update", in: app)
        closeGenreLibrarySettings(in: app)
    }

    @objc func testOpeningGenresPreparesMissingIndexWithoutLaunchPreparation() {
        continueAfterFailure = false
        let app = launch(
            .init(productionShell: true, compactFixtureControls: true, primaryGenres: true))
        selectTab("Library", in: app)
        readGenreCounts("metadata 0 returned 0", in: app)
        tapVisibleCenter(app.buttons["library-category-genres"], in: app)
        XCTAssertTrue(app.navigationBars["Genres"].waitForExistence(timeout: 5))
        let genre = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Fixture Genre")
        ).firstMatch
        XCTAssertTrue(genre.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Rebuild Genres"].exists)
        let appSize = app.frame.size
        let window = app.windows.firstMatch
        let windowSize = window.exists ? window.frame.size : nil
        let windowDescription = windowSize.map { "\($0.width) × \($0.height) pt" } ?? "unavailable"
        captureDiagnosticText(
            "Genres viewport",
            "App \(appSize.width) × \(appSize.height) pt\nFirst scene window \(windowDescription)")
    }

    private func openGenreLibrarySettings(in app: XCUIApplication) {
        selectTab("Home", in: app)
        tapNativeChrome(app.buttons["Profile and settings"], in: app)
        XCTAssertTrue(app.navigationBars["Profile & Settings"].waitForExistence(timeout: 5))
        tapVisibleCenter(app.buttons["Library Settings"], in: app)
        XCTAssertTrue(app.navigationBars["Library Settings"].waitForExistence(timeout: 5))
    }

    private func tapGenreNavigationButton(
        _ name: String, on screen: String, in app: XCUIApplication
    ) {
        XCTAssertTrue(app.navigationBars[screen].exists)
        tapNativeChrome(mainWindow(in: app).buttons[name], in: app)
    }

    private func closeGenreLibrarySettings(in app: XCUIApplication) {
        tapGenreNavigationButton("BackButton", on: "Library Settings", in: app)
        XCTAssertTrue(app.navigationBars["Profile & Settings"].waitForExistence(timeout: 5))
        tapGenreNavigationButton("Done", on: "Profile & Settings", in: app)
    }

    private func readGenreCounts(_ expected: String, in app: XCUIApplication, release: Bool = false)
    {
        openAlphabetFixtureControls(app)
        if release { app.buttons["Release primary genre metadata"].tap() }
        let counts = app.staticTexts["fixture-primary-genre-counts"]
        XCTAssertFalse(
            counts.exists && counts.label == expected, "A new fixture sample is required")
        app.buttons["Read primary genre counts"].tap()
        let proof = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", expected), object: counts)
        XCTAssertEqual(XCTWaiter.wait(for: [proof], timeout: 5), .completed)
        closeAlphabetFixtureControls(app)
    }

    @objc func testCancelledAutomaticGenrePreparationRetriesFromGenresAndIgnoresLateResponse() {
        continueAfterFailure = false
        let app = launch(
            .init(
                productionShell: true, compactFixtureControls: true, primaryGenres: true,
                heldPrimaryGenreMetadata: true, automaticGenres: true,
                fixedGenreFreshnessClock: true))
        openGenreLibrarySettings(in: app)
        let cancel = app.buttons["settings-cancel-genres"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["0 songs checked"].exists)
        tapNativeChrome(cancel, in: app)
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["settings-rebuild-genres"].exists)
        XCTAssertFalse(app.buttons["settings-refresh-library"].exists)
        closeGenreLibrarySettings(in: app)
        readGenreCounts("metadata 1 returned 0", in: app)
        selectTab("Library", in: app)
        tapVisible(app.buttons["library-category-genres"], in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["library-index-genre"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Fixture Rare Genre"].exists)
        tapVisible(app.buttons["primary-genres-retry"], in: app)
        let libraryGenre = app.buttons.matching(
            NSPredicate(
                format: "label == %@ OR label BEGINSWITH %@",
                "Fixture Genre", "View Fixture Genre")
        ).firstMatch
        XCTAssertTrue(libraryGenre.waitForExistence(timeout: 5))
        let other = app.buttons.matching(
            NSPredicate(
                format: "label == %@ OR label BEGINSWITH %@",
                "Fixture Other Genre", "View Fixture Other Genre")
        ).firstMatch
        XCTAssertTrue(other.exists)
        XCTAssertFalse(app.staticTexts["Fixture Rare Genre"].exists)
        readGenreCounts("metadata 2 returned 2", in: app, release: true)
        XCTAssertTrue(libraryGenre.exists)
        XCTAssertFalse(
            app.staticTexts["Fixture Rare Genre"].exists,
            "Late cancelled rare-only metadata cannot replace the accepted primary set")
        selectTab("Search", in: app)
        if app.buttons["search-dismiss-keyboard"].exists {
            app.buttons["search-dismiss-keyboard"].tap()
        }
        XCTAssertTrue(app.buttons["Fixture Genre"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Fixture Other Genre"].exists)
        XCTAssertFalse(app.buttons["Fixture Rare Genre"].exists)
        readGenreCounts("metadata 2 returned 2", in: app)
        capture(
            "Cancelled preparation recovers from Genres and shares one Search and Library snapshot",
            in: app)
    }

    @objc func testPrimaryGenreSeededQueryClearsAndColdDownloadedDestinationUsesCanonicalSongs() {
        continueAfterFailure = false
        let app = launch(
            .init(
                productionShell: true, canonicalDownloadState: "full", compactFixtureControls: true,
                primaryGenres: true, primaryGenreScopedQuery: true, automaticGenres: true,
                fixedGenreFreshnessClock: true))
        selectTab("Search", in: app)
        if app.buttons["search-dismiss-keyboard"].exists {
            app.buttons["search-dismiss-keyboard"].tap()
        }
        XCTAssertFalse(app.buttons["primary-genres-build"].exists)
        XCTAssertTrue(app.buttons["Fixture Genre"].waitForExistence(timeout: 5))
        let search = app.textFields["Search music"]
        tapNativeChrome(search, in: app)
        search.typeText("Fixture Genre")
        app.buttons["search-dismiss-keyboard"].tap()
        tapVisible(app.buttons["See all genres"], in: app)
        let scoped = app.searchFields["Search genres"]
        for _ in 0..<16 {
            if scoped.exists && scoped.isHittable { break }
            scrollContent(in: app, upward: false)
        }
        XCTAssertTrue(scoped.waitForExistence(timeout: 5))
        XCTAssertEqual(scoped.value as? String, "Fixture Genre")
        tapNativeChrome(scoped, in: app)
        scoped.typeText(
            String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Fixture Genre".count))
        let other = app.buttons.matching(
            NSPredicate(
                format: "label == %@ OR label BEGINSWITH %@",
                "Fixture Other Genre", "View Fixture Other Genre")
        ).firstMatch
        let closeSearch = app.navigationBars["Genres"].buttons["Close"]
        if closeSearch.exists { tapNativeChrome(closeSearch, in: app) }
        reveal(other, in: app)
        XCTAssertTrue(other.exists, "Clearing seeded query must clear the filter")
        let genre = app.buttons.matching(
            NSPredicate(
                format: "label == %@ OR label BEGINSWITH %@",
                "Fixture Genre", "View Fixture Genre")
        ).firstMatch
        tapVisible(genre, in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["primary-genre-songs"].waitForExistence(timeout: 5))
        selectCanonicalGenreContent("Tracks", title: "Fixture Genre", in: app)
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture Tone"))
                .firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Primary Song 2"))
                .firstMatch.exists,
            "Online destination must include song-only genres without album tags")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.staticTexts["Canonical fixture ready"].waitForExistence(timeout: 15))
        selectTab("Library", in: app)
        readGenreCounts("metadata 0 returned 0", in: app)
        tapVisible(app.buttons["library-category-genres"], in: app)
        let restored = app.buttons.matching(
            NSPredicate(
                format: "label == %@ OR label BEGINSWITH %@",
                "Fixture Genre", "View Fixture Genre")
        ).firstMatch
        XCTAssertTrue(restored.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["primary-genres-build"].exists)
        readGenreCounts("metadata 1 returned 1", in: app)
        openAlphabetFixtureControls(app)
        app.switches["Simulate unavailable network"].switches.firstMatch.tap()
        closeAlphabetFixtureControls(app)
        tapVisible(restored, in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["primary-genre-songs"].waitForExistence(timeout: 5))
        selectCanonicalGenreContent("Tracks", title: "Fixture Genre", in: app)
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture Tone"))
                .firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Primary Song 2"))
                .firstMatch.exists, "Offline destination contains only ready canonical members")
        readGenreCounts("metadata 1 returned 1", in: app)
        capture("Cold downloaded primary genre resolves songs without a prior album page", in: app)
    }

    @objc func testHomeAutomaticGenrePreviewCardsRenderAcrossSiblingShelvesAndTabReentry() {
        continueAfterFailure = false
        let app = launch(
            .init(
                productionShell: true, canonicalDownloadState: "full", compactFixtureControls: true,
                primaryGenres: true, automaticGenres: true))
        selectTab("Library", in: app)
        tapVisibleCenter(app.buttons["library-category-genres"], in: app)
        for title in ["Fixture Genre", "Fixture Other Genre"] {
            XCTAssertTrue(
                app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title))
                    .firstMatch.waitForExistence(timeout: 10),
                "The canonical snapshot must contain both eligible genres before Home proof")
        }
        selectTab("Home", in: app)
        XCTAssertFalse(app.buttons["primary-genres-build"].exists)
        for pass in 0..<2 {
            for (id, title) in [("genre", "Fixture Genre"), ("other-genre", "Fixture Other Genre")]
            {
                let heading = app.buttons["home-shelf-" + title]
                revealHomeGenrePreview(heading, in: app)
                let card = app.buttons["home-genre-album-" + id + "-album"]
                XCTAssertTrue(
                    card.waitForExistence(timeout: 10),
                    "Automatic publication must render preview albums for every eligible shelf")
                revealHomeGenrePreview(card, in: app)
                XCTAssertTrue(card.isHittable)
                XCTAssertGreaterThanOrEqual(card.frame.width, 140)
                XCTAssertGreaterThanOrEqual(card.frame.height, 144)
                XCTAssertTrue(app.frame.contains(CGPoint(x: card.frame.midX, y: card.frame.midY)))
                capture("Home \(title) populated preview pass \(pass)", in: app)
            }
            if pass == 0 {
                // Expand a minimized tab bar only when it exposes Home.
                // On Duo, selectTab resolves both controls outside the tab bar.
                if app.tabBars.buttons["Home"].exists && !app.tabBars.buttons["Library"].exists {
                    tapNativeChrome(app.tabBars.buttons["Home"], in: app)
                }
                selectTab("Library", in: app)
                selectTab("Home", in: app)
            }
        }
    }

    private func selectCanonicalGenreContent(
        _ content: String, title: String, in app: XCUIApplication
    ) {
        let picker = app.segmentedControls["primary-genre-content-picker"]
        XCTAssertTrue(
            picker.waitForExistence(timeout: 5), "\(title) must show its segmented control")
        XCTAssertTrue(picker.isHittable, "Genre choices must be visible without opening a menu")
        let navigation = app.navigationBars[title]
        XCTAssertTrue(navigation.exists)
        XCTAssertTrue(
            navigation.frame.contains(CGPoint(x: picker.frame.midX, y: picker.frame.midY)),
            "The icon segments belong in the native title bar")
        XCTAssertTrue(app.buttons["primary-genre-sort-filter"].isHittable)
        for choice in ["Albums", "Tracks", "Artists"] {
            XCTAssertTrue(picker.buttons[choice].exists)
        }
        let choice = picker.buttons[content]
        choice.tap()
        XCTAssertTrue(picker.buttons[content].isSelected)
        capture("Genre segmented control selected \(content)", in: app)
    }

    private func revealHomeGenrePreview(_ element: XCUIElement, in app: XCUIApplication) {
        let scroll = app.scrollViews["foundation-home-scroll"]
        XCTAssertTrue(scroll.exists)
        for _ in 0..<6 {
            let viewport = scroll.frame.intersection(app.frame)
            let visible = viewport.insetBy(dx: 0, dy: 100)
            let frame = element.exists ? element.frame : .zero
            if frame.width > 0, frame.height > 0,
                visible.contains(CGPoint(x: frame.midX, y: frame.midY)), element.isHittable
            {
                return
            }
            let upward = frame.height == 0 || frame.midY >= visible.midY
            let start = scroll.coordinate(
                withNormalizedOffset: CGVector(dx: 0.5, dy: upward ? 0.75 : 0.3))
            let end = scroll.coordinate(
                withNormalizedOffset: CGVector(dx: 0.5, dy: upward ? 0.3 : 0.75))
            start.press(forDuration: 0.1, thenDragTo: end)
        }
        capture("Home genre preview target missing after bounded scroll", in: app)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "Home genre preview bounded scroll hierarchy"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
        XCTFail("Home must render and expose every eligible genre preview target")
    }

    @objc func testHomeAutomaticallyPreparedGenresOpenCanonicalSongMembership() {
        continueAfterFailure = false
        let app = launch(
            .init(
                productionShell: true, canonicalDownloadState: "full", compactFixtureControls: true,
                primaryGenres: true, automaticGenres: true))
        selectTab("Home", in: app)
        let shelf = app.buttons["home-shelf-Fixture Genre"]
        XCTAssertFalse(app.buttons["primary-genres-build"].exists)
        revealHomeGenrePreview(shelf, in: app)
        XCTAssertTrue(shelf.waitForExistence(timeout: 10))
        shelf.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["primary-genre-songs"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["View Fixture Album"].waitForExistence(timeout: 5))
        let picker = app.segmentedControls["primary-genre-content-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertTrue(picker.isHittable)
        XCTAssertTrue(picker.buttons["Albums"].isSelected)
        selectCanonicalGenreContent("Artists", title: "Fixture Genre", in: app)
        XCTAssertTrue(app.buttons["View Fixture Artist"].waitForExistence(timeout: 5))
        selectCanonicalGenreContent("Albums", title: "Fixture Genre", in: app)
        XCTAssertTrue(app.buttons["View Fixture Album"].waitForExistence(timeout: 5))
        selectCanonicalGenreContent("Tracks", title: "Fixture Genre", in: app)
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Primary Song 2"))
                .firstMatch.exists, "Home genre routes must preserve song-only canonical membership"
        )
        selectCanonicalGenreContent("Albums", title: "Fixture Genre", in: app)
        XCTAssertTrue(app.buttons["View Fixture Album"].waitForExistence(timeout: 5))
        capture("Home automatic genres use visible native segments and canonical content", in: app)
    }

    @objc func testNewAndPinnedGenresUseCanonicalSongDestinationsWithoutAlbumGenreQueries() {
        continueAfterFailure = false
        let app = launch(
            .init(
                productionShell: true, canonicalDownloadState: "full", compactFixtureControls: true,
                primaryGenres: true, automaticGenres: true, fixedGenreFreshnessClock: true))
        selectTab("Search", in: app)
        if app.buttons["search-dismiss-keyboard"].exists {
            app.buttons["search-dismiss-keyboard"].tap()
        }
        XCTAssertFalse(app.buttons["primary-genres-build"].exists)
        XCTAssertTrue(app.buttons["Fixture Genre"].waitForExistence(timeout: 5))
        selectTab("New", in: app)
        tapVisible(app.buttons["Fixture Genre"], in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["primary-genre-songs"].waitForExistence(timeout: 5))
        selectCanonicalGenreContent("Tracks", title: "Fixture Genre", in: app)
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Primary Song 2"))
                .firstMatch.exists,
            "New must navigate canonical songs even without album genre tags")
        selectTab("Library", in: app)
        tapVisible(app.buttons["library-category-genres"], in: app)
        tapVisible(app.buttons["Actions for Fixture Genre"], in: app)
        let pin = app.buttons["Pin"]
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        pin.tap()
        tapGenreNavigationButton("BackButton", on: "Genres", in: app)
        XCTAssertTrue(app.buttons["library-category-genres"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Pinned"].exists)
        let pinned = app.buttons["Fixture Genre"]
        tapVisible(pinned, in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["primary-genre-songs"].waitForExistence(timeout: 5))
        selectCanonicalGenreContent("Tracks", title: "Fixture Genre", in: app)
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Primary Song 2"))
                .firstMatch.exists,
            "Saved genre pin must resolve the current canonical descriptor")
        openAlphabetFixtureControls(app)
        app.buttons["Read primary genre counts"].tap()
        let census = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "metadata 1 returned 1"),
            object: app.staticTexts["fixture-primary-genre-counts"])
        XCTAssertEqual(XCTWaiter.wait(for: [census], timeout: 5), .completed)
        closeAlphabetFixtureControls(app)
        capture("New and pinned genres share canonical song membership", in: app)
    }
}

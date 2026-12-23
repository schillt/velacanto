#if DEBUG && FOUNDATION_ISOLATED_TEST_HOST && os(macOS)
    import AVFoundation
    import Combine
    import Foundation
    import ImageIO
    import JellyfinAPI
    import XCTest

    @testable import VelacantoFoundation

    @MainActor
    final class FoundationIsolatedHomePerformanceTests: XCTestCase {
        func testAdmissionRequiresExactHostBothFlagsAndValidUUID() throws {
            let arguments = ["-foundationTesting", "-foundationHomePerformance"]
            let environment = ["FOUNDATION_UI_RUN_ID": UUID().uuidString]
            let bundle = "com.chameleonenterprise.velacanto.isolationtesting"
            XCTAssertNotNil(
                FoundationHomePerformanceContext.admitted(
                    arguments: arguments, environment: environment, bundle: bundle))
            for invalidBundle in [
                nil, "com.chameleonenterprise.velacanto",
                "com.chameleonenterprise.velacanto.uitesting",
            ] {
                XCTAssertNil(
                    FoundationHomePerformanceContext.admitted(
                        arguments: arguments, environment: environment, bundle: invalidBundle))
            }
            for invalidArguments in [[], [arguments[0]], [arguments[1]]] {
                XCTAssertNil(
                    FoundationHomePerformanceContext.admitted(
                        arguments: invalidArguments, environment: environment, bundle: bundle))
            }
            for invalidEnvironment in [[:], ["FOUNDATION_UI_RUN_ID": "../unsafe"]] {
                XCTAssertNil(
                    FoundationHomePerformanceContext.admitted(
                        arguments: arguments, environment: invalidEnvironment, bundle: bundle))
            }
        }

        func testCompositionRequiresDedicatedOptInAndOrdinaryContextStaysOff() throws {
            let flags = ["-foundationTesting", "-foundationHomePerformance"]
            let extra = FoundationHomePerformanceContext.compositionArgument
            let environment = ["FOUNDATION_UI_RUN_ID": UUID().uuidString]
            let bundle = "com.chameleonenterprise.velacanto.isolationtesting"
            let ordinary = try XCTUnwrap(
                FoundationHomePerformanceContext.admitted(
                    arguments: flags, environment: environment, bundle: bundle))
            XCTAssertFalse(ordinary.composition)
            XCTAssertThrowsError(try FoundationHomeCompositionFixture(context: ordinary))
            let composition = try XCTUnwrap(
                FoundationHomePerformanceContext.admitted(
                    arguments: flags + [extra], environment: environment, bundle: bundle))
            XCTAssertTrue(composition.composition)
            XCTAssertEqual(composition.root, ordinary.root)
            XCTAssertEqual(composition.suite, ordinary.suite)
            for invalid in [[extra], [flags[0], extra], [flags[1], extra]] {
                XCTAssertNil(
                    FoundationHomePerformanceContext.admitted(
                        arguments: invalid, environment: environment, bundle: bundle))
            }
            XCTAssertNil(
                FoundationHomePerformanceContext.admitted(
                    arguments: flags + [extra], environment: environment,
                    bundle: "com.chameleonenterprise.velacanto"))
            XCTAssertNil(
                FoundationHomePerformanceContext.admitted(
                    arguments: flags + [extra], environment: ["FOUNDATION_UI_RUN_ID": "../unsafe"],
                    bundle: bundle))
        }

        func testCompositionOwnsTwoProtectedCachedRecordsAndClosesBeforeRootCleanup() async throws {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            let context = try XCTUnwrap(
                FoundationHomePerformanceContext.admitted(
                    arguments: [
                        "-foundationTesting", "-foundationHomePerformance",
                        FoundationHomePerformanceContext.compositionArgument,
                    ], environment: ["FOUNDATION_UI_RUN_ID": UUID().uuidString],
                    bundle: "com.chameleonenterprise.velacanto.isolationtesting", base: base))
            let defaults = try XCTUnwrap(UserDefaults(suiteName: context.suite))
            try context.prepare()
            let fixture = try FoundationHomeCompositionFixture(context: context)
            try await fixture.prepare()
            let catalog = try XCTUnwrap(fixture.model.catalog)
            XCTAssertEqual(catalog.state, .ready)
            XCTAssertEqual(catalog.records.count, 2)
            XCTAssertEqual(Set(catalog.records.map(\.id)).count, 2)
            XCTAssertFalse(fixture.workIsActive)
            let storage = context.root.appendingPathComponent("composition/private-index")
            let selection = storage.appendingPathComponent("selection.json")
            let index = storage.appendingPathComponent("catalogs")
                .appendingPathComponent(catalog.sourceID.uuidString + ".json")
            let prior = try Data(contentsOf: index)
            for file in [selection, index] {
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .complete)
            }
            XCTAssertTrue(fixture.beginClosing())
            XCTAssertFalse(fixture.beginClosing())
            XCTAssertTrue(fixture.closing)
            await fixture.model.refresh().value
            XCTAssertEqual(fixture.model.catalog?.state, .unavailable)
            XCTAssertEqual(fixture.model.catalog?.records.count, 2)
            XCTAssertEqual(try Data(contentsOf: index), prior)
            do {
                try await fixture.prepare()
                XCTFail("A closing proof cannot create another selection or source")
            } catch { XCTAssertEqual(FoundationLibraryError.category(error), .unavailable) }
            try await fixture.finishClosing()
            XCTAssertFalse(FileManager.default.fileExists(atPath: selection.path))
            try context.removeOwnedData(defaults: defaults)
            XCTAssertFalse(FileManager.default.fileExists(atPath: context.root.path))
            try FileManager.default.removeItem(at: base)
        }

        func testCatalogIsBoundedAndImagesHaveRequestedRealisticDimensions() async throws {
            let catalog = try FoundationHomePerformanceCatalog()
            let base =
                "https://synthetic.invalid/Items?IncludeItemTypes=Audio&StartIndex=0&Limit=200"
            let (bytes, _) = try await catalog.load(
                URLRequest(url: try XCTUnwrap(URL(string: base))))
            let envelope = try XCTUnwrap(
                JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let items = try XCTUnwrap(envelope["Items"] as? [[String: Any]])
            XCTAssertEqual(items.count, 160)
            XCTAssertEqual(envelope["TotalRecordCount"] as? Int, 160)
            XCTAssertEqual(Set(items.compactMap { $0["Id"] as? String }).count, 160)
            XCTAssertTrue(
                items.allSatisfy { item in
                    (item["UserData"] as? [String: Any])?["Key"] as? String == item["Id"] as? String
                })
            for side in [160, 640] {
                let url = try XCTUnwrap(
                    URL(
                        string: "https://synthetic.invalid/Items/"
                            + FoundationHomePerformanceCatalog.identity(100)
                            + "/Images/Primary?MaxWidth=\(side)"))
                let (image, _) = try await catalog.load(URLRequest(url: url))
                let source = try XCTUnwrap(CGImageSourceCreateWithData(image as CFData, nil))
                let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
                XCTAssertEqual(decoded.width, side)
                XCTAssertEqual(decoded.height, side)
                XCTAssertLessThanOrEqual(image.count, 256 * 1_024)
            }
            let invalidRoutes: [(String, FoundationLibraryError)] = [
                ("https://example.com/Items", .unavailable), ("file:///Items", .unavailable),
                ("https://synthetic.invalid/Unknown", .unavailable),
                ("https://synthetic.invalid/Items?Limit=999999", .invalidResponse),
                ("https://synthetic.invalid/Items?ids=not-canonical", .invalidResponse),
                (
                    "https://synthetic.invalid/Items?ids="
                        + FoundationHomePerformanceCatalog.identity(999_999), .invalidResponse
                ),
                (
                    "https://synthetic.invalid/Items?ids="
                        + FoundationHomePerformanceCatalog.identity(1_000) + "&ids="
                        + FoundationHomePerformanceCatalog.identity(1_000), .invalidResponse
                ),
                (
                    "https://synthetic.invalid/Items?"
                        + (0..<51).map {
                            "ids=" + FoundationHomePerformanceCatalog.identity(1_000 + $0)
                        }.joined(separator: "&"), .invalidResponse
                ),
                (
                    "https://synthetic.invalid/Playlists/"
                        + FoundationHomePerformanceCatalog.identity(705)
                        + "/Items?UserId=" + FoundationHomePerformanceCatalog.userID,
                    .invalidResponse
                ),
                (
                    "https://synthetic.invalid/Playlists/"
                        + FoundationHomePerformanceCatalog.identity(700)
                        + "/Items?Limit=101&UserId=" + FoundationHomePerformanceCatalog.userID,
                    .invalidResponse
                ),
            ]
            for (address, expected) in invalidRoutes {
                do {
                    _ = try await catalog.load(URLRequest(url: try XCTUnwrap(URL(string: address))))
                    XCTFail("Unsupported route must fail locally without fallback")
                } catch { XCTAssertEqual(FoundationLibraryError.category(error), expected) }
            }
            let rejected = await catalog.rejected
            XCTAssertEqual(rejected, 10)
            let library = FoundationJellyfinLibrary(
                session: .init(
                    serverURL: URL(string: "https://synthetic.invalid")!, accessToken: "synthetic",
                    userID: FoundationHomePerformanceCatalog.userID, deviceID: UUID().uuidString),
                load: { try await catalog.load($0) })
            let census: FoundationPrimaryGenreMetadataPage
            do { census = try await library.primaryGenreMetadataPage(startIndex: 0) } catch {
                let shape = await catalog.lastResponseShape
                let decoded = Self.decodeDiagnostic(await catalog.lastJSONResponse)
                XCTFail("Home fixture primaryGenreMetadataPage failed; \(shape); \(decoded)")
                throw error
            }
            XCTAssertEqual(census.total, 160)
            XCTAssertEqual(census.songs.count, 160)
            XCTAssertNil(census.nextStartIndex)
            let albums: FoundationPage
            do { albums = try await library.recentAlbums(startIndex: 0) } catch {
                let shape = await catalog.lastResponseShape
                let decoded = Self.decodeDiagnostic(await catalog.lastJSONResponse)
                XCTFail("Home fixture recentAlbums failed; \(shape); \(decoded)")
                throw error
            }
            XCTAssertEqual(albums.items.count, 24)
            XCTAssertTrue(albums.items.allSatisfy { $0.kind == .album })
            let maximumIDs = (0..<50).map { FoundationHomePerformanceCatalog.identity(1_000 + $0) }
            let maximumRead = try await library.primaryGenreSongs(ids: maximumIDs)
            XCTAssertEqual(maximumRead.map(\.id), maximumIDs)
            let profile = try await library.profile()
            XCTAssertEqual(profile.name, "Synthetic Account")
            let playlist = try await library.playlistTracks(
                playlistID: FoundationHomePerformanceCatalog.identity(700), startIndex: 0)
            XCTAssertEqual(playlist.items.count, 8)
            XCTAssertNil(playlist.nextStartIndex)
            XCTAssertEqual(playlist.items[0].id, playlist.items[2].id)
            XCTAssertEqual(
                playlist.items.map(\.playlistEntryID),
                (0..<8).map { "synthetic-700-occurrence-\($0)" })
            let secondPlaylist = try await library.playlistTracks(
                playlistID: FoundationHomePerformanceCatalog.identity(701), startIndex: 0)
            XCTAssertNotEqual(secondPlaylist.items[0].id, playlist.items[0].id)
            let genres = FoundationPrimaryGenresModel(library: library, appVersion: "synthetic")
            genres.start()
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while genres.isBuilding, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            if genres.isBuilding {
                genres.cancel()
                XCTFail("Synthetic primary genre preparation did not finish within five seconds")
                throw FoundationLibraryError.unavailable
            }
            await genres.buildCompletion?.value
            XCTAssertNil(genres.errorMessage)
            XCTAssertEqual(genres.record?.snapshot.songCount, 160)
            let record = try XCTUnwrap(genres.record)
            let shelves = record.prominentGenres()
            XCTAssertEqual(shelves.count, 5)
            for genre in shelves {
                let page = try await record.songPage(
                    genreID: genre.id, startIndex: 0, library: library)
                XCTAssertEqual(page.items.count, 32)
                XCTAssertEqual(page.items.map(\.id), record.songIDs(for: genre.id))
                XCTAssertEqual(Set(page.items.map(\.id)).count, 32)
                XCTAssertTrue(page.items.allSatisfy { $0.genres.contains { $0.id == genre.id } })
                XCTAssertNil(page.nextStartIndex)
                XCTAssertEqual(
                    FoundationPrimaryGenreContent.albums.items(
                        in: page.items, source: record.snapshot.scope.source
                    ).count, 8)
            }
            let afterSupportedReads = await catalog.rejected
            XCTAssertEqual(
                afterSupportedReads, rejected, "Supported fixture reads must not be rejected")
            await genres.retireAndDrain().value
            let silence = FoundationHomePerformanceCatalog.silentWAV()
            XCTAssertEqual(silence.prefix(4), Data("RIFF".utf8))
            XCTAssertEqual(silence.count, 44 + 120 * 8_000 * 2)
        }

        /// Diagnose this exact synthetic response without changing production decoding or guards.
        private static func decodeDiagnostic(_ data: Data?) -> String {
            guard let data, data.count <= 1_024 * 1_024 else { return "no bounded JSON response" }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .custom { decoder in
                let text = try decoder.singleValueContainer().decode(String.self)
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = formatter.date(from: text) { return date }
                formatter.formatOptions = [.withInternetDateTime]
                guard let date = formatter.date(from: text) else {
                    throw FoundationLibraryError.invalidResponse
                }
                return date
            }
            do {
                let result = try decoder.decode(BaseItemDtoQueryResult.self, from: data)
                let entries = result.items ?? []
                let types = entries.filter { $0.type == .audio }.count
                let ids = entries.filter { $0.id.map(FoundationJellyfinLibrary.validID) == true }
                    .count
                let missingGenres = entries.filter { $0.genres == nil || $0.genreItems == nil }
                    .count
                let invalidReferences = entries.flatMap { $0.genreItems ?? [] }.filter {
                    $0.id.map(FoundationJellyfinLibrary.validID) != true
                        || $0.name?.isEmpty != false
                }.count
                let mismatches = entries.filter { entry in
                    Set((entry.genres ?? []).filter { !$0.isEmpty })
                        != Set((entry.genreItems ?? []).compactMap(\.name))
                }.count
                return
                    "DTOdecoded;items=\(entries.count);audio=\(types);validIDs=\(ids);missingGenres=\(missingGenres);badReferences=\(invalidReferences);genreMismatch=\(mismatches);start=\(result.startIndex ?? -1);total=\(result.totalRecordCount ?? -1)"
            } catch {
                func path(_ context: DecodingError.Context) -> String {
                    context.codingPath.prefix(12).map { String($0.stringValue.prefix(64)) }.joined(
                        separator: ".")
                }
                switch error {
                case DecodingError.typeMismatch(_, let context):
                    return "DTOtypeMismatch at " + path(context)
                case DecodingError.valueNotFound(_, let context):
                    return "DTOvalueNotFound at " + path(context)
                case DecodingError.keyNotFound(let key, let context):
                    return "DTOkeyNotFound at " + path(context) + "." + key.stringValue
                case DecodingError.dataCorrupted(let context):
                    return "DTOdataCorrupted at " + path(context)
                default: return "DTOdecodeFailure without DecodingError path"
                }
            }
        }

        func testMissingLocalMediaCannotPublishRemotePlaybackResource() async throws {
            let catalog = try FoundationHomePerformanceCatalog()
            let library = FoundationJellyfinLibrary(
                session: .init(
                    serverURL: URL(string: "https://synthetic.invalid")!, accessToken: "synthetic",
                    userID: FoundationHomePerformanceCatalog.userID, deviceID: UUID().uuidString),
                load: { try await catalog.load($0) })
            do {
                _ = try await library.playbackResource(
                    for: FoundationHomePerformanceCatalog.firstTrack)
                XCTFail("Synthetic metadata must never provide a remote media fallback")
            } catch { XCTAssertEqual(FoundationLibraryError.category(error), .unavailable) }
        }

        func testOwnPlayerObserversPublishRealLocalClockAndRetireWithoutLateUpdates() async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString, isDirectory: true)
            try FoundationDownloadStorage.prepare(directory)
            let file = directory.appendingPathComponent("synthetic-silence.wav")
            try FoundationHomePerformanceCatalog.silentWAV().write(to: file, options: .atomic)
            try FoundationDownloadStorage.protect(file)
            let player = FoundationPlayer(
                resolve: { _ in file }, activateSession: {}, deactivateSession: {},
                sessionLane: FoundationPlayer.SessionLane(), observeSystemEvents: false)
            defer {
                player.detachIsolatedHomePlaybackObservers()
                player.stop()
                try? FileManager.default.removeItem(at: directory)
            }
            XCTAssertTrue(player.attachIsolatedHomePlaybackObservers())
            XCTAssertTrue(player.attachIsolatedHomePlaybackObservers(), "Attach must be idempotent")
            let playing = XCTestExpectation(description: "Own native player reaches playing")
            let firstClock = XCTestExpectation(
                description: "Own native clock advances continuously")
            let stateSubscription = player.$state.filter { $0 == .playing }.first().sink { _ in
                playing.fulfill()
            }
            let clockSubscription = player.$elapsed.filter { $0 >= 0.5 }.first().sink { _ in
                firstClock.fulfill()
            }
            defer {
                stateSubscription.cancel()
                clockSubscription.cancel()
            }
            player.setQueue([FoundationHomePerformanceCatalog.firstTrack], selectedIndex: 0)
            let occurrence = try XCTUnwrap(player.selectedEntryID)
            let initialResult = await XCTWaiter.fulfillment(of: [playing, firstClock], timeout: 10)
            XCTAssertEqual(initialResult, .completed)
            XCTAssertEqual(player.nativePlayer.currentItem?.status, .readyToPlay)
            XCTAssertEqual(player.nativePlayer.timeControlStatus, .playing)
            XCTAssertGreaterThanOrEqual(player.nativePlayer.currentTime().seconds, 0.5)
            XCTAssertEqual(player.selectedEntryID, occurrence)
            player.pause()
            let pausedPosition = player.elapsed
            XCTAssertFalse(player.wantsPlayback)
            XCTAssertEqual(player.state, .paused)
            let pausedAdvance = XCTestExpectation(description: "Paused clock must not advance")
            pausedAdvance.isInverted = true
            let pausedSubscription = player.$elapsed.filter { abs($0 - pausedPosition) > 0.1 }.sink
            { _ in
                pausedAdvance.fulfill()
            }
            defer { pausedSubscription.cancel() }
            let pausedResult = await XCTWaiter.fulfillment(of: [pausedAdvance], timeout: 1.2)
            XCTAssertEqual(pausedResult, .completed)
            XCTAssertEqual(player.elapsed, pausedPosition, accuracy: 0.1)
            pausedSubscription.cancel()
            let resumed = XCTestExpectation(description: "Same occurrence resumes native clock")
            let resumeSubscription = player.$elapsed.filter { $0 >= pausedPosition + 0.5 }.first()
                .sink { _ in
                    resumed.fulfill()
                }
            defer { resumeSubscription.cancel() }
            player.play()
            let resumedResult = await XCTWaiter.fulfillment(of: [resumed], timeout: 10)
            XCTAssertEqual(resumedResult, .completed)
            XCTAssertEqual(player.selectedEntryID, occurrence)
            XCTAssertEqual(player.state, .playing)
            player.detachIsolatedHomePlaybackObservers()
            player.detachIsolatedHomePlaybackObservers()
            let retiredClock = XCTestExpectation(
                description: "Detached callbacks cannot publish clock")
            retiredClock.isInverted = true
            let retiredSubscription = player.$elapsed.dropFirst().sink { _ in retiredClock.fulfill()
            }
            defer { retiredSubscription.cancel() }
            let retiredResult = await XCTWaiter.fulfillment(of: [retiredClock], timeout: 1.2)
            XCTAssertEqual(retiredResult, .completed)
            retiredSubscription.cancel()
            player.stop()
            try FileManager.default.removeItem(at: directory)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }

        func testOwnedCleanupPreservesUnrelatedDataAndRejectsWrongMarkerAndReuse() throws {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            let context = try XCTUnwrap(
                FoundationHomePerformanceContext.admitted(
                    arguments: ["-foundationTesting", "-foundationHomePerformance"],
                    environment: ["FOUNDATION_UI_RUN_ID": UUID().uuidString],
                    bundle: "com.chameleonenterprise.velacanto.isolationtesting", base: base))
            let unrelated = base.appendingPathComponent("unrelated")
            let sentinel = Data("unrelated synthetic data".utf8)
            try sentinel.write(to: unrelated)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: context.suite))
            do {
                try context.prepare()
                XCTAssertThrowsError(try context.prepare())
                let marker = context.root.appendingPathComponent("fixture-owner")
                try Data("wrong owner".utf8).write(to: marker)
                XCTAssertThrowsError(try context.removeOwnedData(defaults: defaults))
                XCTAssertTrue(FileManager.default.fileExists(atPath: context.root.path))
                let expected = Data(context.runID.uuidString.utf8)
                var oversized = expected
                oversized.append(Data(repeating: 0x41, count: 1_024))
                try oversized.write(to: marker)
                XCTAssertThrowsError(try context.removeOwnedData(defaults: defaults))
                XCTAssertTrue(FileManager.default.fileExists(atPath: context.root.path))
                XCTAssertEqual(try Data(contentsOf: unrelated), sentinel)
                let outsideMarker = base.appendingPathComponent("outside-marker")
                try expected.write(to: outsideMarker)
                try FileManager.default.removeItem(at: marker)
                try FileManager.default.createSymbolicLink(
                    at: marker, withDestinationURL: outsideMarker)
                XCTAssertThrowsError(try context.removeOwnedData(defaults: defaults))
                XCTAssertTrue(FileManager.default.fileExists(atPath: context.root.path))
                XCTAssertEqual(try Data(contentsOf: outsideMarker), expected)
                XCTAssertEqual(try Data(contentsOf: unrelated), sentinel)
                try FileManager.default.removeItem(at: marker)
                try expected.write(to: marker, options: .atomic)
                try FoundationDownloadStorage.protect(marker)
                try context.removeOwnedData(defaults: defaults)
                XCTAssertFalse(FileManager.default.fileExists(atPath: context.root.path))
                XCTAssertEqual(try Data(contentsOf: unrelated), sentinel)
                try FileManager.default.removeItem(at: base)
            } catch { throw error }  // Retain failed fixture evidence.
        }
    }
#endif

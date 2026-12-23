import Combine
import Foundation
import SwiftUI
import XCTest

@testable import VelacantoFoundation

@MainActor
final class FoundationPrimaryGenresTests: XCTestCase {
    private func waitForDownloads(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "Verified download membership did not settle")
    }

    private func seededDownloads(
        root: URL, scope: String, track: FoundationItem
    ) async throws -> FoundationDownloads {
        let downloads = FoundationDownloads(
            scope: scope, library: PrimaryGenreDownloadLibrary(), root: root,
            transfer: { _, destination, _, progress in
                try Data("synthetic audio".utf8).write(to: destination)
                progress(15, 15)
            }, monitorConnectivity: false)
        downloads.updateConnectivity(isAllowed: true)
        downloads.download(track)
        try await waitForDownloads { downloads.isReady(track) }
        downloads.invalidate()
        return downloads
    }

    private struct GenreFixtureTimeout: Error, CustomStringConvertible {
        let description: String
    }

    private func requireGenreCompletion(
        _ task: Task<Void, Never>?, model: FoundationPrimaryGenresModel
    ) async throws {
        let finished = XCTestExpectation(description: "primary genre build returned")
        let observer = Task {
            await task?.value
            finished.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            model.cancel()
            task?.cancel()
            observer.cancel()
            throw GenreFixtureTimeout(
                description: "Primary genre build did not finish within 5 seconds")
        }
    }

    func testVerifiedInventoryAndReadyChangesDriveBoundOfflineGenresWithoutProgressRescans()
        async throws
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let track = FoundationItem(
            id: Self.id(100), title: "Synthetic", subtitle: "", kind: .track, duration: 1)
        _ = try await seededDownloads(root: root, scope: "primary-ready", track: track)
        let inventory = PrimaryGenreGate()
        let transfer = PrimaryGenreGate()
        let downloads = FoundationDownloads(
            scope: "primary-ready", library: PrimaryGenreDownloadLibrary(), root: root,
            transfer: { _, destination, _, progress in
                progress(1, 15)
                await transfer.wait()
                try Data("synthetic audio".utf8).write(to: destination)
                progress(15, 15)
            }, monitorConnectivity: false,
            verifyInventoryFiles: { files, directory in
                if !files.isEmpty { await inventory.wait() }
                return try await FoundationDownloadStorage.verifiedFiles(
                    files, directory: directory)
            })
        defer { downloads.invalidate() }
        let library = try library()
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        do {
            try await requireGenreCompletion(model.buildCompletion, model: model)
        } catch {
            await inventory.release()
            await transfer.release()
            throw error
        }
        model.bindDownloads(downloads)
        guard await inventory.started() else {
            downloads.invalidate()
            model.cancel()
            await inventory.release()
            await transfer.release()
            XCTFail("Primary genre inventory did not enter within 5 seconds")
            return
        }
        XCTAssertTrue(downloads.isLoading)
        XCTAssertTrue(model.items(localOnly: true).isEmpty)
        XCTAssertEqual(downloads.verifiedReadyRevision, 0)
        await inventory.release()
        try await waitForDownloads { model.readySongIDs == [track.id] }
        XCTAssertEqual(model.items(localOnly: true).map(\.id), [Self.id(1), Self.id(2)])
        XCTAssertEqual(downloads.catalogRevision, 0, "Inventory is not a collection metadata edit")
        let readyRevision = downloads.verifiedReadyRevision
        XCTAssertEqual(readyRevision, 1)

        model.cancel()
        model.bind(library.scoped(to: Self.id(78)))
        XCTAssertEqual(model.readySongIDs, [track.id], "Library changes retain account ready IDs")
        model.bind(library)
        model.start()
        try await requireGenreCompletion(model.buildCompletion, model: model)
        downloads.removeTrack(track)
        try await waitForDownloads { model.readySongIDs.isEmpty }
        XCTAssertTrue(model.items(localOnly: true).isEmpty)
        XCTAssertEqual(downloads.verifiedReadyRevision, readyRevision + 1)

        let next = FoundationItem(
            id: Self.id(101), title: "Synthetic next", subtitle: "", kind: .track, duration: 1)
        let beforeProgress = downloads.verifiedReadyRevision
        var readinessEvents = 0
        let observation = downloads.$verifiedReadyRevision.dropFirst().sink { _ in
            readinessEvents += 1
        }
        defer { observation.cancel() }
        downloads.updateConnectivity(isAllowed: true)
        downloads.download(next)
        guard await transfer.started() else {
            downloads.invalidate()
            model.cancel()
            await transfer.release()
            XCTFail("Primary genre transfer did not enter within 5 seconds")
            return
        }
        let progressDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        do {
            while downloads.owners.first?.activeTrackProgress == nil,
                ContinuousClock.now < progressDeadline
            {
                try await Task.sleep(for: .milliseconds(5))
            }
        } catch {
            downloads.invalidate()
            model.cancel()
            await transfer.release()
            throw error
        }
        guard downloads.owners.first?.activeTrackProgress != nil else {
            downloads.invalidate()
            model.cancel()
            await transfer.release()
            XCTFail("Transfer progress did not arrive within 3 seconds")
            return
        }
        XCTAssertEqual(downloads.verifiedReadyRevision, beforeProgress)
        XCTAssertEqual(readinessEvents, 0, "Transfer progress must not trigger a membership scan")
        XCTAssertTrue(model.readySongIDs.isEmpty)
        await transfer.release()
        try await waitForDownloads { model.readySongIDs == [next.id] }
        XCTAssertEqual(readinessEvents, 1)
        XCTAssertEqual(model.items(localOnly: true).map(\.id), [Self.id(1), Self.id(2)])
    }

    func testHeldInventoryCannotPublishThroughReplacedRetiredOrCrossAccountBinding() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var rootSafeToRemove = false
        defer {
            if rootSafeToRemove { try? FileManager.default.removeItem(at: root) }
        }
        let track = FoundationItem(
            id: Self.id(100), title: "Synthetic", subtitle: "", kind: .track, duration: 1)
        for mode in 0..<3 {
            let scope = "primary-binding-\(mode)"
            let seeder = try await seededDownloads(root: root, scope: scope, track: track)
            let inventory = PrimaryGenreGate()
            let old = FoundationDownloads(
                scope: scope, library: PrimaryGenreDownloadLibrary(), root: root,
                monitorConnectivity: false,
                verifyInventoryFiles: { files, directory in
                    if !files.isEmpty { await inventory.wait() }
                    return try await FoundationDownloadStorage.verifiedFiles(
                        files, directory: directory)
                })
            let replacement = FoundationDownloads(
                scope: scope + "-empty", library: PrimaryGenreDownloadLibrary(), root: root,
                monitorConnectivity: false)
            let cleanupState = GenreOwnerCleanupState()
            addTeardownBlock { @MainActor in
                try await self.cleanupGenreOwners(
                    old, replacement, seeder, inventory: inventory, state: cleanupState)
            }
            let model = FoundationPrimaryGenresModel(library: try library())
            model.bindDownloads(old)
            guard await inventory.started() else {
                old.invalidate()
                replacement.invalidate()
                model.cancel()
                await inventory.release()
                XCTFail("Retired genre inventory did not enter within 5 seconds")
                return
            }
            #if DEBUG
                let inventoryTask = try XCTUnwrap(old.inventoryTaskForTesting)
            #endif
            switch mode {
            case 0: model.bindDownloads(replacement)
            case 1: model.retire()
            default:
                model.bind(
                    FoundationJellyfinLibrary(
                        session: .init(
                            serverURL: Self.session.serverURL, accessToken: "synthetic-token",
                            userID: Self.id(98), deviceID: "synthetic-device")))
            }
            await inventory.release()
            try await waitForDownloads { !old.isLoading }
            #if DEBUG
                let inventoryReturned = XCTestExpectation(description: "inventory owner returned")
                let inventoryObserver = Task {
                    await inventoryTask.value
                    inventoryReturned.fulfill()
                }
                guard await XCTWaiter.fulfillment(of: [inventoryReturned], timeout: 5) == .completed
                else {
                    inventoryTask.cancel()
                    inventoryObserver.cancel()
                    old.invalidate()
                    replacement.invalidate()
                    seeder.invalidate()
                    model.cancel()
                    XCTFail("Inventory owner did not return within 5 seconds; fixture retained")
                    return
                }
            #else
                await Task.yield()
            #endif
            XCTAssertTrue(old.isReady(track))
            XCTAssertTrue(model.readySongIDs.isEmpty, "Departed binding resurrected downloaded IDs")
            model.cancel()
            #if DEBUG
                // This independent phase starts with ready old downloads, so a stale
                // queued projection would republish a nonempty ID if the guard failed.
                guard old.isReady(track) else {
                    old.invalidate()
                    replacement.invalidate()
                    seeder.invalidate()
                    XCTFail("Ready old downloads required for queued projection; fixture retained")
                    return
                }
                let queuedModel = FoundationPrimaryGenresModel(library: try library())
                queuedModel.bindDownloads(old)
                let oldBinding = queuedModel.downloadBindingForTesting
                let processed = XCTestExpectation(
                    description: "ready old download binding rejected")
                var acknowledged = false
                queuedModel.staleDownloadProjectionForTesting = { binding in
                    if binding == oldBinding && !acknowledged {
                        acknowledged = true
                        processed.fulfill()
                    }
                }
                switch mode {
                case 0: queuedModel.bindDownloads(replacement)
                case 1: queuedModel.retire()
                default:
                    queuedModel.bind(
                        FoundationJellyfinLibrary(
                            session: .init(
                                serverURL: Self.session.serverURL, accessToken: "synthetic-token",
                                userID: Self.id(98), deviceID: "synthetic-device")))
                }
                guard await XCTWaiter.fulfillment(of: [processed], timeout: 5) == .completed else {
                    old.invalidate()
                    replacement.invalidate()
                    seeder.invalidate()
                    queuedModel.cancel()
                    XCTFail(
                        "Ready old binding guard did not run within 5 seconds; fixture retained")
                    return
                }
                queuedModel.staleDownloadProjectionForTesting = nil
                XCTAssertTrue(
                    queuedModel.readySongIDs.isEmpty,
                    "Queued old ready downloads resurrected departed IDs")
                queuedModel.cancel()
            #endif
            try await cleanupGenreOwners(
                old, replacement, seeder, inventory: inventory, state: cleanupState)
        }
        rootSafeToRemove = true
    }

    private final class GenreOwnerCleanupState {
        var attempted = false
    }

    private func cleanupGenreOwners(
        _ old: FoundationDownloads, _ replacement: FoundationDownloads,
        _ seeder: FoundationDownloads, inventory: PrimaryGenreGate, state: GenreOwnerCleanupState
    ) async throws {
        guard !state.attempted else { return }
        state.attempted = true
        await inventory.release()
        let cleanup = Task {
            #if DEBUG
                // Seeder and old share one store. Retire seeder before its sole
                // clearing owner deletes that store; absence is not a success receipt.
                await seeder.retireOwnedFixtureTasksForTesting()
                let oldCleared = await old.clearAccount()
                let replacementCleared = await replacement.clearAccount()
                return oldCleared && replacementCleared
            #else
                let oldCleared = await old.clearAccount()
                let replacementCleared = await replacement.clearAccount()
                let seederCleared = await seeder.clearAccount()
                return oldCleared && replacementCleared && seederCleared
            #endif
        }
        let finished = XCTestExpectation(description: "genre download fixtures retired")
        let observer = Task {
            _ = await cleanup.value
            finished.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            cleanup.cancel()
            observer.cancel()
            old.invalidate()
            replacement.invalidate()
            seeder.invalidate()
            throw GenreFixtureTimeout(
                description:
                    "Genre fixture owners did not retire within 5 seconds; fixture retained")
        }
        guard await cleanup.value else {
            throw GenreFixtureTimeout(
                description: "Genre fixture owner refused cleanup; fixture retained")
        }
    }

    private static func id(_ number: Int) -> String { String(format: "%032x", number) }
    private static let session = FoundationSession(
        serverURL: URL(string: "https://example.invalid/base/")!, accessToken: "synthetic-token",
        userID: id(99), deviceID: "synthetic-device")

    func testNewMusicArtistsUseLoadedReferencesInOrderAndRejectForeignScope() throws {
        let source = try FoundationCatalogSource.jellyfin(scope: String(repeating: "a", count: 64))
        let foreign = try FoundationCatalogSource.jellyfin(scope: String(repeating: "b", count: 64))
        func music(
            _ id: String, kind: FoundationItem.Kind, artist: String,
            source: FoundationCatalogSource
        ) -> FoundationItem {
            FoundationItem(
                id: id, title: id, subtitle: "", kind: kind, duration: nil,
                artist: .init(
                    id: artist, title: artist, primaryImageTag: "image-" + artist,
                    catalogSource: source), catalogSource: source)
        }
        let first = music("album-1", kind: .album, artist: "artist-1", source: source)
        let second = music("album-2", kind: .album, artist: "artist-2", source: source)
        var mismatched = first
        mismatched.artist = .init(id: "foreign-ref", title: "Wrong owner", catalogSource: foreign)
        let repeated = music("track-1", kind: .track, artist: "artist-1", source: source)
        let third = music("track-2", kind: .track, artist: "artist-3", source: source)
        let entries = FoundationNewMusicProjection.artists(
            albums: [
                first, music("foreign", kind: .album, artist: "foreign", source: foreign),
                mismatched, second, third,
            ],
            tracks: [repeated, third, first], source: source)
        XCTAssertEqual(entries.map(\.id), ["artist-1", "artist-2", "artist-3"])
        XCTAssertTrue(entries.allSatisfy { $0.kind == .artist && $0.catalogSource == source })
        XCTAssertEqual(entries.first?.primaryImageTag, "image-artist-1")
        XCTAssertEqual(first.artist?.id, "artist-1", "Loaded provider metadata is not rewritten")
    }

    func testNewMusicGenreSetsKeepLoadedOrderAndCanonicalMembership() async throws {
        let library = try library()
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        try await requireGenreCompletion(model.buildCompletion, model: model)
        let record = try XCTUnwrap(
            model.completedRecord(libraryScope: library.primaryGenreIndexScope))
        let first = FoundationItem(
            id: Self.id(102), title: "Recent first", subtitle: "", kind: .track, duration: 1,
            genres: [.init(id: Self.id(3), title: "Raw rare tag")],
            catalogSource: record.snapshot.scope.source)
        let second = FoundationItem(
            id: Self.id(101), title: "Recent second", subtitle: "", kind: .track, duration: 1,
            catalogSource: record.snapshot.scope.source)
        var foreign = first
        foreign.catalogSource = .local(sourceID: UUID())
        let unknown = FoundationItem(
            id: "not-in-census", title: "Unknown", subtitle: "", kind: .track, duration: 1,
            genres: [.init(id: Self.id(3), title: "Raw rare tag")])
        // The complete census permits up to two primary genres for one song.
        // This fixture deliberately puts the second song in both genre sets.
        XCTAssertEqual(record.snapshot.primaryBySongID[first.id], [Self.id(1)])
        XCTAssertEqual(record.snapshot.primaryBySongID[second.id], [Self.id(1), Self.id(2)])
        let groups = FoundationNewMusicProjection.genreGroups(
            record: record, tracks: [foreign, unknown, first, first, second])
        XCTAssertEqual(groups.map(\.genre.id), [Self.id(1), Self.id(2)])
        XCTAssertEqual(
            groups.map { $0.tracks.map(\.id) }, [[first.id, second.id], [second.id]],
            "Each canonical genre keeps loaded order and excludes repeated/foreign/unknown songs")
        XCTAssertTrue(
            groups.allSatisfy { $0.genre.primaryGenreCensusID == record.snapshot.censusID })
        XCTAssertTrue(
            FoundationNewMusicProjection.tracks(
                in: Self.id(3), record: record, tracks: [first]
            ).isEmpty,
            "Raw provider tags cannot create New genre membership")
        let offline = FoundationNewMusicProjection.genreGroups(
            record: record, tracks: [first, second], readySongIDs: [second.id])
        XCTAssertEqual(offline.map(\.genre.id), [Self.id(1), Self.id(2)])
        XCTAssertEqual(
            offline.map { $0.tracks.map(\.id) }, [[second.id], [second.id]],
            "Readiness filters songs before grouping without changing their canonical genres")
        XCTAssertEqual(first.genres.map(\.id), [Self.id(3)])
    }

    func testNewGenreProjectionCanBeEmptyUntilExplicitBrowsingLoadsMatchingSongs() async throws {
        let library = try library()
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        try await requireGenreCompletion(model.buildCompletion, model: model)
        let record = try XCTUnwrap(
            model.completedRecord(libraryScope: library.primaryGenreIndexScope))
        let unclassified = FoundationItem(
            id: Self.id(103), title: "Unclassified", subtitle: "", kind: .track, duration: 1,
            genres: [.init(id: Self.id(1), title: "Raw tag")],
            catalogSource: record.snapshot.scope.source)
        let matching = FoundationItem(
            id: Self.id(102), title: "Later loaded", subtitle: "", kind: .track, duration: 1,
            catalogSource: record.snapshot.scope.source)
        XCTAssertEqual(record.snapshot.primaryBySongID[unclassified.id], [])
        XCTAssertFalse(
            record.descriptors.isEmpty, "An available genre index need not match a recent page")
        XCTAssertTrue(
            FoundationNewMusicProjection.genreGroups(record: record, tracks: [unclassified]).isEmpty
        )
        let groups = FoundationNewMusicProjection.genreGroups(
            record: record, tracks: [unclassified, matching])
        XCTAssertEqual(groups.map(\.genre.id), [Self.id(1)])
        XCTAssertEqual(groups.map { $0.tracks.map(\.id) }, [[matching.id]])
        XCTAssertTrue(
            FoundationNewMusicProjection.genreGroups(
                record: record, tracks: [unclassified, matching], readySongIDs: [unclassified.id]
            ).isEmpty)
    }

    func testNewAlbumGenresJoinCanonicalSongsWithoutUsingAlbumTags() async throws {
        let library = try library()
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        try await requireGenreCompletion(model.buildCompletion, model: model)
        let base = try XCTUnwrap(
            model.completedRecord(libraryScope: library.primaryGenreIndexScope))
        let content = FoundationPrimaryGenreContentIndex(
            tracks: [
                Self.id(102): .init(
                    title: "First", albumID: "a", artistID: nil, duration: nil, year: nil,
                    dateAdded: nil),
                Self.id(101): .init(
                    title: "Second", albumID: "b", artistID: nil, duration: nil, year: nil,
                    dateAdded: nil),
                Self.id(103): .init(
                    title: "Unclassified", albumID: "c", artistID: nil, duration: nil, year: nil,
                    dateAdded: nil),
            ], albums: ["a": "A", "b": "B", "c": "C"], artists: [:])
        let record = FoundationPrimaryGenreRecord(
            snapshot: base.snapshot, descriptors: base.descriptors,
            contentMetadataVersion: FoundationPrimaryGenreContentIndex.version,
            contentIndex: content)
        func album(_ id: String) -> FoundationItem {
            FoundationItem(
                id: id, title: id, subtitle: "", kind: .album, duration: nil,
                genres: [.init(id: Self.id(3), title: "Raw tag")],
                catalogSource: base.snapshot.scope.source)
        }
        var foreign = album("a")
        foreign.catalogSource = .local(sourceID: UUID())
        let albums = [foreign, album("c"), album("b"), album("a"), album("b")]
        let groups = FoundationNewMusicProjection.albumGenreGroups(record: record, albums: albums)
        XCTAssertEqual(groups.map(\.genre.id), [Self.id(1), Self.id(2)])
        XCTAssertEqual(groups.map { $0.albums.map(\.id) }, [["b", "a"], ["b"]])
        XCTAssertTrue(groups.allSatisfy { $0.genre.primaryGenreCensusID == base.snapshot.censusID })
        let offline = FoundationNewMusicProjection.albumGenreGroups(
            record: record, albums: albums, readySongIDs: [Self.id(102), Self.id(103)])
        XCTAssertEqual(offline.map(\.genre.id), [Self.id(1)])
        XCTAssertEqual(offline.map { $0.albums.map(\.id) }, [["a"]])
        XCTAssertTrue(
            FoundationNewMusicProjection.albumGenreGroups(
                record: .init(snapshot: base.snapshot, descriptors: base.descriptors),
                albums: albums
            ).isEmpty)
        XCTAssertTrue(
            FoundationNewMusicProjection.albumGenreGroups(
                record: record, albums: [album("c"), foreign]
            ).isEmpty)
        XCTAssertEqual(
            albums.map(\.id), ["a", "c", "b", "a", "b"], "The provider order is not rewritten")
    }

    func testRecentGenresUseOnlyLoadedSongPrimaryMembershipAndTrustedArtwork() async throws {
        let library = try library()
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        await model.buildCompletion?.value
        let record = try XCTUnwrap(
            model.completedRecord(libraryScope: library.primaryGenreIndexScope))
        var first = FoundationItem(
            id: Self.id(102), title: "Recent song", subtitle: "", kind: .track, duration: 1,
            album: .init(id: "trusted-album", title: "Loaded album"),
            genres: [.init(id: Self.id(3), title: "Raw rare tag")])
        first.catalogSource = record.snapshot.scope.source
        let second = FoundationItem(
            id: Self.id(101), title: "Standalone", subtitle: "", kind: .track, duration: 1)
        var foreign = second
        foreign.catalogSource = .local(sourceID: UUID())
        let unknown = FoundationItem(
            id: "not-in-census", title: "Unknown", subtitle: "", kind: .track, duration: 1,
            genres: [.init(id: Self.id(3), title: "Raw rare tag")])
        let rawAlbum = FoundationItem(
            id: Self.id(100), title: "Album is not a song", subtitle: "", kind: .album,
            duration: nil, genres: [.init(id: Self.id(3), title: "Raw rare tag")])
        let entries = record.recentGenres(songs: [foreign, unknown, rawAlbum, first, second])
        XCTAssertEqual(entries.map(\.genre.id), [Self.id(1), Self.id(2)])
        XCTAssertEqual(entries.map(\.artwork.id), ["trusted-album", second.id])
        XCTAssertTrue(
            entries.allSatisfy { $0.genre.primaryGenreCensusID == record.snapshot.censusID })
        XCTAssertEqual(first.genres.map(\.id), [Self.id(3)], "Raw provider tags remain intact")
        XCTAssertEqual(
            record.recentGenres(songs: [first, second], readySongIDs: [first.id]).map(\.genre.id),
            [Self.id(1)], "Offline New must not reclassify tags using local popularity")
        XCTAssertEqual(record.recentGenres(songs: [first, second], limit: 1).count, 1)
        XCTAssertTrue(record.recentGenres(songs: [unknown, rawAlbum]).isEmpty)
        XCTAssertNil(
            model.completedRecord(
                libraryScope: library.scoped(to: Self.id(78)).primaryGenreIndexScope))
    }

    func testHistoricalGenrePinResolvesCurrentScopedDescriptorAndRetainsWhitelistHistory()
        async throws
    {
        let library = try library()
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        await model.buildCompletion?.value
        let original = try XCTUnwrap(model.items(localOnly: false).first)
        var storage: [String: Data] = [:]
        let make = {
            FoundationLibraryActions(
                sourceScope: "primary-pins", read: { storage[$0] }, write: { storage[$0] = $1 },
                mutateFavorite: { _, _ in XCTFail("Pin resolution must not mutate the provider") })
        }
        make().togglePin(original)
        let saved = try XCTUnwrap(make().pins.first)
        XCTAssertNil(saved.catalogSource)
        XCTAssertNil(saved.primaryGenreCensusID, "Stored pins must keep their existing whitelist")
        let history = storage
        XCTAssertEqual(
            model.resolvePinnedGenre(saved, libraryScope: library.primaryGenreIndexScope), original)
        let rare = FoundationItem(
            id: Self.id(3), title: "Raw rare tag", subtitle: "", kind: .genre, duration: nil)
        XCTAssertNil(model.resolvePinnedGenre(rare, libraryScope: library.primaryGenreIndexScope))
        var foreign = saved
        foreign.catalogSource = .local(sourceID: UUID())
        XCTAssertNil(
            model.resolvePinnedGenre(foreign, libraryScope: library.primaryGenreIndexScope))
        XCTAssertNil(
            model.resolvePinnedGenre(
                saved, libraryScope: library.scoped(to: Self.id(78)).primaryGenreIndexScope))
        model.start()
        await model.buildCompletion?.value
        let refreshed = try XCTUnwrap(
            model.resolvePinnedGenre(saved, libraryScope: library.primaryGenreIndexScope))
        XCTAssertNotEqual(refreshed.primaryGenreCensusID, original.primaryGenreCensusID)
        XCTAssertNil(
            model.canonicalRecord(for: original, libraryScope: library.primaryGenreIndexScope))
        model.retire()
        XCTAssertNil(model.resolvePinnedGenre(saved, libraryScope: library.primaryGenreIndexScope))
        XCTAssertEqual(storage, history)
        XCTAssertEqual(make().pins, [saved], "Unavailable genres keep their historical saved pins")
    }

    func testHomeProminenceCapKeepsSixGenreEligibilityAndUsesScopedCensusCountsOffline()
        async throws
    {
        let sets = [[6], [1], [5], [2], [4], [3], [6], [5]]
        let body = try Self.body(start: 0, sets: sets, total: sets.count)
        let library = FoundationJellyfinLibrary(session: Self.session) { request in
            (
                body,
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }.scoped(to: Self.id(77))
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        await model.buildCompletion?.value
        let record = try XCTUnwrap(
            model.completedRecord(libraryScope: library.primaryGenreIndexScope))
        XCTAssertEqual(record.snapshot.eligibleGenreIDs.count, 6)
        XCTAssertEqual(record.prominentGenres().map(\.id), [5, 6, 1, 2, 3].map(Self.id))
        XCTAssertEqual(
            record.matchingItems().count, 6, "The Home cap must not change Library or Search")
        XCTAssertEqual(
            record.prominentGenres(eligibleIDs: Set([2, 4, 6].map(Self.id))).map(\.id),
            [6, 2, 4].map(Self.id),
            "Offline presentation uses server census counts, not local recounts")
        XCTAssertEqual(record.snapshot.primaryBySongID[Self.id(100)], [Self.id(6)])
        XCTAssertEqual(record.prominentGenres(limit: 0).count, 0)
    }

    private static func body(start: Int, sets: [[Int]], total: Int) throws -> Data {
        let items: [[String: Any]] = sets.enumerated().map { offset, genres in
            [
                "Id": id(100 + start + offset), "Type": "Audio",
                "Genres": genres.map { "Genre \($0)" },
                "GenreItems": genres.map { ["Id": id($0), "Name": "Genre \($0)"] },
            ]
        }
        return try JSONSerialization.data(withJSONObject: [
            "Items": items, "StartIndex": start, "TotalRecordCount": total,
        ])
    }

    private func library(
        recorder: PrimaryGenreRequests = PrimaryGenreRequests(),
        cache: FoundationCatalogPageCache? = nil,
        failSecond: Bool = false, gate: PrimaryGenreGate? = nil,
        firstTags: [[Int]] = [[1, 2, 3], [1, 2]], secondTags: [[Int]] = [[1], []]
    ) throws -> FoundationJellyfinLibrary {
        let total = firstTags.count + secondTags.count
        let first = try Self.body(start: 0, sets: firstTags, total: total)
        let second = try Self.body(start: firstTags.count, sets: secondTags, total: total)
        return FoundationJellyfinLibrary(
            session: Self.session,
            load: { request in
                await recorder.append(request)
                let query =
                    URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems
                    ?? []
                let searching = query.contains { $0.name == "searchTerm" }
                let offset = query.first { $0.name == "startIndex" }?.value ?? "0"
                if offset == "0", let gate { await gate.wait() }
                if failSecond, offset == "2" { throw URLError(.timedOut) }
                let data =
                    searching
                    ? Data("{\"Items\":[],\"StartIndex\":0,\"TotalRecordCount\":0}".utf8)
                    : offset == "0" ? first : second
                return (
                    data,
                    HTTPURLResponse(
                        url: request.url!, statusCode: 200,
                        httpVersion: nil, headerFields: nil)!
                )
            }, catalogPageCache: cache
        ).scoped(to: Self.id(77))
    }

    func testVisibleGenrePrefixKeepsRowsAndFooterAlignedBeyondOneRequest() async throws {
        let tags = (1...251).map { [$0] }
        let library = try library(
            firstTags: Array(tags.prefix(125)), secondTags: Array(tags.dropFirst(125)))
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        await model.buildCompletion?.value
        let all = model.items(localOnly: false)
        XCTAssertEqual(all.count, 251)
        for count in [50, 200, 250, 300] {
            let page = model.visiblePrefix(query: "", count: count, localOnly: false)
            XCTAssertEqual(page.items, Array(all.prefix(count)))
            XCTAssertEqual(page.nextStartIndex, count < all.count ? count : nil)
        }
        let query = model.visiblePrefix(query: "Genre 251", count: 50, localOnly: false)
        XCTAssertEqual(query.items.map(\.id), [Self.id(251)])
        XCTAssertNil(query.nextStartIndex)
        let offline = model.visiblePrefix(query: "", count: 50, localOnly: true)
        XCTAssertTrue(offline.items.isEmpty)
        XCTAssertNil(offline.nextStartIndex)
    }

    func testExplicitProductionBuildReadsOnlyScopedSongMetadataAndPublishesPerSongUnion()
        async throws
    {
        let recorder = PrimaryGenreRequests()
        let library = try library(recorder: recorder)
        let model = FoundationPrimaryGenresModel(library: library)
        await model.configure(library)
        let before = await recorder.requests.count
        XCTAssertEqual(before, 0, "Cold configuration must not scan the catalog")
        model.start()
        await model.buildCompletion?.value
        let record = try XCTUnwrap(model.record)
        XCTAssertEqual(record.snapshot.songCount, 4)
        XCTAssertEqual(record.snapshot.eligibleGenreIDs, [Self.id(1), Self.id(2)])
        XCTAssertEqual(model.items(localOnly: false).map(\.id), [Self.id(1), Self.id(2)])
        XCTAssertNil(model.errorMessage)
        let requests = await recorder.requests
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertEqual(request.url?.path, "/base/Items")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
                .queryItems!
            func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
            XCTAssertEqual(value("parentId"), Self.id(77))
            XCTAssertEqual(value("userId"), Self.session.userID)
            XCTAssertEqual(value("includeItemTypes"), "Audio")
            XCTAssertEqual(
                Set(
                    query.filter { $0.name == "fields" }.compactMap(\.value)
                        .flatMap { $0.split(separator: ",").map(String.init) }),
                Set(["Genres", "DateCreated"]))
            XCTAssertEqual(value("enableImages"), "false")
            XCTAssertEqual(value("enableUserData"), "false")
            XCTAssertEqual(value("limit"), "200")
            XCTAssertEqual(
                query.filter { $0.name == "sortBy" }.compactMap(\.value), ["SortName", "Name"])
        }
        model.updateDownloads([
            .init(id: Self.id(100), title: "", subtitle: "", kind: .track, duration: nil),
            .init(id: "unindexed", title: "", subtitle: "", kind: .track, duration: nil),
        ])
        XCTAssertEqual(model.items(localOnly: true).map(\.id), [Self.id(1), Self.id(2)])
        XCTAssertNotNil(model.offlineErrorMessage)
        XCTAssertEqual(
            model.primaryGenreTitles(
                for:
                    .init(id: Self.id(100), title: "", subtitle: "", kind: .track, duration: nil)),
            ["Genre 1", "Genre 2"])
        XCTAssertTrue(model.page(query: "Genre 3", localOnly: false).items.isEmpty)
    }

    private func genreLabelLibrary(_ labels: [String]) throws -> FoundationJellyfinLibrary {
        let pages = try labels.enumerated().map { offset, label in
            try JSONSerialization.data(withJSONObject: [
                "Items": [
                    [
                        "Id": Self.id(100 + offset), "Type": "Audio", "Name": "Song \(offset)",
                        "Genres": [label],
                        "GenreItems": [["Id": Self.id(1), "Name": label]],
                    ]
                ],
                "StartIndex": offset, "TotalRecordCount": labels.count,
            ])
        }
        return FoundationJellyfinLibrary(session: Self.session) { request in
            let query =
                URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems ?? []
            let offset = Int(query.first { $0.name == "startIndex" }?.value ?? "0")!
            return (
                pages[offset],
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }.scoped(to: Self.id(77))
    }

    func testSameGenreIDEdgeWhitespacePublishesCompleteCensusWithStableDisplayName() async throws {
        for labels in [["Rock", " Rock\n"], [" Rock\n", "Rock"]] {
            let library = try genreLabelLibrary(labels)
            let model = FoundationPrimaryGenresModel(library: library)
            model.start()
            try await requireGenreCompletion(model.buildCompletion, model: model)
            let record = try XCTUnwrap(model.record)
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(model.processedSongs, 2)
            XCTAssertEqual(record.snapshot.songCount, 2)
            XCTAssertEqual(record.snapshot.eligibleGenreIDs, [Self.id(1)])
            XCTAssertEqual(record.descriptors.map(\.title), ["Rock"])
            XCTAssertEqual(record.snapshot.primaryBySongID[Self.id(100)], [Self.id(1)])
            XCTAssertEqual(record.snapshot.primaryBySongID[Self.id(101)], [Self.id(1)])
            XCTAssertEqual(
                model.page(query: "rock", localOnly: false).items.map(\.id), [Self.id(1)])
            let genre = try XCTUnwrap(model.page(query: "rock", localOnly: false).items.first)
            XCTAssertEqual(genre.id, Self.id(1))
            XCTAssertNotNil(
                model.canonicalRecord(for: genre, libraryScope: library.primaryGenreIndexScope))
            let requests = PrimaryGenreRequests()
            let items: [[String: Any]] = labels.enumerated().map { offset, label in
                [
                    "Id": Self.id(100 + offset), "Type": "Audio", "Name": "Song \(offset)",
                    "Genres": [label],
                    "GenreItems": [["Id": Self.id(1), "Name": label]],
                ]
            }
            let data = try JSONSerialization.data(withJSONObject: [
                "Items": items, "StartIndex": 0, "TotalRecordCount": 2,
            ])
            let resolver = FoundationJellyfinLibrary(session: Self.session) { request in
                await requests.append(request)
                return (
                    data,
                    HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }.scoped(to: Self.id(77))
            let page = try await record.songPage(
                genreID: genre.id, startIndex: 0, library: resolver)
            XCTAssertEqual(page.items.map(\.id), [Self.id(100), Self.id(101)])
            XCTAssertEqual(page.items.map { $0.genres.map(\.title) }, labels.map { [$0] })
            let captured = await requests.requests
            XCTAssertEqual(captured.count, 1)
            let query =
                URLComponents(
                    url: try XCTUnwrap(captured.first?.url), resolvingAgainstBaseURL: false)!
                .queryItems ?? []
            XCTAssertEqual(
                query.filter { $0.name == "ids" }.compactMap(\.value), [Self.id(100), Self.id(101)])
            XCTAssertEqual(query.first { $0.name == "parentId" }?.value, Self.id(77))
            XCTAssertEqual(query.first { $0.name == "userId" }?.value, Self.session.userID)
            XCTAssertNil(query.first { ["genres", "genreIds", "searchTerm"].contains($0.name) })
        }
    }

    func testMateriallyDifferentNamesForSameGenreIDPreservePriorCompleteCensus() async throws {
        let library = try genreLabelLibrary(["Rock", "Rock"])
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        try await requireGenreCompletion(model.buildCompletion, model: model)
        let before = try XCTUnwrap(model.record)
        model.bind(try genreLabelLibrary(["Rock", "Jazz"]))
        model.start()
        try await requireGenreCompletion(model.buildCompletion, model: model)
        XCTAssertEqual(model.record, before)
        XCTAssertEqual(model.processedSongs, 2)
        XCTAssertEqual(
            model.errorMessage,
            "The library returned conflicting names for the same genre."
                + " The previous complete index is still in use."
        )
    }

    func testGenreDemandExplainsIncompleteCensusWithoutPublishingOrLeakingMetadata() async throws {
        func page(_ start: Int, _ total: Int, _ songs: [Int], _ names: [String]) throws -> Data {
            let items: [[String: Any]] = songs.map { song in
                [
                    "Id": Self.id(song), "Type": "Audio", "Name": "Private Song",
                    "Genres": names,
                    "GenreItems": names.map { ["Id": Self.id(1), "Name": $0] },
                ]
            }
            return try JSONSerialization.data(withJSONObject: [
                "Items": items, "StartIndex": start, "TotalRecordCount": total,
            ])
        }
        let first = try page(0, 2, [100], ["Private A"])
        let conflict = "The library returned conflicting names for the same genre."
        let cases: [([Data], String)] = [
            (
                [first, try page(1, 2, [100], ["Private A"])],
                "The library returned the same song more than once."
            ),
            (
                [first, try page(1, 3, [101], ["Private A"])],
                "The song count changed while genres were being prepared."
            ),
            (
                [first, try page(1, 2, [], [])],
                "The library returned an incomplete page of songs."
            ),
            ([first, try page(1, 2, [101], ["Private B"])], conflict),
            ([try page(0, 1, [100], ["Private A", "Private B"])], conflict),
        ]
        for (pages, reason) in cases {
            let requests = PrimaryGenreRequests()
            let source = FoundationJellyfinLibrary(session: Self.session) { request in
                let query =
                    URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
                    ?? []
                guard let value = query.first(where: { $0.name == "startIndex" })?.value,
                    let offset = Int(value), pages.indices.contains(offset)
                else { throw FoundationLibraryError.invalidResponse }
                await requests.append(request)
                return (
                    pages[offset],
                    HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }.scoped(to: Self.id(77))
            let model = FoundationPrimaryGenresModel(library: source)
            await model.prepareAutomaticallyIfNeeded(allowsNetwork: true)
            try await requireGenreCompletion(model.buildCompletion, model: model)
            XCTAssertNil(model.record)
            XCTAssertTrue(model.canRetryPreparation)
            XCTAssertEqual(model.errorMessage, reason + " No partial index was saved.")
            let count = await requests.requests.count
            XCTAssertEqual(count, pages.count + (reason == conflict ? 1 : 0))
            let repaired = try genreLabelLibrary(["Rock", "Rock"])
            model.bind(repaired)
            await model.checkOnDemand(
                scope: repaired.primaryGenreIndexScope, allowsNetwork: true, refresh: true)
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(model.record?.snapshot.songCount, 2)
            XCTAssertFalse(model.canRetryPreparation)
        }
    }

    func testCaseOnlyGenreNamesChooseStableSpellingAndKeepRawFreshnessEvidence() async throws {
        for labels in [["Rock", "rock"], ["rock", "Rock"]] {
            let model = FoundationPrimaryGenresModel(library: try genreLabelLibrary(labels))
            model.start()
            try await requireGenreCompletion(model.buildCompletion, model: model)
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(model.record?.descriptors.map(\.title), ["Rock"])
            XCTAssertEqual(model.record?.snapshot.songCountsByGenre[Self.id(1)], 2)
        }
        func digest(_ labels: [String]) throws -> Data {
            let tags = labels.map { FoundationItemReference(id: Self.id(1), title: $0) }
            return try FoundationPrimaryGenreMetadataPage.membershipDigest([
                .init(id: Self.id(100), genres: tags)
            ])
        }
        XCTAssertEqual(try digest(["Rock", "rock", "Rock"]), try digest(["rock", "Rock"]))
        XCTAssertNotEqual(try digest(["Rock", "rock"]), try digest(["Rock"]))
        XCTAssertNotEqual(try digest(["Rock", "rock"]), try digest(["Rock", "Jazz"]))
    }

    func testGenreAliasesWithinSongAndAcrossPagesUseOneScopedSummaryAndStableRefresh()
        async throws
    {
        let requests = PrimaryGenreRequests()
        func page(_ offset: Int, _ tags: [(Int, String)]) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "Items": [
                    [
                        "Id": Self.id(100 + offset), "Type": "Audio", "Name": "Song",
                        "Genres": tags.map { $0.1 },
                        "GenreItems": tags.map { ["Id": Self.id($0.0), "Name": $0.1] },
                    ]
                ],
                "StartIndex": offset, "TotalRecordCount": 2,
            ])
        }
        let first = try page(0, [(1, "Rock"), (1, "Rock & Roll"), (2, "Musica")])
        let second = try page(1, [(1, "Rock"), (2, "Música")])
        let summary = try JSONSerialization.data(withJSONObject: [
            "Items": [
                ["Id": Self.id(2), "Type": "MusicGenre", "Name": "Música"],
                ["Id": Self.id(3), "Type": "MusicGenre", "Name": "Album only"],
                ["Id": Self.id(1), "Type": "MusicGenre", "Name": "Rock & Roll"],
            ],
            "StartIndex": 0, "TotalRecordCount": 3,
        ])
        let library = FoundationJellyfinLibrary(session: Self.session) { request in
            await requests.append(request)
            let url = request.url!
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let offset = query.first { $0.name == "startIndex" }?.value
            let data =
                url.path.hasSuffix("/MusicGenres") ? summary : (offset == "0" ? first : second)
            return (
                data,
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }.scoped(to: Self.id(77))
        let scope = library.primaryGenreIndexScope
        let model = FoundationPrimaryGenresModel(library: library)
        await model.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        try await requireGenreCompletion(model.buildCompletion, model: model)
        let record = try XCTUnwrap(model.record)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(record.snapshot.songCountsByGenre, [Self.id(1): 2, Self.id(2): 2])
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: record.descriptors.map { ($0.id, $0.title) }),
            [Self.id(1): "Rock & Roll", Self.id(2): "Música"])
        await model.checkOnDemand(scope: scope, allowsNetwork: false, refresh: true)
        let offline = await requests.requests
        XCTAssertEqual(offline.count, 3)
        let url = try XCTUnwrap(offline.last?.url)
        XCTAssertTrue(url.path.hasSuffix("/MusicGenres"))
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(query.first { $0.name == "userId" }?.value, Self.id(99))
        XCTAssertEqual(query.first { $0.name == "parentId" }?.value, Self.id(77))
        XCTAssertEqual(query.first { $0.name == "enableImages" }?.value, "false")
        XCTAssertEqual(query.first { $0.name == "limit" }?.value, "4096")
        await model.checkOnDemand(scope: scope, allowsNetwork: true, refresh: true)
        XCTAssertEqual(model.record, record)
        XCTAssertNil(model.errorMessage)
        let refreshed = await requests.requests
        XCTAssertEqual(refreshed.count, 4)
        XCTAssertTrue(refreshed.last?.url?.path.hasSuffix("/Items") == true)
    }

    func testGenreSummaryRejectsMissingDuplicateWrongKindAndIncompleteAuthority() async throws {
        let id = Self.id(1)
        let genre = ["Id": id, "Type": "MusicGenre", "Name": "Rock"]
        let cases: [([[String: String]], Int)] = [
            ([genre], 2), ([genre, genre], 2),
            ([["Id": Self.id(2), "Type": "MusicGenre", "Name": "Rock"]], 1),
            ([["Id": id, "Type": "MusicArtist", "Name": "Rock"]], 1),
            ([["Id": id, "Type": "MusicGenre", "Name": ""]], 1),
        ]
        for (items, total) in cases {
            let data = try JSONSerialization.data(withJSONObject: [
                "Items": items, "StartIndex": 0, "TotalRecordCount": total,
            ])
            let library = FoundationJellyfinLibrary(session: Self.session) { request in
                (
                    data,
                    HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }.scoped(to: Self.id(77))
            do {
                _ = try await library.primaryGenreCanonicalNames(ids: [id], kind: .genre)
                XCTFail("An unresolved ID cannot supply a genre display name")
            } catch {}
        }
    }

    func testWhitespaceOnlyGenreDisplayNameRejectsWithoutPublishingPartialCensus() async throws {
        let library = try genreLabelLibrary(["Rock", " \t\n"])
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        try await requireGenreCompletion(model.buildCompletion, model: model)
        XCTAssertNil(model.record)
        XCTAssertEqual(model.processedSongs, 1)
        XCTAssertEqual(
            model.errorMessage, "Some song tags were unavailable. No partial index was saved.")
    }

    func testOmittedGenreFieldsFailWhileExplicitEmptyArraysAreValid() async throws {
        let data = Data(
            "{\"Items\":[{\"Id\":\"\(Self.id(100))\",\"Type\":\"Audio\"}],\"StartIndex\":0,\"TotalRecordCount\":1}"
                .utf8)
        let library = FoundationJellyfinLibrary(session: Self.session) { request in
            (
                data,
                HTTPURLResponse(
                    url: request.url!, statusCode: 200,
                    httpVersion: nil, headerFields: nil)!
            )
        }
        do {
            _ = try await library.primaryGenreMetadataPage(startIndex: 0)
            XCTFail("Missing fields were interpreted as untagged")
        } catch { XCTAssertEqual(error as? FoundationPrimaryGenreIndex.Failure, .unknownMetadata) }

        let emptyData = Data(
            """
            {"Items":[{"Id":"\(Self.id(100))","Type":"Audio","Name":"Synthetic Untagged","Genres":[],"GenreItems":[]}],"StartIndex":0,"TotalRecordCount":1}
            """.utf8)
        let requests = PrimaryGenreRequests()
        let explicitEmptyLibrary = FoundationJellyfinLibrary(session: Self.session) { request in
            await requests.append(request)
            return (
                emptyData,
                HTTPURLResponse(
                    url: request.url!, statusCode: 200,
                    httpVersion: nil, headerFields: nil)!
            )
        }
        let page = try await explicitEmptyLibrary.primaryGenreMetadataPage(startIndex: 0)
        XCTAssertEqual(page.startIndex, 0)
        XCTAssertEqual(page.total, 1)
        XCTAssertNil(page.nextStartIndex)
        XCTAssertEqual(page.songs.count, 1)
        let song = try XCTUnwrap(page.songs.first)
        XCTAssertEqual(song.id, Self.id(100))
        XCTAssertTrue(song.genres.isEmpty, "Explicit empty fields represent an untagged song")
        let sent = await requests.requests.count
        XCTAssertEqual(sent, 1, "Accept explicit empty metadata without a retry or extra demand")
    }

    func testGenreDemandReusesCurrentRecordAndRotatesChecksAcrossPages() async throws {
        @MainActor final class Clock {
            var instant = ContinuousClock.now
        }
        let clock = Clock()
        let model = FoundationPrimaryGenresModel(
            library: try library(), freshnessNow: { clock.instant })
        model.start()
        try await requireGenreCompletion(model.buildCompletion, model: model)
        let saved = try XCTUnwrap(model.record)
        let requests = PrimaryGenreRequests()
        let changed = try library(recorder: requests, secondTags: [[9], []])
        model.bind(changed)
        let scope = changed.primaryGenreIndexScope

        await model.checkOnDemand(scope: scope, allowsNetwork: true, refresh: true)
        XCTAssertEqual(model.record, saved, "An unchanged sample must not replace the census")
        clock.instant = clock.instant.advanced(by: .seconds(299))
        await model.checkOnDemand(scope: scope, allowsNetwork: true)
        let afterReentry = await requests.requests.count
        XCTAssertEqual(afterReentry, 1, "Rapid reentry must reuse the check")
        clock.instant = clock.instant.advanced(by: .seconds(1))
        await model.checkOnDemand(scope: scope, allowsNetwork: true)

        let offsets = await requests.requests.map { request in
            URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "startIndex" })?.value
        }
        XCTAssertEqual(offsets, ["0", "2", "0", "2"])
        XCTAssertNotEqual(model.record?.snapshot.censusID, saved.snapshot.censusID)
        XCTAssertEqual(model.record?.snapshot.primaryBySongID[Self.id(102)], [Self.id(9)])
    }

    func testGenreDemandDetectsChangedThirdTagWhenPreviousPrimaryChoicesMatch() async throws {
        let model = FoundationPrimaryGenresModel(
            library: try library(firstTags: [[1, 2, 3], [1, 2]]))
        model.start()
        try await requireGenreCompletion(model.buildCompletion, model: model)
        let old = try XCTUnwrap(model.record)
        let changed = try library(firstTags: [[1, 2], [1, 2]])
        XCTAssertEqual(
            old.snapshot.primaryBySongID[Self.id(100)],
            old.snapshot.primaryGenreIDs(for: [Self.id(1), Self.id(2)]))
        model.bind(changed)
        await model.checkOnDemand(
            scope: changed.primaryGenreIndexScope, allowsNetwork: true, refresh: true)
        let updated = try XCTUnwrap(model.record)
        XCTAssertEqual(updated.snapshot.songCount, old.snapshot.songCount)
        XCTAssertNotEqual(updated.snapshot.censusID, old.snapshot.censusID)
        XCTAssertEqual(updated.snapshot.primaryBySongID, old.snapshot.primaryBySongID)
        XCTAssertEqual(old.snapshot.songCountsByGenre[Self.id(3)], 1)
        XCTAssertNil(updated.snapshot.songCountsByGenre[Self.id(3)])
    }

    func testGenreDemandLegacyRecordUpgradesOnceAndMalformedCursorRetainsPreviousIndex()
        async throws
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "legacy-genre-demand", root: root)
        let requests = PrimaryGenreRequests()
        let library = try library(recorder: requests, cache: cache)
        let original = FoundationPrimaryGenresModel(library: library, appVersion: "one")
        original.start()
        try await requireGenreCompletion(original.buildCompletion, model: original)
        let saved = try XCTUnwrap(original.record)
        let legacy = FoundationPrimaryGenreRecord(
            snapshot: saved.snapshot, descriptors: saved.descriptors,
            builtWithAppVersion: saved.builtWithAppVersion,
            contentMetadataVersion: saved.contentMetadataVersion,
            contentIndex: saved.contentIndex)
        try await cache.writePrimaryGenres(
            legacy,
            key: library.catalogCacheKey("primary-genres-v\(saved.snapshot.scope.policyVersion)"),
            permit: .init())
        let reopened = FoundationPrimaryGenresModel(library: library, appVersion: "one")
        await reopened.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        XCTAssertEqual(reopened.record, legacy)
        let before = await requests.requests.count
        await reopened.checkOnDemand(scope: library.primaryGenreIndexScope, allowsNetwork: true)
        let upgraded = try XCTUnwrap(reopened.record)
        XCTAssertNotNil(upgraded.membershipDigests)
        XCTAssertNotEqual(upgraded.snapshot.censusID, legacy.snapshot.censusID)
        await reopened.checkOnDemand(scope: library.primaryGenreIndexScope, allowsNetwork: true)
        let after = await requests.requests.count
        XCTAssertEqual(after - before, 2)

        let wrong = try Self.body(start: 1, sets: [[7]], total: 2)
        let invalid = FoundationJellyfinLibrary(session: Self.session) { request in
            (
                wrong,
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }.scoped(to: Self.id(77))
        reopened.bind(invalid)
        await reopened.checkOnDemand(
            scope: invalid.primaryGenreIndexScope, allowsNetwork: true, refresh: true)
        XCTAssertEqual(
            reopened.errorMessage,
            "The library returned an incomplete page of songs."
                + " The previous complete index is still in use."
        )
        XCTAssertEqual(reopened.record, upgraded)
    }

    func testGenreDemandRebuildsSameVersionChangedTotalFromReceivedFirstPage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "genre-demand-total", root: root)
        let model = FoundationPrimaryGenresModel(
            library: try library(cache: cache), appVersion: "same")
        model.start()
        try await requireGenreCompletion(model.buildCompletion, model: model)
        let original = try XCTUnwrap(model.record)
        let requests = PrimaryGenreRequests()
        let changed = try library(recorder: requests, cache: cache, secondTags: [[1], [], [7]])
        let reopened = FoundationPrimaryGenresModel(library: changed, appVersion: "same")
        await reopened.checkOnDemand(scope: changed.primaryGenreIndexScope, allowsNetwork: true)
        let count = await requests.requests.count
        XCTAssertEqual(count, 2, "The first response serves as page zero of the census")
        XCTAssertEqual(reopened.record?.snapshot.songCount, 5)
        XCTAssertEqual(reopened.record?.builtWithAppVersion, original.builtWithAppVersion)
        XCTAssertNotEqual(reopened.record?.snapshot.censusID, original.snapshot.censusID)
        let restored = FoundationPrimaryGenresModel(library: changed, appVersion: "same")
        await restored.configure(changed)
        XCTAssertEqual(restored.record, reopened.record)
    }

    func testGenreDemandCoalescesWindowsAndRetainsSavedIndexOnFailure() async throws {
        let model = FoundationPrimaryGenresModel(library: try library())
        model.start()
        try await requireGenreCompletion(model.buildCompletion, model: model)
        let previous = try XCTUnwrap(model.record)
        let requests = PrimaryGenreRequests()
        let gate = PrimaryGenreGate()
        let broken = try library(
            recorder: requests, failSecond: true, gate: gate, secondTags: [[1], [], [7]])
        model.bind(broken)
        let scope = broken.primaryGenreIndexScope
        let one = Task {
            await model.checkOnDemand(scope: scope, allowsNetwork: true, refresh: true)
        }
        guard await gate.started() else {
            model.cancel()
            await gate.release()
            XCTFail("First freshness request did not reach the synthetic transport")
            return
        }
        let two = Task {
            await model.checkOnDemand(scope: scope, allowsNetwork: true, refresh: true)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while model.genreDemandCountForTesting < 2 && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.genreDemandCountForTesting, 2)
        one.cancel()
        XCTAssertEqual(model.record, previous)
        await gate.release()
        try await requireGenreCompletion(one, model: model)
        try await requireGenreCompletion(two, model: model)
        XCTAssertEqual(model.record, previous)
        XCTAssertNotNil(model.errorMessage)
        await model.checkOnDemand(scope: scope, allowsNetwork: true)
        let count = await requests.requests.count
        XCTAssertEqual(count, 2, "Both windows share the probe and its failing second page")
    }

    func testGenreDemandOfflineAndLibrarySwitchRejectLateProbe() async throws {
        let model = FoundationPrimaryGenresModel(library: try library())
        model.start()
        try await requireGenreCompletion(model.buildCompletion, model: model)
        let original = model.record
        let gate = PrimaryGenreGate()
        let requests = PrimaryGenreRequests()
        let held = try library(recorder: requests, gate: gate, secondTags: [[1], [], [7]])
        model.bind(held)
        let scope = held.primaryGenreIndexScope
        await model.checkOnDemand(scope: scope, allowsNetwork: false, refresh: true)
        let offlineReads = await requests.requests.count
        XCTAssertEqual(offlineReads, 0)
        let one = Task {
            await model.checkOnDemand(scope: scope, allowsNetwork: true, refresh: true)
        }
        guard await gate.started() else {
            model.cancel()
            await gate.release()
            XCTFail("Expected an in-flight freshness request")
            return
        }
        model.suspendForOffline()
        XCTAssertEqual(model.record, original)
        let other = held.scoped(to: Self.id(78))
        model.bind(other)
        await gate.release()
        try await requireGenreCompletion(one, model: model)
        await model.checkOnDemand(scope: scope, allowsNetwork: true, refresh: true)
        let reads = await requests.requests.count
        XCTAssertEqual(reads, 1, "A departing request cannot fetch the new library or publish")
        XCTAssertNil(model.record)
        await model.checkOnDemand(scope: other.primaryGenreIndexScope, allowsNetwork: true)
        XCTAssertEqual(model.record?.snapshot.scope, other.primaryGenreIndexScope)
        XCTAssertEqual(model.record?.snapshot.songCount, 5)
    }

    func testGenreDemandRecoversMissingIndexAndHonorsCancellation() async throws {
        let requests = PrimaryGenreRequests()
        let gate = PrimaryGenreGate()
        let held = try library(recorder: requests, gate: gate)
        let model = FoundationPrimaryGenresModel(library: held)
        let scope = held.primaryGenreIndexScope
        await model.checkOnDemand(scope: scope, allowsNetwork: false)
        let consumer = Task { await model.checkOnDemand(scope: scope, allowsNetwork: true) }
        guard await gate.started() else {
            model.cancel()
            await gate.release()
            XCTFail("Expected a foreground demand for the missing index")
            return
        }
        consumer.cancel()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while model.isBuilding && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(model.isBuilding)
        await gate.release()
        try await requireGenreCompletion(consumer, model: model)
        XCTAssertNil(model.record)
        await model.checkOnDemand(scope: scope, allowsNetwork: true)
        XCTAssertEqual(model.record?.snapshot.songCount, 4)
        let reads = await requests.requests.count
        XCTAssertEqual(reads, 3, "One cancelled page, followed by one complete two-page census")
    }

    func testAutomaticPreparationWaitsForOnlineAndPersistsOneSuccessfulAppVersion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "automatic-primary", root: root)
        let requests = PrimaryGenreRequests()
        let library = try library(recorder: requests, cache: cache)
        let first = FoundationPrimaryGenresModel(library: library, appVersion: "0.6.0(247)")
        await first.prepareAutomaticallyIfNeeded(allowsNetwork: false)
        XCTAssertFalse(first.isBuilding)
        let offlineReads = await requests.requests.count
        XCTAssertEqual(offlineReads, 0)
        async let one: Void = first.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        async let two: Void = first.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        _ = await (one, two)
        await first.buildCompletion?.value
        XCTAssertEqual(first.record?.builtWithAppVersion, "0.6.0(247)")
        let afterFirst = await requests.requests.count
        XCTAssertEqual(afterFirst, 2, "Concurrent app/connectivity boundaries share one census")
        let nextLaunch = FoundationPrimaryGenresModel(library: library, appVersion: "0.6.0(247)")
        await nextLaunch.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        XCTAssertFalse(nextLaunch.isBuilding)
        XCTAssertEqual(nextLaunch.record, first.record)
        let afterRelaunch = await requests.requests.count
        XCTAssertEqual(
            afterRelaunch, afterFirst, "A persisted successful marker suppresses duplicate work")
    }

    func testAppUpdatePublishesPreviousGenresWhileBuildingReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "automatic-update", root: root)
        let firstLibrary = try library(cache: cache)
        let first = FoundationPrimaryGenresModel(library: firstLibrary, appVersion: "0.6.0(246)")
        await first.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        try await requireGenreCompletion(first.buildCompletion, model: first)
        let previous = try XCTUnwrap(first.record)
        let gate = PrimaryGenreGate()
        let updatedLibrary = try library(cache: cache, gate: gate)
        let updated = FoundationPrimaryGenresModel(
            library: updatedLibrary, appVersion: "0.6.0(247)")
        await updated.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        guard await gate.started() else {
            updated.cancel()
            await gate.release()
            XCTFail("Primary genre request did not enter its hold within 5 seconds")
            return
        }
        XCTAssertTrue(updated.isBuilding)
        XCTAssertEqual(updated.record, previous)
        await gate.release()
        try await requireGenreCompletion(updated.buildCompletion, model: updated)
        XCTAssertEqual(updated.record?.builtWithAppVersion, "0.6.0(247)")
        XCTAssertNotEqual(updated.record?.snapshot.censusID, previous.snapshot.censusID)
    }

    func testFailedAutomaticBuildDoesNotMarkVersionOrLoopAndVisibleRetryCanRecover() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "automatic-failure", root: root)
        let requests = PrimaryGenreRequests()
        let good = try library(recorder: requests, cache: cache)
        let previous = FoundationPrimaryGenresModel(library: good, appVersion: "0.6.0(246)")
        await previous.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        await previous.buildCompletion?.value
        let accepted = try XCTUnwrap(previous.record)
        let failing = try library(recorder: requests, cache: cache, failSecond: true)
        let updated = FoundationPrimaryGenresModel(library: failing, appVersion: "0.6.0(247)")
        await updated.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        await updated.buildCompletion?.value
        XCTAssertEqual(updated.record, accepted)
        XCTAssertNotNil(updated.errorMessage)
        let failedReads = await requests.requests.count
        await updated.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        await updated.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        let repeatedReads = await requests.requests.count
        XCTAssertEqual(
            repeatedReads, failedReads,
            "Foreground/appearance changes cannot endlessly retry failure")
        XCTAssertTrue(updated.canRetryPreparation)
        updated.bind(good)
        await updated.checkOnDemand(
            scope: good.primaryGenreIndexScope, allowsNetwork: true, refresh: true)
        XCTAssertEqual(updated.record?.builtWithAppVersion, "0.6.0(247)")
        XCTAssertFalse(updated.canRetryPreparation)
    }

    func testOfflineSuspensionRejectsLateAutomaticResultAndResumesAfterOnlineReturn() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "automatic-suspend", root: root)
        let gate = PrimaryGenreGate()
        let held = try library(cache: cache, gate: gate)
        let model = FoundationPrimaryGenresModel(library: held, appVersion: "0.6.0(247)")
        await model.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        guard await gate.started() else {
            model.cancel()
            await gate.release()
            XCTFail("Primary genre request did not enter its hold within 5 seconds")
            return
        }
        let old = model.buildCompletion
        model.suspendForOffline()
        await model.prepareAutomaticallyIfNeeded(allowsNetwork: false)
        XCTAssertFalse(model.isBuilding)
        await gate.release()
        try await requireGenreCompletion(old, model: model)
        XCTAssertNil(model.record)
        let good = try library(cache: cache)
        model.bind(good)
        await model.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        try await requireGenreCompletion(model.buildCompletion, model: model)
        XCTAssertEqual(model.record?.builtWithAppVersion, "0.6.0(247)")
    }

    func testFailedCacheWriteDoesNotPublishSuccessfulVersionMarker() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "automatic-write-failure", root: root)
        _ = await cache.invalidate()
        let library = try library(cache: cache)
        let model = FoundationPrimaryGenresModel(library: library, appVersion: "0.6.0(247)")
        await model.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        await model.buildCompletion?.value
        XCTAssertNotNil(
            model.record, "Complete in-memory data remains useful after a cache write failure")
        XCTAssertNil(model.record?.builtWithAppVersion)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.canRetryPreparation)
        let writable = FoundationCatalogPageCache(scope: "automatic-write-failure", root: root)
        let recoveredLibrary = try self.library(cache: writable)
        model.bind(recoveredLibrary)
        await model.checkOnDemand(
            scope: recoveredLibrary.primaryGenreIndexScope, allowsNetwork: true, refresh: true)
        XCTAssertEqual(model.record?.builtWithAppVersion, "0.6.0(247)")
        XCTAssertFalse(model.canRetryPreparation)
    }

    func testCompletedCacheRestoresWithoutNetworkAndFailedRefreshKeepsPreviousResult() async throws
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "primary-fixture", root: root)
        let recorder = PrimaryGenreRequests()
        let good = try library(recorder: recorder, cache: cache)
        let model = FoundationPrimaryGenresModel(library: good)
        model.start()
        await model.buildCompletion?.value
        let accepted = try XCTUnwrap(model.record)
        let savedReads = await recorder.requests.count
        let failing = try library(recorder: recorder, cache: cache, failSecond: true)
        let restored = FoundationPrimaryGenresModel(library: failing)
        await restored.configure(failing)
        let restoredReads = await recorder.requests.count
        XCTAssertEqual(restoredReads, savedReads)
        XCTAssertEqual(restored.record, accepted)
        restored.start()
        await restored.buildCompletion?.value
        XCTAssertEqual(restored.record, accepted)
        XCTAssertNotNil(restored.errorMessage)
    }

    func testScopeChangeAndCancellationRejectLateProductionResponse() async throws {
        let gate = PrimaryGenreGate()
        let data = try Self.body(start: 0, sets: [[1]], total: 1)
        let library = FoundationJellyfinLibrary(session: Self.session) { request in
            await gate.wait()
            return (
                data,
                HTTPURLResponse(
                    url: request.url!, statusCode: 200,
                    httpVersion: nil, headerFields: nil)!
            )
        }
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        let pending = model.buildCompletion
        guard await gate.started() else {
            model.cancel()
            await gate.release()
            XCTFail("Primary genre request did not enter its hold within 5 seconds")
            return
        }
        model.bind(library.scoped(to: Self.id(77)))
        await gate.release()
        try await requireGenreCompletion(pending, model: model)
        XCTAssertNil(model.record)
        XCTAssertFalse(model.isBuilding)
        XCTAssertTrue(model.items(localOnly: false).isEmpty)
    }

    func testTypedGenreResolverUsesCanonicalMapWithoutRemoteGenreQuery() async throws {
        let recorder = PrimaryGenreRequests()
        let library = try library(recorder: recorder)
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        await model.buildCompletion?.value
        let record = try XCTUnwrap(model.record)
        let resolver = FoundationSearchResolver(
            library: library,
            genreSearch: { query, _, limit in
                record.page(query: query, limit: limit)
            })
        let result = try await resolver.resolve(query: "Genre 1")
        XCTAssertEqual(
            result.direct.first { $0.kind == .genre }?.page.items.map(\.id), [Self.id(1)])
        let requests = await recorder.requests
        XCTAssertFalse(requests.contains { $0.url?.path.hasSuffix("MusicGenres") == true })
    }

    func testPrimaryCachePreservesPriorRecordOnRejectedWriteAndRetiresWithAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "primary-cache", root: root)
        let library = try library()
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        await model.buildCompletion?.value
        let record = try XCTUnwrap(model.record)
        try await cache.writePrimaryGenres(record, key: "primary-v1", permit: .init())
        let invalid = FoundationPrimaryGenreRecord(snapshot: record.snapshot, descriptors: [])
        do {
            try await cache.writePrimaryGenres(invalid, key: "primary-v1", permit: .init())
            XCTFail("Invalid codec payload replaced a valid record")
        } catch {}
        let retained = try await cache.readPrimaryGenres(
            key: "primary-v1", scope: record.snapshot.scope)
        XCTAssertEqual(retained, record)
        let revoked = FoundationPageWritePermit()
        revoked.revoke()
        do {
            try await cache.writePrimaryGenres(record, key: "primary-v1", permit: revoked)
            XCTFail("Revoked writer published")
        } catch {}
        let removed = await cache.invalidate()
        XCTAssertTrue(removed)
        do {
            try await cache.writePrimaryGenres(record, key: "primary-v1", permit: .init())
            XCTFail("Retired writer recreated account cache")
        } catch {}
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: root.appendingPathComponent(cache.scope).path))
    }
    func testCorruptCacheIsReportedAndPrimaryTrimmingPreservesOrdinaryPages() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "primary-corrupt", root: root)
        let model = FoundationPrimaryGenresModel(library: try library())
        model.start()
        await model.buildCompletion?.value
        let record = try XCTUnwrap(model.record)
        await cache.write(.init(items: [], nextStartIndex: nil), key: "ordinary")
        for key in ["one", "two", "three"] {
            try await cache.writePrimaryGenres(record, key: key, permit: .init())
        }
        let directory = root.appendingPathComponent(cache.scope)
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey])
        XCTAssertEqual(urls.filter { $0.pathExtension == "primarygenres" }.count, 2)
        XCTAssertEqual(urls.filter { $0.pathExtension == "page" }.count, 1)
        XCTAssertFalse(urls.contains { $0.pathExtension == "primarytmp" })
        let expectedBytes = try urls.reduce(Int64(0)) {
            $0 + Int64(try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        let measuredBytes = await cache.storageBytes()
        XCTAssertEqual(measuredBytes, expectedBytes)
        let corrupted = directory.appendingPathComponent(
            FoundationArtworkCache.digest("three") + ".primarygenres")
        try Data([0, 1, 2]).write(to: corrupted)
        do {
            _ = try await cache.readPrimaryGenres(key: "three", scope: record.snapshot.scope)
            XCTFail("Corruption was treated as an empty successful index")
        } catch {}
    }

    func testCacheSaveFailureKeepsCompleteRuntimeResultAndReportsFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([0]).write(to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "primary-save-failure", root: root)
        let library = try library(cache: cache)
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        await model.buildCompletion?.value
        XCTAssertNotNil(model.record)
        XCTAssertEqual(
            model.errorMessage, "Primary genres are ready, but this index could not be saved.")
        XCTAssertFalse(model.items(localOnly: false).isEmpty)
    }

    func testMetadataPageBudgetRejectsRequest1001BeforeTransport() async throws {
        let recorder = PrimaryGenreRequests()
        let library = FoundationJellyfinLibrary(session: Self.session) { request in
            await recorder.append(request)
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
                .queryItems!
            let offset = Int(query.first { $0.name == "startIndex" }!.value!)!
            let id = String(format: "%032x", offset + 100)
            let data = Data(
                "{\"Items\":[{\"Id\":\"\(id)\",\"Type\":\"Audio\",\"Genres\":[\"Genre\"],\"GenreItems\":[{\"Id\":\"00000000000000000000000000000001\",\"Name\":\"Genre\"}]}],\"StartIndex\":\(offset),\"TotalRecordCount\":1001}"
                    .utf8)
            return (
                data,
                HTTPURLResponse(
                    url: request.url!, statusCode: 200,
                    httpVersion: nil, headerFields: nil)!
            )
        }
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        await model.buildCompletion?.value
        let count = await recorder.requests.count
        XCTAssertEqual(count, 1000)
        XCTAssertNil(model.record)
        XCTAssertTrue(model.errorMessage?.contains("indexing limits") == true)
    }

    func testCrashStagingIsAccountedRecoveredAndUnknownPathsArePreserved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "primary-staging", root: root)
        let model = FoundationPrimaryGenresModel(library: try library())
        model.start()
        await model.buildCompletion?.value
        let record = try XCTUnwrap(model.record)
        try await cache.writePrimaryGenres(record, key: "primary", permit: .init())
        let measuredBaseline = await cache.storageBytes()
        let baseline = try XCTUnwrap(measuredBaseline)
        let directory = root.appendingPathComponent(cache.scope)
        let staging = directory.appendingPathComponent(UUID().uuidString + ".primarytmp")
        try Data(repeating: 1, count: 1024).write(to: staging)
        let withStaging = await cache.storageBytes()
        XCTAssertEqual(withStaging, baseline + 1024)
        let restored = try await cache.readPrimaryGenres(
            key: "primary", scope: record.snapshot.scope)
        XCTAssertEqual(restored, record)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        let unknown = directory.appendingPathComponent("unknown.primarytmp")
        try Data([1]).write(to: unknown)
        do {
            _ = try await cache.readPrimaryGenres(key: "primary", scope: record.snapshot.scope)
            XCTFail("Unknown staging name was silently accepted or removed")
        } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: unknown.path))
        try FileManager.default.removeItem(at: unknown)
        let afterRecovery = try await cache.readPrimaryGenres(
            key: "primary", scope: record.snapshot.scope)
        XCTAssertEqual(afterRecovery, record)
    }

    func testCanonicalGenreRoutesRejectStaleMarkerCrossScopeAndRefreshSameGenre() async throws {
        let library = try library()
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        await model.buildCompletion?.value
        let original = try XCTUnwrap(model.record?.descriptors.first)
        XCTAssertNotNil(
            model.canonicalRecord(for: original, libraryScope: library.primaryGenreIndexScope))
        var relabeled = original
        relabeled.title = "Unrecognized descriptor"
        XCTAssertNil(
            model.canonicalRecord(for: relabeled, libraryScope: library.primaryGenreIndexScope))
        var foreign = original
        foreign.catalogSource = .local(sourceID: UUID())
        XCTAssertNil(
            model.canonicalRecord(for: foreign, libraryScope: library.primaryGenreIndexScope))
        XCTAssertNil(
            model.canonicalRecord(
                for: original,
                libraryScope: library.scoped(to: Self.id(78)).primaryGenreIndexScope))
        model.start()
        await model.buildCompletion?.value
        let updated = try XCTUnwrap(model.record?.descriptors.first { $0.id == original.id })
        XCTAssertNotEqual(updated.primaryGenreCensusID, original.primaryGenreCensusID)
        XCTAssertNil(
            model.canonicalRecord(for: original, libraryScope: library.primaryGenreIndexScope))
        XCTAssertNotNil(
            model.canonicalRecord(for: updated, libraryScope: library.primaryGenreIndexScope))
        let encoded = try JSONEncoder().encode(updated)
        XCTAssertEqual(try JSONDecoder().decode(FoundationItem.self, from: encoded), updated)
        let legacy = FoundationItem(
            id: "legacy", title: "", subtitle: "", kind: .genre, duration: nil)
        let legacyData = try JSONEncoder().encode(legacy)
        XCTAssertNil(
            try JSONDecoder().decode(FoundationItem.self, from: legacyData).primaryGenreCensusID)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: legacyData) as? [String: Any])
        XCTAssertNil(object["primaryGenreCensusID"])
    }

    func testCanonicalDestinationUsesOrderedSongMembershipOnlineAndColdDownloadedProjection()
        async throws
    {
        let model = FoundationPrimaryGenresModel(library: try library())
        model.start()
        await model.buildCompletion?.value
        let record = try XCTUnwrap(model.record)
        let membership = record.songIDs(for: Self.id(1))
        XCTAssertEqual(membership, [Self.id(100), Self.id(101), Self.id(102)])
        let recorder = PrimaryGenreRequests()
        let resolver = FoundationJellyfinLibrary(session: Self.session) { request in
            await recorder.append(request)
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
                .queryItems!
            let ids = query.filter { $0.name == "ids" }.compactMap(\.value)
            let items: [[String: Any]] = ids.reversed().map {
                ["Id": $0, "Name": "Song " + String($0.suffix(2)), "Type": "Audio"]
            }
            let data = try JSONSerialization.data(withJSONObject: [
                "Items": items, "StartIndex": 0, "TotalRecordCount": ids.count,
            ])
            return (
                data,
                HTTPURLResponse(
                    url: request.url!, statusCode: 200,
                    httpVersion: nil, headerFields: nil)!
            )
        }.scoped(to: Self.id(77))
        let page = try await record.songPage(genreID: Self.id(1), startIndex: 0, library: resolver)
        XCTAssertEqual(
            page.items.map(\.id), membership,
            "Provider response order must not replace census order")
        XCTAssertNil(page.nextStartIndex)
        let requests = await recorder.requests
        XCTAssertEqual(requests.count, 1)
        let query = URLComponents(url: requests[0].url!, resolvingAgainstBaseURL: false)!
            .queryItems!
        XCTAssertEqual(query.filter { $0.name == "ids" }.compactMap(\.value), membership)
        XCTAssertEqual(query.first { $0.name == "includeItemTypes" }?.value, "Audio")
        XCTAssertNil(query.first { $0.name == "genreIds" })
        XCTAssertEqual(query.first { $0.name == "parentId" }?.value, Self.id(77))
        var foreign = FoundationItem(
            id: Self.id(101), title: "", subtitle: "", kind: .track, duration: nil)
        foreign.catalogSource = .local(sourceID: UUID())
        let downloaded = [
            FoundationItem(id: Self.id(102), title: "", subtitle: "", kind: .track, duration: nil),
            FoundationItem(id: Self.id(100), title: "", subtitle: "", kind: .track, duration: nil),
            foreign,
        ]
        XCTAssertEqual(
            record.readySongs(membershipIDs: membership, from: downloaded).map(\.id),
            [Self.id(100), Self.id(102)],
            "Cold downloads need no album genre tags or previous remote page")
        do {
            _ = try await record.songPage(
                genreID: Self.id(1), startIndex: 0,
                library: resolver.scoped(to: Self.id(78)))
            XCTFail("Canonical destination crossed selected-library scope")
        } catch { XCTAssertEqual(error as? FoundationLibraryError, .unavailable) }
        let stale = FoundationJellyfinLibrary(session: Self.session) { request in
            (
                Data("{\"Items\":[],\"StartIndex\":0,\"TotalRecordCount\":0}".utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }.scoped(to: Self.id(77))
        do {
            _ = try await record.songPage(genreID: Self.id(1), startIndex: 0, library: stale)
            XCTFail("Missing canonical IDs were presented as a successful empty genre")
        } catch { XCTAssertEqual(error as? FoundationLibraryError, .unavailable) }
    }

    func testCanonicalGenreModesProjectOnlyLoadedScopedSongReferences() throws {
        let source = try FoundationCatalogSource.jellyfin(scope: String(repeating: "a", count: 64))
        let foreign = FoundationCatalogSource.local(sourceID: UUID())
        let first = FoundationItem(
            id: Self.id(100), title: "One", subtitle: "", kind: .track, duration: 10,
            album: .init(id: Self.id(10), title: "First Album"),
            artist: .init(id: Self.id(20), title: "First Artist"), catalogSource: source)
        let repeated = FoundationItem(
            id: Self.id(101), title: "Two", subtitle: "", kind: .track, duration: 10,
            album: first.album, artist: first.artist, catalogSource: source)
        let second = FoundationItem(
            id: Self.id(102), title: "Three", subtitle: "", kind: .track, duration: 10,
            album: .init(id: Self.id(11), title: "Second Album"),
            artist: .init(id: Self.id(21), title: "Second Artist"), catalogSource: source)
        let missing = FoundationItem(
            id: Self.id(103), title: "No References", subtitle: "", kind: .track, duration: 10,
            catalogSource: source)
        var foreignSong = second
        foreignSong.catalogSource = foreign
        var foreignReference = second
        foreignReference.album = .init(
            id: Self.id(99), title: "Foreign Album", catalogSource: foreign)
        foreignReference.artist = .init(
            id: Self.id(98), title: "Foreign Artist", catalogSource: foreign)
        let songs = [first, repeated, second, missing, foreignSong, foreignReference]
        let albums = FoundationPrimaryGenreContent.albums.items(in: songs, source: source)
        let artists = FoundationPrimaryGenreContent.artists.items(in: songs, source: source)
        XCTAssertEqual(albums.map(\.id), [Self.id(10), Self.id(11)])
        XCTAssertEqual(artists.map(\.id), [Self.id(20), Self.id(21)])
        XCTAssertTrue(albums.allSatisfy { $0.kind == .album && $0.catalogSource == source })
        XCTAssertTrue(artists.allSatisfy { $0.kind == .artist && $0.catalogSource == source })
        XCTAssertEqual(first.relatedAlbum?.id, albums.first?.id)
        XCTAssertEqual(first.relatedArtist?.id, artists.first?.id)
        XCTAssertEqual(
            FoundationPrimaryGenreContent.tracks.items(in: songs, source: source).map(\.id),
            [first.id, repeated.id, second.id, missing.id, foreignReference.id])
    }

    func testGenreProjectionKeepsRawPaginationAndStopsDuplicateCollectionDemand() async throws {
        let source = try FoundationCatalogSource.jellyfin(scope: String(repeating: "a", count: 64))
        let track = FoundationItem(
            id: Self.id(100), title: "One", subtitle: "", kind: .track, duration: 10,
            album: .init(id: Self.id(10), title: "Album"), catalogSource: source)
        let missing = FoundationItem(
            id: Self.id(101), title: "No References", subtitle: "", kind: .track, duration: 10,
            catalogSource: source)
        let model = FoundationBrowseModel()
        model.configureCatalogPagination()
        await model.load(.initial) { _ in .init(items: [track], nextStartIndex: 50) }
        let first = FoundationPrimaryGenreContent.albums.items(in: model.items, source: source)
        let demand = FoundationPrimaryGenreContent.albums.pageDemandIdentity(for: first)
        await model.loadNextPage { offset in
            XCTAssertEqual(offset, 50)
            return .init(items: [track, missing], nextStartIndex: 100)
        }
        XCTAssertEqual(model.nextStartIndex, 100)
        XCTAssertNil(model.errorMessage)
        let second = FoundationPrimaryGenreContent.albums.items(in: model.items, source: source)
        XCTAssertEqual(second, first)
        XCTAssertEqual(FoundationPrimaryGenreContent.albums.pageDemandIdentity(for: second), demand)
        XCTAssertTrue(
            FoundationPrimaryGenreContent.artists.items(in: model.items, source: source).isEmpty)
        XCTAssertNil(FoundationPrimaryGenreContent.tracks.pageDemandIdentity(for: model.items))
    }

    func testNewUserScrollDemandReachesAlbumAfterDuplicateOrMissingReferencePage() async throws {
        let source = try FoundationCatalogSource.jellyfin(scope: String(repeating: "a", count: 64))
        let first = FoundationItem(
            id: Self.id(100), title: "One", subtitle: "", kind: .track, duration: 10,
            album: .init(id: Self.id(10), title: "First Album"), catalogSource: source)
        let missing = FoundationItem(
            id: Self.id(101), title: "No References", subtitle: "", kind: .track, duration: 10,
            catalogSource: source)
        let later = FoundationItem(
            id: Self.id(102), title: "Later", subtitle: "", kind: .track, duration: 10,
            album: .init(id: Self.id(11), title: "Later Album"), catalogSource: source)
        let model = FoundationBrowseModel()
        model.configureCatalogPagination()
        await model.load(.initial) { _ in .init(items: [first], nextStartIndex: 50) }
        var demand = FoundationCatalogPageDemand()
        let firstEpoch = demand.epoch
        let initialIdentity = FoundationPrimaryGenreContent.albums.pageDemandIdentity(
            for: FoundationPrimaryGenreContent.albums.items(in: model.items, source: source))
        var offsets: [Int] = []
        await model.loadNextPage { offset in
            offsets.append(offset)
            return .init(items: [first, missing], nextStartIndex: 100)
        }
        XCTAssertEqual(model.nextStartIndex, 100)
        XCTAssertEqual(
            FoundationPrimaryGenreContent.albums.pageDemandIdentity(
                for: FoundationPrimaryGenreContent.albums.items(in: model.items, source: source)),
            initialIdentity)
        XCTAssertEqual(
            demand.epoch, firstEpoch, "A duplicate raw page cannot create another demand")
        for phase: ScrollPhase in [.idle, .tracking, .decelerating, .animating] {
            demand.scrollPhaseChanged(
                to: phase, footerVisible: true, active: true,
                allowsNetwork: true, isLoading: false, hasError: false)
            XCTAssertEqual(demand.epoch, firstEpoch)
        }
        let suppressed: [(footer: Bool, active: Bool, online: Bool, loading: Bool, error: Bool)] = [
            (false, true, true, false, false), (true, false, true, false, false),
            (true, true, false, false, false), (true, true, true, true, false),
            (true, true, true, false, true),
        ]
        for state in suppressed {
            demand.scrollPhaseChanged(
                to: .interacting, footerVisible: state.footer, active: state.active,
                allowsNetwork: state.online, isLoading: state.loading, hasError: state.error)
            XCTAssertEqual(demand.epoch, firstEpoch)
        }
        XCTAssertEqual(offsets, [50], "Suppressed phase changes must not fetch another raw page")
        demand.scrollPhaseChanged(
            to: .interacting, footerVisible: true, active: true,
            allowsNetwork: true, isLoading: false, hasError: false)
        XCTAssertNotEqual(demand.epoch, firstEpoch)
        await model.loadNextPage { offset in
            offsets.append(offset)
            return .init(items: [later], nextStartIndex: nil)
        }
        XCTAssertEqual(offsets, [50, 100])
        XCTAssertEqual(
            FoundationPrimaryGenreContent.albums.items(in: model.items, source: source).map(\.id),
            [Self.id(10), Self.id(11)])
        XCTAssertNil(model.nextStartIndex)
    }

    func testVisibleCanonicalGenrePagingIsBoundedOfflineSafeAndRequiresExplicitFailureRetry()
        async throws
    {
        let recorder = PrimaryGenreRequests()
        let resolver = FoundationJellyfinLibrary(session: Self.session) { request in
            await recorder.append(request)
            let requests = await recorder.requests
            if requests.count == 2 { throw URLError(.timedOut) }
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
                .queryItems!
            let ids = query.filter { $0.name == "ids" }.compactMap(\.value)
            let items = ids.reversed().map { ["Id": $0, "Name": "Synthetic", "Type": "Audio"] }
            let data = try JSONSerialization.data(withJSONObject: [
                "Items": items, "StartIndex": 0, "TotalRecordCount": ids.count,
            ])
            return (
                data,
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }.scoped(to: Self.id(77))
        let scope = try XCTUnwrap(resolver.primaryGenreIndexScope)
        let ids = (100..<225).map(Self.id)
        let census = UUID()
        let record = FoundationPrimaryGenreRecord(
            snapshot: .init(
                scope: scope, songCount: ids.count, censusID: census, completedAt: Date(),
                songCountsByGenre: [Self.id(1): ids.count], eligibleGenreIDs: [Self.id(1)],
                primaryBySongID: Dictionary(uniqueKeysWithValues: ids.map { ($0, [Self.id(1)]) }),
                orderedSongIDs: ids),
            descriptors: [
                .init(
                    id: Self.id(1), title: "Genre", subtitle: "", kind: .genre,
                    duration: nil, primaryGenreCensusID: census, catalogSource: scope.source)
            ])
        let model = FoundationBrowseModel()
        model.configureCatalogPagination()
        let load: (Int) async throws -> FoundationPage = {
            try await record.songPage(genreID: Self.id(1), startIndex: $0, library: resolver)
        }
        await model.load(.initial, using: load)
        XCTAssertEqual(model.items.count, 50)
        XCTAssertEqual(model.nextStartIndex, 50)
        await model.loadNextPage(ifActive: false, using: load)
        await model.loadNextPage(allowsNetwork: false, using: load)
        let admitted = await recorder.requests
        XCTAssertEqual(admitted.count, 1)
        await model.loadNextPage(using: load)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.items.count, 50)
        await model.loadNextPage(using: load)
        let afterFailure = await recorder.requests
        XCTAssertEqual(afterFailure.count, 2, "Visible demand must not automatically retry failure")
        await model.load(.more, using: load)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.items.count, 100)
        XCTAssertEqual(model.nextStartIndex, 100)
        await model.loadNextPage(using: load)
        XCTAssertEqual(model.items.map(\.id), ids)
        XCTAssertNil(model.nextStartIndex)
        await model.loadNextPage(using: load)
        let requests = await recorder.requests
        XCTAssertEqual(requests.count, 4)
        let counts = requests.map {
            URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)!.queryItems!
                .filter { $0.name == "ids" }.count
        }
        XCTAssertEqual(counts, [50, 50, 50, 25])
        XCTAssertTrue(requests.allSatisfy { !$0.url!.absoluteString.contains("genreIds") })
    }

    private func orderedGenreRecord(scope: FoundationPrimaryGenreIndex.Scope)
        -> (FoundationPrimaryGenreRecord, [FoundationPrimaryGenreMetadataPage.Song])
    {
        let rows: [FoundationPrimaryGenreMetadataPage.Song] = (0..<125).map { offset in
            let album = (offset * 7) % 65
            let artist = (offset * 11) % 53
            return .init(
                id: Self.id(1000 + offset), genres: [.init(id: Self.id(1), title: "Genre")],
                content: .init(
                    title: String(format: "Title %03d", (offset * 37) % 125),
                    album: .init(
                        id: Self.id(10_000 + album), title: String(format: "Album %03d", 64 - album)
                    ),
                    artist: .init(
                        id: Self.id(20_000 + artist),
                        title: String(format: "Artist %03d", 52 - artist)),
                    duration: offset.isMultiple(of: 10) ? nil : Double(500 - offset),
                    year: offset.isMultiple(of: 9) ? nil : 2000 + offset % 5,
                    dateAdded: offset.isMultiple(of: 8)
                        ? nil : Date(timeIntervalSince1970: 1_600_000_000 + Double(offset))))
        }
        var builder = FoundationPrimaryGenreContentIndex.Builder()
        builder.append(rows, source: scope.source)
        let census = UUID()
        let ids = rows.map(\.id)
        let record = FoundationPrimaryGenreRecord(
            snapshot: .init(
                scope: scope, songCount: ids.count, censusID: census, completedAt: Date(),
                songCountsByGenre: [Self.id(1): ids.count], eligibleGenreIDs: [Self.id(1)],
                primaryBySongID: Dictionary(uniqueKeysWithValues: ids.map { ($0, [Self.id(1)]) }),
                orderedSongIDs: ids),
            descriptors: [
                .init(
                    id: Self.id(1), title: "Genre", subtitle: "", kind: .genre,
                    duration: nil, primaryGenreCensusID: census, catalogSource: scope.source)
            ],
            contentMetadataVersion: FoundationPrimaryGenreContentIndex.version,
            contentIndex: builder.finish(songIDs: Set(ids)))
        return (record, rows)
    }

    func testFullGenreAlphabeticalOrderPrecedesPagingForAllThreeMediaTypes() async throws {
        let requests = PrimaryGenreRequests()
        let resolver = FoundationJellyfinLibrary(session: Self.session) { request in
            await requests.append(request)
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
                .queryItems!
            let ids = query.filter { $0.name == "ids" }.compactMap(\.value)
            let type = query.first { $0.name == "includeItemTypes" }!.value!
            let entries = ids.reversed().map { id -> [String: Any] in
                let value = Int(id, radix: 16)!
                let title: String
                switch type {
                case "Audio": title = String(format: "Title %03d", ((value - 1000) * 37) % 125)
                case "MusicAlbum": title = String(format: "Album %03d", 64 - (value - 10_000))
                default: title = String(format: "Artist %03d", 52 - (value - 20_000))
                }
                return [
                    "Id": id, "Name": title, "Type": type,
                    "ImageTags": ["Primary": "synthetic"],
                ]
            }
            let data = try JSONSerialization.data(withJSONObject: [
                "Items": entries, "StartIndex": 0, "TotalRecordCount": entries.count,
            ])
            return (
                data,
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }.scoped(to: Self.id(77))
        let scope = try XCTUnwrap(resolver.primaryGenreIndexScope)
        let (record, rows) = orderedGenreRecord(scope: scope)
        XCTAssertTrue(record.isValid(for: scope))
        let expectedTracks = rows.sorted { $0.content!.title < $1.content!.title }.map(\.id)
        let expectedAlbums = (0..<65).reversed().map { Self.id(10_000 + $0) }
        let expectedArtists = (0..<53).reversed().map { Self.id(20_000 + $0) }
        XCTAssertNotEqual(Array(expectedTracks.prefix(50)), Array(rows.prefix(50).map(\.id)))
        for (kind, expected) in [
            (FoundationItem.Kind.track, expectedTracks), (.album, expectedAlbums),
            (.artist, expectedArtists),
        ] {
            let source = try XCTUnwrap(record.contentSource(genreID: Self.id(1), kind: kind))
            XCTAssertEqual(source.ids, expected)
            let reverse = try XCTUnwrap(
                record.contentSource(genreID: Self.id(1), kind: kind, descending: true))
            XCTAssertEqual(reverse.ids, Array(expected.reversed()))
            var offset: Int? = 0
            var result: [String] = []
            var titles: [String] = []
            while let current = offset {
                let page = try await source.page(startIndex: current, library: resolver)
                XCTAssertLessThanOrEqual(page.items.count, 50)
                result += page.items.map(\.id)
                titles += page.items.map(\.title)
                XCTAssertTrue(page.items.allSatisfy { $0.catalogSource == scope.source })
                if kind != .track {
                    XCTAssertTrue(page.items.allSatisfy { $0.primaryImageTag == "synthetic" })
                }
                offset = page.nextStartIndex
            }
            XCTAssertEqual(
                result, expected, "Concatenated pages must preserve complete logical order")
            XCTAssertEqual(titles, titles.sorted())
            let finished = try await source.page(startIndex: expected.count, library: resolver)
            XCTAssertTrue(finished.items.isEmpty)
        }
        let captured = await requests.requests
        XCTAssertEqual(
            captured.count, 7, "125 tracks,65 albums,53 artists require3+2+2 bounded reads")
        for request in captured {
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
                .queryItems!
            XCTAssertLessThanOrEqual(query.filter { $0.name == "ids" }.count, 50)
            XCTAssertNil(query.first { $0.name == "genreIds" })
            let artist = query.first { $0.name == "includeItemTypes" }?.value == "MusicArtist"
            XCTAssertEqual(query.first { $0.name == "parentId" }?.value, artist ? nil : Self.id(77))
        }
        let source = try XCTUnwrap(record.contentSource(genreID: Self.id(1), kind: .album))
        do {
            _ = try await source.page(startIndex: 0, library: resolver.scoped(to: Self.id(78)))
            XCTFail("Changed library cannot resolve an old logical genre source")
        } catch { XCTAssertEqual(error as? FoundationLibraryError, .unavailable) }
        let after = await requests.requests
        XCTAssertEqual(after.count, captured.count)
    }

    func testMissingGenreCollectionMetadataDoesNotSilentlyCompleteAFilteredPage() async throws {
        let requests = PrimaryGenreRequests()
        let resolver = FoundationJellyfinLibrary(session: Self.session) { request in
            await requests.append(request)
            let data = Data("{\"Items\":[],\"StartIndex\":0,\"TotalRecordCount\":0}".utf8)
            return (
                data,
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }.scoped(to: Self.id(77))
        let scope = try XCTUnwrap(resolver.primaryGenreIndexScope)
        let (record, _) = orderedGenreRecord(scope: scope)
        let source = try XCTUnwrap(record.contentSource(genreID: Self.id(1), kind: .album))
        do {
            _ = try await source.page(startIndex: 0, library: resolver)
            XCTFail("Missing canonical album metadata must not become a successful empty result")
        } catch { XCTAssertEqual(error as? FoundationLibraryError, .unavailable) }
        let captured = await requests.requests
        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(source.ids.count, 65)
    }

    func testGenreDownloadedFilterAppliesBeforeSortingDeduplicationAndPaging() throws {
        let scope = try XCTUnwrap(
            FoundationJellyfinLibrary(session: Self.session).scoped(to: Self.id(77))
                .primaryGenreIndexScope)
        let (record, rows) = orderedGenreRecord(scope: scope)
        let readyRows = rows.enumerated().filter { $0.offset.isMultiple(of: 3) }.map(\.element)
        let ready = Set(readyRows.map(\.id) + [Self.id(999_999)])
        let expectedTracks = readyRows.sorted { $0.content!.title < $1.content!.title }.map(\.id)
        let expectedAlbums = Array(Set(readyRows.compactMap { $0.content?.album?.id })).sorted(
            by: >)
        let expectedArtists = Array(Set(readyRows.compactMap { $0.content?.artist?.id })).sorted(
            by: >)
        for (kind, expected) in [
            (FoundationItem.Kind.track, expectedTracks), (.album, expectedAlbums),
            (.artist, expectedArtists),
        ] {
            let source = try XCTUnwrap(
                record.contentSource(genreID: Self.id(1), kind: kind, readySongIDs: ready))
            XCTAssertEqual(source.ids, expected)
            XCTAssertFalse(source.ids.contains(Self.id(999_999)))
            XCTAssertTrue(
                try XCTUnwrap(
                    record.contentSource(genreID: Self.id(1), kind: kind, readySongIDs: [])
                ).ids.isEmpty)
        }
    }

    func testGenreSortOptionsUseOwnMediaFactsAndUnknownValuesRemainLast() throws {
        let scope = try XCTUnwrap(
            FoundationJellyfinLibrary(session: Self.session).primaryGenreIndexScope)
        let (record, rows) = orderedGenreRecord(scope: scope)
        let index = try XCTUnwrap(record.contentIndex)
        XCTAssertEqual(index.supportedSorts(kind: .album, membership: rows.map(\.id)), [.name])
        XCTAssertEqual(index.supportedSorts(kind: .artist, membership: rows.map(\.id)), [.name])
        XCTAssertEqual(
            Set(index.supportedSorts(kind: .track, membership: rows.map(\.id))),
            Set(FoundationPrimaryGenreSort.allCases))
        let duration = try XCTUnwrap(
            record.contentSource(
                genreID: Self.id(1), kind: .track, sort: .duration, descending: true))
        let known = duration.ids.compactMap { index.tracks[$0]?.duration }
        XCTAssertEqual(known, known.sorted(by: >))
        let firstUnknown = try XCTUnwrap(
            duration.ids.firstIndex { index.tracks[$0]?.duration == nil })
        XCTAssertTrue(
            duration.ids[firstUnknown...].allSatisfy { index.tracks[$0]?.duration == nil })
        XCTAssertNil(record.contentSource(genreID: Self.id(1), kind: .album, sort: .year))
        XCTAssertNil(record.contentSource(genreID: Self.id(1), kind: .artist, sort: .dateAdded))
        var builder = FoundationPrimaryGenreContentIndex.Builder()
        builder.append(
            [
                .init(id: "b", genres: [], content: .init(title: "Same")),
                .init(id: "a", genres: [], content: .init(title: "Same")),
            ], source: scope.source)
        let ties = try XCTUnwrap(builder.finish(songIDs: ["a", "b"]))
        XCTAssertEqual(ties.orderedIDs(membership: ["b", "a"], kind: .track), ["a", "b"])
        XCTAssertEqual(
            ties.orderedIDs(membership: ["b", "a"], kind: .track, descending: true), ["a", "b"])
    }

    func testLegacyGenreRecordKeepsEligibilityAndOfflineAlbumsWithoutClaimingPartialSort() throws {
        let scope = try XCTUnwrap(
            FoundationJellyfinLibrary(session: Self.session).primaryGenreIndexScope)
        let (current, _) = orderedGenreRecord(scope: scope)
        let legacy = FoundationPrimaryGenreRecord(
            snapshot: current.snapshot, descriptors: current.descriptors)
        XCTAssertTrue(legacy.isValid(for: scope))
        XCTAssertEqual(legacy.matchingItems(), current.matchingItems())
        XCTAssertNil(legacy.contentSource(genreID: Self.id(1), kind: .album))
        let unsupported = FoundationPrimaryGenreRecord(
            snapshot: current.snapshot, descriptors: current.descriptors,
            contentMetadataVersion: FoundationPrimaryGenreContentIndex.version + 1,
            contentIndex: current.contentIndex)
        XCTAssertNil(unsupported.contentSource(genreID: Self.id(1), kind: .album))
        XCTAssertNil(unsupported.contentSource(genreID: Self.id(1), kind: .track))
        let downloaded = [
            FoundationItem(
                id: Self.id(1000), title: "Z Track", subtitle: "", kind: .track, duration: 10,
                album: .init(id: "z-album", title: "Z Album")),
            FoundationItem(
                id: Self.id(1001), title: "A Track", subtitle: "", kind: .track, duration: 10,
                album: .init(id: "a-album", title: "A Album")),
        ]
        XCTAssertEqual(
            legacy.offlineContent(genreID: Self.id(1), kind: .album, downloaded: downloaded).map(
                \.id), ["a-album", "z-album"])
        XCTAssertEqual(
            legacy.offlineContent(genreID: Self.id(1), kind: .track, downloaded: downloaded).map(
                \.id), [Self.id(1001), Self.id(1000)])
        let data = try PropertyListEncoder().encode(legacy)
        let restored = try PropertyListDecoder().decode(
            FoundationPrimaryGenreRecord.self, from: data)
        XCTAssertEqual(restored, legacy)
        XCTAssertNil(restored.contentMetadataVersion)
    }

    func testGenreProviderDiagnosticDistinguishesRawMissingInvalidAndMismatchedMetadata()
        async throws
    {
        let cases: [(FoundationPrimaryGenreContentIssue, [String: Any])] = [
            (.rawGenreFieldsMissing, [:]),
            (
                .rawGenreDescriptorInvalid,
                [
                    "Genres": ["Private Genre"],
                    "GenreItems": [["Id": "invalid", "Name": "Private Genre"]],
                ]
            ),
            (
                .rawGenreReferenceMismatch,
                [
                    "Genres": ["Private Genre"],
                    "GenreItems": [["Id": Self.id(2), "Name": "Other Private Genre"]],
                ]
            ),
        ]
        for (expected, fields) in cases {
            var entry: [String: Any] = [
                "Id": Self.id(1), "Name": "Private Song Name", "Type": "Audio",
            ]
            entry.merge(fields) { _, value in value }
            let data = try JSONSerialization.data(withJSONObject: [
                "Items": [entry], "StartIndex": 0, "TotalRecordCount": 1,
            ])
            let library = FoundationJellyfinLibrary(session: Self.session) { request in
                (
                    data,
                    HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            let recorder = FoundationPrimaryGenreCensusDiagnostic()
            do {
                _ = try await FoundationPrimaryGenreCensusDiagnostic.$current.withValue(recorder) {
                    try await library.primaryGenreMetadataPage(startIndex: 0)
                }
                XCTFail("Invalid raw genre metadata must retain the original failure")
            } catch {
                XCTAssertEqual(error as? FoundationPrimaryGenreIndex.Failure, .unknownMetadata)
            }
            XCTAssertEqual(recorder.report()?.counts, [expected: 1])
            XCTAssertFalse(recorder.report()?.settingsSummary.contains("Private") == true)
        }
    }

    func testGenreBuilderDiagnosticCountsNameValidationConflictAndCoverageWithoutPayloads() throws {
        let scope = try XCTUnwrap(
            FoundationJellyfinLibrary(session: Self.session).primaryGenreIndexScope)
        let cases: [(FoundationPrimaryGenreContentIssue, FoundationPrimaryGenreContentMetadata)] = [
            (.emptyTrackTitle, .init(title: "")),
            (.oversizedTrackTitle, .init(title: String(repeating: "private", count: 100))),
            (.controlTrackTitle, .init(title: "private\nname")),
            (.emptyAlbumName, .init(title: "private", album: .init(id: Self.id(5), title: ""))),
            (
                .oversizedArtistName,
                .init(
                    title: "private",
                    artist: .init(id: Self.id(6), title: String(repeating: "private", count: 100)))
            ),
        ]
        for (expected, metadata) in cases {
            var builder = FoundationPrimaryGenreContentIndex.Builder()
            builder.append(
                [.init(id: Self.id(1), genres: [], content: metadata)], source: scope.source)
            XCTAssertNil(builder.finish(songIDs: [Self.id(1)]))
            XCTAssertEqual(builder.issueCounts, [expected: 1])
            XCTAssertFalse(
                FoundationPrimaryGenreContentFailure(counts: builder.issueCounts).settingsSummary
                    .contains("private"))
        }
        var conflict = FoundationPrimaryGenreContentIndex.Builder()
        conflict.append(
            (0..<2).map { value in
                .init(
                    id: Self.id(value + 1), genres: [],
                    content: .init(
                        title: "private", album: .init(id: Self.id(5), title: "private-\(value)"),
                        artist: .init(id: Self.id(6), title: "private-\(value)")))
            }, source: scope.source)
        XCTAssertNil(conflict.finish(songIDs: [Self.id(1), Self.id(2)]))
        XCTAssertEqual(conflict.issueCounts, [.conflictingAlbumName: 1, .conflictingArtistName: 1])
        var coverage = FoundationPrimaryGenreContentIndex.Builder()
        coverage.append(
            [.init(id: Self.id(1), genres: [], content: .init(title: "private"))],
            source: scope.source)
        XCTAssertNil(coverage.finish(songIDs: [Self.id(1), Self.id(2)]))
        XCTAssertEqual(coverage.issueCounts, [.coverageMismatch: 1])
    }

    func testGenreDiagnosticUsesOnlyExistingAutomaticCensusAndRetiresWithAccount() async throws {
        let requests = PrimaryGenreRequests()
        let data = try JSONSerialization.data(withJSONObject: [
            "Items": [
                [
                    "Id": Self.id(1), "Name": "", "Type": "Audio", "Genres": ["private"],
                    "GenreItems": [["Id": Self.id(2), "Name": "private"]],
                ]
            ], "StartIndex": 0, "TotalRecordCount": 1,
        ])
        let library = FoundationJellyfinLibrary(session: Self.session) { request in
            await requests.append(request)
            return (
                data,
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let model = FoundationPrimaryGenresModel(library: library, appVersion: "diagnostic")
        await model.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        await model.buildCompletion?.value
        XCTAssertNil(model.record, "Diagnostics must not change canonical publication behavior")
        XCTAssertEqual(model.preparationDiagnostic?.counts, [.emptyTrackTitle: 1])
        XCTAssertEqual(
            model.errorMessage, "Some song tags were unavailable. No partial index was saved.")
        await model.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        await model.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        let count = await requests.requests.count
        XCTAssertEqual(count, 1, "Diagnostics cannot add a provider read or foreground retry")
        model.bind(library.scoped(to: Self.id(3)))
        XCTAssertNil(model.preparationDiagnostic)
    }

    private func canonicalConflictSongs() -> [[String: Any]] {
        (0..<3).map { value in
            [
                "Id": Self.id(100 + value), "Name": ["C song", "A song", "B song"][value],
                "Type": "Audio", "Genres": ["Genre"],
                "GenreItems": [["Id": Self.id(1), "Name": "Genre"]],
                "AlbumId": Self.id(value == 2 ? 11 : 10),
                "Album": ["Z alias", "A alias", "M unchanged"][value],
                "AlbumArtists": [
                    [
                        "Id": Self.id(value == 2 ? 21 : 20),
                        "Name": ["Z alias", "A alias", "M unchanged"][value],
                    ]
                ],
            ]
        }
    }

    func testCanonicalConflictingNamesUseAuthoritativeNamesBeforeAllMediaPaging() async throws {
        let requests = PrimaryGenreRequests()
        let songData = try JSONSerialization.data(withJSONObject: [
            "Items": canonicalConflictSongs(), "StartIndex": 0, "TotalRecordCount": 3,
        ])
        let albumData = try JSONSerialization.data(withJSONObject: [
            "Items": [["Id": Self.id(10), "Name": "ZZ canonical", "Type": "MusicAlbum"]],
            "StartIndex": 0, "TotalRecordCount": 1,
        ])
        let artistData = try JSONSerialization.data(withJSONObject: [
            "Items": [["Id": Self.id(20), "Name": "ZZ canonical", "Type": "MusicArtist"]],
            "StartIndex": 0, "TotalRecordCount": 1,
        ])
        let library = FoundationJellyfinLibrary(session: Self.session) { request in
            await requests.append(request)
            let query =
                URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let kind = query.first { $0.name == "includeItemTypes" }?.value
            let data: Data
            if kind == "Audio" {
                data = songData
            } else {
                data = kind == "MusicAlbum" ? albumData : artistData
            }
            return (
                data,
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil,
                    headerFields: nil)!
            )
        }
        let model = FoundationPrimaryGenresModel(
            library: library.scoped(to: Self.id(88)), appVersion: "canonical")
        model.start()
        await model.buildCompletion?.value
        let record = try XCTUnwrap(model.record)
        let index = try XCTUnwrap(record.contentIndex)
        let membership = record.songIDs(for: Self.id(1))
        XCTAssertEqual(Set(membership), Set((100..<103).map(Self.id)))
        XCTAssertEqual(
            index.orderedIDs(membership: membership, kind: .track),
            [Self.id(101), Self.id(102), Self.id(100)])
        for kind in [FoundationItem.Kind.album, .artist] {
            let ordered = index.orderedIDs(membership: membership, kind: kind)
            let expected =
                kind == .album ? [Self.id(11), Self.id(10)] : [Self.id(21), Self.id(20)]
            XCTAssertEqual(Array(ordered.prefix(1)), Array(expected.prefix(1)))
            XCTAssertEqual(Array(ordered.dropFirst(1)), Array(expected.dropFirst(1)))
        }
        let observed = await requests.requests
        XCTAssertEqual(
            observed.count, 3, "One original page and exactly one unique-ID batch per kind")
        for request in observed.dropFirst() {
            let query =
                URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(query.first { $0.name == "enableImages" }?.value, "false")
            XCTAssertEqual(query.first { $0.name == "enableUserData" }?.value, "false")
            XCTAssertEqual(query.first { $0.name == "limit" }?.value, "1")
            let isAlbum = query.first { $0.name == "includeItemTypes" }?.value == "MusicAlbum"
            XCTAssertEqual(
                query.first { $0.name == "parentId" }?.value,
                isAlbum ? Self.id(88) : nil)
        }
    }

    func testCanonicalNamesDoNotRequestAnythingWhenReferencesAgree() async throws {
        let requests = PrimaryGenreRequests()
        let songs = canonicalConflictSongs().prefix(1).map { $0 }
        let data = try JSONSerialization.data(withJSONObject: [
            "Items": songs, "StartIndex": 0, "TotalRecordCount": 1,
        ])
        let library = FoundationJellyfinLibrary(session: Self.session) { request in
            await requests.append(request)
            return (
                data,
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil,
                    headerFields: nil)!
            )
        }
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        await model.buildCompletion?.value
        XCTAssertNotNil(model.record)
        let count = await requests.requests.count
        XCTAssertEqual(count, 1)
    }

    func testCanonicalConflictBatchesDeduplicateAndValidateSourceMembershipAndNames() throws {
        let scope = try XCTUnwrap(
            FoundationJellyfinLibrary(session: Self.session).primaryGenreIndexScope)
        var builder = FoundationPrimaryGenreContentIndex.Builder()
        let songs: [FoundationPrimaryGenreMetadataPage.Song] = (0..<102).map { value in
            .init(
                id: Self.id(value + 1000), genres: [],
                content: .init(
                    title: "Song",
                    album: .init(
                        id: Self.id(value / 2 + 1),
                        title: value % 2 == 0 ? "First" : "Other")))
        }
        builder.append(songs, source: scope.source)
        let first = try builder.conflictBatch(kind: .album)
        XCTAssertEqual(first.count, 50)
        let names = first.map {
            FoundationItemReference(id: $0, title: "Canonical", catalogSource: scope.source)
        }
        XCTAssertThrowsError(
            try builder.resolveConflicts(
                ids: first, kind: .album,
                names: names.map { .init(id: $0.id, title: $0.title) }, source: scope.source))
        XCTAssertThrowsError(
            try builder.resolveConflicts(
                ids: first, kind: .album,
                names: names.map { .init(id: $0.id, title: "", catalogSource: scope.source) },
                source: scope.source))
        XCTAssertThrowsError(
            try builder.resolveConflicts(
                ids: first, kind: .artist,
                names: names, source: scope.source))
        try builder.resolveConflicts(ids: first, kind: .album, names: names, source: scope.source)
        let last = try builder.conflictBatch(kind: .album)
        XCTAssertEqual(last.count, 1)
        XCTAssertTrue(Set(first).isDisjoint(with: last))
        try builder.resolveConflicts(
            ids: last, kind: .album,
            names: last.map { .init(id: $0, title: "Canonical", catalogSource: scope.source) },
            source: scope.source)
        XCTAssertTrue(try builder.conflictBatch(kind: .album).isEmpty)
        XCTAssertNotNil(builder.finish(songIDs: Set(songs.map(\.id))))
    }

    func testCanonicalNameProviderRejectsMissingRawNamesWrongTypeIDsAndResponseShape() async throws
    {
        let requested = Self.id(10)
        let cases: [[String: Any]] = [
            [
                "Items": [["Id": requested, "Type": "MusicAlbum"]], "StartIndex": 0,
                "TotalRecordCount": 1,
            ],
            [
                "Items": [["Id": requested, "Name": "", "Type": "MusicAlbum"]], "StartIndex": 0,
                "TotalRecordCount": 1,
            ],
            [
                "Items": [["Id": requested, "Name": "Name", "Type": "MusicArtist"]],
                "StartIndex": 0, "TotalRecordCount": 1,
            ],
            [
                "Items": [["Id": Self.id(11), "Name": "Name", "Type": "MusicAlbum"]],
                "StartIndex": 0, "TotalRecordCount": 1,
            ],
            [
                "Items": [["Id": requested, "Name": "Name", "Type": "MusicAlbum"]], "StartIndex": 1,
                "TotalRecordCount": 1,
            ],
        ]
        for payload in cases {
            let data = try JSONSerialization.data(withJSONObject: payload)
            let library = FoundationJellyfinLibrary(session: Self.session) { request in
                (
                    data,
                    HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            do {
                _ = try await library.primaryGenreCanonicalNames(ids: [requested], kind: .album)
                XCTFail("Canonical ordering cannot use a guessed or mismatched Name")
            } catch {}
        }
    }

    func testCanonicalNameLookupCancellationCannotPublishOrContinueToArtistLookup() async throws {
        let gate = PrimaryGenreGate()
        let requests = PrimaryGenreRequests()
        let songData = try JSONSerialization.data(withJSONObject: [
            "Items": canonicalConflictSongs(), "StartIndex": 0, "TotalRecordCount": 3,
        ])
        let albumData = try JSONSerialization.data(withJSONObject: [
            "Items": [["Id": Self.id(10), "Name": "ZZ canonical", "Type": "MusicAlbum"]],
            "StartIndex": 0, "TotalRecordCount": 1,
        ])
        let library = FoundationJellyfinLibrary(session: Self.session) { request in
            await requests.append(request)
            let query =
                URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let kind = query.first { $0.name == "includeItemTypes" }?.value
            let data: Data
            if kind == "Audio" {
                data = songData
            } else {
                await gate.wait()
                data = albumData
            }
            return (
                data,
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let model = FoundationPrimaryGenresModel(library: library)
        model.start()
        let completion = model.buildCompletion
        guard await gate.started() else {
            model.cancel()
            await gate.release()
            XCTFail("Primary genre request did not enter its hold within 5 seconds")
            return
        }
        model.bind(library.scoped(to: Self.id(99)))
        await gate.release()
        try await requireGenreCompletion(completion, model: model)
        XCTAssertNil(model.record)
        let count = await requests.requests.count
        XCTAssertEqual(count, 2, "Retired account/library generation cannot issue the artist batch")
    }

    func testPackedGenreIdentitiesPreserveExactUUIDSpellingAndRejectCorruptFrames() throws {
        let ids = [
            "abcdefab12345678901234567890abcd", "ABCDEFAB12345678901234567890ABCD",
            "aBcDeFaB-1234-5678-9012-34567890aBcD",
        ]
        let table = try FoundationPrimaryGenreIdentityTable(ids)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(table)
        XCTAssertEqual(
            try PropertyListDecoder().decode(FoundationPrimaryGenreIdentityTable.self, from: data),
            table)
        var fields = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        fields["uuidBytes"] = Data([0])
        let corrupt = try PropertyListSerialization.data(
            fromPropertyList: fields, format: .binary, options: 0)
        XCTAssertThrowsError(
            try PropertyListDecoder().decode(
                FoundationPrimaryGenreIdentityTable.self, from: corrupt))
        XCTAssertThrowsError(try FoundationPrimaryGenreIdentityTable([ids[0], ids[0]]))
        let generic = try FoundationPrimaryGenreIdentityTable(["fixture-track", "fixture-album"])
        XCTAssertEqual(
            try PropertyListDecoder().decode(
                FoundationPrimaryGenreIdentityTable.self, from: encoder.encode(generic)), generic)
    }

    func testPackedSnapshotKeepsZeroOneTwoPrimaryMembershipAndReadsLegacyEnvelope() throws {
        let scope = try XCTUnwrap(
            FoundationJellyfinLibrary(session: Self.session).primaryGenreIndexScope)
        let (record, _) = orderedGenreRecord(scope: scope)
        struct Legacy: Encodable {
            let snapshot: FoundationPrimaryGenreIndex.Snapshot
            let descriptors: [FoundationItem]
            let builtWithAppVersion: String?
            let contentMetadataVersion: Int?
        }
        let legacy = Legacy(
            snapshot: record.snapshot, descriptors: record.descriptors,
            builtWithAppVersion: "0.6.0(259)", contentMetadataVersion: 1)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let restored = try PropertyListDecoder().decode(
            FoundationPrimaryGenreRecord.self, from: encoder.encode(legacy))
        XCTAssertEqual(restored.snapshot, record.snapshot)
        XCTAssertTrue(restored.isValid(for: scope))
        XCTAssertEqual(restored.contentMetadataVersion, 1)
        let ids = [Self.id(1), Self.id(2), Self.id(3)]
        let a = Self.id(100)
        let b = Self.id(101)
        let snapshot = FoundationPrimaryGenreIndex.Snapshot(
            scope: scope, songCount: 3, censusID: UUID(), completedAt: Date(),
            songCountsByGenre: [a: 2, b: 1], eligibleGenreIDs: [a, b],
            primaryBySongID: [ids[0]: [], ids[1]: [a], ids[2]: [a, b]], orderedSongIDs: ids)
        let packed = try FoundationPrimaryGenrePackedSnapshot(snapshot)
        XCTAssertEqual(try packed.unpack(), snapshot)
        let data = try encoder.encode(packed)
        var fields = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        fields["primaryPairs"] = FoundationPrimaryGenreWords.encode([
            UInt16.max, 0, UInt16.max, UInt16.max, 0, 1,
        ])
        let malformed = try PropertyListSerialization.data(
            fromPropertyList: fields, format: .binary, options: 0)
        XCTAssertThrowsError(
            try PropertyListDecoder().decode(
                FoundationPrimaryGenrePackedSnapshot.self, from: malformed
            ).unpack())
    }

    func testPackedNameRanksKeepEqualNameIDTiesAndNeverPersistSecondSongIdentityTable() throws {
        let scope = try XCTUnwrap(
            FoundationJellyfinLibrary(session: Self.session).primaryGenreIndexScope)
        let (record, _) = orderedGenreRecord(scope: scope)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(record)
        let fields = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertNil(fields["snapshot"])
        let content = try XCTUnwrap(fields["contentIndex"] as? [String: Any])
        XCTAssertNil(content["tracks"])
        let ranks = try XCTUnwrap(content["ranks"] as? [String: Any])
        XCTAssertNil(ranks["songIDs"])
        XCTAssertEqual(
            Set(ranks.keys),
            [
                "albumIDs", "artistIDs", "trackNames", "albumNames", "artistNames", "trackAlbums",
                "trackArtists",
            ])
        let restored = try PropertyListDecoder().decode(
            FoundationPrimaryGenreRecord.self, from: data)
        for kind in [FoundationItem.Kind.track, .album, .artist] {
            for descending in [false, true] {
                XCTAssertEqual(
                    restored.contentSource(genreID: Self.id(1), kind: kind, descending: descending)?
                        .ids,
                    record.contentSource(genreID: Self.id(1), kind: kind, descending: descending)?
                        .ids)
            }
        }
        var builder = FoundationPrimaryGenreContentIndex.Builder()
        builder.append(
            ["b", "a"].map {
                .init(
                    id: $0, genres: [],
                    content: .init(
                        title: "Same", album: .init(id: "album-\($0)", title: "Same"),
                        artist: .init(id: "artist-\($0)", title: "Same")))
            }, source: scope.source)
        let index = try XCTUnwrap(builder.finish(songIDs: ["a", "b"]))
        for kind in [FoundationItem.Kind.track, .album, .artist] {
            let ordered = index.orderedIDs(membership: ["b", "a"], kind: kind)
            XCTAssertEqual(
                index.orderedIDs(membership: ["b", "a"], kind: kind, descending: true), ordered)
            XCTAssertEqual(ordered, ordered.sorted())
        }
    }

    func testMaximumPackedGenreRecordRetainsEveryNameOrderWithinOriginalEightMiB() async throws {
        let scope = try XCTUnwrap(
            FoundationJellyfinLibrary(session: Self.session).primaryGenreIndexScope)
        let worker = FoundationPrimaryGenreContentWorker()
        let census = FoundationPrimaryGenreIndex()
        let generation = try await census.begin(scope: scope)
        func uuid(_ value: Int) -> String {
            let raw = Array(
                Self.id(value).enumerated().map { offset, character in
                    offset.isMultiple(of: 2) ? String(character) : String(character).uppercased()
                }.joined())
            return [
                String(raw[0..<8]), String(raw[8..<12]), String(raw[12..<16]), String(raw[16..<20]),
                String(raw[20..<32]),
            ].joined(separator: "-")
        }
        func name(_ value: Int) -> String {
            String(format: "%08d", value) + String(repeating: "x", count: 504)
        }
        let genres = (0..<4096).map {
            FoundationItemReference(id: uuid(1_000_000 + $0), title: name($0))
        }
        var songIDs: [String] = []
        var albumIDs: [String] = []
        var artistIDs: [String] = []
        for start in stride(from: 0, to: 50_000, by: 200) {
            let rows: [FoundationPrimaryGenreMetadataPage.Song] = (start..<start + 200).map {
                value in
                let id = uuid(value + 1)
                let album = uuid(100_000 + value)
                let artist = uuid(200_000 + value)
                songIDs.append(id)
                albumIDs.append(album)
                artistIDs.append(artist)
                return .init(
                    id: id, genres: [genres[value % 4096], genres[(value + 1) % 4096]],
                    content: .init(
                        title: name(50_000 - value),
                        album: .init(id: album, title: name(50_000 - value)),
                        artist: .init(id: artist, title: name(50_000 - value)),
                        duration: Double(value), year: 2000 + value % 25,
                        dateAdded: Date(timeIntervalSinceReferenceDate: Double(value))))
            }
            try await worker.append(rows, source: scope.source)
            try await census.append(
                .init(
                    startIndex: start, total: 50_000,
                    songs: rows.map { .init(id: $0.id, genreIDs: $0.genres.map(\.id)) },
                    nextStartIndex: start + 200 < 50_000 ? start + 200 : nil),
                generation: generation)
        }
        let snapshot = try await census.finish(generation: generation)
        let descriptors = genres.map {
            FoundationItem(
                id: $0.id, title: $0.title, subtitle: "", kind: .genre, duration: nil,
                primaryGenreCensusID: snapshot.censusID, catalogSource: scope.source)
        }
        let record = try await worker.finish(
            snapshot: snapshot, descriptors: descriptors, builtWithAppVersion: "0.6.0(261)")
        XCTAssertEqual(record.builtWithAppVersion, "0.6.0(261)")
        XCTAssertTrue(record.isValid(for: scope))
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(record)
        XCTAssertLessThanOrEqual(data.count, 8 * 1_024 * 1_024)
        print("Maximum packed primary genre record bytes: \(data.count)")
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let cache = FoundationCatalogPageCache(scope: "maximum-packed-genre", root: cacheRoot)
        try await cache.writePrimaryGenres(record, key: "complete", permit: .init())
        let cached = try await cache.readPrimaryGenres(key: "complete", scope: scope)
        XCTAssertEqual(
            cached, record, "The exact version-bearing fitted record must pass the real cache cap")
        let runtime = record.replacingBuiltWithAppVersion(nil)
        XCTAssertNil(runtime.builtWithAppVersion)
        XCTAssertEqual(runtime.contentIndex, record.contentIndex)
        XCTAssertEqual(runtime.snapshot, record.snapshot)
        let restored = try PropertyListDecoder().decode(
            FoundationPrimaryGenreRecord.self, from: data)
        XCTAssertEqual(restored.snapshot, snapshot)
        XCTAssertEqual(restored, record)
        let index = try XCTUnwrap(restored.contentIndex)
        for (kind, expected) in [
            (FoundationItem.Kind.track, Array(songIDs.reversed())),
            (.album, Array(albumIDs.reversed())), (.artist, Array(artistIDs.reversed())),
        ] {
            let ordered = index.orderedIDs(membership: songIDs, kind: kind)
            XCTAssertEqual(ordered, expected)
            XCTAssertEqual(ordered.count, 50_000)
            XCTAssertEqual(Set(ordered).count, 50_000)
            XCTAssertEqual(Array(ordered.prefix(50)), Array(expected.prefix(50)))
            XCTAssertEqual(Array(ordered.suffix(50)), Array(expected.suffix(50)))
            XCTAssertEqual(
                index.orderedIDs(membership: songIDs, kind: kind, descending: true),
                Array(expected.reversed()))
        }
    }

    func testTightRecordBudgetOmitsOptionalFactsBeforeAnyMandatoryNameOrMembership() async throws {
        let scope = try XCTUnwrap(
            FoundationJellyfinLibrary(session: Self.session).primaryGenreIndexScope)
        let (record, rows) = orderedGenreRecord(scope: scope)
        let content = try XCTUnwrap(record.contentIndex)
        let withoutDates = FoundationPrimaryGenreRecord(
            snapshot: record.snapshot, descriptors: record.descriptors,
            builtWithAppVersion: "0.6.0(261)",
            contentMetadataVersion: FoundationPrimaryGenreContentIndex.version,
            contentIndex: content.omitting(.dateAdded))
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let target = try encoder.encode(withoutDates).count
        XCTAssertLessThan(target, try encoder.encode(record).count)
        let worker = FoundationPrimaryGenreContentWorker(maximumRecordBytes: target)
        try await worker.append(rows, source: scope.source)
        let fitted = try await worker.finish(
            snapshot: record.snapshot, descriptors: record.descriptors,
            builtWithAppVersion: "0.6.0(261)")
        XCTAssertEqual(fitted.builtWithAppVersion, "0.6.0(261)")
        XCTAssertEqual(fitted.snapshot, record.snapshot)
        let fittedContent = try XCTUnwrap(fitted.contentIndex)
        XCTAssertFalse(
            fittedContent.supportedSorts(kind: .track, membership: rows.map(\.id)).contains(
                .dateAdded))
        XCTAssertTrue(
            fittedContent.supportedSorts(kind: .track, membership: rows.map(\.id)).contains(
                .duration))
        XCTAssertTrue(
            fittedContent.supportedSorts(kind: .track, membership: rows.map(\.id)).contains(.year))
        for kind in [FoundationItem.Kind.track, .album, .artist] {
            XCTAssertEqual(
                fitted.contentSource(genreID: Self.id(1), kind: kind)?.ids,
                record.contentSource(genreID: Self.id(1), kind: kind)?.ids)
        }
        XCTAssertLessThanOrEqual(try encoder.encode(fitted).count, target)
    }

    func testCancelledGenreRankWorkerCannotPublishCompletedOrder() async throws {
        let scope = try XCTUnwrap(
            FoundationJellyfinLibrary(session: Self.session).primaryGenreIndexScope)
        let (record, rows) = orderedGenreRecord(scope: scope)
        let worker = FoundationPrimaryGenreContentWorker()
        try await worker.append(rows, source: scope.source)
        let operation = Task {
            try await worker.finish(snapshot: record.snapshot, descriptors: record.descriptors)
        }
        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("Cancelled rank preparation cannot publish")
        } catch is CancellationError {} catch { XCTFail("Unexpected cancellation error: \(error)") }
    }

    func testOrderingMetadataBudgetCannotRemoveExistingGenreEligibility() throws {
        let scope = try XCTUnwrap(
            FoundationJellyfinLibrary(session: Self.session).primaryGenreIndexScope)
        let (record, _) = orderedGenreRecord(scope: scope)
        var builder = FoundationPrimaryGenreContentIndex.Builder()
        let rows: [FoundationPrimaryGenreMetadataPage.Song] = (0..<20_000).map {
            .init(
                id: Self.id($0 + 1000), genres: [],
                content: .init(title: String(repeating: "x", count: 512)))
        }
        builder.append(rows, source: scope.source)
        XCTAssertFalse(builder.exceededBudget)
        let ordered = try XCTUnwrap(builder.finish(songIDs: Set(rows.map(\.id))))
        XCTAssertTrue(ordered.tracks.values.allSatisfy { $0.title.isEmpty })
        XCTAssertEqual(
            ordered.orderedIDs(membership: rows.map(\.id), kind: .track).count, rows.count)
        let membershipOnly = FoundationPrimaryGenreRecord(
            snapshot: record.snapshot, descriptors: record.descriptors,
            contentMetadataVersion: FoundationPrimaryGenreContentIndex.version)
        XCTAssertTrue(membershipOnly.isValid(for: scope))
        XCTAssertEqual(membershipOnly.matchingItems(), record.matchingItems())
        XCTAssertEqual(membershipOnly.songIDs(for: Self.id(1)), record.songIDs(for: Self.id(1)))
        XCTAssertNil(membershipOnly.contentSource(genreID: Self.id(1), kind: .track))
    }

    func testOrderingRecordRoundTripAndEightMiBCacheLimitPreservePriorRecord() async throws {
        let scope = try XCTUnwrap(
            FoundationJellyfinLibrary(session: Self.session).primaryGenreIndexScope)
        let (record, _) = orderedGenreRecord(scope: scope)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(record)
        XCTAssertLessThan(data.count, 8 * 1_024 * 1_024)
        XCTAssertEqual(
            try PropertyListDecoder().decode(FoundationPrimaryGenreRecord.self, from: data), record)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "ordered-record-cache", root: root)
        try await cache.writePrimaryGenres(
            record, key: "content-index", permit: FoundationPageWritePermit())
        let ids = (0..<18_000).map { Self.id(50_000 + $0) }
        let tracks = Dictionary(
            uniqueKeysWithValues: ids.map { id in
                (
                    id,
                    FoundationPrimaryGenreContentIndex.Track(
                        title: String(repeating: "x", count: 480) + id, albumID: nil, artistID: nil,
                        duration: nil, year: nil, dateAdded: nil)
                )
            })
        let census = UUID()
        var descriptor = record.descriptors[0]
        descriptor.primaryGenreCensusID = census
        let tooLarge = FoundationPrimaryGenreRecord(
            snapshot: .init(
                scope: scope, songCount: ids.count, censusID: census, completedAt: Date(),
                songCountsByGenre: [Self.id(1): ids.count], eligibleGenreIDs: [Self.id(1)],
                primaryBySongID: Dictionary(uniqueKeysWithValues: ids.map { ($0, [Self.id(1)]) }),
                orderedSongIDs: ids), descriptors: [descriptor],
            contentMetadataVersion: FoundationPrimaryGenreContentIndex.version,
            contentIndex: .init(tracks: tracks, albums: [:], artists: [:]))
        XCTAssertTrue(tooLarge.isValid(for: scope))
        XCTAssertGreaterThan(try encoder.encode(tooLarge).count, 8 * 1_024 * 1_024)
        do {
            try await cache.writePrimaryGenres(
                tooLarge, key: "content-index", permit: FoundationPageWritePermit())
            XCTFail("Ordering metadata cannot widen the existing eight-MiB record cap")
        } catch { XCTAssertEqual(error as? FoundationPrimaryGenreIndex.Failure, .resourceLimit) }
        let retained = try await cache.readPrimaryGenres(key: "content-index", scope: scope)
        XCTAssertEqual(
            retained, record, "An oversized replacement must preserve the prior complete record")
    }

    func testContentSchemaUpgradeRebuildsOnceEvenWhenTheAppVersionMarkerIsCurrent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "content-schema-upgrade", root: root)
        let recorder = PrimaryGenreRequests()
        let library = try library(recorder: recorder, cache: cache)
        let first = FoundationPrimaryGenresModel(library: library, appVersion: "0.6.0(256)")
        await first.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        await first.buildCompletion?.value
        let fresh = try XCTUnwrap(first.record)
        let legacy = FoundationPrimaryGenreRecord(
            snapshot: fresh.snapshot, descriptors: fresh.descriptors,
            builtWithAppVersion: "0.6.0(256)")
        try await cache.writePrimaryGenres(
            legacy, key: library.catalogCacheKey("primary-genres-v2"),
            permit: FoundationPageWritePermit())
        let next = FoundationPrimaryGenresModel(library: library, appVersion: "0.6.0(256)")
        await next.prepareAutomaticallyIfNeeded(allowsNetwork: false)
        XCTAssertEqual(next.record, legacy)
        let before = await recorder.requests.count
        await next.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        await next.buildCompletion?.value
        XCTAssertEqual(
            next.record?.contentMetadataVersion, FoundationPrimaryGenreContentIndex.version)
        XCTAssertNotNil(next.record?.contentIndex)
        let after = await recorder.requests.count
        XCTAssertEqual(after, before + 2)
        await next.prepareAutomaticallyIfNeeded(allowsNetwork: true)
        let final = await recorder.requests.count
        XCTAssertEqual(final, after, "The schema upgrade cannot become a foreground census loop")
    }

    func testAccountOwnerSharesOneBuildAndFreshSnapshotAcrossTwoWindowsAndRetiresBoth() async throws
    {
        let recorder = PrimaryGenreRequests()
        let library = try library(recorder: recorder)
        let owner = FoundationAppModel(prepareCaches: { true }, restoreAccount: { _ in })
        owner.configurePrimaryGenres(library)
        let shared = try XCTUnwrap(owner.primaryGenres)
        let player = FoundationPlayer(library: library)
        let first = FoundationLibraryView(
            library: library, player: player, primaryGenres: shared, signOut: {})
        let second = FoundationLibraryView(
            library: library, player: player, primaryGenres: shared, signOut: {})
        XCTAssertTrue(first.primaryGenres === second.primaryGenres)
        first.primaryGenres.start()
        second.primaryGenres.start()
        try await requireGenreCompletion(shared.buildCompletion, model: shared)
        let count = await recorder.requests.count
        XCTAssertEqual(count, 2, "Two windows must share the same two-page build")
        XCTAssertNotNil(second.primaryGenres.record)
        XCTAssertEqual(first.primaryGenres.record, second.primaryGenres.record)
        owner.configurePrimaryGenres(library.scoped(to: Self.id(78)))
        XCTAssertTrue(owner.primaryGenres === shared)
        XCTAssertNil(first.primaryGenres.record)
        XCTAssertNil(second.primaryGenres.record)
        let gate = PrimaryGenreGate()
        let incoming = try Self.body(start: 0, sets: [[1]], total: 1)
        let held = FoundationJellyfinLibrary(session: Self.session) { request in
            await gate.wait()
            return (
                incoming,
                HTTPURLResponse(
                    url: request.url!, statusCode: 200,
                    httpVersion: nil, headerFields: nil)!
            )
        }.scoped(to: Self.id(78))
        owner.configurePrimaryGenres(held)
        shared.start()
        let pending = shared.buildCompletion
        guard await gate.started() else {
            shared.cancel()
            await gate.release()
            XCTFail("Primary genre request did not enter its hold within 5 seconds")
            return
        }
        owner.retirePrimaryGenres()
        await gate.release()
        try await requireGenreCompletion(pending, model: shared)
        XCTAssertNil(owner.primaryGenres)
        XCTAssertFalse(shared.isSupported)
        XCTAssertNil(first.primaryGenres.record)
        XCTAssertNil(second.primaryGenres.record)
    }

    func testPrimaryCacheRejectsUnknownSchemaAndDuplicateOrderedMembership() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "primary-schema", root: root)
        let model = FoundationPrimaryGenresModel(library: try library())
        model.start()
        await model.buildCompletion?.value
        let record = try XCTUnwrap(model.record)
        try await cache.writePrimaryGenres(record, key: "primary", permit: .init())
        let good = try PropertyListEncoder().encode(record)
        let original = try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: good, options: [], format: nil) as? [String: Any])
        let file = root.appendingPathComponent(cache.scope).appendingPathComponent(
            FoundationArtworkCache.digest("primary") + ".primarygenres")
        for fault in ["duplicate", "policy", "storage"] {
            var malformed = original
            var snapshot = try XCTUnwrap(malformed["packedSnapshot"] as? [String: Any])
            if fault == "duplicate" {
                var identities = try XCTUnwrap(snapshot["songIDs"] as? [String: Any])
                var bytes = try XCTUnwrap(identities["uuidBytes"] as? Data)
                var spelling = try XCTUnwrap(identities["spelling"] as? Data)
                bytes.replaceSubrange(16..<32, with: bytes.prefix(16))
                spelling.replaceSubrange(5..<10, with: spelling.prefix(5))
                identities["uuidBytes"] = bytes
                identities["spelling"] = spelling
                snapshot["songIDs"] = identities
            } else if fault == "policy" {
                var scope = try XCTUnwrap(snapshot["scope"] as? [String: Any])
                scope["policyVersion"] = 1
                snapshot["scope"] = scope
            } else {
                malformed["storageVersion"] = 999
            }
            malformed["packedSnapshot"] = snapshot
            let data = try PropertyListSerialization.data(
                fromPropertyList: malformed, format: .binary, options: 0)
            try data.write(to: file, options: .atomic)
            do {
                _ = try await cache.readPrimaryGenres(key: "primary", scope: record.snapshot.scope)
                XCTFail("Unsupported or inconsistent ordered index was accepted")
            } catch {}
        }
    }

    func testPrimaryTrimFailurePreservesPriorSameScopeRecordAndUnknownFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FoundationCatalogPageCache(scope: "primary-trim-failure", root: root)
        let model = FoundationPrimaryGenresModel(library: try library())
        model.start()
        await model.buildCompletion?.value
        let prior = try XCTUnwrap(model.record)
        try await cache.writePrimaryGenres(prior, key: "primary", permit: .init())
        model.start()
        await model.buildCompletion?.value
        let replacement = try XCTUnwrap(model.record)
        XCTAssertNotEqual(prior.snapshot.censusID, replacement.snapshot.censusID)
        let unknown = root.appendingPathComponent(cache.scope).appendingPathComponent(
            "unknown.primarygenres")
        try Data([1]).write(to: unknown)
        do {
            try await cache.writePrimaryGenres(replacement, key: "primary", permit: .init())
            XCTFail("Unknown cache path was silently trimmed")
        } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: unknown.path))
        let retained = try await cache.readPrimaryGenres(
            key: "primary", scope: prior.snapshot.scope)
        XCTAssertEqual(retained, prior)
    }

}

private struct PrimaryGenreDownloadLibrary: FoundationLibrary {
    func albums(startIndex: Int) async throws -> FoundationPage {
        .init(items: [], nextStartIndex: nil)
    }
    func tracks(albumID: String, startIndex: Int) async throws -> FoundationPage {
        .init(items: [], nextStartIndex: nil)
    }
    func playbackURL(for item: FoundationItem) async throws -> URL {
        URL(string: "https://example.invalid/synthetic")!
    }
    func downloadSource(for item: FoundationItem) async throws -> FoundationDownloadSource {
        .init(
            request: URLRequest(url: URL(string: "https://example.invalid/synthetic")!),
            fileExtension: "mp3", expectedBytes: nil)
    }
}

private actor PrimaryGenreRequests {
    var requests: [URLRequest] = []
    func append(_ request: URLRequest) { requests.append(request) }
}

private actor PrimaryGenreGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var didStart = false
    private var released = false
    func wait() async {
        didStart = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func started() async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !didStart && !Task.isCancelled && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return didStart && !Task.isCancelled
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

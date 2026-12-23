import Combine
import Foundation
import XCTest

@testable import VelacantoFoundation

@MainActor
final class FoundationCollectionOccurrenceIdentityTests: XCTestCase {
    func testPlaylistAppearanceRefreshRearmsAlreadyCompletedSearchOnce() async {
        let model = collectionModel(.playlist)
        model.installSnapshot([track("snapshot")])
        let previous = model.playlistAppearanceRefreshID
        await model.loadPlaylistForSearch(
            ifActive: alwaysActive, allowsNetwork: alwaysActive
        ) { _ in
            XCTFail("No unrequested refresh for an already complete snapshot")
            return .init(items: [], nextStartIndex: nil)
        }
        XCTAssertEqual(previous, model.playlistAppearanceRefreshID)
        await model.refreshCollection { offset in
            XCTAssertNotEqual(previous, model.playlistAppearanceRefreshID)
            XCTAssertEqual(offset, 0)
            return .init(items: [self.track("first")], nextStartIndex: 1)
        }
        let restored = model.playlistAppearanceRefreshID
        var offsets: [Int] = []
        await model.loadPlaylistForSearch(
            ifActive: alwaysActive, allowsNetwork: alwaysActive
        ) { offset in
            offsets.append(offset)
            return .init(items: [self.track("needle")], nextStartIndex: nil)
        }
        XCTAssertEqual(offsets, [1])
        XCTAssertEqual(model.rawItems.map(\.id), ["first", "needle"])
        XCTAssertFalse(model.hasMorePages)
        XCTAssertEqual(restored, model.playlistAppearanceRefreshID)
    }

    func testReliablePlaylistMembershipReorderAndRemovalKeepExactOccurrence() throws {
        let model = collectionModel(.playlist)
        let actions = makeActions()
        let first = track("same", membership: "m1")
        var second = track("same", membership: "m2")
        let b = track("b", membership: "m3")
        model.installSnapshot([first, second, b])
        let original = model.collectionOccurrences
        XCTAssertNotEqual(original[0].id, original[1].id)
        second.title = "Current second occurrence"
        model.installSnapshot([b, second, first])
        XCTAssertEqual(
            model.collectionOccurrences.map(\.id), [original[2].id, original[1].id, original[0].id])
        XCTAssertEqual(model.collectionOccurrences[1].item, second)
        let selected = try XCTUnwrap(
            model.collectionTrackQueue(
                selecting: original[1].id, using: actions, isAvailable: { $0.id != "b" }))
        XCTAssertEqual(selected.items, [second, first])
        XCTAssertEqual(selected.index, 0)
        XCTAssertEqual(selected.items[selected.index].playlistEntryID, "m2")
        model.installSnapshot([b, second])
        XCTAssertNil(model.collectionTrackQueue(selecting: original[0].id, using: actions))
        XCTAssertEqual(model.collectionOccurrences[1].id, original[1].id)
        XCTAssertFalse(FoundationLibraryIndexSelection.admits(original[1].item, current: second))
    }

    func testAnonymousReplacementNeverMapsOldFirstOrSecondToRemainingSong() throws {
        let model = collectionModel(.playlist)
        let actions = makeActions()
        let a = track("same")
        let b = track("b")
        model.installSnapshot([a, a, b])
        let old = model.collectionOccurrences
        XCTAssertEqual(Set(old.map(\.id)).count, 3)
        model.installSnapshot([a, b])
        XCTAssertEqual(model.rawItems, [a, b])
        XCTAssertEqual(model.collectionOccurrences.map(\.item), [a, b])
        XCTAssertNil(model.collectionTrackQueue(selecting: old[0].id, using: actions))
        XCTAssertNil(model.collectionTrackQueue(selecting: old[1].id, using: actions))
        XCTAssertFalse(old.map(\.id).contains(model.collectionOccurrences[0].id))
        let fresh = try XCTUnwrap(
            model.collectionTrackQueue(
                selecting: model.collectionOccurrences[0].id, using: actions))
        XCTAssertEqual(fresh.items[fresh.index], a)
    }

    func testAmbiguousMembershipRecoveryCannotReviveRetiredProviderAction() {
        let model = collectionModel(.playlist)
        let actions = makeActions()
        let a = track("a", membership: "reused")
        let b = track("b", membership: "reused")
        model.installSnapshot([a])
        let old = model.collectionOccurrences[0].id
        model.installSnapshot([a, b])
        XCTAssertEqual(Set(model.collectionOccurrences.map(\.id)).count, 2)
        XCTAssertNil(model.collectionTrackQueue(selecting: old, using: actions))
        model.installSnapshot([a])
        XCTAssertNotEqual(model.collectionOccurrences[0].id, old)
        XCTAssertNil(model.collectionTrackQueue(selecting: old, using: actions))
    }

    func testAlbumProjectionCarriesActualAlternateAndRepeatedOccurrenceProvenance() throws {
        let model = collectionModel(.album)
        let actions = makeActions()
        var a = track("a")
        a.trackNumber = 1
        a.discNumber = 1
        a.title = "Same logical album track"
        let alternate = FoundationItem(
            id: "alternate", title: a.title, subtitle: "", kind: .track,
            duration: nil, trackNumber: 1, discNumber: 1)
        model.installSnapshot([a, a, alternate])
        let raw = model.collectionOccurrences
        let available: (FoundationItem) -> Bool = { $0.id == "alternate" }
        let expected = FoundationAlbumTrackPolicy.visibleTracks(
            [a, a, alternate], albumID: "collection", showDuplicates: false, isAvailable: available)
        XCTAssertEqual(expected, [alternate, a])
        XCTAssertEqual(
            FoundationAlbumTrackPolicy.visibleSourceIndices(
                [a, a, alternate], albumID: "collection", showDuplicates: false,
                isAvailable: available), [2, 1])
        let projected = model.visibleCollectionOccurrences(
            using: actions, albumID: "collection", isAvailable: available)
        XCTAssertEqual(projected.map(\.item), expected)
        XCTAssertEqual(projected.map(\.id), [raw[2].id, raw[1].id])
        let playable = try XCTUnwrap(
            model.collectionTrackQueue(
                selecting: raw[2].id, using: actions, albumID: "collection", isAvailable: available)
        )
        XCTAssertEqual(playable.items, [alternate])
        XCTAssertEqual(playable.index, 0)
        XCTAssertNil(
            model.collectionTrackQueue(
                selecting: raw[0].id, using: actions, albumID: "collection", isAvailable: available)
        )
        XCTAssertNil(
            model.collectionTrackQueue(
                selecting: raw[1].id, using: actions, albumID: "collection", isAvailable: available)
        )
    }

    func testActualAppendRetainsOwnedTokensAndRawPublisherRemainsCoherent() async {
        let model = collectionModel(.playlist)
        let a = track("same")
        let b = track("b")
        var received: [[FoundationItem]] = []
        var pairedAtRawPublication: [[FoundationItem]] = []
        var previousRawValues: [[FoundationItem]] = []
        let observation = model.$rawItems.dropFirst().sink { incoming in
            received.append(incoming)
            pairedAtRawPublication.append(model.collectionOccurrences.map(\.item))
            previousRawValues.append(model.rawItems)
        }
        defer { observation.cancel() }
        await model.load(.initial) { offset in
            XCTAssertEqual(offset, 0)
            return .init(items: [a, a], nextStartIndex: 2)
        }
        let owned = model.collectionOccurrences.map(\.id)
        await model.load(.more) { offset in
            XCTAssertEqual(offset, 2)
            return .init(items: [b], nextStartIndex: nil)
        }
        XCTAssertEqual(Array(model.collectionOccurrences.prefix(2)).map(\.id), owned)
        XCTAssertEqual(Set(model.collectionOccurrences.map(\.id)).count, 3)
        XCTAssertEqual(received, [[a, a], [a, a, b]])
        XCTAssertEqual(pairedAtRawPublication, received)
        XCTAssertEqual(
            previousRawValues, [[], [a, a]], "Keep the existing Published willSet seam")
        model.configureCatalogPagination()
        XCTAssertFalse(model.hasUniqueCatalogIdentity)
        XCTAssertEqual(model.rawItems, [a, a, b], "Collection mode must not deduplicate songs")
    }

    func testLegacyMetadataClearAndAccountReplacementRetireOldTokens() throws {
        let model = collectionModel(.playlist)
        let actions = makeActions()
        let online = track("same", membership: "membership")
        model.installSnapshot([online])
        let onlineID = model.collectionOccurrences[0].id
        let data = try JSONEncoder().encode(FoundationStoredDownloadItem(online))
        let restored = try JSONDecoder().decode(FoundationStoredDownloadItem.self, from: data).item
        XCTAssertNil(restored.playlistEntryID)
        model.installSnapshot([restored, restored])
        XCTAssertNil(model.collectionTrackQueue(selecting: onlineID, using: actions))
        let admitted = model.collectionOccurrences.map(\.id)
        XCTAssertEqual(model.visibleCollectionOccurrences(using: actions).map(\.id), admitted)
        XCTAssertEqual(model.visibleCollectionOccurrences(using: actions).map(\.id), admitted)
        model.clearRetainedData()
        XCTAssertTrue(model.collectionOccurrences.isEmpty)
        model.installSnapshot([online])
        XCTAssertNotEqual(model.collectionOccurrences[0].id, onlineID)
        XCTAssertNil(model.collectionTrackQueue(selecting: onlineID, using: actions))
        let beforeAccount = model.collectionOccurrences[0].id
        model.configureCollectionOccurrences(
            sourceScope: "other-account", collection: collection(.playlist))
        model.installSnapshot([online])
        XCTAssertNotEqual(model.collectionOccurrences[0].id, beforeAccount)
        XCTAssertEqual(model.collectionOccurrences[0].id.owner.sourceScope, "other-account")
        XCTAssertNil(model.collectionTrackQueue(selecting: beforeAccount, using: actions))
        let current = model.collectionOccurrences[0].id
        actions.invalidate()
        XCTAssertNil(model.collectionTrackQueue(selecting: current, using: actions))
    }

    func testSynchronousWillChangeCannotResolveRetiredAnonymousOrOldMetadataPayload() throws {
        let actions = makeActions()
        let model = collectionModel(.playlist)
        let repeated = track("same")
        model.installSnapshot([repeated, repeated])
        let held = model.collectionOccurrences[0].id
        var attemptedAnonymousRead = false
        var anonymousSelected: FoundationTrackQueueSelection?
        let anonymousObservation = model.objectWillChange.first().sink {
            attemptedAnonymousRead = true
            anonymousSelected = model.collectionTrackQueue(selecting: held, using: actions)
        }
        model.installSnapshot([repeated])
        anonymousObservation.cancel()
        XCTAssertTrue(attemptedAnonymousRead)
        XCTAssertNil(anonymousSelected, "Retire admission before Published exposes its old payload")

        var reliable = track("reliable", membership: "stable")
        model.installSnapshot([reliable])
        let reliableID = model.collectionOccurrences[0].id
        reliable.title = "Current metadata"
        var currentDuringWillChange: FoundationTrackQueueSelection?
        let metadataObservation = model.objectWillChange.first().sink {
            currentDuringWillChange = model.collectionTrackQueue(
                selecting: reliableID, using: actions)
        }
        model.installSnapshot([reliable])
        metadataObservation.cancel()
        XCTAssertEqual(try XCTUnwrap(currentDuringWillChange).items, [reliable])

        var selectedDuringClear: FoundationTrackQueueSelection?
        let clearObservation = model.objectWillChange.first().sink {
            selectedDuringClear = model.collectionTrackQueue(selecting: reliableID, using: actions)
        }
        model.clearRetainedData()
        clearObservation.cancel()
        XCTAssertNil(selectedDuringClear)
    }

    func testForeignActiveAccountAndRetiredActionsCannotAdmitHeldOccurrence() throws {
        let model = collectionModel(.playlist)
        let accountA = makeActions()
        let accountB = makeActions(sourceScope: "other-account")
        let item = track("same", membership: "stable-membership")
        model.installSnapshot([item])
        let held = model.collectionOccurrences[0].id
        XCTAssertEqual(model.visibleCollectionOccurrences(using: accountA).map(\.item), [item])
        XCTAssertNotNil(model.collectionTrackQueue(selecting: held, using: accountA))
        XCTAssertNotNil(accountB.catalogIdentityScope, "The foreign account is active")
        XCTAssertTrue(model.visibleCollectionOccurrences(using: accountB).isEmpty)
        XCTAssertNil(model.collectionTrackQueue(selecting: held, using: accountB))
        accountA.invalidate()
        XCTAssertTrue(model.visibleCollectionOccurrences(using: accountA).isEmpty)
        XCTAssertNil(model.collectionTrackQueue(selecting: held, using: accountA))
        XCTAssertEqual(
            model.collectionOccurrences[0].id, held, "Rejection does not rewrite retained data")
    }

    func testUnconfiguredCatalogModelDoesNotGainCollectionPublications() {
        let model = FoundationBrowseModel()
        var payloadEvents = 0
        let observation = model.$collectionOccurrences.dropFirst().sink { _ in payloadEvents += 1 }
        defer { observation.cancel() }
        model.configureCatalogPagination()
        model.installSnapshot([track("a")])
        model.request(.refresh)
        model.clearRetainedData()
        XCTAssertEqual(payloadEvents, 0)
        XCTAssertTrue(model.collectionOccurrences.isEmpty)
    }

    func testPlaylistSearchPreservesOrdinalsDuplicateMembershipAndOrdinaryQueueMapping() throws {
        let model = collectionModel(.playlist)
        let actions = makeActions()
        let first = track("same", membership: "m0")
        let middle = track("other", membership: "m1")
        let second = track("same", membership: "m2")
        model.installSnapshot([first, middle, second])
        let search = FoundationPlaylistTrackSearch()
        let context = FoundationPlaylistTrackSearch.Context(
            metadataScope: "account-a", playlistID: "list")
        search.bind(
            context: context, occurrences: model.visibleCollectionOccurrences(using: actions))
        let ordinary = search.rows
        search.query = "same"
        XCTAssertEqual(search.rows.map(\.sourceIndex), [0, 2])
        XCTAssertEqual(search.rows.map(\.id), [ordinary[0].id, ordinary[2].id])
        let selected = try XCTUnwrap(
            model.collectionTrackQueue(selecting: search.rows[1].id, using: actions))
        XCTAssertEqual(selected.items.map(\.playlistEntryID), ["m0", "m1", "m2"])
        XCTAssertEqual(selected.index, 2)
        search.query = "No matching title"
        XCTAssertTrue(search.rows.isEmpty)
        search.query = ""
        XCTAssertEqual(search.rows, ordinary)
        search.query = "same"
        search.bind(context: .init(metadataScope: "account-b", playlistID: "list"), occurrences: [])
        XCTAssertTrue(search.query.isEmpty)
        XCTAssertTrue(search.rows.isEmpty)
        search.bind(
            context: .init(metadataScope: "account-a", playlistID: "other-list"),
            occurrences: model.collectionOccurrences)
        XCTAssertTrue(search.query.isEmpty)
        XCTAssertEqual(search.rows.count, 3)
        let publication = model.$collectionOccurrences.dropFirst().sink { emitted in
            search.bind(
                context: context,
                occurrences: model.visibleCollectionOccurrences(projecting: emitted, using: actions)
            )
        }
        model.installSnapshot([track("published", membership: "new")])
        XCTAssertEqual(search.rows.map { $0.occurrence.item.id }, ["published"])
        withExtendedLifetime(publication) {}
    }

    func testPlaylistSearchMatchesVisibleTrackMetadataWithoutReplacingTokens() {
        let model = collectionModel(.playlist)
        var item = track("a", membership: "m0")
        item.title = "First title"
        item.album = .init(id: "album", title: "Distinct Album")
        item.artist = .init(id: "artist", title: "Distinct Artist")
        model.installSnapshot([item])
        let search = FoundationPlaylistTrackSearch()
        search.bind(
            context: .init(metadataScope: "account", playlistID: "list"),
            occurrences: model.collectionOccurrences)
        for query in ["first", "Distinct Album", "Distinct Artist"] {
            search.query = query
            XCTAssertEqual(search.rows.first?.id, model.collectionOccurrences[0].id)
        }
        search.query = "not present"
        item.title = "not present now"
        model.installSnapshot([item])
        search.bind(
            context: .init(metadataScope: "account", playlistID: "list"),
            occurrences: model.collectionOccurrences)
        XCTAssertEqual(search.rows.first?.occurrence.item.title, item.title)
    }

    func testPlaylistSearchCompletesOnlyCurrentOwnerAndRejectsNonadvancingPage() async {
        let model = collectionModel(.playlist)
        var offsets: [Int] = []
        await model.loadPlaylistForSearch(
            ifActive: self.alwaysActive, allowsNetwork: self.alwaysActive
        ) {
            offset in
            offsets.append(offset)
            return .init(
                items: [self.track("item-\(offset)", membership: "m\(offset)")],
                nextStartIndex: offset == 0 ? 1 : nil)
        }
        XCTAssertEqual(offsets, [0, 1])
        XCTAssertEqual(model.collectionOccurrences.count, 2)
        XCTAssertFalse(model.hasMorePages)
        await model.loadPlaylistForSearch(
            ifActive: self.alwaysActive, allowsNetwork: self.alwaysActive
        ) {
            _ in
            XCTFail("A different query cannot refetch completed membership")
            return .init(items: [], nextStartIndex: nil)
        }
        let invalid = collectionModel(.playlist)
        var attempts = 0
        await invalid.loadPlaylistForSearch(
            ifActive: self.alwaysActive, allowsNetwork: self.alwaysActive
        ) {
            _ in
            attempts += 1
            return .init(items: [self.track("a")], nextStartIndex: 0)
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertNotNil(invalid.errorMessage)
        XCTAssertTrue(invalid.rawItems.isEmpty)
    }

    func testPlaylistSearchHasFiniteMembershipLimitAndOfflineDoesNotFetch() async {
        let model = collectionModel(.playlist)
        var calls = 0
        await model.loadPlaylistForSearch(
            ifActive: self.alwaysActive, allowsNetwork: self.noNetwork
        ) { _ in
            XCTFail("Offline search cannot issue a provider request")
            return .init(items: [], nextStartIndex: nil)
        }
        await model.loadPlaylistForSearch(
            ifActive: self.alwaysActive, allowsNetwork: self.alwaysActive
        ) {
            offset in
            calls += 1
            return .init(
                items: Array(repeating: self.track("same"), count: 100),
                nextStartIndex: offset + 100)
        }
        XCTAssertEqual(calls, 100)
        XCTAssertEqual(model.rawItems.count, 10_000)
        XCTAssertTrue(model.hasMorePages)
        XCTAssertNotNil(model.playlistSearchCoverageMessage)
        let sparse = collectionModel(.playlist)
        var sparseCalls = 0
        await sparse.loadPlaylistForSearch(
            ifActive: self.alwaysActive, allowsNetwork: self.alwaysActive
        ) { offset in
            sparseCalls += 1
            return .init(items: [self.track("sparse-\(offset)")], nextStartIndex: offset + 1)
        }
        XCTAssertEqual(sparseCalls, 100, "The demanded initial page counts toward the page ceiling")
        XCTAssertEqual(sparse.rawItems.count, 100)
        XCTAssertTrue(sparse.hasMorePages)
        XCTAssertNotNil(sparse.playlistSearchCoverageMessage)
    }

    func testCancelledSearchWaiterDoesNotCancelAnotherConsumersInitialPage() async {
        let model = collectionModel(.playlist)
        let entered = XCTestExpectation(description: "other consumer owns initial page")
        var release: (() -> Void)?
        var providerCancelled = false
        let original = Task {
            await model.load(.initial) { _ in
                await withCheckedContinuation { continuation in
                    release = { continuation.resume() }
                    entered.fulfill()
                }
                providerCancelled = Task.isCancelled
                return .init(items: [self.track("retained")], nextStartIndex: nil)
            }
        }
        guard await XCTWaiter.fulfillment(of: [entered], timeout: 5) == .completed else {
            original.cancel()
            release?()
            XCTFail("Initial owner failed to enter")
            return
        }
        let search = Task {
            await model.loadPlaylistForSearch(
                ifActive: self.alwaysActive, allowsNetwork: self.alwaysActive
            ) {
                _ in
                XCTFail("Search must join the current owner")
                return .init(items: [], nextStartIndex: nil)
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while model.pendingInitialLoadDemandCount == 0, ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertEqual(model.pendingInitialLoadDemandCount, 1)
        search.cancel()
        let cancelled = XCTestExpectation(description: "search waiter cancelled independently")
        let observer = Task {
            await search.value
            cancelled.fulfill()
        }
        let cancellationResult = await XCTWaiter.fulfillment(of: [cancelled], timeout: 5)
        guard cancellationResult == .completed else {
            release?()
            await original.value
            observer.cancel()
            XCTFail("Cancelling a search waiter did not return within five seconds")
            return
        }
        XCTAssertTrue(model.isLoading)
        release?()
        await original.value
        XCTAssertFalse(providerCancelled)
        XCTAssertEqual(model.rawItems.map(\.id), ["retained"])
    }

    func testPlaylistSearchJoinsRetainedRefreshAndCompletesLaterMatch() async {
        await checkRetainedRefresh(.complete)
    }

    func testPlaylistSearchRetainedRefreshRespectsCancellationFailureAndOwnerReset() async {
        for outcome in [RefreshOutcome.cancelSearch, .replaceOwner, .offline, .fail, .cancelOwner] {
            await checkRetainedRefresh(outcome)
        }
    }

    private enum RefreshOutcome {
        case complete, cancelSearch, replaceOwner, offline, fail, cancelOwner
    }

    private func checkRetainedRefresh(_ outcome: RefreshOutcome) async {
        let model = collectionModel(.playlist)
        model.installSnapshot([track("snapshot")])
        let entered = XCTestExpectation(description: "ordinary refresh held")
        var release: (() -> Void)?
        var offsets: [Int] = []
        let refresh = Task {
            await model.load(.refresh) { offset in
                XCTAssertEqual(offset, 0)
                await withCheckedContinuation { continuation in
                    release = { continuation.resume() }
                    entered.fulfill()
                }
                if outcome == .fail { throw FoundationLibraryError.invalidResponse }
                return .init(items: [self.track("first")], nextStartIndex: 1)
            }
        }
        guard await XCTWaiter.fulfillment(of: [entered], timeout: 5) == .completed else {
            refresh.cancel()
            release?()
            XCTFail("Refresh did not start")
            return
        }
        var online = true
        var returned = false
        let search = Task {
            defer { returned = true }
            await model.loadPlaylistForSearch(
                ifActive: self.alwaysActive, allowsNetwork: { online }
            ) { offset in
                offsets.append(offset)
                if offset == 0 {
                    return .init(items: [self.track("replacement")], nextStartIndex: 1)
                }
                return .init(items: [self.track("needle")], nextStartIndex: nil)
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !returned, model.pendingInitialLoadDemandCount == 0, ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertFalse(returned, "A retained snapshot cannot settle a live refresh")
        XCTAssertTrue(offsets.isEmpty)
        switch outcome {
        case .cancelSearch: search.cancel()
        case .replaceOwner:
            model.configureCollectionOccurrences(
                sourceScope: "replacement-account", collection: collection(.playlist))
            model.installSnapshot([track("other")])
        case .offline: online = false
        case .cancelOwner: refresh.cancel()
        case .complete, .fail: break
        }
        release?()
        await refresh.value
        await search.value
        XCTAssertEqual(model.pendingInitialLoadDemandCount, 0)
        switch outcome {
        case .complete, .cancelOwner:
            XCTAssertEqual(offsets, outcome == .complete ? [1] : [0, 1])
            let first = outcome == .complete ? "first" : "replacement"
            XCTAssertEqual(model.rawItems.map(\.id), [first, "needle"])
            XCTAssertFalse(model.hasMorePages)
            XCTAssertNil(model.errorMessage)
            XCTAssertNil(model.playlistSearchCoverageMessage)
        case .replaceOwner:
            XCTAssertTrue(offsets.isEmpty)
            XCTAssertEqual(model.rawItems.map(\.id), ["other"])
        case .cancelSearch, .offline:
            XCTAssertTrue(offsets.isEmpty)
            XCTAssertEqual(model.rawItems.map(\.id), ["first"])
            XCTAssertTrue(model.hasMorePages)
        case .fail:
            XCTAssertTrue(offsets.isEmpty)
            XCTAssertEqual(model.rawItems.map(\.id), ["snapshot"])
            XCTAssertNotNil(model.errorMessage)
        }
    }

    private var alwaysActive: @MainActor () -> Bool { { true } }
    private var noNetwork: @MainActor () -> Bool { { false } }

    private func collection(_ kind: FoundationItem.Kind) -> FoundationItem {
        FoundationItem(
            id: "collection", title: "Collection", subtitle: "", kind: kind, duration: nil)
    }

    private func collectionModel(_ kind: FoundationItem.Kind) -> FoundationBrowseModel {
        let model = FoundationBrowseModel()
        model.configureCollectionOccurrences(
            sourceScope: "synthetic-account", collection: collection(kind))
        return model
    }

    private func track(_ id: String, membership: String? = nil) -> FoundationItem {
        FoundationItem(
            id: id, title: id, subtitle: "", kind: .track, duration: nil,
            playlistEntryID: membership)
    }

    private func makeActions(sourceScope: String = "synthetic-account") -> FoundationLibraryActions
    {
        FoundationLibraryActions(
            sourceScope: sourceScope, read: { _ in nil }, write: { _, _ in },
            showDuplicateAlbumTracks: { false },
            mutateFavorite: { _, _ in XCTFail("Occurrence identity must not call a provider") })
    }
}

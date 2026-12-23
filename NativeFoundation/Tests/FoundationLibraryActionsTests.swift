import XCTest

@testable import VelacantoFoundation

@MainActor
final class FoundationLibraryActionsTests: XCTestCase {
    private let album = FoundationItem(
        id: "synthetic", title: "Synthetic", subtitle: "", kind: .album, duration: nil)

    func testPlaybackCommitGateRunsImmediatelyBeforeReplacingQueue() async throws {
        for shouldAllow in [false, true] {
            let gate = CollectionGate()
            let library = makeCollectionLibrary { request in
                await gate.hold()
                return selfContainedResponse(
                    request,
                    items: "{\"Id\":\"00000000000000000000000000000002\",\"Type\":\"Audio\"}")
            }
            let prior = FoundationItem(
                id: "prior", title: "Prior", subtitle: "", kind: .track, duration: nil)
            let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
            player.setQueue([prior], selectedIndex: 0)
            let priorID = player.selectedEntryID
            let actions = makeCollectionActions()
            var checks = 0
            actions.play(
                collectionItem, shuffled: false, library: library, player: player,
                shouldCommit: {
                    checks += 1
                    XCTAssertEqual(player.selectedEntryID, priorID)
                    return shouldAllow
                })
            let preparation = try XCTUnwrap(actions.queueTask)
            try await requireCollectionStart(gate, actions: actions, player: player)
            XCTAssertEqual(checks, 0)
            await gate.release()
            try await requireCollectionCompletion(
                preparation, gate: gate, actions: actions, player: player)
            XCTAssertEqual(checks, 1)
            XCTAssertEqual(player.selectedEntryID == priorID, !shouldAllow)
            XCTAssertEqual(
                player.queue.last?.item.id,
                shouldAllow ? "00000000000000000000000000000002" : "prior")
            player.stop()
        }
    }

    #if os(iOS)
        func testSiriPauseCancelsOwnedCollectionAndRejectsItsLateRead() async throws {
            let gate = CollectionGate()
            let priorRead = CollectionGate()
            let library = makeCollectionLibrary { request in
                await gate.hold()
                return selfContainedResponse(
                    request,
                    items: "{\"Id\":\"00000000000000000000000000000002\",\"Type\":\"Audio\"}")
            }
            let player = FoundationPlayer(resolve: { _ in
                await priorRead.hold()
                throw CancellationError()
            })
            defer { Task { await priorRead.release() } }
            let prior = FoundationItem(
                id: "prior", title: "Prior", subtitle: "", kind: .track, duration: nil)
            player.setQueue([prior], selectedIndex: 0)
            do {
                try await priorRead.waitUntilStarted()
            } catch {
                player.stop()
                await priorRead.release()
                throw error
            }
            let priorID = player.selectedEntryID
            let actions = makeCollectionActions()
            let owner = UUID()
            var cancellations = 0
            let commandGuard = FoundationSiriCommandGuard(player: player) {
                cancellations += 1
                actions.cancelQueueAdditionOwned(by: owner)
            }
            actions.play(
                collectionItem, shuffled: false, library: library, player: player, owner: owner,
                shouldCommit: {
                    guard commandGuard.isCurrent else { return false }
                    commandGuard.disarm()
                    return true
                })
            let preparation = try XCTUnwrap(actions.queueTask)
            try await requireCollectionStart(gate, actions: actions, player: player)
            player.pause()
            XCTAssertEqual(cancellations, 1)
            XCTAssertTrue(preparation.isCancelled)
            await gate.release()
            try await requireCollectionCompletion(
                preparation, gate: gate, actions: actions, player: player)
            XCTAssertEqual(player.selectedEntryID, priorID)
            XCTAssertEqual(player.queue.map(\.item.id), ["prior"])
            XCTAssertFalse(player.wantsPlayback)
            player.stop()
        }
    #endif

    func testRetiringCompletedCollectionOwnerRemovesOnlyItsStaleRetry() async {
        let responses = CollectionResponses()
        let library = makeCollectionLibrary { _ in
            _ = await responses.next()
            throw Failure.synthetic
        }
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        let actions = makeCollectionActions()
        let owner = UUID()
        actions.play(
            collectionItem, shuffled: false, library: library, player: player, owner: owner)
        await actions.queueTask?.value
        XCTAssertTrue(actions.canRetryQueueAddition)
        actions.cancelQueueAdditionOwned(by: UUID())
        XCTAssertTrue(actions.canRetryQueueAddition)
        actions.cancelQueueAdditionOwned(by: owner)
        XCTAssertFalse(actions.canRetryQueueAddition)
        actions.retryQueueAddition()
        let calls = await responses.count()
        XCTAssertEqual(calls, 1)
        XCTAssertNotNil(actions.queueErrorMessage)
    }

    func testPlaybackCommitGateRejectsRetiredAccountAfterDelayedRead() async throws {
        let gate = CollectionGate()
        let library = makeCollectionLibrary { request in
            await gate.hold()
            return selfContainedResponse(
                request, items: "{\"Id\":\"00000000000000000000000000000002\",\"Type\":\"Audio\"}")
        }
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        let actions = makeCollectionActions()
        var accountIsCurrent = true
        actions.play(
            collectionItem, shuffled: false, library: library, player: player,
            shouldCommit: { accountIsCurrent })
        let preparation = try XCTUnwrap(actions.queueTask)
        try await requireCollectionStart(gate, actions: actions, player: player)
        accountIsCurrent = false
        await gate.release()
        try await requireCollectionCompletion(
            preparation, gate: gate, actions: actions, player: player)
        XCTAssertTrue(player.queue.isEmpty)
        XCTAssertNil(player.selectedEntryID)
        player.stop()
    }

    func testPlaylistHeaderReadsCappedPagesAndPreservesOccurrences() async throws {
        let playlist = FoundationItem(
            id: collectionItem.id, title: "Playlist", subtitle: "", kind: .playlist, duration: nil)
        for mode in ["play", "shuffle", "ordinary", "enqueue"] {
            let header = mode == "play" || mode == "shuffle"
            #if os(macOS)
                let limit = header ? 200 : 100
            #else
                let limit = 100
            #endif
            let first = limit == 200 ? 101 : 2
            let responses = CollectionResponses()
            let library = makeCollectionLibrary { request in
                let call = await responses.next()
                guard call <= 2 else { throw FoundationLibraryError.invalidResponse }
                let start = call == 1 ? 0 : first
                let end = call == 1 ? first : first + 1
                let query = try XCTUnwrap(
                    URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems)
                XCTAssertTrue(query.contains(URLQueryItem(name: "limit", value: String(limit))))
                XCTAssertTrue(
                    query.contains(URLQueryItem(name: "startIndex", value: String(start))))
                XCTAssertEqual(FoundationRequestIntent.isPlayback, mode != "enqueue")
                XCTAssertEqual(request.networkServiceType, .default)
                let rows = (start..<end).map { index in
                    """
                    {"Id":"00000000000000000000000000000002","Type":"Audio",
                    "PlaylistItemId":"entry-\(index)"}
                    """
                }.joined(separator: ",")
                let body = """
                    {"Items":[\(rows)],"StartIndex":\(start),"TotalRecordCount":\(first + 1)}
                    """
                return (
                    Data(body.utf8),
                    HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
            let actions = makeCollectionActions()
            defer { player.stop() }
            if mode == "enqueue" {
                actions.enqueue(playlist, position: .last, library: library, player: player)
            } else {
                actions.play(
                    playlist, shuffled: mode == "shuffle", library: library, player: player,
                    playlistHeader: header)
            }
            let task = try XCTUnwrap(actions.queueTask)
            try await requireCollectionCompletion(
                task, gate: CollectionGate(), actions: actions, player: player)
            let calls = await responses.count()
            XCTAssertEqual(calls, 2)
            let entries = player.queue.compactMap { $0.item.playlistEntryID }
            let expected = (0...first).map { "entry-\($0)" }
            if mode == "shuffle" {
                XCTAssertEqual(entries.sorted(), expected.sorted())
            } else {
                XCTAssertEqual(entries, expected)
            }
        }
    }

    func testOnlyExplicitPlayCarriesProtectedIntentAcrossCollectionPages() async throws {
        for startsPlayback in [true, false] {
            let responses = CollectionResponses()
            let library = makeCollectionLibrary { request in
                XCTAssertEqual(FoundationRequestIntent.isPlayback, startsPlayback)
                let page = await responses.next() - 1
                let body = """
                    {"Items":[{"Id":"0000000000000000000000000000000\(page + 4)","Type":"Audio"}],"StartIndex":\(page),"TotalRecordCount":2}
                    """
                return (
                    Data(body.utf8),
                    HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
            let actions = makeCollectionActions()
            if startsPlayback {
                actions.play(collectionItem, shuffled: false, library: library, player: player)
            } else {
                actions.enqueue(collectionItem, position: .last, library: library, player: player)
            }
            await actions.queueTask?.value
            let calls = await responses.count()
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(player.queue.count, 2)
            XCTAssertFalse(FoundationRequestIntent.isPlayback)
            player.stop()
        }
    }

    func testDepartingAncestorCannotCancelDestinationCollectionWork() async throws {
        for startsPlayback in [true, false] {
            let gate = CollectionGate()
            let library = makeCollectionLibrary { request in
                await gate.hold()
                return selfContainedResponse(
                    request,
                    items: "{\"Id\":\"00000000000000000000000000000002\",\"Type\":\"Audio\"}")
            }
            let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
            let actions = makeCollectionActions()
            let destinationOwner = UUID()
            if startsPlayback {
                actions.play(
                    collectionItem, shuffled: false, library: library, player: player,
                    owner: destinationOwner)
            } else {
                actions.enqueue(
                    collectionItem, position: .last, library: library, player: player,
                    owner: destinationOwner)
            }
            let task = try XCTUnwrap(actions.queueTask)
            try await requireCollectionStart(gate, actions: actions, player: player)
            actions.cancelQueueAdditionOwned(by: UUID())
            actions.cancelQueueAdditionOwned(by: nil)
            XCTAssertFalse(task.isCancelled)
            XCTAssertNil(actions.queueNotice)
            await gate.release()
            try await requireCollectionCompletion(
                task, gate: gate, actions: actions, player: player)
            XCTAssertEqual(player.queue.count, 1)
            player.stop()
        }
    }

    func testDepartingPlaybackOwnerCancelsQuietlyAndRejectsLateResult() async throws {
        let gate = CollectionGate()
        let library = makeCollectionLibrary { request in
            await gate.hold()
            return selfContainedResponse(
                request, items: "{\"Id\":\"00000000000000000000000000000002\",\"Type\":\"Audio\"}")
        }
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        let actions = makeCollectionActions()
        let owner = UUID()
        actions.play(collectionItem, shuffled: true, library: library, player: player, owner: owner)
        let task = try XCTUnwrap(actions.queueTask)
        try await requireCollectionStart(gate, actions: actions, player: player)
        actions.cancelQueueAdditionOwned(by: owner)
        XCTAssertTrue(task.isCancelled)
        await gate.release()
        try await requireCollectionCompletion(
            task, gate: gate, actions: actions, player: player)
        XCTAssertNil(actions.queueNotice)
        XCTAssertTrue(player.queue.isEmpty)
    }

    func testDelayedCollectionPlayAndEnqueueCannotOverwriteExplicitUpcomingEdits() async throws {
        for startsPlayback in [true, false] {
            for removesEntry in [true, false] {
                let gate = CollectionGate()
                let session = FoundationSession(
                    serverURL: URL(string: "https://example.invalid")!, accessToken: "synthetic",
                    userID: "00000000000000000000000000000001", deviceID: "synthetic")
                let library = FoundationJellyfinLibrary(session: session) { request in
                    await gate.hold()
                    let body = """
                        {"Items":[{"Id":"00000000000000000000000000000002","Type":"Audio"}],"TotalRecordCount":1}
                        """
                    return (
                        Data(body.utf8),
                        HTTPURLResponse(
                            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    )
                }
                let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
                let track = FoundationItem(
                    id: "synthetic-track", title: "", subtitle: "", kind: .track, duration: nil)
                player.enqueue([track, track, track, track], position: .last)
                player.select(player.queue[1].id)
                await player.selectionTask?.value
                let actions = FoundationLibraryActions(
                    sourceScope: "synthetic", read: { _ in nil }, write: { _, _ in },
                    mutateFavorite: { _, _ in })
                let collection = FoundationItem(
                    id: "00000000000000000000000000000003", title: "", subtitle: "", kind: .album,
                    duration: nil)
                if startsPlayback {
                    actions.play(collection, shuffled: false, library: library, player: player)
                } else {
                    actions.enqueue(collection, position: .last, library: library, player: player)
                }
                XCTAssertEqual(actions.queueOperation, startsPlayback ? .playback : .enqueue)
                let expansion = try XCTUnwrap(actions.queueTask)
                try await requireCollectionStart(gate, actions: actions, player: player)
                let selected = player.selectedEntryID
                if removesEntry {
                    player.removeUpcoming(player.upcoming[0].id)
                } else {
                    player.reorderUpcoming([player.upcoming[0].id], before: nil)
                }
                let edited = player.queue
                XCTAssertTrue(expansion.isCancelled)
                XCTAssertTrue(actions.isQueueLoading)
                XCTAssertEqual(actions.queueOperation, startsPlayback ? .playback : .enqueue)
                await gate.release()
                try await requireCollectionCompletion(
                    expansion, gate: gate, actions: actions, player: player)
                XCTAssertEqual(player.queue, edited)
                XCTAssertEqual(player.selectedEntryID, selected)
                XCTAssertFalse(actions.isQueueLoading)
                XCTAssertNil(actions.queueOperation)
                XCTAssertNil(actions.queueErrorMessage)
                if startsPlayback { XCTAssertNil(actions.queueNotice) }
            }
        }
    }

    func testStaleCollectionAlertCannotDismissOrRetryNewActionWithIdenticalError() async throws {
        for reuseOwner in [false, true] {
            let responses = CollectionResponses()
            let library = makeCollectionLibrary { request in
                if await responses.next() <= 2 { throw URLError(.timedOut) }
                return selfContainedResponse(
                    request,
                    items: "{\"Id\":\"00000000000000000000000000000002\",\"Type\":\"Audio\"}")
            }
            let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
            let actions = makeCollectionActions()
            let firstOwner = UUID()
            actions.play(
                collectionItem, shuffled: false, library: library, player: player, owner: firstOwner
            )
            await actions.queueTask?.value
            let oldOutcome = try XCTUnwrap(actions.collectionOutcome(ownedBy: firstOwner))
            XCTAssertTrue(oldOutcome.canRetry)
            let nextOwner = reuseOwner ? firstOwner : UUID()
            actions.play(
                collectionItem, shuffled: false, library: library, player: player, owner: nextOwner)
            await actions.queueTask?.value
            let nextOutcome = try XCTUnwrap(actions.collectionOutcome(ownedBy: nextOwner))
            XCTAssertEqual(oldOutcome.message, nextOutcome.message)
            XCTAssertNotEqual(oldOutcome, nextOutcome)
            if !reuseOwner { XCTAssertNil(actions.collectionOutcome(ownedBy: firstOwner)) }
            XCTAssertNil(actions.collectionOutcome(ownedBy: nil))
            actions.dismissQueueOutcome(matching: oldOutcome)
            actions.retryQueueAddition(matching: oldOutcome)
            XCTAssertEqual(actions.collectionOutcome(ownedBy: nextOwner), nextOutcome)
            let callsBeforeRetry = await responses.count()
            XCTAssertEqual(callsBeforeRetry, 2)
            actions.retryQueueAddition(matching: nextOutcome)
            XCTAssertNil(actions.collectionOutcome(ownedBy: nextOwner))
            await actions.queueTask?.value
            let callsAfterRetry = await responses.count()
            XCTAssertEqual(callsAfterRetry, 3)
            XCTAssertEqual(player.queue.count, 1)
            XCTAssertNil(actions.collectionOutcome(ownedBy: nextOwner))
            player.stop()
        }
    }

    func testRetiredCollectionAlertCannotRetryOrClearChangedOutcome() async throws {
        let responses = CollectionResponses()
        let library = makeCollectionLibrary { _ in
            _ = await responses.next()
            throw URLError(.timedOut)
        }
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        let actions = makeCollectionActions()
        let owner = UUID()
        actions.play(
            collectionItem, shuffled: false, library: library, player: player, owner: owner)
        await actions.queueTask?.value
        let displayed = try XCTUnwrap(actions.collectionOutcome(ownedBy: owner))
        actions.cancelQueueAdditionOwned(by: owner)
        let retired = try XCTUnwrap(actions.collectionOutcome(ownedBy: owner))
        XCTAssertFalse(retired.canRetry)
        actions.retryQueueAddition(matching: displayed)
        actions.dismissQueueOutcome(matching: displayed)
        XCTAssertEqual(actions.collectionOutcome(ownedBy: owner), retired)
        let calls = await responses.count()
        XCTAssertEqual(calls, 1)
        actions.dismissQueueOutcome(matching: retired)
        XCTAssertNil(actions.collectionOutcome(ownedBy: owner))
        XCTAssertNil(actions.queueErrorMessage)
        actions.invalidate()
        actions.retryQueueAddition(matching: displayed)
        XCTAssertNil(actions.collectionOutcome(ownedBy: owner))
    }

    func testCollectionFailureCanRetryExplicitlyWithoutReplacingQueueUntilSuccess() async throws {
        let responses = CollectionResponses()
        let library = makeCollectionLibrary { request in
            if await responses.next() == 1 { throw URLError(.timedOut) }
            return selfContainedResponse(
                request, items: "{\"Id\":\"00000000000000000000000000000002\",\"Type\":\"Audio\"}")
        }
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        let track = FoundationItem(
            id: "existing", title: "", subtitle: "", kind: .track, duration: nil)
        player.setQueue([track], selectedIndex: 0)
        await player.selectionTask?.value
        let original = player.queue
        let actions = makeCollectionActions()
        actions.enqueue(collectionItem, position: .last, library: library, player: player)
        await actions.queueTask?.value
        XCTAssertNotNil(actions.queueErrorMessage)
        XCTAssertNil(actions.queueOperation)
        XCTAssertTrue(actions.canRetryQueueAddition)
        XCTAssertEqual(player.queue, original)
        let calls = await responses.count()
        XCTAssertEqual(calls, 1)
        actions.retryQueueAddition()
        XCTAssertEqual(actions.queueOperation, .enqueue)
        await actions.queueTask?.value
        XCTAssertNil(actions.queueOperation)
        XCTAssertNil(actions.queueErrorMessage)
        XCTAssertFalse(actions.canRetryQueueAddition)
        XCTAssertEqual(player.queue.count, 2)
        player.stop()
    }

    func testOwnershipChangeDiscardsRetryFromFailedCollection() async {
        let responses = CollectionResponses()
        let library = makeCollectionLibrary { _ in
            _ = await responses.next()
            throw URLError(.timedOut)
        }
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        let actions = makeCollectionActions()
        actions.play(collectionItem, shuffled: false, library: library, player: player)
        await actions.queueTask?.value
        XCTAssertTrue(actions.canRetryQueueAddition)
        actions.cancelQueueAddition()
        XCTAssertFalse(actions.canRetryQueueAddition)
        actions.retryQueueAddition()
        let calls = await responses.count()
        XCTAssertEqual(calls, 1)
        XCTAssertNil(actions.queueTask)
        XCTAssertTrue(player.queue.isEmpty)
    }

    func testEmptyCollectionHasVisibleOutcomeWithoutChangingQueue() async {
        let library = makeCollectionLibrary { request in selfContainedResponse(request, items: "") }
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        let actions = makeCollectionActions()
        actions.play(collectionItem, shuffled: false, library: library, player: player)
        await actions.queueTask?.value
        XCTAssertEqual(actions.queueNotice, "This collection has no songs.")
        XCTAssertNil(actions.queueErrorMessage)
        XCTAssertFalse(actions.canRetryQueueAddition)
        XCTAssertTrue(player.queue.isEmpty)
        actions.dismissQueueOutcome()
        XCTAssertNil(actions.queueNotice)
    }

    func testExplicitCancellationRejectsLateSuccessAndAllowsLaterAction() async throws {
        let gate = CollectionGate()
        let library = makeCollectionLibrary { request in
            await gate.hold()
            return selfContainedResponse(
                request, items: "{\"Id\":\"00000000000000000000000000000002\",\"Type\":\"Audio\"}")
        }
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        let actions = makeCollectionActions()
        actions.enqueue(collectionItem, position: .last, library: library, player: player)
        let task = try XCTUnwrap(actions.queueTask)
        try await requireCollectionStart(gate, actions: actions, player: player)
        actions.cancelQueueAddition()
        XCTAssertTrue(task.isCancelled)
        XCTAssertTrue(actions.isQueueLoading)
        XCTAssertEqual(actions.queueOperation, .enqueue)
        await gate.release()
        try await requireCollectionCompletion(
            task, gate: gate, actions: actions, player: player)
        XCTAssertFalse(actions.isQueueLoading)
        XCTAssertNil(actions.queueOperation)
        XCTAssertTrue(player.queue.isEmpty)
        XCTAssertEqual(actions.queueNotice, "Collection loading cancelled.")
        XCTAssertFalse(actions.canRetryQueueAddition)
        let empty = makeCollectionLibrary { request in selfContainedResponse(request, items: "") }
        actions.play(collectionItem, shuffled: true, library: empty, player: player)
        XCTAssertEqual(actions.queueOperation, .playback)
        await actions.queueTask?.value
        XCTAssertNil(actions.queueOperation)
        XCTAssertEqual(actions.queueNotice, "This collection has no songs.")
    }

    func testInvalidationRetainsPlaybackDomainUntilCancelledReadActuallyFinishes() async throws {
        let gate = CollectionGate()
        let library = makeCollectionLibrary { request in
            await gate.hold()
            return selfContainedResponse(
                request, items: "{\"Id\":\"00000000000000000000000000000002\",\"Type\":\"Audio\"}")
        }
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        let existing = FoundationItem(
            id: "existing", title: "", subtitle: "", kind: .track, duration: nil)
        player.setQueue([existing], selectedIndex: 0)
        await player.selectionTask?.value
        let previous = player.queue
        let actions = makeCollectionActions()
        actions.play(collectionItem, shuffled: true, library: library, player: player)
        let task = try XCTUnwrap(actions.queueTask)
        try await requireCollectionStart(gate, actions: actions, player: player)
        actions.invalidate()
        XCTAssertTrue(task.isCancelled)
        XCTAssertTrue(actions.isQueueLoading)
        XCTAssertEqual(actions.queueOperation, .playback)
        actions.dismissQueueOutcome()
        XCTAssertEqual(actions.queueOperation, .playback)
        XCTAssertEqual(player.queue, previous)
        await gate.release()
        try await requireCollectionCompletion(
            task, gate: gate, actions: actions, player: player)
        XCTAssertFalse(actions.isQueueLoading)
        XCTAssertNil(actions.queueOperation)
        XCTAssertEqual(player.queue, previous)
        actions.dismissQueueOutcome()
        XCTAssertNil(actions.queueOperation)
        player.stop()
    }

    func testCollectionPageBudgetFailsWithoutCommittingPartialQueue() async {
        let responses = CollectionResponses()
        let library = makeCollectionLibrary { request in
            let index = await responses.next() - 1
            let body =
                "{\"Items\":[{\"Id\":\"00000000000000000000000000000002\",\"Type\":\"Audio\"}],\"StartIndex\":\(index),\"TotalRecordCount\":1000}"
            return (
                Data(body.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        let actions = makeCollectionActions()
        actions.enqueue(collectionItem, position: .last, library: library, player: player)
        await actions.queueTask?.value
        let calls = await responses.count()
        XCTAssertEqual(calls, FoundationLibraryActions.maximumCollectionPages)
        XCTAssertEqual(actions.queueLoadedCount, calls)
        XCTAssertNotNil(actions.queueErrorMessage)
        XCTAssertFalse(actions.canRetryQueueAddition)
        XCTAssertTrue(player.queue.isEmpty)
    }

    private var collectionItem: FoundationItem {
        FoundationItem(
            id: "00000000000000000000000000000003", title: "", subtitle: "", kind: .album,
            duration: nil)
    }

    private func makeCollectionActions() -> FoundationLibraryActions {
        FoundationLibraryActions(
            sourceScope: "synthetic", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in })
    }

    private func makeCollectionLibrary(
        send: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) -> FoundationJellyfinLibrary {
        FoundationJellyfinLibrary(
            session: FoundationSession(
                serverURL: URL(string: "https://example.invalid")!, accessToken: "synthetic",
                userID: "00000000000000000000000000000001", deviceID: "synthetic"), load: send)
    }

    private actor CollectionResponses {
        private var calls = 0
        func next() -> Int {
            calls += 1
            return calls
        }
        func count() -> Int { calls }
    }

    private enum CollectionCompletionFailure: Error { case heldWorkDidNotFinish }

    private func requireCollectionStart(
        _ gate: CollectionGate, actions: FoundationLibraryActions, player: FoundationPlayer
    ) async throws {
        do {
            try await gate.waitUntilStarted()
        } catch {
            actions.invalidate()
            player.stop()
            await gate.release()
            throw error
        }
    }

    private func requireCollectionCompletion(
        _ task: Task<Void, Never>, gate: CollectionGate,
        actions: FoundationLibraryActions, player: FoundationPlayer
    ) async throws {
        let finished = XCTestExpectation(description: "held collection work returned")
        let observer = Task {
            await task.value
            finished.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            task.cancel()
            actions.invalidate()
            player.stop()
            await gate.release()
            observer.cancel()
            throw CollectionCompletionFailure.heldWorkDidNotFinish
        }
    }

    private actor CollectionGate {
        private enum WaitFailure: Error { case collectionEntryTimedOut }
        private var held: [CheckedContinuation<Void, Never>] = []
        private var released = false
        func hold() async {
            guard !released else { return }
            await withCheckedContinuation { held.append($0) }
        }
        func waitUntilStarted() async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(5))
            do {
                while held.isEmpty {
                    guard clock.now < deadline else { throw WaitFailure.collectionEntryTimedOut }
                    try await Task.sleep(for: .milliseconds(10))
                }
            } catch {
                release()
                throw error
            }
        }
        func release() {
            released = true
            let pending = held
            held.removeAll()
            for continuation in pending { continuation.resume() }
        }
    }

    func testPinsPersistWithinSourceAndSeparateKindsWithoutNetwork() {
        var storage: [String: Data] = [:]
        let make: (String) -> FoundationLibraryActions = { scope in
            FoundationLibraryActions(
                sourceScope: scope, read: { storage[$0] }, write: { storage[$0] = $1 },
                mutateFavorite: { _, _ in XCTFail("Pinning must not call the provider") })
        }
        let first = make("source-a")
        let artist = FoundationItem(
            id: album.id, title: "Synthetic", subtitle: "", kind: .artist, duration: nil)
        first.togglePin(album)
        first.togglePin(artist)
        XCTAssertEqual(make("source-a").pins, [album, artist])
        XCTAssertTrue(make("source-b").pins.isEmpty)
        first.togglePin(album)
        XCTAssertEqual(make("source-a").pins, [artist])
    }

    func testLegacyScopedPinsAreRemovedWithoutTouchingCurrentAccountOrOtherPreferences() {
        let defaults = UserDefaults(suiteName: "Velacanto.PinTests.\(UUID().uuidString)")!
        let currentKey = FoundationPinStorage.key(for: "current")
        let oldKey = FoundationPinStorage.key(for: "old-account")
        let unrelatedKey = "Velacanto.Foundation.OtherPreference"
        defer {
            for key in [currentKey, oldKey, unrelatedKey] { defaults.removeObject(forKey: key) }
        }
        let make: (String) -> FoundationLibraryActions = { scope in
            FoundationLibraryActions(
                sourceScope: scope, read: { defaults.data(forKey: $0) },
                write: { defaults.set($1, forKey: $0) },
                mutateFavorite: { _, _ in XCTFail("Pinning must not call the provider") })
        }
        make("current").togglePin(album)
        defaults.set(Data("synthetic-old-pin".utf8), forKey: oldKey)
        defaults.set("keep", forKey: unrelatedKey)

        // Relaunch with a saved session keeps only its own pins.
        XCTAssertTrue(
            FoundationPinStorage.removeStoredPins(retaining: "current", defaults: defaults))
        XCTAssertEqual(make("current").pins, [album])
        XCTAssertNil(defaults.object(forKey: oldKey))
        XCTAssertEqual(defaults.string(forKey: unrelatedKey), "keep")

        // Sign-out (including offline sign-out) leaves no scoped pin snapshots.
        XCTAssertTrue(FoundationPinStorage.removeStoredPins(defaults: defaults))
        XCTAssertTrue(make("current").pins.isEmpty)
        XCTAssertNil(defaults.object(forKey: currentKey))
        XCTAssertEqual(defaults.string(forKey: unrelatedKey), "keep")
    }

    func testAccountSwitchRemovesPreviousPinSnapshotBeforeNewScopeLoads() {
        let defaults = UserDefaults(suiteName: "Velacanto.PinTests.\(UUID().uuidString)")!
        let previousKey = FoundationPinStorage.key(for: "previous")
        let nextKey = FoundationPinStorage.key(for: "next")
        defer {
            defaults.removeObject(forKey: previousKey)
            defaults.removeObject(forKey: nextKey)
        }
        let previous = FoundationLibraryActions(
            sourceScope: "previous", read: { defaults.data(forKey: $0) },
            write: { defaults.set($1, forKey: $0) }, mutateFavorite: { _, _ in })
        previous.togglePin(album)
        XCTAssertNotNil(defaults.object(forKey: previousKey))

        XCTAssertTrue(FoundationPinStorage.removeStoredPins(defaults: defaults))
        previous.invalidate()
        let next = FoundationLibraryActions(
            sourceScope: "next", read: { defaults.data(forKey: $0) },
            write: { defaults.set($1, forKey: $0) }, mutateFavorite: { _, _ in })
        XCTAssertNil(defaults.object(forKey: previousKey))
        XCTAssertTrue(next.pins.isEmpty)
    }

    func testFailedLocalSignOutKeepsActivePinsAndStoredPinsCoherent() {
        var storage: [String: Data] = [:]
        let key = FoundationPinStorage.key(for: "current")
        let make: () -> FoundationLibraryActions = {
            FoundationLibraryActions(
                sourceScope: "current", read: { storage[$0] },
                write: { storage[$0] = $1 }, mutateFavorite: { _, _ in })
        }
        let actions = make()
        actions.togglePin(album)
        let savedBeforeAttempt = storage[key]
        var cleanupCalls = 0

        let attempt = FoundationSignOutPolicy.begin {
            Task { false }
        } clear: {
            throw FoundationLibraryError.credentials
        } clearPins: {
            cleanupCalls += 1
            storage.removeValue(forKey: key)
            return true
        }
        XCTAssertFalse(attempt.localCleared)
        XCTAssertFalse(attempt.pinsCleared)
        XCTAssertEqual(cleanupCalls, 0)
        XCTAssertEqual(storage[key], savedBeforeAttempt)
        XCTAssertEqual(actions.pins, [album])

        let artist = FoundationItem(
            id: "synthetic-artist", title: "Synthetic", subtitle: "", kind: .artist,
            duration: nil)
        actions.togglePin(artist)
        XCTAssertEqual(make().pins, [album, artist])
    }

    func testPinWriteFailureRetainsPriorStateAndTrackCannotPin() {
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil },
            write: { _, _ in throw Failure.synthetic }, mutateFavorite: { _, _ in })
        actions.togglePin(album)
        XCTAssertTrue(actions.pins.isEmpty)
        XCTAssertNotNil(actions.pinErrorMessage)
        let track = FoundationItem(
            id: "track", title: "Synthetic", subtitle: "", kind: .track, duration: nil)
        actions.togglePin(track)
        XCTAssertTrue(actions.pins.isEmpty)
    }

    func testExplicitFalseInFavoritesResponseOverridesMembershipAndSuccessfulMutation() async {
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in })
        var item = album
        item.isFavorite = false
        await actions.setFavorite(for: item, isFavorite: true)
        XCTAssertEqual(actions.favoriteItems(in: [item]).count, 1)
        actions.observeFavorites(
            in: [item], knownFavorites: true, read: actions.beginFavoriteRead())
        XCTAssertEqual(actions.favoriteState(for: item, initial: nil), false)
        XCTAssertTrue(actions.favoriteItems(in: [item]).isEmpty)
        await actions.setFavorite(for: item, isFavorite: false)
        actions.observeFavorites(
            in: [item], knownFavorites: true, read: actions.beginFavoriteRead())
        XCTAssertTrue(actions.favoriteItems(in: [item]).isEmpty)
        item.isFavorite = true
        actions.observeFavorites(
            in: [item], knownFavorites: true, read: actions.beginFavoriteRead())
        XCTAssertEqual(actions.favoriteItems(in: [item]).count, 1)
        XCTAssertEqual(actions.favoriteState(for: item, initial: nil), true)
        let unknown = FoundationItem(
            id: "unknown", title: "Unknown", subtitle: "", kind: .album,
            duration: nil, isFavorite: nil)
        actions.observeFavorites(
            in: [unknown], knownFavorites: true, read: actions.beginFavoriteRead())
        XCTAssertEqual(actions.favoriteState(for: unknown, initial: nil), true)
    }

    func testFavoriteDisplayFilteringPreservesRawPagingAndDuplicateTrackSelection() async {
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in })
        let hidden = FoundationItem(
            id: "hidden", title: "Hidden", subtitle: "", kind: .track,
            duration: nil, isFavorite: false)
        let track = FoundationItem(
            id: "same", title: "Same", subtitle: "", kind: .track,
            duration: nil, isFavorite: true)
        let items = [hidden, track, album, track]
        let selection = actions.favoriteTrackQueue(in: items, selecting: 3)
        XCTAssertEqual(selection?.items.map(\.id), ["same", "same"])
        XCTAssertEqual(selection?.index, 1)
        XCTAssertNil(actions.favoriteTrackQueue(in: items, selecting: 0))
        let model = FoundationBrowseModel()
        model.configureCatalogPagination()
        model.configureFavoriteObservations(actions, knownFavorites: true)
        await model.load(.initial) { _ in FoundationPage(items: [hidden], nextStartIndex: 1) }
        XCTAssertTrue(actions.favoriteItems(in: model.items).isEmpty)
        XCTAssertEqual(model.items.count, 1)
        XCTAssertEqual(model.nextStartIndex, 1)
        await model.loadNextPage { offset in
            XCTAssertEqual(offset, 1)
            return FoundationPage(items: [track], nextStartIndex: nil)
        }
        XCTAssertEqual(actions.favoriteItems(in: model.items).map(\.id), ["same"])
        XCTAssertEqual(model.items.count, 2)
    }

    func testFavoriteFailureKeepsInitialStateWithoutRetry() async {
        let gate = MutationGate()
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in
                await gate.countCall()
                throw Failure.synthetic
            })
        await actions.setFavorite(for: album, isFavorite: true)
        XCTAssertEqual(actions.favoriteState(for: album, initial: false), false)
        XCTAssertNotNil(actions.errorMessage(for: album))
        XCTAssertFalse(actions.isPending(album))
        XCTAssertEqual(actions.favoriteRevision, 0)
        let calls = await gate.calls
        XCTAssertEqual(calls, 1)
    }

    func testFavoriteMembershipHydratesRelatedAlbumWithoutOverwritingMutation() async {
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in })
        XCTAssertNil(actions.favoriteState(for: album, initial: nil))
        actions.observeFavorites(
            in: [album], knownFavorites: true, read: actions.beginFavoriteRead())
        XCTAssertEqual(actions.favoriteState(for: album, initial: nil), true)
        XCTAssertEqual(actions.favoriteRevision, 0)
        let staleRead = actions.beginFavoriteRead()
        await actions.setFavorite(for: album, isFavorite: false)
        actions.observeFavorites(in: [album], knownFavorites: true, read: staleRead)
        var stale = album
        stale.isFavorite = true
        actions.observeFavorites(in: [stale], read: staleRead)
        XCTAssertEqual(actions.favoriteState(for: album, initial: true), false)
        XCTAssertEqual(actions.favoriteRevision, 1)
    }

    func testAuthoritativeReadReconcilesMutationAndRejectsOlderResponses() async {
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in })
        for mutatedValue in [true, false] {
            let beforeMutation = actions.beginFavoriteRead()
            await actions.setFavorite(for: album, isFavorite: mutatedValue)
            var external = album
            external.isFavorite = !mutatedValue
            actions.observeFavorites(in: [external], read: beforeMutation)
            XCTAssertEqual(actions.favoriteState(for: album, initial: nil), mutatedValue)
            let older = actions.beginFavoriteRead()
            let newer = actions.beginFavoriteRead()
            actions.observeFavorites(in: [external], read: newer)
            XCTAssertEqual(actions.favoriteState(for: album, initial: nil), !mutatedValue)
            external.isFavorite = mutatedValue
            actions.observeFavorites(in: [external], read: older)
            XCTAssertEqual(actions.favoriteState(for: album, initial: nil), !mutatedValue)
        }
        XCTAssertEqual(actions.favoriteRevision, 2)
    }

    func testReadsStartedDuringMutationCannotUndoSuccess() async {
        let gate = HeldFavoriteFixture()
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in
                await gate.hold()
                await gate.providerReturned()
            })
        let item = album
        let mutation = Task {
            await actions.setFavorite(for: item, isFavorite: true)
            await gate.publicReturned()
        }
        let context = "read during favorite mutation"
        guard await gate.waitForEntry(context: context) else {
            await gate.cleanUp(task: mutation, actions: actions, context: context)
            return
        }
        let duringMutation = actions.beginFavoriteRead()
        var external = album
        external.isFavorite = false
        actions.observeFavorites(in: [external], read: duringMutation)
        XCTAssertNil(actions.favoriteState(for: album, initial: nil))
        await gate.release()
        guard await gate.waitForReturn(context: context) else {
            await gate.cleanUp(task: mutation, actions: actions, context: context)
            return
        }
        actions.observeFavorites(in: [external], read: duringMutation)
        XCTAssertEqual(actions.favoriteState(for: album, initial: nil), true)
        actions.observeFavorites(in: [external], read: actions.beginFavoriteRead())
        XCTAssertEqual(actions.favoriteState(for: album, initial: nil), false)
    }

    func testReadOwnershipAndUnknownMetadataPreserveState() async {
        let old = FoundationLibraryActions(
            sourceScope: "old", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in })
        let actions = FoundationLibraryActions(
            sourceScope: "new", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in })
        await actions.setFavorite(for: album, isFavorite: false)
        actions.observeFavorites(in: [album], knownFavorites: true, read: old.beginFavoriteRead())
        actions.observeFavorites(in: [album], read: actions.beginFavoriteRead())
        actions.observeFavorites(in: [], knownFavorites: true, read: actions.beginFavoriteRead())
        XCTAssertEqual(actions.favoriteState(for: album, initial: nil), false)
        let read = actions.beginFavoriteRead()
        actions.invalidate()
        actions.observeFavorites(in: [album], knownFavorites: true, read: read)
        XCTAssertEqual(actions.favoriteState(for: album, initial: nil), false)
    }

    func testFavoriteFailureAllowsAuthoritativeRefreshAndExplicitRetry() async {
        let gate = MutationGate()
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in
                await gate.countCall()
                if await gate.calls == 1 { throw Failure.synthetic }
            })
        await actions.setFavorite(for: album, isFavorite: true)
        XCTAssertNotNil(actions.errorMessage(for: album))
        actions.observeFavorites(
            in: [album], knownFavorites: true, read: actions.beginFavoriteRead())
        XCTAssertEqual(actions.favoriteState(for: album, initial: nil), true)
        await actions.setFavorite(for: album, isFavorite: false)
        XCTAssertNil(actions.errorMessage(for: album))
        XCTAssertEqual(actions.favoriteState(for: album, initial: nil), false)
        let calls = await gate.calls
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(actions.favoriteRevision, 1)
    }

    func testBrowseRefreshPublishesFavoriteMetadataEvenWhenRowsAreUnchanged() async {
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in })
        let model = FoundationBrowseModel()
        model.configureFavoriteObservations(actions, knownFavorites: true)
        let item = album
        await model.load(.initial) { _ in FoundationPage(items: [item], nextStartIndex: nil) }
        await actions.setFavorite(for: album, isFavorite: false)
        await model.load(.refresh) { _ in FoundationPage(items: [item], nextStartIndex: nil) }
        XCTAssertEqual(actions.favoriteState(for: album, initial: nil), true)
        XCTAssertEqual(actions.favoriteRevision, 1)
        model.installSnapshot([item])
        await actions.setFavorite(for: album, isFavorite: false)
        await model.loadPending(allowsNetwork: false) { _ in
            XCTFail("An offline retained snapshot must not fetch or reconcile favorites")
            return FoundationPage(items: [item], nextStartIndex: nil)
        }
        XCTAssertEqual(actions.favoriteState(for: album, initial: nil), false)
    }

    func testSupersededAndCancelledBrowsePagesCannotPublishFavoriteMetadata() async {
        for cancels in [false, true] {
            let gate = HeldFavoriteFixture()
            let actions = FoundationLibraryActions(
                sourceScope: "source", read: { _ in nil }, write: { _, _ in },
                mutateFavorite: { _, _ in })
            let model = FoundationBrowseModel()
            model.configureFavoriteObservations(actions, knownFavorites: true)
            let item = album
            let task = Task {
                await model.load(.initial) { _ in
                    await gate.hold()
                    await gate.providerReturned()
                    return FoundationPage(items: [item], nextStartIndex: nil)
                }
                await gate.publicReturned()
            }
            let context = "browse favorite page cancel=\(cancels)"
            guard await gate.waitForEntry(context: context) else {
                await gate.cleanUp(task: task, actions: actions, context: context)
                return
            }
            if cancels { task.cancel() } else { model.request(.refresh) }
            await gate.release()
            guard await gate.waitForReturn(context: context) else {
                await gate.cleanUp(task: task, actions: actions, context: context)
                return
            }
            XCTAssertTrue(model.items.isEmpty)
            XCTAssertNil(actions.favoriteState(for: album, initial: nil))
        }
    }

    func testCompleteFavoritesRefreshReconcilesMissingRowsOnlyAfterFinalPage() async {
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in })
        let model = FoundationBrowseModel()
        model.configureFavoriteObservations(actions, knownFavorites: true)
        let item = album
        let other = FoundationItem(
            id: "other", title: "Other", subtitle: "", kind: .album, duration: nil)
        await model.load(.initial) { _ in FoundationPage(items: [item], nextStartIndex: nil) }
        await model.load(.refresh) { _ in FoundationPage(items: [other], nextStartIndex: 1) }
        XCTAssertEqual(actions.favoriteState(for: album, initial: nil), true)
        await model.loadNextPage { offset in
            XCTAssertEqual(offset, 1)
            return FoundationPage(items: [], nextStartIndex: nil)
        }
        XCTAssertEqual(actions.favoriteState(for: album, initial: nil), false)
        XCTAssertEqual(actions.favoriteState(for: other, initial: nil), true)
        XCTAssertEqual(actions.favoriteRevision, 0)
    }

    func testCompleteEmptyFavoritesRefreshReconcilesPreviousMembership() async {
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in })
        let model = FoundationBrowseModel()
        model.configureFavoriteObservations(actions, knownFavorites: true)
        let item = album
        await model.load(.initial) { _ in FoundationPage(items: [item], nextStartIndex: nil) }
        await model.load(.refresh) { _ in FoundationPage(items: [], nextStartIndex: nil) }
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(actions.favoriteState(for: album, initial: nil), false)
        XCTAssertEqual(actions.favoriteRevision, 0)
    }

    func testIncompleteFavoritesRefreshCannotUndoLaterMutationOrAccountScopeReset() async {
        for resetsScope in [false, true] {
            let actions = FoundationLibraryActions(
                sourceScope: "source", read: { _ in nil }, write: { _, _ in },
                mutateFavorite: { _, _ in })
            let model = FoundationBrowseModel()
            model.configureCatalogPagination()
            model.configureFavoriteObservations(actions, knownFavorites: true)
            let item = album
            let other = FoundationItem(
                id: "other", title: "Other", subtitle: "", kind: .album, duration: nil)
            await model.load(.initial) { _ in FoundationPage(items: [item], nextStartIndex: nil) }
            await model.load(.refresh) { _ in FoundationPage(items: [other], nextStartIndex: 1) }
            if resetsScope {
                model.clearRetainedData()
                await model.load(.initial) { _ in FoundationPage(items: [], nextStartIndex: nil) }
            } else {
                await actions.setFavorite(for: album, isFavorite: true)
                await model.loadNextPage { _ in FoundationPage(items: [], nextStartIndex: nil) }
            }
            XCTAssertEqual(actions.favoriteState(for: album, initial: nil), true)
        }
    }

    func testRelatedArtistHydratesSharedStateAndKnownStateSkipsAnotherRead() async throws {
        var source = album
        source.artist = .init(id: "artist", title: "Artist", primaryImageTag: nil)
        let artist = try XCTUnwrap(source.relatedArtist)
        XCTAssertNil(artist.isFavorite)
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in })
        var detail = artist
        detail.isFavorite = false
        let response = detail
        await actions.resolveFavorite(for: artist) { response }
        XCTAssertEqual(actions.favoriteState(for: artist, initial: nil), false)
        await actions.resolveFavorite(for: artist) {
            XCTFail("Known shared artist state must not trigger another detail read")
            return nil
        }
    }

    func testCollectionDetailHydrationPreservesUnknownAndExplicitFalse() async {
        let artist = FoundationItem(
            id: "artist", title: "Artist", subtitle: "", kind: .artist, duration: nil)
        for item in [album, artist] {
            for state: Bool? in [nil, false, true] {
                let actions = FoundationLibraryActions(
                    sourceScope: "source", read: { _ in nil }, write: { _, _ in },
                    mutateFavorite: { _, _ in })
                var detail = item
                detail.isFavorite = state
                let response = detail
                await actions.resolveFavorite(for: item) { response }
                XCTAssertEqual(actions.favoriteState(for: item, initial: nil), state)
                XCTAssertEqual(actions.favoriteRevision, 0)
            }
        }
    }

    func testLateCollectionDetailCannotOverwriteMutationOrNewObservation() async {
        let artist = FoundationItem(
            id: "artist", title: "Artist", subtitle: "", kind: .artist, duration: nil)
        for item in [album, artist] {
            for mutates in [false, true] {
                let gate = HeldFavoriteFixture()
                let actions = FoundationLibraryActions(
                    sourceScope: "source", read: { _ in nil }, write: { _, _ in },
                    mutateFavorite: { _, _ in })
                var detail = item
                detail.isFavorite = false
                let response = detail
                let task = Task {
                    await actions.resolveFavorite(for: item) {
                        await gate.hold()
                        await gate.providerReturned()
                        return response
                    }
                    await gate.publicReturned()
                }
                let context = "late collection detail \(item.kind) mutation=\(mutates)"
                guard await gate.waitForEntry(context: context) else {
                    await gate.cleanUp(task: task, actions: actions, context: context)
                    return
                }
                if mutates {
                    await actions.setFavorite(for: item, isFavorite: true)
                } else {
                    actions.observeFavorites(
                        in: [item], knownFavorites: true, read: actions.beginFavoriteRead())
                }
                await gate.release()
                guard await gate.waitForReturn(context: context) else {
                    await gate.cleanUp(task: task, actions: actions, context: context)
                    return
                }
                XCTAssertEqual(actions.favoriteState(for: item, initial: nil), true)
            }
        }
    }

    func testCollectionDetailCancellationAndAccountInvalidationDiscardLateMetadata() async {
        let artist = FoundationItem(
            id: "artist", title: "Artist", subtitle: "", kind: .artist, duration: nil)
        for item in [album, artist] {
            for invalidates in [false, true] {
                let gate = HeldFavoriteFixture()
                let actions = FoundationLibraryActions(
                    sourceScope: "source", read: { _ in nil }, write: { _, _ in },
                    mutateFavorite: { _, _ in })
                var detail = item
                detail.isFavorite = true
                let response = detail
                let task = Task {
                    await actions.resolveFavorite(for: item) {
                        await gate.hold()
                        await gate.providerReturned()
                        return response
                    }
                    await gate.publicReturned()
                }
                let context = "cancelled collection detail \(item.kind) invalidate=\(invalidates)"
                guard await gate.waitForEntry(context: context) else {
                    await gate.cleanUp(task: task, actions: actions, context: context)
                    return
                }
                if invalidates { actions.invalidate() } else { task.cancel() }
                await gate.release()
                guard await gate.waitForReturn(context: context) else {
                    await gate.cleanUp(task: task, actions: actions, context: context)
                    return
                }
                actions.observeFavorites(in: [], read: actions.beginFavoriteRead())
                XCTAssertNil(actions.favoriteState(for: item, initial: nil))
            }
        }
    }

    func testCollectionDetailReadUsesCanonicalIDAndPreservesFavoriteMetadata() async throws {
        for (kind, serverType) in [
            (FoundationItem.Kind.album, "MusicAlbum"), (.artist, "MusicArtist"),
        ] {
            let item = FoundationItem(
                id: "00000000000000000000000000000002", title: "Album", subtitle: "",
                kind: kind, duration: nil)
            let session = FoundationSession(
                serverURL: URL(string: "https://example.invalid")!, accessToken: "synthetic",
                userID: "00000000000000000000000000000001", deviceID: "synthetic")
            let library = FoundationJellyfinLibrary(session: session) { request in
                XCTAssertTrue(request.url!.path.hasSuffix("/Items/" + item.id))
                let body = """
                    {"Id":"00000000000000000000000000000002","Type":"\(serverType)","UserData":{"Key":"synthetic-key","IsFavorite":true}}
                    """
                return (
                    Data(body.utf8),
                    HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            let result = try await library.itemDetails(for: item)
            XCTAssertEqual(result?.id, item.id)
            XCTAssertEqual(result?.isFavorite, true)
        }
    }

    func testPendingFavoriteDeduplicatesAndPublishesOnlyAfterSuccess() async {
        let gate = HeldFavoriteFixture()
        let mutations = MutationGate()
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in
                await mutations.countCall()
                await gate.hold()
                await gate.providerReturned()
            })
        let item = album
        let task = Task {
            await actions.setFavorite(for: item, isFavorite: true)
            await gate.publicReturned()
        }
        let context = "pending favorite mutation"
        guard await gate.waitForEntry(context: context) else {
            await gate.cleanUp(task: task, actions: actions, context: context)
            return
        }
        XCTAssertTrue(actions.isPending(item))
        XCTAssertEqual(actions.favoriteState(for: item, initial: false), false)
        // This call must return without admitting another held provider. A
        // separate tail acknowledgement keeps a deduplication regression bounded.
        let duplicate = HeldFavoriteFixture()
        let duplicateTask = Task {
            await actions.setFavorite(for: item, isFavorite: false)
            await duplicate.publicReturned()
        }
        let duplicateContext = "deduplicated favorite request"
        guard await duplicate.waitForReturn(context: duplicateContext) else {
            duplicateTask.cancel()
            await gate.cleanUp(task: task, actions: actions, context: context)
            await duplicate.cleanUp(
                task: duplicateTask, actions: actions, context: duplicateContext)
            return
        }
        let calls = await mutations.calls
        XCTAssertEqual(calls, 1)
        await gate.release()
        guard await gate.waitForReturn(context: context) else {
            await gate.cleanUp(task: task, actions: actions, context: context)
            return
        }
        XCTAssertEqual(actions.favoriteState(for: item, initial: false), true)
        XCTAssertFalse(actions.isPending(item))
        XCTAssertEqual(actions.favoriteRevision, 1)
    }

    func testSourceInvalidationDiscardsLateFavoriteCompletion() async {
        let gate = HeldFavoriteFixture()
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in
                await gate.hold()
                await gate.providerReturned()
            })
        let item = album
        let task = Task {
            await actions.setFavorite(for: item, isFavorite: true)
            await gate.publicReturned()
        }
        let context = "source invalidation during favorite mutation"
        guard await gate.waitForEntry(context: context) else {
            await gate.cleanUp(task: task, actions: actions, context: context)
            return
        }
        actions.invalidate()
        await gate.release()
        guard await gate.waitForReturn(context: context) else {
            await gate.cleanUp(task: task, actions: actions, context: context)
            return
        }
        XCTAssertEqual(actions.favoriteState(for: item, initial: false), false)
        XCTAssertEqual(actions.favoriteRevision, 0)
        XCTAssertNil(actions.errorMessage(for: item))
        XCTAssertFalse(actions.isPending(item))
    }

    func testSourceInvalidationCancelsUnderlyingFavoriteOperation() async {
        let gate = HeldFavoriteFixture()
        let cancellation = CancellationGate(held: gate)
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in await cancellation.holdUntilCancelled() })
        let item = album
        let task = Task {
            await actions.setFavorite(for: item, isFavorite: true)
            await gate.publicReturned()
        }
        let context = "source invalidation cancels favorite provider"
        guard await gate.waitForEntry(context: context) else {
            await gate.cleanUp(task: task, actions: actions, context: context)
            return
        }
        XCTAssertTrue(actions.isPending(item))
        actions.invalidate()
        guard await cancellation.waitForCancellation(context: context) else {
            await gate.cleanUp(task: task, actions: actions, context: context)
            return
        }
        guard await gate.waitForReturn(context: context) else {
            await gate.cleanUp(task: task, actions: actions, context: context)
            return
        }
        XCTAssertFalse(actions.isPending(item))
        XCTAssertEqual(actions.favoriteState(for: item, initial: false), false)
        XCTAssertEqual(actions.favoriteRevision, 0)
        XCTAssertNil(actions.errorMessage(for: item))
    }

    func testCallerCancellationCancelsUnderlyingFavoriteOperation() async {
        let gate = HeldFavoriteFixture()
        let cancellation = CancellationGate(held: gate)
        let actions = FoundationLibraryActions(
            sourceScope: "source", read: { _ in nil }, write: { _, _ in },
            mutateFavorite: { _, _ in await cancellation.holdUntilCancelled() })
        let item = album
        let task = Task {
            await actions.setFavorite(for: item, isFavorite: true)
            await gate.publicReturned()
        }
        let context = "caller cancellation cancels favorite provider"
        guard await gate.waitForEntry(context: context) else {
            await gate.cleanUp(task: task, actions: actions, context: context)
            return
        }
        XCTAssertTrue(actions.isPending(item))
        task.cancel()
        guard await cancellation.waitForCancellation(context: context) else {
            await gate.cleanUp(task: task, actions: actions, context: context)
            return
        }
        guard await gate.waitForReturn(context: context) else {
            await gate.cleanUp(task: task, actions: actions, context: context)
            return
        }
        XCTAssertFalse(actions.isPending(item))
        XCTAssertEqual(actions.favoriteState(for: item, initial: false), false)
        XCTAssertEqual(actions.favoriteRevision, 0)
        XCTAssertNil(actions.errorMessage(for: item))
    }

    /// Used only by the bounded held favorite/detail and browse fixtures.
    private actor HeldFavoriteFixture {
        private let entered = XCTestExpectation(description: "favorite provider held")
        private var held: [CheckedContinuation<Void, Never>] = []
        private var released = false
        private var announced = false
        private var entries = 0
        private var returns = 0
        private var didPublicReturn = false
        var isHeld: Bool { !held.isEmpty }
        private var isRetired: Bool {
            didPublicReturn && entries == returns && held.isEmpty
        }

        func hold(announce: Bool = true) async {
            entries += 1
            guard !released else { return }
            await withCheckedContinuation { continuation in
                held.append(continuation)
                if announce, !announced {
                    announced = true
                    entered.fulfill()
                }
            }
        }

        func providerReturned() { returns += 1 }
        func publicReturned() { didPublicReturn = true }

        func release() {
            released = true
            let pending = held
            held.removeAll()
            for continuation in pending { continuation.resume() }
        }

        func waitForEntry(context: String) async -> Bool {
            let result = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
            guard result == .completed, !Task.isCancelled else {
                XCTFail("Timed out or cancelled waiting for \(context) entry")
                return false
            }
            return true
        }

        func waitForReturn(context: String, stopOnCancellation: Bool = true) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !isRetired {
                if stopOnCancellation, Task.isCancelled {
                    XCTFail("Cancelled waiting for \(context) completion")
                    return false
                }
                guard ContinuousClock.now < deadline else {
                    XCTFail("Timed out waiting for \(context) completion")
                    return false
                }
                await Task.yield()
            }
            if stopOnCancellation, Task.isCancelled {
                XCTFail("Cancelled waiting for \(context) completion")
                return false
            }
            return true
        }

        func cleanUp(
            task: Task<Void, Never>, actions: FoundationLibraryActions, context: String
        ) async {
            await actions.invalidate()
            task.cancel()
            release()
            _ = await waitForReturn(context: "cleanup \(context)", stopOnCancellation: false)
            XCTAssertTrue(didPublicReturn, "Cleanup must observe the captured public task return")
            XCTAssertEqual(returns, entries, "Cleanup must observe every admitted provider return")
            XCTAssertTrue(held.isEmpty, "Cleanup must release every held provider")
        }
    }

    /// Normal release and its acknowledgement come only from the actual provider
    /// task's cancellation handler. Failed-test cleanup may separately force the
    /// held fixture to release; that path never satisfies cancellation acceptance.
    private actor CancellationGate {
        private let held: HeldFavoriteFixture
        private let cancelled = XCTestExpectation(description: "favorite provider cancelled")
        private var didCancel = false

        init(held: HeldFavoriteFixture) { self.held = held }

        func holdUntilCancelled() async {
            await withTaskCancellationHandler {
                await held.hold()
                await held.providerReturned()
            } onCancel: {
                Task { await self.observeCancellation() }
            }
        }

        func waitForCancellation(context: String) async -> Bool {
            let result = await XCTWaiter.fulfillment(of: [cancelled], timeout: 5)
            guard result == .completed, !Task.isCancelled else {
                XCTFail("Timed out or cancelled waiting for \(context) cancellation")
                return false
            }
            return true
        }

        private func observeCancellation() async {
            guard !didCancel else { return }
            didCancel = true
            await held.release()
            cancelled.fulfill()
        }
    }

    private enum Failure: Error { case synthetic }

    /// Also used by the unchanged immediate-failure and explicit-retry tests.
    private actor MutationGate {
        private(set) var calls = 0
        func countCall() { calls += 1 }
    }
}

private func selfContainedResponse(_ request: URLRequest, items: String) -> (Data, HTTPURLResponse)
{
    let count = items.isEmpty ? 0 : 1
    return (
        Data("{\"Items\":[\(items)],\"StartIndex\":0,\"TotalRecordCount\":\(count)}".utf8),
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    )
}

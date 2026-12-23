import AVFoundation
import Combine
import XCTest

@testable import VelacantoFoundation

@MainActor
final class FoundationHandoffPlayerTests: XCTestCase {
    func testPausedContinuationPreservesFullQueueModesAndPositionWithoutResolving() async throws {
        let probe = HandoffPlaybackProbe()
        let resolver = HandoffResourceProbe()
        let player = makePlayer(probe, resolver: resolver)
        defer { player.stop() }
        let value = snapshot()
        XCTAssertTrue(player.continueSession(value, position: 3, wasPlaying: false))
        XCTAssertEqual(player.persistedQueue.map(\.id), value.entries.map(\.id))
        XCTAssertEqual(player.selectedEntryID, value.selectedEntryID)
        XCTAssertTrue(player.shuffleEnabled)
        XCTAssertEqual(player.repeatMode, .all)
        XCTAssertEqual(player.elapsed, 3)
        XCTAssertEqual(player.state, .paused)
        XCTAssertNil(player.nativePlayer.currentItem)
        XCTAssertNil(player.selectionTask)
        let calls = await resolver.calls
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(probe.starts, 0)
        XCTAssertEqual(probe.activations, 0)
    }

    func testPausedHandoffCommitsDeferredTimeWithItsFirstQueueRevision() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        let store = FoundationPlaybackSessionStore(scope: "synthetic", root: root)
        let owner = FoundationPlaybackSessionPersistence(store: store)
        let probe = HandoffPlaybackProbe()
        let resolver = HandoffResourceProbe()
        let player = makePlayer(probe, resolver: resolver)
        let value = snapshot()
        // Mirror the app's synchronous admission. No pause, seek or lifecycle flush
        // should be necessary to correct the first queue revision.
        let subscription = Publishers.Merge(
            player.sessionChanged.map { true }, player.sessionCheckpointRequested.map { false }
        ).sink { changed in
            if changed || owner.needsSnapshot(for: player.selectedEntryID) {
                owner.submitSnapshot(
                    FoundationPlaybackSnapshot(player: player),
                    position: player.savedPlaybackPosition)
            } else if let id = player.selectedEntryID, let time = player.savedPlaybackPosition {
                owner.submitCheckpoint(occurrence: id, position: time)
            }
        }
        defer {
            subscription.cancel()
            player.stop()
        }
        XCTAssertTrue(player.continueSession(value, position: 3.25, wasPlaying: false))
        XCTAssertEqual(player.savedPlaybackPosition, 3.25)
        XCTAssertEqual(owner.admittedSequence, 1, "Exactly one queue write, no repair checkpoint")
        XCTAssertEqual(owner.latestRestoration?.snapshot.selectedEntryID, value.selectedEntryID)
        XCTAssertEqual(owner.latestRestoration?.position, 3.25, "Time at synchronous admission")
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertNil(player.nativePlayer.currentItem)
        XCTAssertNil(player.selectionTask)
        XCTAssertEqual(probe.activations, 0)
        XCTAssertEqual(probe.starts, 0)

        // Drain only what was already submitted. This does not request another checkpoint.
        let drain = owner.retireAndDrain()
        let finished = XCTestExpectation(description: "Paused Handoff queue write settled")
        let observer = Task {
            let result = await drain.value
            finished.fulfill()
            return result
        }
        try await assertCompleted([finished], timeout: 5)
        let outcome = await observer.value
        defer { try? FileManager.default.removeItem(at: root) }
        guard outcome == .saved else {
            XCTFail("Protected queue write failed independently of admission: \(outcome)")
            return
        }
        let record = try XCTUnwrap(store.loadRecord())
        XCTAssertEqual(record.position, 3.25, "Position read back from committed queue")
        XCTAssertEqual(record.snapshot.selectedEntryID, value.selectedEntryID)
        XCTAssertEqual(record.snapshot.entries.map(\.id), value.entries.map(\.id))
        XCTAssertTrue(record.snapshot.shuffleEnabled)
        XCTAssertEqual(record.snapshot.repeatMode, .all)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.checkpointFile.path))
        let calls = await resolver.calls
        XCTAssertEqual(calls, 0)
    }

    func testExplicitPlayResolvesOnceAndCannotStartBeforeInitialSeekCompletes() async throws {
        let probe = HandoffPlaybackProbe()
        let resolver = HandoffResourceProbe()
        let player = makePlayer(probe, resolver: resolver)
        defer { player.stop() }
        let value = snapshot()
        XCTAssertTrue(player.continueSession(value, position: 2, wasPlaying: false))
        player.seek(to: 5, entryID: value.selectedEntryID!)
        XCTAssertEqual(player.elapsed, 5)
        player.play()
        try await initialSeek(probe)
        XCTAssertEqual(try request(probe).0.seconds, 5, accuracy: 0.001)
        XCTAssertEqual(probe.starts, 0)
        XCTAssertEqual(probe.activations, 0)
        player.play()
        XCTAssertEqual(probe.requests.count, 1)
        try request(probe).1(true)
        try await started(probe)
        let calls = await resolver.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(probe.starts, 1)
        XCTAssertEqual(player.selectedEntryID, value.selectedEntryID)
    }

    func testPauseDuringInitialSeekDoesNotStartButLaterPlayUsesItsCompletedPosition() async throws {
        let probe = HandoffPlaybackProbe()
        let resolver = HandoffResourceProbe()
        let player = makePlayer(probe, resolver: resolver)
        defer { player.stop() }
        XCTAssertTrue(player.continueSession(snapshot(), position: 3, wasPlaying: true))
        try await initialSeek(probe)
        player.pause()
        try request(probe).1(true)
        let noStart = probe.noStartWindow()
        try await assertCompleted([noStart], timeout: 0.2)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertEqual(player.state, .paused)
        probe.forbiddenStart = nil
        player.play()
        try await started(probe)
        XCTAssertEqual(probe.requests.count, 1)
        let calls = await resolver.calls
        XCTAssertEqual(calls, 1)
    }

    func testFailedInitialSeekCannotStartAndExplicitRetryDoesNotRestoreStalePosition() async throws
    {
        let probe = HandoffPlaybackProbe()
        let resolver = HandoffResourceProbe()
        let player = makePlayer(probe, resolver: resolver)
        defer { player.stop() }
        XCTAssertTrue(player.continueSession(snapshot(), position: 3, wasPlaying: true))
        try await initialSeek(probe)
        let failed = expectation(description: "Initial seek fails")
        let observation = player.$state.filter { $0 == .failed }.first().sink { _ in
            failed.fulfill()
        }
        try request(probe).1(false)
        try await assertCompleted([failed], timeout: 5)
        observation.cancel()
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertEqual(probe.starts, 0)
        XCTAssertEqual(probe.activations, 0)
        XCTAssertEqual(
            player.errorMessage, FoundationHandoffError.positionUnavailable.errorDescription)
        player.play()
        try await started(probe)
        let calls = await resolver.calls
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(probe.requests.count, 1)
    }

    func testReplacementSelectionRejectsLateSeekCompletion() async throws {
        let probe = HandoffPlaybackProbe()
        let resolver = HandoffResourceProbe()
        let player = makePlayer(probe, resolver: resolver)
        defer { player.stop() }
        let value = snapshot()
        XCTAssertTrue(player.continueSession(value, position: 3, wasPlaying: true))
        try await initialSeek(probe)
        let other = try XCTUnwrap(player.queue.first { $0.id != value.selectedEntryID })
        player.select(other.id)
        try await started(probe)
        let installed = player.nativePlayer.currentItem
        let noStart = probe.noStartWindow()
        try request(probe).1(true)
        try await assertCompleted([noStart], timeout: 0.2)
        XCTAssertEqual(player.selectedEntryID, other.id)
        XCTAssertTrue(player.nativePlayer.currentItem === installed)
        XCTAssertEqual(probe.starts, 1)
    }

    func testStopRejectsLateSeekAndCannotAcknowledgeNativeStart() async throws {
        let probe = HandoffPlaybackProbe()
        let resolver = HandoffResourceProbe()
        let player = makePlayer(probe, resolver: resolver)
        defer { player.stop() }
        let value = snapshot()
        XCTAssertTrue(player.continueSession(value, position: 3, wasPlaying: true))
        let generation = player.continuationGeneration
        try await initialSeek(probe)
        player.stop()
        let noStart = probe.noStartWindow()
        try request(probe).1(true)
        try await assertCompleted([noStart], timeout: 0.2)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertNil(player.nativePlayer.currentItem)
        XCTAssertFalse(
            player.isNativeContinuationPlaying(
                generation: generation, occurrence: value.selectedEntryID!))
    }

    func testExplicitNewSeekSupersedesAnEarlierInitialPosition() async throws {
        let probe = HandoffPlaybackProbe()
        let resolver = HandoffResourceProbe()
        let player = makePlayer(probe, resolver: resolver)
        defer { player.stop() }
        let value = snapshot()
        XCTAssertTrue(player.continueSession(value, position: 2, wasPlaying: true))
        try await initialSeek(probe)
        probe.seek = expectation(description: "New explicit position")
        player.seek(to: 5, entryID: value.selectedEntryID!)
        try await assertCompleted([probe.seek], timeout: 5)
        XCTAssertEqual(probe.requests.count, 2)
        XCTAssertEqual(try request(probe, index: 1).0.seconds, 5, accuracy: 0.001)
        let noStart = probe.noStartWindow()
        try request(probe).1(true)
        try await assertCompleted([noStart], timeout: 0.2)
        probe.forbiddenStart = nil
        try request(probe, index: 1).1(true)
        try await started(probe)
        XCTAssertEqual(probe.starts, 1)
    }

    func testNativeContinuationStartsAfterTheRequestedPositionOnExistingPlayer() async throws {
        let resolver = HandoffResourceProbe()
        let player = FoundationPlayer(
            resolve: { try await resolver.resolve($0) }, activateSession: {}, deactivateSession: {})
        player.nativePlayer.volume = 0
        defer { player.stop() }
        let value = snapshot()
        let native = player.nativePlayer
        let playing = expectation(description: "Native continued playback")
        let observation = player.$state.filter { $0 == .playing }.first().sink { _ in
            playing.fulfill()
        }
        XCTAssertTrue(player.continueSession(value, position: 3, wasPlaying: true))
        let generation = player.continuationGeneration
        try await assertCompleted([playing], timeout: 8)
        observation.cancel()
        XCTAssertTrue(player.nativePlayer === native)
        XCTAssertGreaterThanOrEqual(player.nativePlayer.currentTime().seconds, 2.9)
        XCTAssertTrue(
            player.isNativeContinuationPlaying(
                generation: generation, occurrence: value.selectedEntryID!))
        XCTAssertFalse(
            player.isNativeContinuationPlaying(
                generation: generation &- 1, occurrence: value.selectedEntryID!))
    }

    func testInvalidContinuationLeavesExistingQueueAndModesUntouched() async throws {
        let probe = HandoffPlaybackProbe()
        let resolver = HandoffResourceProbe()
        let player = makePlayer(probe, resolver: resolver)
        defer { player.stop() }
        let original = snapshot()
        player.restoreSession(original)
        let invalid = FoundationPlaybackSnapshot(
            entries: original.entries.map(\.entry), selectedEntryID: UUID(),
            shuffleEnabled: false, repeatMode: .off)
        XCTAssertFalse(player.continueSession(invalid, position: 4, wasPlaying: true))
        XCTAssertEqual(player.persistedQueue.map(\.id), original.entries.map(\.id))
        XCTAssertEqual(player.selectedEntryID, original.selectedEntryID)
        XCTAssertTrue(player.shuffleEnabled)
        XCTAssertEqual(player.repeatMode, .all)
        let calls = await resolver.calls
        XCTAssertEqual(calls, 0)
    }

    func testReadinessProviderRunsOnceAfterNativeItemReadyAndBeforeSeekOrActivation() async throws {
        let probe = HandoffPlaybackProbe()
        let gate = FinalPositionGate()
        let resolver = HandoffResourceProbe()
        let player = makePlayer(probe, resolver: resolver)
        defer {
            gate.complete(5)
            player.stop()
        }
        XCTAssertTrue(
            player.continueSession(
                snapshot(), position: 1, wasPlaying: true,
                finalPosition: { try await gate.position() }))
        try await assertCompleted([gate.entered], timeout: 5)
        XCTAssertEqual(player.nativePlayer.currentItem?.status, .readyToPlay)
        XCTAssertEqual(gate.calls, 1)
        XCTAssertTrue(probe.requests.isEmpty)
        XCTAssertEqual(probe.activations, 0)
        XCTAssertEqual(probe.starts, 0)
        gate.complete(5)
        try await initialSeek(probe)
        XCTAssertEqual(try request(probe).0.seconds, 5, accuracy: 0.001)
        XCTAssertEqual(probe.requests.count, 1)
        try request(probe).1(true)
        try await started(probe)
        XCTAssertEqual(probe.starts, 1)
    }

    func testPausedContinuationNeverRequestsReadinessClockOrAudio() async throws {
        let probe = HandoffPlaybackProbe()
        let gate = FinalPositionGate()
        let resolver = HandoffResourceProbe()
        let player = makePlayer(probe, resolver: resolver)
        defer { player.stop() }
        XCTAssertTrue(
            player.continueSession(
                snapshot(), position: 3, wasPlaying: false,
                finalPosition: { try await gate.position() }))
        XCTAssertEqual(gate.calls, 0)
        XCTAssertEqual(player.elapsed, 3)
        XCTAssertNil(player.nativePlayer.currentItem)
        XCTAssertTrue(probe.requests.isEmpty)
        let calls = await resolver.calls
        XCTAssertEqual(calls, 0)
    }

    func testReplacementSelectionRejectsLateReadinessClockWithoutOldSeek() async throws {
        let probe = HandoffPlaybackProbe()
        let gate = FinalPositionGate()
        let resolver = HandoffResourceProbe()
        let player = makePlayer(probe, resolver: resolver)
        defer {
            gate.complete(5)
            player.stop()
        }
        let value = snapshot()
        XCTAssertTrue(
            player.continueSession(
                value, position: 1, wasPlaying: true,
                finalPosition: { try await gate.position() }))
        try await assertCompleted([gate.entered], timeout: 5)
        let other = try XCTUnwrap(player.queue.first { $0.id != value.selectedEntryID })
        player.select(other.id)
        try await started(probe)
        let noSeek = expectation(description: "no late old readiness seek")
        noSeek.isInverted = true
        probe.forbiddenSeek = noSeek
        gate.complete(5)
        try await assertCompleted([noSeek], timeout: 0.2)
        XCTAssertTrue(probe.requests.isEmpty)
        XCTAssertEqual(player.selectedEntryID, other.id)
        XCTAssertEqual(probe.starts, 1)
    }

    func testPauseDuringReadinessClockCannotLateSeekAndExplicitPlayUsesNewIntent() async throws {
        let probe = HandoffPlaybackProbe()
        let gate = FinalPositionGate()
        let resolver = HandoffResourceProbe()
        let player = makePlayer(probe, resolver: resolver)
        defer {
            gate.complete(5)
            player.stop()
        }
        XCTAssertTrue(
            player.continueSession(
                snapshot(), position: 1, wasPlaying: true,
                finalPosition: { try await gate.position() }))
        try await assertCompleted([gate.entered], timeout: 5)
        player.pause()
        let noSeek = expectation(description: "paused clock cannot seek")
        noSeek.isInverted = true
        probe.forbiddenSeek = noSeek
        gate.complete(5)
        try await assertCompleted([noSeek], timeout: 0.2)
        XCTAssertTrue(probe.requests.isEmpty)
        XCTAssertEqual(probe.starts, 0)
        XCTAssertFalse(player.wantsPlayback)
        player.play()
        try await started(probe)
        XCTAssertEqual(probe.starts, 1)
        XCTAssertTrue(probe.requests.isEmpty)
    }

    private func cancelledReadyReceiver(
        _ probe: HandoffPlaybackProbe, _ resolver: HandoffResourceProbe,
        snapshot: FoundationPlaybackSnapshot
    ) async throws -> FoundationPlayer {
        let player = makePlayer(probe, resolver: resolver)
        let gate = FinalPositionGate()
        defer { gate.complete(5) }
        XCTAssertTrue(
            player.continueSession(
                snapshot, position: 1, wasPlaying: true,
                finalPosition: { try await gate.position() }))
        try await assertCompleted([gate.entered], timeout: 5)
        let item = try XCTUnwrap(player.nativePlayer.currentItem)
        XCTAssertEqual(item.status, .readyToPlay)
        player.pause()
        XCTAssertTrue(player.nativePlayer.currentItem === item)
        XCTAssertEqual(player.state, .paused)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertNil(player.selectionTask)
        return player
    }

    func testRetainedCheckpointLandedUserSeekSurvivesPauseAndDiskReload() async throws {
        let probe = HandoffPlaybackProbe()
        let resolver = HandoffResourceProbe()
        let value = snapshot()
        let player = try await cancelledReadyReceiver(probe, resolver, snapshot: value)
        defer { player.stop() }
        let id = try XCTUnwrap(player.selectedEntryID)
        let item = try XCTUnwrap(player.nativePlayer.currentItem)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FoundationPlaybackSessionStore(scope: "synthetic", root: root)
        let owner = FoundationPlaybackSessionPersistence(store: store)
        owner.submitSnapshot(FoundationPlaybackSnapshot(player: player), position: 0)
        var positions: [Double] = []
        let subscription = player.sessionCheckpointRequested.sink {
            if let position = player.savedPlaybackPosition {
                positions.append(position)
                owner.submitCheckpoint(occurrence: id, position: position)
            }
        }
        defer { subscription.cancel() }
        let landed = expectation(description: "Explicit paused scrub landed")
        let observer = player.playbackPositionChanged.first().sink { landed.fulfill() }
        defer { observer.cancel() }
        player.seek(to: 2, entryID: id)
        try await assertCompleted([landed], timeout: 5)
        XCTAssertNil(player.pendingSeekPosition)
        XCTAssertTrue(player.nativePlayer.currentItem === item)
        XCTAssertEqual(player.nativePlayer.currentTime().seconds, 2, accuracy: 0.05)
        XCTAssertEqual(try XCTUnwrap(player.savedPlaybackPosition), 2, accuracy: 0.05)
        player.pause()
        XCTAssertEqual(positions.count, 3)
        for position in positions { XCTAssertEqual(position, 2, accuracy: 0.05) }
        let result = await owner.retireAndDrain().value
        XCTAssertEqual(result, .saved)
        let record = try XCTUnwrap(store.loadRecord())
        XCTAssertEqual(record.snapshot.selectedEntryID, id)
        XCTAssertEqual(try XCTUnwrap(record.position), 2, accuracy: 0.05)
        let next = makePlayer(probe, resolver: resolver)
        defer { next.stop() }
        XCTAssertTrue(next.restoreSavedSession(record.snapshot, position: record.position))
        XCTAssertEqual(try XCTUnwrap(next.savedPlaybackPosition), 2, accuracy: 0.05)
        XCTAssertNil(next.nativePlayer.currentItem)
        XCTAssertTrue(probe.requests.isEmpty)
        XCTAssertEqual(probe.activations, 0)
        XCTAssertEqual(probe.starts, 0)
        let count = await resolver.calls
        XCTAssertEqual(count, 1)
    }

    func testRetainedCheckpointRejectsForeignReplacementAndStop() async throws {
        let probe = HandoffPlaybackProbe()
        let resolver = HandoffResourceProbe()
        let player = try await cancelledReadyReceiver(probe, resolver, snapshot: snapshot())
        defer { player.stop() }
        let original = try XCTUnwrap(player.nativePlayer.currentItem)
        let other = AVPlayerItem(asset: AVMutableComposition())
        player.nativePlayer.replaceCurrentItem(with: other)
        XCTAssertTrue(player.nativePlayer.currentItem === other)
        XCTAssertFalse(original === other)
        XCTAssertNil(player.savedPlaybackPosition)
        player.stop()
        XCTAssertNil(player.nativePlayer.currentItem)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertEqual(probe.starts, 0)
    }

    func testRetainedCheckpointSameUUIDRestoreSupersedesCancelledGeneration() async throws {
        let probe = HandoffPlaybackProbe()
        let resolver = HandoffResourceProbe()
        let value = snapshot()
        let player = try await cancelledReadyReceiver(probe, resolver, snapshot: value)
        defer { player.stop() }
        let stale = player.continuationGeneration
        let old = try XCTUnwrap(player.nativePlayer.currentItem)
        XCTAssertTrue(player.continueSession(value, position: 3.25, wasPlaying: false))
        player.cancelPendingContinuation(generation: stale)
        player.didReachEnd(old)
        XCTAssertEqual(player.selectedEntryID, value.selectedEntryID)
        XCTAssertNil(player.nativePlayer.currentItem)
        XCTAssertNil(player.selectionTask)
        XCTAssertEqual(player.savedPlaybackPosition, 3.25)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertEqual(probe.starts, 0)
    }

    func testRetainedCheckpointExplicitPlayReadsAdvancingClockAfterCancellation() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        try FoundationPlayerTests.silentWAV().write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }
        let gate = FinalPositionGate()
        let player = FoundationPlayer(
            resolve: { _ in file }, activateSession: {}, deactivateSession: {})
        defer {
            gate.complete(5)
            player.stop()
        }
        XCTAssertTrue(
            player.continueSession(
                snapshot(), position: 1, wasPlaying: true,
                finalPosition: { try await gate.position() }))
        try await assertCompleted([gate.entered], timeout: 5)
        let item = try XCTUnwrap(player.nativePlayer.currentItem)
        player.cancelPendingContinuation(generation: player.continuationGeneration)
        gate.complete(5)
        let advanced = expectation(description: "Retained silent fixture advanced")
        let observation = player.$elapsed.filter { $0 > 0.5 }.first().sink { _ in
            advanced.fulfill()
        }
        defer { observation.cancel() }
        player.play()
        try await assertCompleted([advanced], timeout: 5)
        player.pause()
        XCTAssertTrue(player.nativePlayer.currentItem === item)
        let native = player.nativePlayer.currentTime().seconds
        XCTAssertGreaterThan(native, 0.5)
        XCTAssertEqual(try XCTUnwrap(player.savedPlaybackPosition), native, accuracy: 0.05)
    }

    private func request(_ probe: HandoffPlaybackProbe, index: Int = 0) throws
        -> (CMTime, @Sendable (Bool) -> Void)
    {
        try XCTUnwrap(probe.requests.indices.contains(index) ? probe.requests[index] : nil)
    }

    private struct ExpectationFailure: Error, CustomStringConvertible {
        let description: String
    }

    private func assertCompleted(
        _ expectations: [XCTestExpectation], timeout: TimeInterval
    ) async throws {
        let result = await XCTWaiter.fulfillment(of: expectations, timeout: timeout)
        guard result == .completed else {
            throw ExpectationFailure(
                description: "Expected test event did not complete within \(timeout) seconds")
        }
    }

    private func snapshot() -> FoundationPlaybackSnapshot {
        let item = FoundationTestTones.items[0]
        let entries = [FoundationQueueEntry(item: item), FoundationQueueEntry(item: item)]
        return .init(
            entries: entries, selectedEntryID: entries[1].id, shuffleEnabled: true, repeatMode: .all
        )
    }

    private func makePlayer(_ probe: HandoffPlaybackProbe, resolver: HandoffResourceProbe)
        -> FoundationPlayer
    {
        FoundationPlayer(
            resolve: { try await resolver.resolve($0) },
            activateSession: { probe.activations += 1 },
            deactivateSession: {}, startPlayback: { _ in probe.started() },
            seekForContinuation: { _, time, completion in
                probe.requested(time, completion: completion)
            })
    }

    private func initialSeek(_ probe: HandoffPlaybackProbe) async throws {
        try await assertCompleted([probe.seek], timeout: 5)
    }

    private func started(_ probe: HandoffPlaybackProbe) async throws {
        try await assertCompleted([probe.start], timeout: 5)
    }
}

@MainActor
private final class HandoffPlaybackProbe {
    var requests: [(CMTime, @Sendable (Bool) -> Void)] = []
    var starts = 0
    var activations = 0
    var seek = XCTestExpectation(description: "Native initial seek")
    let start = XCTestExpectation(description: "Native playback requested")
    var forbiddenStart: XCTestExpectation?
    var forbiddenSeek: XCTestExpectation?

    func requested(_ time: CMTime, completion: @escaping @Sendable (Bool) -> Void) {
        requests.append((time, completion))
        seek.fulfill()
        forbiddenSeek?.fulfill()
    }

    func started() {
        starts += 1
        start.fulfill()
        forbiddenStart?.fulfill()
    }

    func noStartWindow() -> XCTestExpectation {
        let value = XCTestExpectation(description: "No obsolete native start")
        value.isInverted = true
        forbiddenStart = value
        return value
    }
}

private actor HandoffResourceProbe {
    private(set) var calls = 0
    func resolve(_ item: FoundationItem) throws -> URL {
        calls += 1
        guard let url = try FoundationTestTones.resolve(item) else {
            throw URLError(.unsupportedURL)
        }
        return url
    }
}

@MainActor
private final class FinalPositionGate {
    let entered = XCTestExpectation(description: "native readiness clock requested")
    var calls = 0
    private var continuations: [CheckedContinuation<Double, Error>] = []
    private var completedPosition: Double?
    func position() async throws -> Double {
        calls += 1
        if calls == 1 {
            entered.fulfill()
        } else {
            XCTFail("Final-position fixture entered more than once")
        }
        if let completedPosition { return completedPosition }
        return try await withCheckedThrowingContinuation { continuations.append($0) }
    }
    func complete(_ seconds: Double) {
        completedPosition = seconds
        let pending = continuations
        continuations.removeAll()
        for continuation in pending { continuation.resume(returning: seconds) }
    }
}

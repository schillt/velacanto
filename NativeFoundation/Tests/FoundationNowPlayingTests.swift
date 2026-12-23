import AVFoundation
import Combine
import NowPlaying
import XCTest

@testable import VelacantoFoundation

@MainActor
final class FoundationNowPlayingTests: XCTestCase {
    private let track = FoundationItem(
        id: "synthetic", title: "Test title", subtitle: "Test artist", kind: .track, duration: 8)

    func testNativeTransportPausedSkipsPreserveIntentAcrossDuplicateOccurrencesAndModes()
        async throws
    {
        let entries = (0..<3).map { _ in FoundationQueueEntry(item: track) }
        for shuffled in [false, true] {
            for repeatMode in FoundationPlayer.RepeatMode.allCases {
                for forward in [false, true] {
                    let source = NowPlayingSourceProbe()
                    var activations = 0
                    var starts = 0
                    let player = FoundationPlayer(
                        resolve: { _ in await source.resolve() },
                        makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
                        activateSession: { activations += 1 }, deactivateSession: {},
                        startPlayback: { _ in starts += 1 })
                    let snapshot = FoundationPlaybackSnapshot(
                        entries: entries, selectedEntryID: entries[1].id,
                        shuffleEnabled: shuffled, repeatMode: repeatMode)
                    XCTAssertTrue(player.restoreSavedSession(snapshot, position: 0))
                    let bridge = FoundationNowPlaying(player: player)
                    defer {
                        bridge.invalidate()
                        player.stop()
                    }
                    let old = try XCTUnwrap(bridge.entryID)
                    try bridge.perform(forward ? .next : .previous, entryID: old)
                    let expected = entries[forward ? 2 : 0].id
                    XCTAssertEqual(player.selectedEntryID, expected)
                    XCTAssertFalse(
                        player.wantsPlayback, "A paused native skip is not a Play command")
                    XCTAssertThrowsError(try bridge.perform(.next, entryID: old))
                    guard await finishTransportTasks(player, bridge: bridge) else { return }
                    XCTAssertFalse(player.wantsPlayback)
                    XCTAssertEqual(player.state, .paused)
                    XCTAssertEqual(activations, 0)
                    XCTAssertEqual(starts, 0)
                    XCTAssertEqual(bridge.entryID, expected)
                    XCTAssertTrue(bridge.availability.play)
                    XCTAssertFalse(bridge.availability.pause)
                    XCTAssertEqual(player.persistedQueue.map(\.id), entries.map(\.id))
                    XCTAssertEqual(player.shuffleEnabled, shuffled)
                    XCTAssertEqual(player.repeatMode, repeatMode)
                }
            }
        }
    }

    func testNativeRepeatedPreviousDuringHeldRestartUsesDuplicateHistory() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        try FoundationPlayerTests.silentWAV(seconds: 12).write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }
        for playing in [false, true] {
            let entries = [FoundationQueueEntry(item: track), FoundationQueueEntry(item: track)]
            let current = entries[1].id
            let seeks = UserSeekProbe()
            let player = FoundationPlayer(
                resolve: { _ in file }, activateSession: {}, deactivateSession: {},
                seekForUser: { seeks.calls.append(($0, $1, $2)) })
            let bridge = FoundationNowPlaying(player: player)
            defer {
                bridge.invalidate()
                player.stop()
            }
            let mode: FoundationPlayer.RepeatMode = playing ? .one : .all
            XCTAssertTrue(
                player.restoreSavedSession(
                    FoundationPlaybackSnapshot(
                        entries: entries, selectedEntryID: current, shuffleEnabled: true,
                        repeatMode: mode), position: 4))
            try bridge.perform(.play, entryID: current)
            await waitForPlayback(player)
            if !playing { try bridge.perform(.pause, entryID: current) }
            XCTAssertGreaterThan(player.nativePlayer.currentTime().seconds, 3)
            try bridge.perform(.previous, entryID: current)
            XCTAssertEqual(player.selectedEntryID, current)
            XCTAssertEqual(player.pendingSeekPosition, 0)
            XCTAssertEqual(try XCTUnwrap(seeks.calls.first).1.seconds, 0)
            try bridge.perform(.previous, entryID: current)
            XCTAssertEqual(player.selectedEntryID, entries[0].id)
            XCTAssertEqual(seeks.calls.count, 1)
            XCTAssertNil(player.pendingSeekPosition)
            XCTAssertThrowsError(try bridge.perform(.next, entryID: current))
            seeks.complete(0, finished: true)
            guard await finishTransportTasks(player, bridge: bridge) else { return }
            XCTAssertEqual(bridge.entryID, entries[0].id)
            XCTAssertEqual(player.wantsPlayback, playing)
            XCTAssertEqual(player.repeatMode, mode)
            XCTAssertTrue(player.shuffleEnabled)
            XCTAssertEqual(player.persistedQueue.map(\.id), entries.map(\.id))
        }
    }

    func testNativePreviousHonorsPendingScrubAndFirstOccurrenceBoundary() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        try FoundationPlayerTests.silentWAV().write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }
        for index in [0, 1] {
            let entries = [FoundationQueueEntry(item: track), FoundationQueueEntry(item: track)]
            let current = entries[index].id
            let seeks = UserSeekProbe()
            let player = FoundationPlayer(
                resolve: { _ in file }, activateSession: {}, deactivateSession: {},
                seekForUser: { seeks.calls.append(($0, $1, $2)) })
            let bridge = FoundationNowPlaying(player: player)
            defer {
                bridge.invalidate()
                player.stop()
            }
            XCTAssertTrue(
                player.restoreSavedSession(
                    FoundationPlaybackSnapshot(
                        entries: entries, selectedEntryID: current, shuffleEnabled: false,
                        repeatMode: .off), position: 0))
            player.play()
            await waitForPlayback(player)
            player.pause()
            XCTAssertLessThan(player.nativePlayer.currentTime().seconds, 3)
            try bridge.perform(.seek(4), entryID: current)
            try bridge.perform(.previous, entryID: current)
            XCTAssertEqual(player.selectedEntryID, current)
            XCTAssertEqual(seeks.calls.map { $0.1.seconds }, [4, 0])
            guard seeks.calls.count == 2 else { continue }
            seeks.complete(0, finished: false)
            await bridge.updateTask?.value
            XCTAssertEqual(player.pendingSeekPosition, 0)
            XCTAssertEqual(bridge.availability.previous, index > 0)
            if index == 0 {
                XCTAssertThrowsError(try bridge.perform(.previous, entryID: current))
            } else {
                try bridge.perform(.previous, entryID: current)
                XCTAssertEqual(player.selectedEntryID, entries[0].id)
            }
            seeks.complete(1, finished: false)
            XCTAssertFalse(player.wantsPlayback)
        }
    }

    func testNativePreviousInstalledContinuationUsesClampedTarget() async throws {
        for seconds: UInt32 in [2, 6] {
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
            try FoundationPlayerTests.silentWAV(seconds: seconds).write(to: file, options: .atomic)
            defer { try? FileManager.default.removeItem(at: file) }
            for saved in [false, true] {
                let entries = [
                    FoundationQueueEntry(item: track), FoundationQueueEntry(item: track),
                ]
                let current = entries[1].id
                let snapshot = FoundationPlaybackSnapshot(
                    entries: entries, selectedEntryID: current, shuffleEnabled: true,
                    repeatMode: .all)
                let issued = expectation(description: "Initial continuation seek issued")
                let seeks = UserSeekProbe()
                let player = FoundationPlayer(
                    resolve: { _ in file },
                    activateSession: { XCTFail("Unwanted activation") }, deactivateSession: {},
                    startPlayback: { _ in XCTFail("Unexpected autoplay") },
                    seekForContinuation: { native, time, completion in
                        seeks.calls.append((native, time, completion))
                        if seeks.calls.count == 1 { issued.fulfill() }
                    })
                let bridge = FoundationNowPlaying(player: player)
                defer {
                    bridge.invalidate()
                    player.stop()
                }
                if saved {
                    XCTAssertTrue(player.restoreSavedSession(snapshot, position: 7))
                } else {
                    XCTAssertTrue(player.continueSession(snapshot, position: 7, wasPlaying: false))
                }
                try bridge.perform(.play, entryID: current)
                let result = await XCTWaiter.fulfillment(of: [issued], timeout: 5)
                guard result == .completed else { return XCTFail("Initial seek never issued") }
                try bridge.perform(.pause, entryID: current)
                let target = Double(seconds) - (saved ? 0.5 : 0)
                XCTAssertEqual(seeks.calls[0].1.seconds, target, accuracy: 0.01)
                XCTAssertEqual(
                    try XCTUnwrap(player.continuationPresentationPosition), target,
                    accuracy: 0.01)
                XCTAssertEqual(player.nativePlayer.currentTime().seconds, 0, accuracy: 0.01)
                try bridge.perform(.previous, entryID: current)
                if target > 3 {
                    XCTAssertEqual(player.selectedEntryID, current)
                    XCTAssertEqual(seeks.calls.map { $0.1.seconds }, [target, 0])
                    guard player.selectedEntryID == current else { continue }
                    try bridge.perform(.previous, entryID: current)
                }
                XCTAssertEqual(player.selectedEntryID, entries[0].id)
                XCTAssertFalse(player.wantsPlayback)
                for i in seeks.calls.indices { seeks.complete(i, finished: true) }
                guard await finishTransportTasks(player, bridge: bridge) else { return }
                XCTAssertFalse(player.wantsPlayback)
                XCTAssertEqual(bridge.entryID, entries[0].id)
                XCTAssertNil(player.continuationPresentationPosition)
            }
        }
    }

    func testNativeBurstSkipsUnresolvedRestorationAndRejectsStaleCommands() async throws {
        for shuffled in [false, true] {
            for mode in FoundationPlayer.RepeatMode.allCases {
                let entries = (0..<3).map { _ in FoundationQueueEntry(item: track) }
                let ids = entries.map(\.id)
                let file = try XCTUnwrap(FoundationTestTones.resolve(FoundationTestTones.items[0]))
                let player = FoundationPlayer(
                    resolve: { _ in file }, activateSession: { XCTFail("Unwanted activation") },
                    deactivateSession: {}, startPlayback: { _ in XCTFail("Unexpected autoplay") })
                let bridge = FoundationNowPlaying(player: player)
                defer {
                    bridge.invalidate()
                    player.stop()
                }
                XCTAssertTrue(
                    player.restoreSavedSession(
                        FoundationPlaybackSnapshot(
                            entries: entries, selectedEntryID: ids[1], shuffleEnabled: shuffled,
                            repeatMode: mode), position: 5))
                try bridge.perform(.play, entryID: ids[1])
                try bridge.perform(.pause, entryID: ids[1])
                XCTAssertNotNil(player.selectionTask)
                XCTAssertNil(player.nativePlayer.currentItem)
                // Unresolved selection intentionally navigates queue history immediately.
                try bridge.perform(.previous, entryID: ids[1])
                XCTAssertEqual(player.selectedEntryID, ids[0])
                XCTAssertThrowsError(try bridge.perform(.previous, entryID: ids[1]))
                XCTAssertThrowsError(try bridge.perform(.previous, entryID: ids[0]))
                try bridge.perform(.next, entryID: ids[0])
                XCTAssertThrowsError(try bridge.perform(.next, entryID: ids[0]))
                try bridge.perform(.next, entryID: ids[1])
                XCTAssertEqual(player.selectedEntryID, ids[2])
                if mode == .all {
                    try bridge.perform(.next, entryID: ids[2])
                    XCTAssertEqual(player.selectedEntryID, ids[0])
                } else {
                    XCTAssertThrowsError(try bridge.perform(.next, entryID: ids[2]))
                    try bridge.perform(.previous, entryID: ids[2])
                    try bridge.perform(.previous, entryID: ids[1])
                }
                guard await finishTransportTasks(player, bridge: bridge) else { return }
                XCTAssertEqual(bridge.entryID, ids[0])
                XCTAssertEqual(player.persistedQueue.map(\.id), ids)
                XCTAssertEqual(player.repeatMode, mode)
                XCTAssertEqual(player.shuffleEnabled, shuffled)
                XCTAssertFalse(player.wantsPlayback)
                XCTAssertTrue(bridge.availability.play)
                bridge.invalidate()
                XCTAssertThrowsError(try bridge.perform(.next, entryID: ids[0]))
            }
        }
    }

    func testNativePreviousAdmitsOnlyActionableFirstDeferredOccurrence() async {
        let unknown = FoundationItem(
            id: "synthetic", title: "Test title", subtitle: "Test artist", kind: .track,
            duration: nil)
        for item in [unknown, track] {
            let entries = (0..<2).map { _ in FoundationQueueEntry(item: item) }
            let first = entries[0].id
            let snapshot = FoundationPlaybackSnapshot(
                entries: entries, selectedEntryID: first, shuffleEnabled: false, repeatMode: .all)
            for handoff in [false, true] {
                for position in [3.0, 3.001] {
                    let player = FoundationPlayer(
                        resolve: { _ in
                            XCTFail("Deferred restart must not resolve media")
                            throw CancellationError()
                        },
                        activateSession: { XCTFail("Deferred restart must not activate audio") },
                        deactivateSession: {},
                        startPlayback: { _ in XCTFail("Deferred restart must stay paused") })
                    let bridge = FoundationNowPlaying(player: player)
                    defer {
                        bridge.invalidate()
                        player.stop()
                    }
                    XCTAssertFalse(player.restoreSavedSession(snapshot, position: .nan))
                    XCTAssertFalse(bridge.availability.previous)
                    XCTAssertThrowsError(try bridge.perform(.previous, entryID: first))
                    if handoff {
                        XCTAssertTrue(
                            player.continueSession(snapshot, position: position, wasPlaying: false))
                    } else {
                        XCTAssertTrue(player.restoreSavedSession(snapshot, position: position))
                    }
                    bridge.refresh()
                    XCTAssertEqual(bridge.availability.previous, position > 3)
                    XCTAssertFalse(bridge.availability.seek)
                    XCTAssertThrowsError(try bridge.perform(.previous, entryID: entries[1].id))
                    XCTAssertEqual(player.savedPlaybackPosition, position)
                    if position > 3 {
                        XCTAssertNoThrow(try bridge.perform(.previous, entryID: first))
                    }
                    // Reject a queued second press even before the next bridge refresh.
                    XCTAssertThrowsError(try bridge.perform(.previous, entryID: first))
                    guard await finishTransportTasks(player, bridge: bridge) else { return }
                    XCTAssertFalse(bridge.availability.previous)
                    XCTAssertEqual(player.savedPlaybackPosition, position > 3 ? 0 : position)
                    XCTAssertEqual(player.elapsed, position > 3 ? 0 : position)
                    XCTAssertEqual(player.selectedEntryID, first)
                    XCTAssertEqual(player.persistedQueue.map(\.id), entries.map(\.id))
                    XCTAssertEqual(player.repeatMode, .all)
                    XCTAssertEqual(player.state, .paused)
                    XCTAssertFalse(player.wantsPlayback)
                    XCTAssertNil(player.selectionTask)
                    XCTAssertNil(player.nativePlayer.currentItem)
                }
            }
        }
    }

    func testNativeNextWrapAndBoundaryRemainPausedWithoutReplacingQueue() async throws {
        let entries = (0..<2).map { _ in FoundationQueueEntry(item: track) }
        for repeatMode in FoundationPlayer.RepeatMode.allCases {
            let player = FoundationPlayer(
                resolve: { _ in URL(fileURLWithPath: "/synthetic") },
                makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
                activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
            XCTAssertTrue(
                player.restoreSavedSession(
                    FoundationPlaybackSnapshot(
                        entries: entries, selectedEntryID: entries[1].id,
                        shuffleEnabled: false, repeatMode: repeatMode), position: 0))
            let bridge = FoundationNowPlaying(player: player)
            defer {
                bridge.invalidate()
                player.stop()
            }
            if repeatMode == .all {
                try bridge.perform(.next, entryID: entries[1].id)
                XCTAssertEqual(player.selectedEntryID, entries[0].id)
                guard await finishTransportTasks(player, bridge: bridge) else { return }
            } else {
                XCTAssertThrowsError(try bridge.perform(.next, entryID: entries[1].id))
                XCTAssertEqual(player.selectedEntryID, entries[1].id)
                XCTAssertNil(player.selectionTask)
            }
            XCTAssertFalse(player.wantsPlayback)
            XCTAssertEqual(player.persistedQueue.map(\.id), entries.map(\.id))
        }
    }

    func testNativeSkipsRetainPlayingIntentWhileSourceResolutionIsPending() async throws {
        let entries = (0..<3).map { _ in FoundationQueueEntry(item: track) }
        for forward in [false, true] {
            var activations = 0
            var starts = 0
            let player = FoundationPlayer(
                resolve: { _ in URL(fileURLWithPath: "/synthetic") },
                makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
                activateSession: { activations += 1 }, deactivateSession: {},
                startPlayback: { _ in starts += 1 })
            XCTAssertTrue(
                player.restoreSavedSession(
                    FoundationPlaybackSnapshot(
                        entries: entries, selectedEntryID: entries[1].id,
                        shuffleEnabled: false, repeatMode: .off), position: 0))
            player.play()
            XCTAssertNotNil(player.selectionTask)
            XCTAssertTrue(player.wantsPlayback)
            let bridge = FoundationNowPlaying(player: player)
            defer {
                bridge.invalidate()
                player.stop()
            }
            try bridge.perform(forward ? .next : .previous, entryID: entries[1].id)
            XCTAssertEqual(player.selectedEntryID, entries[forward ? 2 : 0].id)
            XCTAssertTrue(player.wantsPlayback, "Pending playback intent must survive a skip")
            guard await finishTransportTasks(player, bridge: bridge) else { return }
            XCTAssertTrue(player.wantsPlayback)
            XCTAssertEqual(activations, 1)
            XCTAssertEqual(starts, 1)
            XCTAssertEqual(player.persistedQueue.map(\.id), entries.map(\.id))
        }
    }

    private func finishTransportTasks(
        _ player: FoundationPlayer, bridge: FoundationNowPlaying
    ) async -> Bool {
        let finished = XCTestExpectation(description: "Native transport tasks settle")
        let observer = Task {
            await player.selectionTask?.value
            await player.playTask?.value
            await bridge.updateTask?.value
            finished.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            player.stop()
            bridge.invalidate()
            observer.cancel()
            XCTFail("Native transport tasks did not settle within 5 seconds")
            return false
        }
        return true
    }

    private func transportClock(
        _ bridge: FoundationNowPlaying, _ state: MediaPlaybackSnapshot.PlaybackState,
        _ seconds: Double, file: StaticString = #filePath, line: UInt = #line
    ) async {
        await bridge.updateTask?.value
        XCTAssertEqual(
            bridge.playbackSnapshot,
            MediaPlaybackSnapshot(
                state: state, elapsedTime: seconds, timestamp: Date(timeIntervalSince1970: 100)),
            file: file, line: line)
    }

    func testTransportClockPausedHandoffPlayPauseAndPendingNext() async throws {
        let file = try XCTUnwrap(FoundationTestTones.resolve(FoundationTestTones.items[0]))
        let source = NowPlayingHandoffProbe(file: file)
        _ = try await source.resolve()
        let entries = [FoundationQueueEntry(item: track), FoundationQueueEntry(item: track)]
        let player = FoundationPlayer(
            resolve: { _ in try await source.resolve() },
            activateSession: { XCTFail("Activation") },
            deactivateSession: {}, startPlayback: { _ in XCTFail("Unexpected start") })
        let bridge = FoundationNowPlaying(
            player: player, snapshotClock: { Date(timeIntervalSince1970: 100) })
        defer {
            bridge.invalidate()
            player.stop()
        }
        XCTAssertTrue(
            player.continueSession(
                FoundationPlaybackSnapshot(
                    entries: entries, selectedEntryID: entries[0].id,
                    shuffleEnabled: false, repeatMode: .off), position: 3, wasPlaying: false))
        await transportClock(bridge, .paused, 3)
        try bridge.perform(.play, entryID: entries[0].id)
        let pending = await source.waitForPending()
        XCTAssertEqual(pending, .completed)
        await transportClock(bridge, .buffering, 3)
        XCTAssertTrue(bridge.availability.pause)
        try bridge.perform(.pause, entryID: entries[0].id)
        await transportClock(bridge, .paused, 3)
        XCTAssertTrue(bridge.availability.play)
        XCTAssertFalse(bridge.availability.seek)
        try bridge.perform(.next, entryID: entries[0].id)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertThrowsError(try bridge.perform(.play, entryID: entries[0].id))
        await source.complete()
        await player.selectionTask?.value
        await transportClock(bridge, .paused, 0)
        XCTAssertEqual(bridge.entryID, entries[1].id)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertTrue(bridge.availability.play)
    }

    func testTransportClockScheduledFinalCorrectionAndClamp() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        try FoundationPlayerTests.silentWAV().write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }
        for corrected in [4.0, 10.0] {
            let source = NowPlayingHandoffProbe(file: file)
            let issued = expectation(description: "Corrected seek issued")
            let probe = UserSeekProbe()
            let player = FoundationPlayer(
                resolve: { _ in try await source.resolve() },
                activateSession: { XCTFail("Activation") }, deactivateSession: {},
                startPlayback: { _ in XCTFail("Unexpected start") },
                seekForContinuation: { native, time, completion in
                    probe.calls.append((native, time, completion))
                    issued.fulfill()
                })
            let bridge = FoundationNowPlaying(
                player: player, snapshotClock: { Date(timeIntervalSince1970: 100) })
            let entry = FoundationQueueEntry(item: track)
            var changes = 0
            var writes = 0
            let position = player.playbackPositionChanged.sink { changes += 1 }
            let checkpoint = player.sessionCheckpointRequested.sink { writes += 1 }
            defer {
                position.cancel()
                checkpoint.cancel()
                bridge.invalidate()
                player.stop()
            }
            XCTAssertTrue(
                player.continueSession(
                    FoundationPlaybackSnapshot(
                        entries: [entry], selectedEntryID: entry.id, shuffleEnabled: false,
                        repeatMode: .off), position: 1, wasPlaying: true,
                    finalPosition: {
                        _ = try await source.resolve()
                        return corrected
                    }))
            let pending = await source.waitForPending()
            XCTAssertEqual(pending, .completed)
            await transportClock(bridge, .buffering, 1)
            let priorWrites = writes
            await source.complete()
            let result = await XCTWaiter.fulfillment(of: [issued], timeout: 5)
            XCTAssertEqual(result, .completed)
            let target = min(6, corrected)
            XCTAssertEqual(try XCTUnwrap(probe.calls.first).1.seconds, target, accuracy: 0.001)
            await transportClock(bridge, .buffering, target)
            XCTAssertEqual(probe.calls.count, 1)
            XCTAssertEqual(changes, 0)
            XCTAssertEqual(writes, priorWrites)
            XCTAssertEqual(player.savedPlaybackPosition, 1)
            player.pause()
            await transportClock(bridge, .paused, 0)
            probe.complete(0, finished: true)
            await Task.yield()
            await transportClock(bridge, .paused, 0)
            XCTAssertFalse(player.wantsPlayback)
        }
    }

    func testTransportClockScheduledSupersedingPausedSeekAndCompletion() async throws {
        let file = try XCTUnwrap(FoundationTestTones.resolve(FoundationTestTones.items[0]))
        let issued = expectation(description: "Deferred seek issued")
        let probe = UserSeekProbe()
        let player = FoundationPlayer(
            resolve: { _ in file }, activateSession: { XCTFail("Activation") },
            deactivateSession: {}, startPlayback: { _ in XCTFail("Unexpected start") },
            seekForContinuation: { native, time, completion in
                probe.calls.append((native, time, completion))
                if probe.calls.count == 1 { issued.fulfill() }
            })
        let bridge = FoundationNowPlaying(
            player: player, snapshotClock: { Date(timeIntervalSince1970: 100) })
        defer {
            bridge.invalidate()
            player.stop()
        }
        let entry = FoundationQueueEntry(item: track)
        XCTAssertTrue(
            player.continueSession(
                FoundationPlaybackSnapshot(
                    entries: [entry], selectedEntryID: entry.id, shuffleEnabled: false,
                    repeatMode: .off), position: 3, wasPlaying: false))
        player.play()
        let result = await XCTWaiter.fulfillment(of: [issued], timeout: 5)
        XCTAssertEqual(result, .completed)
        player.pause()
        await transportClock(bridge, .paused, 3)
        player.seek(to: 4, entryID: entry.id)
        guard probe.calls.count == 2 else { return XCTFail("Superseding seek missing") }
        await transportClock(bridge, .paused, 4)
        probe.complete(0, finished: true)
        await Task.yield()
        await transportClock(bridge, .paused, 4)
        // The synthetic seek completes without moving the native clock. No transport
        // state changes occur, so the bridge must explicitly retire the target.
        var changes = 0
        var writes = 0
        let committed = expectation(description: "Existing completion checkpoint")
        let position = player.playbackPositionChanged.sink { changes += 1 }
        let checkpoint = player.sessionCheckpointRequested.sink {
            writes += 1
            committed.fulfill()
        }
        defer {
            position.cancel()
            checkpoint.cancel()
        }
        probe.complete(1, finished: true)
        let landed = await XCTWaiter.fulfillment(of: [committed], timeout: 5)
        XCTAssertEqual(landed, .completed)
        await transportClock(bridge, .paused, 0)
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(probe.calls.count, 2)
        XCTAssertFalse(player.wantsPlayback)
    }

    func testTransportClockRepeatOneRetainedItemNeverLeaksIntoPendingPause() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        try FoundationPlayerTests.silentWAV().write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }
        let source = NowPlayingHandoffProbe(file: file)
        let player = FoundationPlayer(
            resolve: { _ in try await source.resolve() }, activateSession: {},
            deactivateSession: {})
        let bridge = FoundationNowPlaying(
            player: player, snapshotClock: { Date(timeIntervalSince1970: 100) })
        defer {
            bridge.invalidate()
            player.stop()
        }
        let entry = FoundationQueueEntry(item: track)
        XCTAssertTrue(
            player.restoreSavedSession(
                FoundationPlaybackSnapshot(
                    entries: [entry], selectedEntryID: entry.id, shuffleEnabled: false,
                    repeatMode: .one), position: 2))
        player.play()
        await waitForPlayback(player)
        let old = try XCTUnwrap(player.nativePlayer.currentItem)
        player.didReachEnd(old)
        let pending = await source.waitForPending()
        XCTAssertEqual(pending, .completed)
        await transportClock(bridge, .buffering, 0)
        XCTAssertTrue(player.nativePlayer.currentItem === old)
        XCTAssertEqual(bridge.entryID, entry.id)
        XCTAssertThrowsError(try bridge.perform(.seek(1), entryID: entry.id))
        try bridge.perform(.pause, entryID: entry.id)
        await transportClock(bridge, .paused, 0)
        XCTAssertTrue(bridge.availability.play)
        XCTAssertFalse(bridge.availability.seek)
        await source.complete()
        await player.selectionTask?.value
        await transportClock(bridge, .paused, 0)
        XCTAssertFalse(player.wantsPlayback)
    }

    func testPausedHandoffPublishesDeferredClockAndRetiresItOnReplacement() {
        let entries = (0..<2).map { _ in FoundationQueueEntry(item: track) }
        let first = entries[0].id
        let snapshot = FoundationPlaybackSnapshot(
            entries: entries, selectedEntryID: first, shuffleEnabled: false, repeatMode: .off)
        let player = FoundationPlayer(
            resolve: { _ in
                XCTFail("Paused Handoff must not resolve media")
                throw CancellationError()
            },
            activateSession: { XCTFail("Paused Handoff must not activate audio") },
            deactivateSession: {},
            startPlayback: { _ in XCTFail("Paused Handoff must stay paused") })
        let bridge = FoundationNowPlaying(player: player)
        defer {
            bridge.invalidate()
            player.stop()
        }
        let timestamp = Date(timeIntervalSince1970: 100)
        func assertClock(_ expected: Double, occurrence: UUID) {
            bridge.refresh(timestamp: timestamp)
            XCTAssertNil(player.nativePlayer.currentItem)
            XCTAssertNil(player.selectionTask)
            XCTAssertNil(player.restoredSessionPresentationPosition)
            XCTAssertEqual(player.elapsed, expected)
            XCTAssertFalse(player.wantsPlayback)
            XCTAssertEqual(bridge.entryID, occurrence)
            XCTAssertEqual(
                bridge.playbackSnapshot,
                MediaPlaybackSnapshot(state: .paused, elapsedTime: expected, timestamp: timestamp),
                "Unloaded native clock: \(player.nativePlayer.currentTime().seconds)")
        }
        XCTAssertTrue(player.continueSession(snapshot, position: 3, wasPlaying: false))
        assertClock(3, occurrence: first)
        player.seek(to: 5, entryID: first)
        assertClock(5, occurrence: first)
        player.restoreSession(
            FoundationPlaybackSnapshot(
                entries: entries, selectedEntryID: entries[1].id,
                shuffleEnabled: false, repeatMode: .off))
        assertClock(0, occurrence: entries[1].id)
    }

    func testSavedSessionMetadataKeepsPausedTimeAndRetiresItForANewerSelection() {
        let entries = [FoundationQueueEntry(item: track), FoundationQueueEntry(item: track)]
        let snapshot = FoundationPlaybackSnapshot(
            entries: entries, selectedEntryID: entries[1].id,
            shuffleEnabled: false, repeatMode: .off)
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        XCTAssertTrue(player.restoreSavedSession(snapshot, position: 3))
        let bridge = FoundationNowPlaying(player: player)
        defer {
            bridge.invalidate()
            player.stop()
        }
        let timestamp = Date(timeIntervalSince1970: 100)
        bridge.refresh(timestamp: timestamp)
        XCTAssertEqual(
            bridge.playbackSnapshot,
            MediaPlaybackSnapshot(state: .paused, elapsedTime: 3, timestamp: timestamp))
        XCTAssertEqual(bridge.entryID, entries[1].id)
        XCTAssertEqual((bridge.content as? MusicContent)?.id, entries[1].id.uuidString)
        XCTAssertNil(player.nativePlayer.currentItem)
        XCTAssertNil(player.selectionTask)
        player.setQueue([track], selectedIndex: 0)
        bridge.refresh(timestamp: timestamp)
        XCTAssertNil(player.restoredSessionPresentationPosition)
        XCTAssertNotEqual(bridge.entryID, entries[1].id)
        XCTAssertEqual(
            bridge.playbackSnapshot,
            MediaPlaybackSnapshot(state: .buffering, elapsedTime: 0, timestamp: timestamp))
    }

    func testSavedSessionMetadataUsesActualClockAfterNativeResumeReadiness() async throws {
        let file = try XCTUnwrap(FoundationTestTones.resolve(FoundationTestTones.items[0]))
        let entry = FoundationQueueEntry(item: track)
        let snapshot = FoundationPlaybackSnapshot(
            entries: [entry], selectedEntryID: entry.id, shuffleEnabled: false, repeatMode: .off)
        let player = FoundationPlayer(
            resolve: { _ in file }, activateSession: {}, deactivateSession: {})
        player.nativePlayer.volume = 0
        XCTAssertTrue(player.restoreSavedSession(snapshot, position: 3))
        let bridge = FoundationNowPlaying(player: player)
        defer {
            bridge.invalidate()
            player.stop()
        }
        player.play()
        await waitForPlayback(player)
        player.pause()
        await bridge.updateTask?.value
        let timestamp = Date(timeIntervalSince1970: 100)
        bridge.refresh(timestamp: timestamp)
        let nativeTime = player.nativePlayer.currentTime().seconds
        XCTAssertEqual(nativeTime, 3, accuracy: 0.5)
        XCTAssertNil(player.restoredSessionPresentationPosition)
        XCTAssertEqual(bridge.entryID, entry.id)
        XCTAssertEqual(
            bridge.playbackSnapshot,
            MediaPlaybackSnapshot(state: .paused, elapsedTime: nativeTime, timestamp: timestamp))
    }

    func testSystemModesFollowPhoneChangesAndPreserveQueueOccurrence() async throws {
        let source = NowPlayingSourceProbe()
        let player = FoundationPlayer(
            resolve: { _ in await source.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
        let bridge = FoundationNowPlaying(player: player)
        defer {
            bridge.invalidate()
            player.stop()
        }
        player.setQueue([track, track, track], selectedIndex: 0)
        await player.selectionTask?.value
        await player.playTask?.value
        await bridge.updateTask?.value
        let occurrence = try XCTUnwrap(bridge.entryID)
        let occurrences = Set(player.queue.map(\.id))
        XCTAssertEqual(bridge.shuffleMode, .off)
        XCTAssertEqual(bridge.repeatMode, .off)

        player.setShuffle(true)
        await bridge.updateTask?.value
        XCTAssertEqual(bridge.shuffleMode, .items)
        XCTAssertEqual(player.selectedEntryID, occurrence)
        XCTAssertEqual(Set(player.queue.map(\.id)), occurrences)
        for (phone, system) in [
            (FoundationPlayer.RepeatMode.all, MediaCommand.RepeatMode.all),
            (.one, .one), (.off, .off),
        ] {
            player.setRepeat(phone)
            await bridge.updateTask?.value
            XCTAssertEqual(bridge.repeatMode, system)
        }
        try bridge.perform(.shuffle(.off), entryID: occurrence)
        try bridge.perform(.repeatMode(.one), entryID: occurrence)
        await bridge.updateTask?.value
        XCTAssertFalse(player.shuffleEnabled)
        XCTAssertEqual(bridge.shuffleMode, .off)
        XCTAssertEqual(player.repeatMode, .one)
        XCTAssertEqual(bridge.repeatMode, .one)
        XCTAssertEqual(player.selectedEntryID, occurrence)
        XCTAssertEqual(Set(player.queue.map(\.id)), occurrences)
        XCTAssertThrowsError(try bridge.perform(.shuffle(.collections), entryID: occurrence))
        XCTAssertFalse(player.shuffleEnabled)

        try bridge.perform(.next, entryID: occurrence)
        XCTAssertNotEqual(player.selectedEntryID, occurrence)
        XCTAssertThrowsError(try bridge.perform(.shuffle(.items), entryID: occurrence))
        XCTAssertThrowsError(try bridge.perform(.repeatMode(.all), entryID: occurrence))
        let selected = try XCTUnwrap(player.selectedEntryID)
        bridge.invalidate()
        XCTAssertThrowsError(try bridge.perform(.shuffle(.items), entryID: selected))
        XCTAssertThrowsError(try bridge.perform(.repeatMode(.all), entryID: selected))
        XCTAssertFalse(player.shuffleEnabled)
        XCTAssertEqual(player.repeatMode, .one)
    }

    func testPendingSeekHoldsBothPresentationsWhileActualClockStillAdvances() async throws {
        let seeks = UserSeekProbe()
        let player = try await readySeekPlayer(seeks)
        let bridge = FoundationNowPlaying(player: player)
        defer {
            bridge.invalidate()
            player.stop()
        }
        try bridge.perform(.seek(6), entryID: player.selectedEntryID)
        XCTAssertEqual(player.pendingSeekPosition, 6)
        XCTAssertEqual(player.presentationElapsed, 6)
        XCTAssertLessThan(player.elapsed, 6)
        let ticked = expectation(description: "Actual native clock advances during held seek")
        let tick = player.$elapsed.filter { $0 >= 1 }.first().sink { _ in ticked.fulfill() }
        let result = await XCTWaiter.fulfillment(of: [ticked], timeout: 5)
        tick.cancel()
        XCTAssertEqual(result, .completed)
        XCTAssertLessThan(player.elapsed, 6)
        XCTAssertEqual(player.presentationElapsed, 6)
        let timestamp = Date(timeIntervalSince1970: 100)
        bridge.refresh(timestamp: timestamp)
        XCTAssertEqual(
            bridge.playbackSnapshot,
            MediaPlaybackSnapshot(state: .buffering, elapsedTime: 6, timestamp: timestamp))

        let completed = expectation(description: "Actual seek completes")
        let completion = player.playbackPositionChanged.first().sink { completed.fulfill() }
        seeks.land(0)
        let landed = await XCTWaiter.fulfillment(of: [completed], timeout: 5)
        completion.cancel()
        XCTAssertEqual(landed, .completed)
        XCTAssertNil(player.pendingSeekPosition)
        XCTAssertEqual(player.presentationElapsed, 6, accuracy: 0.3)
        XCTAssertEqual(player.nativePlayer.currentTime().seconds, 6, accuracy: 0.3)
    }

    func testObsoleteSeekCannotClearLatestTargetAndCancelledLatestRestoresNativeClock() async throws
    {
        let seeks = UserSeekProbe()
        let player = try await readySeekPlayer(seeks)
        defer { player.stop() }
        player.pause()
        let occurrence = try XCTUnwrap(player.selectedEntryID)
        player.seek(to: 3, entryID: occurrence)
        player.seek(to: 6, entryID: occurrence)
        let cleared = expectation(description: "Obsolete completion must not clear latest seek")
        cleared.isInverted = true
        let observation = player.$pendingSeekPosition.dropFirst().sink { _ in cleared.fulfill() }
        seeks.complete(0, finished: false)
        let obsolete = await XCTWaiter.fulfillment(of: [cleared], timeout: 0.2)
        observation.cancel()
        XCTAssertEqual(obsolete, .completed)
        XCTAssertEqual(player.presentationElapsed, 6)
        let bridge = FoundationNowPlaying(player: player)
        defer { bridge.invalidate() }
        let timestamp = Date(timeIntervalSince1970: 100)
        bridge.refresh(timestamp: timestamp)
        XCTAssertEqual(
            bridge.playbackSnapshot,
            MediaPlaybackSnapshot(state: .paused, elapsedTime: 6, timestamp: timestamp))
        let completed = expectation(description: "Latest cancelled seek retires its target")
        let completion = player.playbackPositionChanged.first().sink { completed.fulfill() }
        seeks.complete(1, finished: false)
        let cancelled = await XCTWaiter.fulfillment(of: [completed], timeout: 5)
        completion.cancel()
        XCTAssertEqual(cancelled, .completed)
        XCTAssertNil(player.pendingSeekPosition)
        XCTAssertEqual(player.presentationElapsed, player.elapsed)
        XCTAssertEqual(player.elapsed, player.nativePlayer.currentTime().seconds, accuracy: 0.1)
    }

    func testSeekPresentationRetiresOnStopEndAndNativeFailure() async throws {
        for boundary in ["stop", "end", "failure"] {
            let seeks = UserSeekProbe()
            let player = try await readySeekPlayer(seeks)
            defer { player.stop() }
            player.pause()
            let occurrence = try XCTUnwrap(player.selectedEntryID)
            let item = try XCTUnwrap(player.nativePlayer.currentItem)
            player.seek(to: 6, entryID: occurrence)
            XCTAssertEqual(player.presentationElapsed, 6)
            switch boundary {
            case "stop": player.stop()
            case "end": player.didReachEnd(item)
            default:
                let failed = expectation(description: "Native failure")
                let failure = player.$state.filter { $0 == .failed }.first().sink { _ in
                    failed.fulfill()
                }
                NotificationCenter.default.post(
                    name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
                let result = await XCTWaiter.fulfillment(of: [failed], timeout: 5)
                failure.cancel()
                XCTAssertEqual(result, .completed)
            }
            XCTAssertNil(player.pendingSeekPosition, boundary)
            let stale = expectation(description: "Retired seek cannot publish completion")
            stale.isInverted = true
            let event = player.playbackPositionChanged.first().sink { stale.fulfill() }
            seeks.complete(0, finished: true)
            let result = await XCTWaiter.fulfillment(of: [stale], timeout: 0.2)
            event.cancel()
            XCTAssertEqual(result, .completed)
            XCTAssertNil(player.pendingSeekPosition, boundary)
        }
    }

    private func readySeekPlayer(_ seeks: UserSeekProbe) async throws -> FoundationPlayer {
        let file = try XCTUnwrap(FoundationTestTones.resolve(FoundationTestTones.items[0]))
        let player = FoundationPlayer(
            resolve: { _ in file }, activateSession: {}, deactivateSession: {},
            seekForUser: { native, target, completion in
                seeks.calls.append((native, target, completion))
            })
        player.nativePlayer.volume = 0
        let playing = expectation(description: "Real native player ready")
        let state = player.$state.filter { $0 == .playing }.first().sink { _ in playing.fulfill() }
        player.setQueue([track], selectedIndex: 0)
        let result = await XCTWaiter.fulfillment(of: [playing], timeout: 10)
        state.cancel()
        XCTAssertEqual(result, .completed)
        guard result == .completed else {
            player.stop()
            return try XCTUnwrap(nil as FoundationPlayer?)
        }
        return player
    }

    func testHLSCredentialResourcesPreservePlayingMetadataWithoutPublishingSecrets() async throws {
        let file = try XCTUnwrap(FoundationTestTones.resolve(FoundationTestTones.items[0]))
        let token = "synthetic-metadata-credential-25"
        let sourceID = "synthetic-private-source-25"
        let sessionID = "synthetic-private-session-25"
        #if DEBUG
            #if FOUNDATION_ISOLATED_TEST_HOST
                let journalFile = FileManager.default.temporaryDirectory.appendingPathComponent(
                    "now-playing-metadata-journal-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: journalFile) }
                let journalOwner = FoundationJournal(file: journalFile)
                let diagnostic: (@Sendable (String) -> Void)? = { journalOwner.record($0) }
            #else
                let journalOwner = FoundationJournal.shared
                let diagnostic: (@Sendable (String) -> Void)? = nil
            #endif
        #else
            let diagnostic: (@Sendable (String) -> Void)? = nil
        #endif
        for delivery in [FoundationPlaybackSource.Delivery.hlsCopy, .hlsAAC] {
            let url = try XCTUnwrap(
                URL(
                    string: "https://playback-metadata.invalid/audio/master.m3u8?ApiKey=\(token)"
                        + "&MediaSourceId=\(sourceID)&PlaySessionId=\(sessionID)"))
            var receivedURLs: [URL] = []
            let player = FoundationPlayer(
                resolve: { _ in
                    XCTFail("Resource resolver must own this selection")
                    return file
                },
                resolveResource: { _ in
                    FoundationPlaybackResource(
                        url: url,
                        source: .init(
                            delivery: delivery, mediaSourceID: sourceID, serverSessionID: sessionID)
                    )
                },
                makeItem: { received in
                    receivedURLs.append(received)
                    // Exercise real native playback without allowing a synthetic remote request.
                    return AVPlayerItem(url: file)
                },
                activateSession: {}, deactivateSession: {}, diagnostic: diagnostic)
            player.nativePlayer.volume = 0
            let bridge = FoundationNowPlaying(player: player)
            defer {
                bridge.invalidate()
                player.stop()
            }
            player.setQueue([track], selectedIndex: 0)
            await player.selectionTask?.value
            await player.playTask?.value
            await waitForPlayback(player)
            await bridge.updateTask?.value
            XCTAssertEqual(player.state, .playing)
            XCTAssertTrue(player.wantsPlayback)
            XCTAssertNil(player.errorMessage)
            XCTAssertEqual(receivedURLs, [url])
            let occurrence = try XCTUnwrap(player.selectedEntryID)
            let content = try XCTUnwrap(bridge.content as? MusicContent)
            XCTAssertEqual(bridge.entryID, occurrence)
            XCTAssertEqual(content.id, occurrence.uuidString)
            XCTAssertEqual(content.songTitle, track.title)
            XCTAssertEqual(content.artistName, track.subtitle)
            XCTAssertEqual(content.albumName, "")
            XCTAssertNil(content.artwork)
            XCTAssertNotNil(bridge.playbackSnapshot)
            // Include the full public content projection, not just an empty/error placeholder.
            let metadata = String(reflecting: content)
            for sentinel in [
                token, url.absoluteString, "playback-metadata.invalid", sourceID, sessionID,
            ] {
                XCTAssertFalse(metadata.contains(sentinel))
            }
            #if DEBUG
                #if FOUNDATION_ISOLATED_TEST_HOST
                    XCTAssertFalse(FoundationJournal.shared.isEnabled)
                    XCTAssertEqual(FoundationJournal.shared.snapshot(), "")
                #endif
                XCTAssertTrue(journalOwner.isEnabled)
                let journal = journalOwner.snapshot()
                XCTAssertTrue(journal.contains("requestedDelivery=" + delivery.rawValue))
                for sentinel in [
                    token, url.absoluteString, "playback-metadata.invalid", sourceID, sessionID,
                ] {
                    XCTAssertFalse(journal.contains(sentinel))
                }
            #endif
        }
    }

    func testRepeatAllEnablesSystemNextAtEndAndWrapsOccurrence() async throws {
        let source = NowPlayingSourceProbe()
        let player = FoundationPlayer(
            resolve: { _ in await source.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
        let bridge = FoundationNowPlaying(player: player)
        defer {
            bridge.invalidate()
            player.stop()
        }
        player.enqueue([track, track], position: .last)
        player.select(player.queue[1].id)
        await player.selectionTask?.value
        await player.playTask?.value
        await bridge.updateTask?.value
        let last = try XCTUnwrap(player.selectedEntryID)
        XCTAssertFalse(bridge.availability.next)
        player.setRepeat(.all)
        await bridge.updateTask?.value
        XCTAssertTrue(bridge.availability.next)
        try bridge.perform(.next, entryID: last)
        await player.selectionTask?.value
        await player.playTask?.value
        XCTAssertEqual(player.selectedEntryID, player.queue.first?.id)
        XCTAssertThrowsError(try bridge.perform(.next, entryID: last))
    }

    func testTextCommandsBoundariesAndDuplicateOccurrenceOwnership() async throws {
        let source = NowPlayingSourceProbe()
        let player = FoundationPlayer(
            resolve: { _ in await source.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
        let bridge = FoundationNowPlaying(player: player)
        defer {
            bridge.invalidate()
            player.stop()
        }
        XCTAssertNil(bridge.content)
        XCTAssertFalse(bridge.availability.play)
        player.setQueue([track, track], selectedIndex: 0)
        await player.selectionTask?.value
        await player.playTask?.value
        await bridge.updateTask?.value
        let first = try XCTUnwrap(bridge.entryID)
        let content = try XCTUnwrap(bridge.content as? MusicContent)
        XCTAssertEqual(content.songTitle, track.title)
        XCTAssertNil(content.artwork)
        XCTAssertTrue(bridge.availability.next)
        try bridge.perform(.pause, entryID: first)
        try bridge.perform(.play, entryID: first)
        await player.playTask?.value
        XCTAssertTrue(player.wantsPlayback)
        try bridge.perform(.play, entryID: first)
        await player.playTask?.value
        XCTAssertTrue(player.wantsPlayback)
        try bridge.perform(.next, entryID: first)
        await player.selectionTask?.value
        await player.playTask?.value
        await bridge.updateTask?.value
        let second = try XCTUnwrap(bridge.entryID)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual((bridge.content as? MusicContent)?.id, second.uuidString)
        XCTAssertFalse(bridge.availability.next)
        XCTAssertThrowsError(try bridge.perform(.next, entryID: second))
        XCTAssertThrowsError(try bridge.perform(.seek(2), entryID: first))
        XCTAssertThrowsError(try bridge.perform(.pause, entryID: first))
        let before = await source.count
        _ = bridge.commands
        _ = bridge.content
        _ = bridge.playbackSnapshot
        let after = await source.count
        XCTAssertEqual(before, after)
        XCTAssertEqual(after, 2)
        bridge.invalidate()
        XCTAssertNil(bridge.content)
        XCTAssertNil(bridge.playbackSnapshot)
        XCTAssertThrowsError(try bridge.perform(.pause, entryID: second))
        XCTAssertTrue(player.wantsPlayback)
    }

    func testSnapshotsDoNotFollowPeriodicElapsedTicksButUpdateAfterSeek() async throws {
        let file = try XCTUnwrap(
            FoundationTestTones.resolve(FoundationTestTones.items[0]))
        let player = FoundationPlayer(
            resolve: { _ in file }, activateSession: {}, deactivateSession: {})
        player.nativePlayer.volume = 0
        let bridge = FoundationNowPlaying(player: player)
        defer {
            bridge.invalidate()
            player.stop()
        }
        let playing = XCTestExpectation(description: "Native playback")
        let state = player.$state.filter { $0 == .playing }.first().sink { _ in playing.fulfill() }
        defer { state.cancel() }
        player.setQueue([track], selectedIndex: 0)
        let started = await XCTWaiter.fulfillment(of: [playing], timeout: 10)
        XCTAssertEqual(started, .completed)
        await bridge.updateTask?.value
        let snapshot = bridge.playbackSnapshot
        let ticked = XCTestExpectation(description: "Existing player elapsed tick")
        let tick = player.$elapsed.filter { $0 >= 1 }.first().sink { _ in ticked.fulfill() }
        let tickResult = await XCTWaiter.fulfillment(of: [ticked], timeout: 5)
        tick.cancel()
        XCTAssertEqual(tickResult, .completed)
        await bridge.updateTask?.value
        XCTAssertEqual(bridge.playbackSnapshot, snapshot)
        let sought = XCTestExpectation(description: "Native seek completed")
        let seek = player.playbackPositionChanged.first().sink { sought.fulfill() }
        try bridge.perform(.seek(3), entryID: bridge.entryID)
        let seekResult = await XCTWaiter.fulfillment(of: [sought], timeout: 5)
        seek.cancel()
        XCTAssertEqual(seekResult, .completed)
        await bridge.updateTask?.value
        XCTAssertNotEqual(bridge.playbackSnapshot, snapshot)
        XCTAssertEqual(player.nativePlayer.currentTime().seconds, 3, accuracy: 0.3)
    }

    func testNativePauseBeforePublishedStateKeepsSnapshotValid() async throws {
        let file = try XCTUnwrap(FoundationTestTones.resolve(FoundationTestTones.items[0]))
        let player = FoundationPlayer(
            resolve: { _ in file }, activateSession: {}, deactivateSession: {})
        player.nativePlayer.volume = 0
        player.setQueue([track], selectedIndex: 0)
        await waitForPlayback(player)
        // Native changes precede the queued MainActor callback updating published state.
        player.nativePlayer.pause()
        XCTAssertEqual(player.state, .playing)
        XCTAssertEqual(player.nativePlayer.rate, 0)
        let bridge = FoundationNowPlaying(player: player)
        defer {
            bridge.invalidate()
            player.stop()
        }
        XCTAssertNotNil(bridge.playbackSnapshot)
        XCTAssertTrue(player.wantsPlayback, "Presentation must not change playback intent")
        XCTAssertTrue(bridge.availability.pause)
        let paused = XCTestExpectation(description: "Native pause reaches published player state")
        let subscription = player.$state.filter { $0 == .paused }.first()
            .sink { _ in paused.fulfill() }
        let result = await XCTWaiter.fulfillment(of: [paused], timeout: 5)
        subscription.cancel()
        XCTAssertEqual(result, .completed)
        await bridge.updateTask?.value
        XCTAssertEqual(player.state, .paused)
        XCTAssertNotNil(bridge.playbackSnapshot)
    }

    func testDeniedPrimacyDoesNotRetryDuringNaturalHandoff() async throws {
        let file = try XCTUnwrap(
            FoundationTestTones.resolve(FoundationTestTones.items[0]))
        let source = NowPlayingHandoffProbe(file: file)
        let player = FoundationPlayer(
            resolve: { _ in try await source.resolve() }, activateSession: {}, deactivateSession: {}
        )
        player.nativePlayer.volume = 0
        player.setQueue([track, track], selectedIndex: 0)
        await waitForPlayback(player)
        var requests = 0
        let bridge = FoundationNowPlaying(
            player: player,
            applicationPrimacyRequest: {
                requests += 1
                throw MediaSessionError.invalidState
            })
        defer {
            bridge.invalidate()
            player.stop()
            Task { await source.complete() }
        }
        await bridge.primacyTask?.value
        XCTAssertEqual(requests, 1)
        player.didReachEnd(try XCTUnwrap(player.nativePlayer.currentItem))
        let handoff = await source.waitForPending()
        guard handoff == .completed else {
            let calls = await source.calls
            await source.complete()
            XCTFail(
                "Natural handoff did not reach the second source resolve; observed \(calls) resolves"
            )
            return
        }
        await bridge.updateTask?.value
        XCTAssertEqual(player.state, .loading)
        XCTAssertTrue(player.wantsPlayback)
        XCTAssertEqual(requests, 1)
        let selection = try XCTUnwrap(player.selectionTask)
        await source.complete()
        let returned = XCTestExpectation(description: "handoff selection returned")
        let observer = Task {
            await selection.value
            returned.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [returned], timeout: 5) == .completed else {
            player.stop()
            bridge.invalidate()
            selection.cancel()
            await source.complete()
            observer.cancel()
            XCTFail("Handoff selection did not return within 5 seconds")
            return
        }
        await waitForPlayback(player)
        await bridge.updateTask?.value
        await bridge.primacyTask?.value
        XCTAssertEqual(requests, 1)
        player.pause()
        await bridge.updateTask?.value
        player.play()
        await waitForPlayback(player)
        await bridge.updateTask?.value
        await bridge.primacyTask?.value
        XCTAssertEqual(requests, 2)
    }

    func testHandoffProbeMissingSecondResolveHasFiniteTimeout() async throws {
        let source = NowPlayingHandoffProbe(file: URL(fileURLWithPath: "/synthetic"))
        _ = try await source.resolve()
        let outcome = await source.waitForPending(timeout: 0.01)
        XCTAssertEqual(outcome, .timedOut)
        let calls = await source.calls
        XCTAssertEqual(calls, 1, "The missing event is the second source resolve")
        await source.complete()
    }

    func testHandoffProbeCancellationReleasesHeldResolve() async throws {
        let source = NowPlayingHandoffProbe(file: URL(fileURLWithPath: "/synthetic"))
        _ = try await source.resolve()
        let finished = XCTestExpectation(description: "Cancelled source resolve completed")
        let resolving = Task {
            defer { finished.fulfill() }
            return try await source.resolve()
        }
        let outcome = await source.waitForPending(timeout: 2)
        guard outcome == .completed else {
            resolving.cancel()
            await source.complete()
            XCTFail("Fixture did not hold the second source resolve")
            return
        }
        resolving.cancel()
        let cancelled = await XCTWaiter.fulfillment(of: [finished], timeout: 2)
        guard cancelled == .completed else {
            await source.complete()
            XCTFail("Cancellation did not release the held second source resolve")
            return
        }
        do {
            _ = try await resolving.value
            XCTFail("Cancelled fixture returned a playable source")
        } catch is CancellationError {} catch {
            XCTFail("Unexpected fixture cancellation error")
        }
        let isPending = await source.isPending
        XCTAssertFalse(isPending)
        await source.complete()
    }

    func testPauseBeforeQueuedPrimacyPreventsRequest() async throws {
        let file = try XCTUnwrap(
            FoundationTestTones.resolve(FoundationTestTones.items[0]))
        let player = FoundationPlayer(
            resolve: { _ in file }, activateSession: {}, deactivateSession: {})
        player.nativePlayer.volume = 0
        player.setQueue([track], selectedIndex: 0)
        await waitForPlayback(player)
        var requests = 0
        let bridge = FoundationNowPlaying(
            player: player, applicationPrimacyRequest: { requests += 1 })
        defer {
            bridge.invalidate()
            player.stop()
        }
        XCTAssertNotNil(bridge.primacyTask)
        player.pause()
        await bridge.primacyTask?.value
        await bridge.updateTask?.value
        XCTAssertEqual(requests, 0)
    }

    private func waitForPlayback(_ player: FoundationPlayer) async {
        let playing = XCTestExpectation(description: "Native playback")
        let subscription = player.$state.filter { $0 == .playing }.first()
            .sink { _ in playing.fulfill() }
        let result = await XCTWaiter.fulfillment(of: [playing], timeout: 10)
        subscription.cancel()
        XCTAssertEqual(result, .completed)
    }

    #if os(iOS)
        func testSystemInterruptionPublishesInterruptedAndExplicitPlayClearsIt() async {
            let player = FoundationPlayer(
                resolve: { _ in URL(fileURLWithPath: "/synthetic") },
                makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
                activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
            let bridge = FoundationNowPlaying(player: player)
            defer {
                bridge.invalidate()
                player.stop()
            }
            player.setQueue([track], selectedIndex: 0)
            await player.selectionTask?.value
            await player.playTask?.value
            player.didDeactivateAudioSession(source: .system)
            await bridge.updateTask?.value
            XCTAssertTrue(player.isInterrupted)
            XCTAssertTrue(bridge.availability.play)
            player.play()
            XCTAssertFalse(player.isInterrupted)
        }
    #endif
}

private actor NowPlayingSourceProbe {
    private(set) var count = 0
    func resolve() -> URL {
        count += 1
        return URL(fileURLWithPath: "/synthetic")
    }
}

private actor NowPlayingHandoffProbe {
    let file: URL
    private(set) var calls = 0
    private var pending: CheckedContinuation<URL, Error>?
    private var released = false
    private let pendingEvent = XCTestExpectation(description: "Second source resolve reached")
    var isPending: Bool { pending != nil }

    init(file: URL) { self.file = file }

    func resolve() async throws -> URL {
        try Task.checkCancellation()
        calls += 1
        guard calls == 2, !released else { return file }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                pendingEvent.fulfill()
            }
        } onCancel: {
            Task { await self.cancelPending() }
        }
    }

    func waitForPending(timeout: TimeInterval = 10) async -> XCTWaiter.Result {
        await XCTWaiter.fulfillment(of: [pendingEvent], timeout: timeout)
    }

    private func cancelPending() {
        released = true
        pending?.resume(throwing: CancellationError())
        pending = nil
    }

    func complete() {
        released = true
        pending?.resume(returning: file)
        pending = nil
    }
}

@MainActor
private final class UserSeekProbe {
    var calls: [(AVPlayer, CMTime, @Sendable (Bool) -> Void)] = []

    func land(_ index: Int) {
        let (player, target, completion) = calls[index]
        player.seek(
            to: target, toleranceBefore: .zero, toleranceAfter: .zero,
            completionHandler: completion)
    }

    func complete(_ index: Int, finished: Bool) {
        calls[index].2(finished)
    }
}

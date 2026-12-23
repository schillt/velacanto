import AVFoundation
import Combine
import Foundation
import XCTest

@testable import VelacantoFoundation

@MainActor
final class FoundationPlayerTests: XCTestCase {
    private let track = FoundationItem(
        id: "synthetic", title: "", subtitle: "", kind: .track, duration: nil)

    #if os(iOS)
        private typealias SessionConfiguration = FoundationPlaybackSessionActivation.Configuration

        private enum ConfigurationProbeFailure: Error, Equatable {
            case configure, activate
        }

        @MainActor
        private final class ConfigurationProbe {
            var configuration: SessionConfiguration
            var events: [String] = []
            var configured: [SessionConfiguration] = []
            var activationCalls = 0
            var configurationFails = false
            var configurationFailsAfterMutation = false
            var results: [Result<Bool, ConfigurationProbeFailure>] = [.success(true)]
            var epoch: FoundationPlaybackSessionActivation.ConfigurationEpoch?
            var duringConfigure: (() -> Void)?
            var duringActivate: (() -> Void)?

            init(_ configuration: SessionConfiguration = .desired) {
                self.configuration = configuration
            }

            func run() async throws -> Bool {
                try await FoundationPlaybackSessionActivation.perform(
                    epoch: epoch,
                    readConfiguration: {
                        self.events.append("read")
                        return self.configuration
                    },
                    configure: { desired in
                        self.events.append("configure")
                        self.configured.append(desired)
                        if self.configurationFails { throw ConfigurationProbeFailure.configure }
                        self.configuration = desired
                        self.duringConfigure?()
                        if self.configurationFailsAfterMutation {
                            throw ConfigurationProbeFailure.configure
                        }
                    },
                    activate: {
                        self.events.append("activate")
                        self.activationCalls += 1
                        self.duringActivate?()
                        guard self.activationCalls <= self.results.count else {
                            throw ConfigurationProbeFailure.activate
                        }
                        return try self.results[self.activationCalls - 1].get()
                    })
            }
        }

        func testPlaybackSessionMatchingConfigurationSkipsSetterButStillActivates() async throws {
            let probe = ConfigurationProbe()
            let result = try await probe.run()
            XCTAssertTrue(result)
            XCTAssertEqual(probe.configured.count, 0)
            XCTAssertEqual(probe.activationCalls, 1)
            XCTAssertEqual(probe.events, ["read", "activate"])
        }

        func testPlaybackSessionFreshConfigurationReusesResumeAndRepairsLaterDrift() async throws {
            let probe = ConfigurationProbe(
                .init(category: .ambient, mode: .default, policy: .default, options: []))
            probe.results = [.success(true), .success(true), .success(true)]
            let first = try await probe.run()
            let resumed = try await probe.run()
            XCTAssertTrue(first && resumed)
            XCTAssertEqual(probe.configured, [.desired])
            XCTAssertEqual(probe.activationCalls, 2)
            XCTAssertEqual(probe.events, ["read", "configure", "activate", "read", "activate"])

            // No cached configured flag may hide an external/native configuration reset.
            probe.configuration = .init(
                category: .playback, mode: .default, policy: .longFormAudio,
                options: [.mixWithOthers])
            let afterDrift = try await probe.run()
            XCTAssertTrue(afterDrift)
            XCTAssertEqual(probe.configured, [.desired, .desired])
            XCTAssertEqual(probe.activationCalls, 3)
            XCTAssertEqual(Array(probe.events.suffix(3)), ["read", "configure", "activate"])
        }

        func testPlaybackSessionEveryConfigurationMismatchIsRepairedBeforeActivation() async throws
        {
            let mismatches: [SessionConfiguration] = [
                .init(category: .ambient, mode: .default, policy: .longFormAudio, options: []),
                .init(category: .playback, mode: .spokenAudio, policy: .longFormAudio, options: []),
                .init(category: .playback, mode: .default, policy: .default, options: []),
                .init(
                    category: .playback, mode: .default, policy: .longFormAudio,
                    options: [.mixWithOthers]),
                .init(
                    category: .playback, mode: .default, policy: .longFormAudio,
                    options: .init(rawValue: 1 << 30)),
            ]
            for configuration in mismatches {
                let probe = ConfigurationProbe(configuration)
                let result = try await probe.run()
                XCTAssertTrue(result)
                XCTAssertEqual(probe.configured, [.desired])
                XCTAssertEqual(probe.configuration, .desired)
                XCTAssertEqual(probe.activationCalls, 1)
                XCTAssertEqual(probe.events, ["read", "configure", "activate"])
            }
        }

        func testPlaybackSessionConfigurationFailureNeverAttemptsActivation() async {
            let original = SessionConfiguration(
                category: .ambient, mode: .default, policy: .default, options: [])
            let probe = ConfigurationProbe(original)
            probe.configurationFails = true
            do {
                _ = try await probe.run()
                XCTFail("Configuration failure must propagate")
            } catch {
                XCTAssertEqual(error as? ConfigurationProbeFailure, .configure)
            }
            XCTAssertEqual(probe.configuration, original)
            XCTAssertEqual(probe.configured, [.desired])
            XCTAssertEqual(probe.activationCalls, 0)
            XCTAssertEqual(probe.events, ["read", "configure"])
        }

        func testPlaybackSessionActivationDeclineAndErrorPropagateWithoutRetry() async throws {
            let original = SessionConfiguration(
                category: .ambient, mode: .default, policy: .default, options: [])
            let declined = ConfigurationProbe(original)
            declined.results = [.success(false)]
            let result = try await declined.run()
            XCTAssertFalse(result)
            XCTAssertEqual(declined.configured, [.desired])
            XCTAssertEqual(declined.activationCalls, 1)
            XCTAssertEqual(declined.events, ["read", "configure", "activate"])

            let failed = ConfigurationProbe(original)
            failed.results = [.failure(.activate)]
            do {
                _ = try await failed.run()
                XCTFail("Activation error must propagate")
            } catch {
                XCTAssertEqual(error as? ConfigurationProbeFailure, .activate)
            }
            XCTAssertEqual(failed.configured, [.desired])
            XCTAssertEqual(failed.activationCalls, 1)
            XCTAssertEqual(failed.events, ["read", "configure", "activate"])
        }

        func testPlaybackSessionLaterExplicitActivationRemainsAvailableAfterFailure() async throws {
            let probe = ConfigurationProbe()
            probe.results = [.failure(.activate), .success(true)]
            do {
                _ = try await probe.run()
                XCTFail("First activation error must propagate")
            } catch {
                XCTAssertEqual(error as? ConfigurationProbeFailure, .activate)
            }
            XCTAssertEqual(probe.activationCalls, 1, "No automatic retry")
            let result = try await probe.run()
            XCTAssertTrue(result)
            XCTAssertEqual(probe.configured.count, 0)
            XCTAssertEqual(probe.activationCalls, 2)
            XCTAssertEqual(probe.events, ["read", "activate", "read", "activate"])
        }

        func testPlaybackSessionPartiallyAppliedConfigurationFailureForcesNextMatchingAttempt()
            async throws
        {
            let epoch = FoundationPlaybackSessionActivation.ConfigurationEpoch()
            let probe = ConfigurationProbe()
            probe.epoch = epoch
            probe.results = [.success(true), .success(true), .success(true)]
            let initial = try await probe.run()
            XCTAssertTrue(initial)
            XCTAssertFalse(epoch.requiresConfiguration)
            XCTAssertEqual(probe.configured.count, 1)

            probe.configuration = .init(
                category: .ambient, mode: .default, policy: .default, options: [])
            probe.configurationFailsAfterMutation = true
            do {
                _ = try await probe.run()
                XCTFail("A partially applied setter error must propagate")
            } catch {
                XCTAssertEqual(error as? ConfigurationProbeFailure, .configure)
            }
            XCTAssertEqual(
                probe.configuration, .desired,
                "The throwing setter already changed the public getters")
            XCTAssertTrue(
                epoch.requiresConfiguration,
                "Setter failure must invalidate a previously configured epoch")
            XCTAssertEqual(probe.configured.count, 2)
            XCTAssertEqual(probe.activationCalls, 1, "A throwing setter cannot activate")

            probe.configurationFailsAfterMutation = false
            let retried = try await probe.run()
            XCTAssertTrue(retried)
            XCTAssertEqual(
                probe.configured.count, 3,
                "Matching getters cannot suppress explicit retry after a setter error")
            XCTAssertEqual(probe.activationCalls, 2)
            XCTAssertFalse(epoch.requiresConfiguration)
            XCTAssertEqual(Array(probe.events.suffix(3)), ["read", "configure", "activate"])

            let resumed = try await probe.run()
            XCTAssertTrue(resumed)
            XCTAssertEqual(
                probe.configured.count, 3,
                "Successful retry restores the same epoch; do not rotate it on each setter attempt")
            XCTAssertEqual(probe.activationCalls, 3)
            XCTAssertEqual(Array(probe.events.suffix(2)), ["read", "activate"])
        }

        func testPlaybackSessionFirstNativeEpochForcesOneConfigurationWhenMatching() async throws {
            let epoch = FoundationPlaybackSessionActivation.ConfigurationEpoch()
            let probe = ConfigurationProbe()
            probe.epoch = epoch
            probe.results = [.success(true), .success(true)]
            XCTAssertTrue(epoch.requiresConfiguration)
            let first = try await probe.run()
            XCTAssertTrue(first)
            XCTAssertFalse(epoch.requiresConfiguration)
            XCTAssertEqual(probe.configured, [.desired])
            XCTAssertEqual(probe.activationCalls, 1)

            let resumed = try await probe.run()
            XCTAssertTrue(resumed)
            XCTAssertEqual(probe.configured, [.desired])
            XCTAssertEqual(probe.activationCalls, 2)
            XCTAssertEqual(probe.events, ["read", "configure", "activate", "read", "activate"])
        }

        func testPlaybackSessionResetInvalidatesWithoutActionsUntilNextExplicitAttempt()
            async throws
        {
            let epoch = FoundationPlaybackSessionActivation.ConfigurationEpoch()
            let probe = ConfigurationProbe()
            probe.epoch = epoch
            probe.results = [.success(true), .success(true), .success(true)]
            let initial = try await probe.run()
            XCTAssertTrue(initial)
            XCTAssertFalse(epoch.requiresConfiguration)
            let events = probe.events

            epoch.invalidate()
            epoch.invalidate()
            XCTAssertTrue(epoch.requiresConfiguration)
            XCTAssertEqual(probe.events, events)
            XCTAssertEqual(probe.configured.count, 1, "Reset cannot reconfigure automatically")
            XCTAssertEqual(probe.activationCalls, 1, "Reset cannot activate or resume playback")

            let afterReset = try await probe.run()
            let laterResume = try await probe.run()
            XCTAssertTrue(afterReset && laterResume)
            XCTAssertFalse(epoch.requiresConfiguration)
            XCTAssertEqual(probe.configured, [.desired, .desired])
            XCTAssertEqual(probe.activationCalls, 3)
            XCTAssertEqual(
                probe.events,
                [
                    "read", "configure", "activate", "read", "configure", "activate", "read",
                    "activate",
                ])
        }

        func testPlaybackSessionFailedResetConfigurationStaysPendingForExplicitRetry() async throws
        {
            let epoch = FoundationPlaybackSessionActivation.ConfigurationEpoch()
            let probe = ConfigurationProbe()
            probe.epoch = epoch
            probe.results = [.success(true), .success(true)]
            let initial = try await probe.run()
            XCTAssertTrue(initial)
            epoch.invalidate()
            probe.configurationFails = true
            do {
                _ = try await probe.run()
                XCTFail("Failed post-reset configuration must propagate")
            } catch {
                XCTAssertEqual(error as? ConfigurationProbeFailure, .configure)
            }
            XCTAssertTrue(epoch.requiresConfiguration)
            XCTAssertEqual(
                probe.configuration, .desired, "Matching getters cannot consume reset invalidation")
            XCTAssertEqual(probe.configured.count, 2)
            XCTAssertEqual(probe.activationCalls, 1)

            probe.configurationFails = false
            let retried = try await probe.run()
            XCTAssertTrue(retried)
            XCTAssertFalse(epoch.requiresConfiguration)
            XCTAssertEqual(probe.configured, [.desired, .desired, .desired])
            XCTAssertEqual(probe.activationCalls, 2)
        }

        func testPlaybackSessionResetDuringConfigurationCannotBeClearedByOlderSuccess() async throws
        {
            let epoch = FoundationPlaybackSessionActivation.ConfigurationEpoch()
            let probe = ConfigurationProbe()
            probe.epoch = epoch
            probe.results = [.success(true), .success(true)]
            probe.duringConfigure = { epoch.invalidate() }
            probe.duringActivate = {
                XCTAssertTrue(
                    epoch.requiresConfiguration,
                    "Old setter success cannot restore a newer reset epoch")
            }
            let first = try await probe.run()
            XCTAssertTrue(first)
            XCTAssertTrue(epoch.requiresConfiguration)
            XCTAssertEqual(probe.configured.count, 1)
            XCTAssertEqual(probe.activationCalls, 1)

            probe.duringConfigure = nil
            probe.duringActivate = nil
            let retried = try await probe.run()
            XCTAssertTrue(retried)
            XCTAssertFalse(epoch.requiresConfiguration)
            XCTAssertEqual(probe.configured, [.desired, .desired])
            XCTAssertEqual(probe.activationCalls, 2)
        }

        func testPlaybackSessionResetDuringActivationSurvivesOlderCompletion() async throws {
            let epoch = FoundationPlaybackSessionActivation.ConfigurationEpoch()
            let probe = ConfigurationProbe()
            probe.epoch = epoch
            probe.results = [.success(true), .success(true), .success(true)]
            probe.duringActivate = {
                XCTAssertFalse(
                    epoch.requiresConfiguration,
                    "Mark successful configuration before awaiting activation")
                epoch.invalidate()
            }
            let first = try await probe.run()
            XCTAssertTrue(first)
            XCTAssertTrue(
                epoch.requiresConfiguration,
                "Older activation completion cannot clear a newer reset")
            XCTAssertEqual(probe.activationCalls, 1)

            probe.duringActivate = nil
            let afterReset = try await probe.run()
            let resumed = try await probe.run()
            XCTAssertTrue(afterReset && resumed)
            XCTAssertFalse(epoch.requiresConfiguration)
            XCTAssertEqual(probe.configured, [.desired, .desired])
            XCTAssertEqual(probe.activationCalls, 3)
        }
    #endif

    func testNewQueueReusesVisibleProjectionAndKeepsRepeatedOccurrences() {
        for refreshDuringObservation in [false, true] {
            let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
            defer { player.stop() }
            var projections = [[String]]()
            var publications = [[UUID]]()
            player.configureTrackProjection(
                project: { items in
                    if !items.isEmpty { projections.append(items.compactMap(\.playlistEntryID)) }
                    return items
                },
                observe: { [weak player] items in
                    if refreshDuringObservation, !items.isEmpty { player?.refreshTrackVisibility() }
                })
            let observation = player.$queue.dropFirst().sink { publications.append($0.map(\.id)) }
            defer { observation.cancel() }
            player.setQueue([track, track, track, track], selectedIndex: 1)
            let ids = player.persistedQueue.map(\.id)
            XCTAssertEqual(Set(ids).count, 3)
            XCTAssertEqual(player.selectedEntryID, ids.first)
            XCTAssertEqual(player.upcoming.map(\.id), Array(ids.dropFirst()))
            XCTAssertEqual(publications, [ids])
            // Resolve the requested suffix, then publish the installed queue once.
            let expected = ids.map(\.uuidString)
            XCTAssertEqual(projections, [expected, expected])
            player.refreshTrackVisibility()
            XCTAssertEqual(projections, [expected, expected, expected])
            XCTAssertEqual(publications, [ids])
        }
    }

    func testNewQueuePublishesHiddenSelectionInOrderAfterRetainedHistory() throws {
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        defer { player.stop() }
        player.configureTrackProjection(project: { Array($0.prefix(1)) })
        player.setQueue([track, track], selectedIndex: 0)
        let history = try XCTUnwrap(player.selectedEntryID)
        var publications = [[UUID]]()
        let observation = player.$queue.dropFirst().sink { publications.append($0.map(\.id)) }
        defer { observation.cancel() }
        player.setQueue([track, track], selectedIndex: 0)
        let current = try XCTUnwrap(player.selectedEntryID)
        XCTAssertNotEqual(current, history)
        XCTAssertEqual(publications, [[history, current]])
        XCTAssertEqual(player.persistedQueue.count, 3)
        XCTAssertEqual(player.history.map(\.id), [history])
        XCTAssertTrue(player.upcoming.isEmpty)
        let snapshot = FoundationPlaybackSnapshot(player: player)
        XCTAssertEqual(snapshot.entries.map(\.id), player.persistedQueue.map(\.id))
        XCTAssertEqual(snapshot.selectedEntryID, current)
        player.configureTrackProjection(project: { $0 })
        XCTAssertEqual(player.queue.map(\.id), player.persistedQueue.map(\.id))
    }

    func testInitialSavedQueueProjectsOnceAndPublishesDuplicateInOrder() {
        for revisionDuringObservation in [false, true] {
            let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
            defer { player.stop() }
            let entries = (0..<3).map { _ in FoundationQueueEntry(item: track) }
            let ids = entries.map(\.id)
            let snapshot = FoundationPlaybackSnapshot(
                entries: entries, selectedEntryID: ids[1], shuffleEnabled: true, repeatMode: .all)
            var calls = 0
            var events: [String] = []
            var subscriptions = Set<AnyCancellable>()
            player.configureTrackProjection(
                project: { items in
                    if !items.isEmpty {
                        calls += 1
                        XCTAssertEqual(items.compactMap(\.playlistEntryID), ids.map(\.uuidString))
                    }
                    return items
                },
                observe: { [weak player] items in
                    guard !items.isEmpty else { return }
                    events.append("observe")
                    if revisionDuringObservation { player?.refreshTrackVisibility() }
                })
            player.$selectedEntryID.dropFirst().sink { id in
                events.append(id == nil ? "clear" : "select")
                if let id { XCTAssertEqual(id, ids[1]) }
            }.store(in: &subscriptions)
            player.$queue.dropFirst().sink { queue in
                events.append("queue")
                XCTAssertEqual(queue.map(\.id), ids)
            }.store(in: &subscriptions)
            player.sessionChanged.sink { events.append("session") }.store(in: &subscriptions)
            XCTAssertTrue(player.restoreSavedSession(snapshot, position: 17))
            XCTAssertEqual(events, ["clear", "observe", "queue", "select", "session"])
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(player.history.map(\.id), [ids[0]])
            XCTAssertEqual(player.upcoming.map(\.id), [ids[2]])
            XCTAssertEqual(player.selectedEntryID, ids[1])
            XCTAssertEqual(player.savedPlaybackPosition, 17)
            XCTAssertEqual(player.state, .paused)
            XCTAssertNil(player.selectionTask)
            player.refreshTrackVisibility()
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(events.count, 5)
            subscriptions.removeAll()
        }
    }

    func testInitialSavedQueueAddsHiddenSelectionAfterPublishingVisibleHistory() {
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        defer { player.stop() }
        let entries = (0..<4).map { _ in FoundationQueueEntry(item: track) }
        let ids = entries.map(\.id)
        let snapshot = FoundationPlaybackSnapshot(
            entries: entries, selectedEntryID: ids[2], shuffleEnabled: false, repeatMode: .off)
        var events: [String] = []
        var queues: [[UUID]] = []
        var subscriptions = Set<AnyCancellable>()
        player.configureTrackProjection(
            project: { items in
                items.filter {
                    $0.playlistEntryID == ids[0].uuidString
                        || $0.playlistEntryID == ids[3].uuidString
                }
            },
            observe: { [weak player] _ in player?.refreshTrackVisibility() })
        player.$selectedEntryID.dropFirst().sink { id in
            events.append(id == nil ? "clear" : "select")
        }.store(in: &subscriptions)
        player.$queue.dropFirst().sink { queue in
            events.append("queue")
            queues.append(queue.map(\.id))
        }.store(in: &subscriptions)
        player.sessionChanged.sink { events.append("session") }.store(in: &subscriptions)
        XCTAssertTrue(player.restoreSavedSession(snapshot, position: 12))
        XCTAssertEqual(events, ["clear", "queue", "select", "queue", "session"])
        XCTAssertEqual(queues, [[ids[0], ids[3]], [ids[0], ids[2], ids[3]]])
        XCTAssertEqual(player.persistedQueue.map(\.id), ids)
        XCTAssertEqual(player.history.map(\.id), [ids[0]])
        XCTAssertEqual(player.upcoming.map(\.id), [ids[3]])
        XCTAssertEqual(player.selectedEntryID, ids[2])
        XCTAssertEqual(player.savedPlaybackPosition, 12)
        subscriptions.removeAll()
        // A later visibility change must still rebuild from every raw occurrence.
        player.configureTrackProjection(project: { $0 })
        XCTAssertEqual(player.queue.map(\.id), ids)
        XCTAssertEqual(player.history.map(\.id), Array(ids.prefix(2)))
    }

    func testRestoredPreviousRestartsSavedOccurrenceWithoutResolvingOrAutoplay() {
        let item = FoundationItem(
            id: "restored-previous", title: "Synthetic", subtitle: "", kind: .track, duration: 20)
        let entries = (0..<3).map { _ in FoundationQueueEntry(item: item) }
        for index in [0, 1] {
            for position in [3.001, 7.0] {
                let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
                defer { player.stop() }
                let snapshot = FoundationPlaybackSnapshot(
                    entries: entries, selectedEntryID: entries[index].id,
                    shuffleEnabled: false, repeatMode: .off)
                XCTAssertTrue(player.restoreSavedSession(snapshot, position: position))
                player.previous()
                XCTAssertEqual(player.selectedEntryID, entries[index].id)
                XCTAssertEqual(player.savedPlaybackPosition, 0)
                XCTAssertEqual(player.elapsed, 0)
                XCTAssertFalse(player.wantsPlayback)
                XCTAssertEqual(player.state, .paused)
                XCTAssertNil(player.selectionTask)
                XCTAssertNil(player.nativePlayer.currentItem)
                XCTAssertEqual(player.persistedQueue.map(\.id), entries.map(\.id))
            }
        }
    }

    func
        testExplicitAppSelectionKeepsAutoplayAndRetiredSavedPositionCannotRestartAnotherOccurrence()
    {
        let entries = (0..<3).map { _ in FoundationQueueEntry(item: track) }
        for action in ["select", "next", "previous"] {
            let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
            defer { player.stop() }
            XCTAssertTrue(
                player.restoreSavedSession(
                    FoundationPlaybackSnapshot(
                        entries: entries, selectedEntryID: entries[1].id,
                        shuffleEnabled: false, repeatMode: .off), position: 7))
            // Ordinary replacement retires the saved position before a different occurrence acts.
            player.restoreSession(
                FoundationPlaybackSnapshot(
                    entries: entries, selectedEntryID: entries[2].id,
                    shuffleEnabled: false, repeatMode: .all))
            XCTAssertNil(player.restoredSessionPresentationPosition)
            switch action {
            case "select": player.select(entries[1].id)
            case "next": player.next()
            default: player.previous()
            }
            XCTAssertEqual(player.selectedEntryID, entries[action == "next" ? 0 : 1].id)
            XCTAssertTrue(player.wantsPlayback, "Explicit app selection keeps existing autoplay")
            XCTAssertNotNil(player.selectionTask)
            XCTAssertEqual(player.persistedQueue.map(\.id), entries.map(\.id))
        }
    }

    func testPausedHandoffPreviousRestartsMatchingDeferredPositionWithoutResolution() {
        let entries = (0..<2).map { _ in FoundationQueueEntry(item: track) }
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        defer { player.stop() }
        XCTAssertTrue(
            player.continueSession(
                FoundationPlaybackSnapshot(
                    entries: entries, selectedEntryID: entries[1].id,
                    shuffleEnabled: false, repeatMode: .off), position: 7, wasPlaying: false))
        player.previous()
        XCTAssertEqual(player.selectedEntryID, entries[1].id)
        XCTAssertEqual(player.savedPlaybackPosition, 0)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertNil(player.selectionTask)
        XCTAssertNil(player.nativePlayer.currentItem)
    }

    func testSavedPlaybackRestoresPositionPausedAndResumesTheSameDuplicateOccurrence() async throws
    {
        let tone = FoundationTestTones.items[0]
        let file = try XCTUnwrap(try FoundationTestTones.resolve(tone))
        let entries = (0..<3).map { _ in FoundationQueueEntry(item: tone) }
        let snapshot = FoundationPlaybackSnapshot(
            entries: entries, selectedEntryID: entries[1].id,
            shuffleEnabled: true, repeatMode: .all)
        let resolver = SavedSessionResolutionProbe(file: file)
        var activations = 0
        let player = FoundationPlayer(
            resolve: { _ in try await resolver.resolve() },
            activateSession: { activations += 1 }, deactivateSession: {})
        player.nativePlayer.volume = 0
        defer { player.stop() }
        XCTAssertTrue(player.restoreSavedSession(snapshot, position: 3))
        XCTAssertEqual(player.state, .paused)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertEqual(player.elapsed, 3)
        XCTAssertEqual(player.savedPlaybackPosition, 3)
        XCTAssertNil(player.nativePlayer.currentItem)
        XCTAssertNil(player.selectionTask)
        XCTAssertEqual(activations, 0)
        let before = await resolver.calls
        XCTAssertEqual(before, 0)
        let playing = expectation(description: "Saved session starts after its native seek")
        let state = player.$state.filter { $0 == .playing }.first().sink { _ in playing.fulfill() }
        player.play()
        let result = await XCTWaiter.fulfillment(of: [playing], timeout: 10)
        state.cancel()
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(player.nativePlayer.currentTime().seconds, 3, accuracy: 0.5)
        XCTAssertEqual(player.selectedEntryID, entries[1].id)
        XCTAssertEqual(player.persistedQueue.map(\.id), entries.map(\.id))
        XCTAssertTrue(player.shuffleEnabled)
        XCTAssertEqual(player.repeatMode, .all)
        XCTAssertEqual(activations, 1)
    }

    func testNaturalSuccessorPublishesFreshPositionBeforeReplacingExhaustedItem() async throws {
        let tone = FoundationTestTones.items[0]
        let file = try XCTUnwrap(try FoundationTestTones.resolve(tone))
        for mode in [FoundationPlayer.RepeatMode.off, .one, .all] {
            let entries = [FoundationQueueEntry(item: tone), FoundationQueueEntry(item: tone)]
            let start = mode == .all ? 1 : 0
            let successor = mode == .off ? 1 : 0
            let queue = FoundationPlaybackSnapshot(
                entries: entries, selectedEntryID: entries[start].id, shuffleEnabled: false,
                repeatMode: mode)
            let player = FoundationPlayer(
                resolve: { _ in file }, activateSession: {}, deactivateSession: {})
            player.nativePlayer.volume = 0
            defer { player.stop() }
            XCTAssertTrue(player.restoreSavedSession(queue, position: 6.5))
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = FoundationPlaybackSessionStore(
                scope: String(repeating: "a", count: 64), root: root)
            let writer = FoundationPlaybackSessionPersistence(store: store)
            let published = XCTestExpectation(description: "Native successor published: \(mode)")
            // Capture the same full publication as FoundationApp. No later checkpoint may
            // hide the value that a relaunch immediately after this write would restore.
            player.play()
            let subscription = player.sessionChanged.first().sink {
                XCTAssertNotNil(player.nativePlayer.currentItem)
                XCTAssertGreaterThan(player.nativePlayer.currentTime().seconds, 7)
                let position = player.savedPlaybackPosition
                XCTAssertEqual(position, 0, "Published exhausted time for \(mode) before disk I/O")
                writer.submitSnapshot(
                    FoundationPlaybackSnapshot(player: player),
                    position: position)
                published.fulfill()
            }
            let result = await XCTWaiter.fulfillment(of: [published], timeout: 12)
            subscription.cancel()
            let outcome = await writer.retireAndDrain().value
            XCTAssertEqual(outcome, .saved)
            XCTAssertEqual(result, .completed)
            let record = try XCTUnwrap(store.loadRecord())
            XCTAssertEqual(record.snapshot.selectedEntryID, entries[successor].id)
            XCTAssertEqual(record.snapshot.entries.map(\.id), entries.map(\.id))
            XCTAssertEqual(record.snapshot.repeatMode, mode)
            XCTAssertTrue(player.restoreSavedSession(record.snapshot, position: record.position))
            XCTAssertEqual(player.state, .paused)
            XCTAssertEqual(player.elapsed, 0, "Exhausted native clock leaked into \(mode)")
        }
    }

    func testSavedPositionValidationLegacyDefaultAndNearEndDoNotReplaceQueue() {
        let entries = [FoundationQueueEntry(item: track), FoundationQueueEntry(item: track)]
        let snapshot = FoundationPlaybackSnapshot(
            entries: entries, selectedEntryID: entries[0].id,
            shuffleEnabled: false, repeatMode: .off)
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        defer { player.stop() }
        XCTAssertTrue(player.restoreSavedSession(snapshot, position: nil))
        XCTAssertEqual(player.elapsed, 0)
        for position in [-1, .nan, .infinity, Double(Int64.max)] {
            XCTAssertFalse(player.restoreSavedSession(snapshot, position: position))
            XCTAssertEqual(player.selectedEntryID, entries[0].id)
            XCTAssertEqual(player.persistedQueue.map(\.id), entries.map(\.id))
        }
        XCTAssertEqual(FoundationPlayer.savedResumePosition(8, duration: 8), 7.5)
        XCTAssertEqual(FoundationPlayer.savedResumePosition(500, duration: 8), 7.5)
        XCTAssertEqual(FoundationPlayer.savedResumePosition(0.1, duration: 0.2), 0)
        XCTAssertEqual(FoundationPlayer.savedResumePosition(3, duration: nil), 3)
        XCTAssertTrue(player.restoreSavedSession(snapshot, position: 3))
        let changed = FoundationPlaybackSnapshot(
            entries: entries, selectedEntryID: entries[1].id,
            shuffleEnabled: false, repeatMode: .off)
        player.restoreSession(changed)
        XCTAssertEqual(
            player.elapsed, 0, "An ordinary/Handoff restore retires local restart intent")
        XCTAssertEqual(player.selectedEntryID, entries[1].id)
    }

    func testUnavailableSavedSourceRetainsItsPositionForExplicitRetry() async throws {
        let tone = FoundationTestTones.items[0]
        let file = try XCTUnwrap(try FoundationTestTones.resolve(tone))
        let entry = FoundationQueueEntry(item: tone)
        let snapshot = FoundationPlaybackSnapshot(
            entries: [entry], selectedEntryID: entry.id, shuffleEnabled: false, repeatMode: .off)
        let resolver = SavedSessionResolutionProbe(file: file, failures: 1)
        let player = FoundationPlayer(
            resolve: { _ in try await resolver.resolve() }, activateSession: {},
            deactivateSession: {})
        player.nativePlayer.volume = 0
        defer { player.stop() }
        XCTAssertTrue(player.restoreSavedSession(snapshot, position: 3))
        let failed = expectation(description: "Unavailable saved media reports failure")
        let failure = player.$state.filter { $0 == .failed }.first().sink { _ in failed.fulfill() }
        player.play()
        let unavailable = await XCTWaiter.fulfillment(of: [failed], timeout: 5)
        failure.cancel()
        XCTAssertEqual(unavailable, .completed)
        XCTAssertEqual(player.savedPlaybackPosition, 3)
        XCTAssertEqual(player.selectedEntryID, entry.id)
        XCTAssertEqual(player.persistedQueue.map(\.id), [entry.id])
        XCTAssertFalse(player.wantsPlayback)
        let playing = expectation(description: "Explicit retry seeks before starting")
        let success = player.$state.filter { $0 == .playing }.first().sink { _ in playing.fulfill()
        }
        player.play()
        let retried = await XCTWaiter.fulfillment(of: [playing], timeout: 10)
        success.cancel()
        XCTAssertEqual(retried, .completed)
        XCTAssertEqual(player.nativePlayer.currentTime().seconds, 3, accuracy: 0.5)
        XCTAssertEqual(player.selectedEntryID, entry.id)
        let calls = await resolver.calls
        XCTAssertEqual(calls, 2)
    }

    func testSupersededSavedSeekCannotStartOrRepositionANewerOccurrence() async throws {
        let tone = FoundationTestTones.items[0]
        let file = try XCTUnwrap(try FoundationTestTones.resolve(tone))
        let entries = [FoundationQueueEntry(item: tone), FoundationQueueEntry(item: tone)]
        let snapshot = FoundationPlaybackSnapshot(
            entries: entries, selectedEntryID: entries[0].id,
            shuffleEnabled: false, repeatMode: .off)
        let probe = SavedSessionSeekProbe()
        let player = FoundationPlayer(
            resolve: { _ in file }, activateSession: {}, deactivateSession: {},
            startPlayback: { native in
                native.play()
                probe.starts += 1
                probe.unexpectedStart?.fulfill()
            },
            seekForContinuation: { _, target, completion in
                probe.target = target.seconds
                probe.completion = completion
                probe.entered.fulfill()
            })
        player.nativePlayer.volume = 0
        defer { player.stop() }
        XCTAssertTrue(player.restoreSavedSession(snapshot, position: 3))
        player.play()
        let seeking = await XCTWaiter.fulfillment(of: [probe.entered], timeout: 5)
        XCTAssertEqual(seeking, .completed)
        guard seeking == .completed else { return }
        XCTAssertEqual(probe.target, 3)
        XCTAssertEqual(probe.starts, 0)
        let playing = expectation(description: "New occurrence starts normally")
        let state = player.$state.filter { $0 == .playing }.first().sink { _ in playing.fulfill() }
        player.select(entries[1].id)
        let selected = await XCTWaiter.fulfillment(of: [playing], timeout: 10)
        state.cancel()
        XCTAssertEqual(selected, .completed)
        guard selected == .completed else { return }
        let starts = probe.starts
        let unexpected = expectation(description: "Old resume cannot start playback again")
        unexpected.isInverted = true
        probe.unexpectedStart = unexpected
        try XCTUnwrap(probe.completion)(true)
        let obsolete = await XCTWaiter.fulfillment(of: [unexpected], timeout: 0.2)
        XCTAssertEqual(obsolete, .completed)
        XCTAssertEqual(probe.starts, starts)
        XCTAssertEqual(player.selectedEntryID, entries[1].id)
        XCTAssertLessThan(player.nativePlayer.currentTime().seconds, 2)
    }

    func testPausedSavedSeekAndPauseCheckpointImmediatelyWithoutPeriodicPausedWrites() {
        let entry = FoundationQueueEntry(item: track)
        let snapshot = FoundationPlaybackSnapshot(
            entries: [entry], selectedEntryID: entry.id, shuffleEnabled: false, repeatMode: .off)
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        defer { player.stop() }
        XCTAssertTrue(player.restoreSavedSession(snapshot, position: 3))
        var checkpoints: [Double] = []
        let subscription = player.sessionCheckpointRequested.sink {
            if let position = player.savedPlaybackPosition { checkpoints.append(position) }
        }
        defer { subscription.cancel() }
        player.checkpointPlaybackSession(force: false)
        XCTAssertTrue(checkpoints.isEmpty)
        player.seek(to: 4, entryID: entry.id)
        XCTAssertEqual(checkpoints, [4])
        player.pause()
        XCTAssertEqual(checkpoints, [4, 4])
        XCTAssertEqual(player.selectedEntryID, entry.id)
        XCTAssertNil(player.nativePlayer.currentItem)
    }

    func testCheckpointScheduleHasFiveSecondCadenceAndImmediateExplicitBoundaries() {
        var schedule = FoundationPlayer.CheckpointSchedule()
        let first = UUID()
        let second = UUID()
        XCTAssertTrue(schedule.admit(occurrence: first, now: 0, force: false))
        XCTAssertFalse(schedule.admit(occurrence: first, now: 4.999, force: false))
        XCTAssertTrue(schedule.admit(occurrence: first, now: 5, force: false))
        XCTAssertTrue(schedule.admit(occurrence: first, now: 5.1, force: true))
        XCTAssertFalse(schedule.admit(occurrence: first, now: 10, force: false))
        XCTAssertTrue(schedule.admit(occurrence: second, now: 10, force: false))
        XCTAssertFalse(schedule.admit(occurrence: second, now: .nan, force: true))
        XCTAssertTrue(schedule.admit(occurrence: second, now: 15, force: false))
    }

    func testSavedSessionCheckpointBindsRevisionOccurrenceAndScopeAndCannotRecreateCleanup()
        async throws
    {
        let scope = String(repeating: "a", count: 64)
        let otherScope = String(repeating: "b", count: 64)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let entries = [FoundationQueueEntry(item: track), FoundationQueueEntry(item: track)]
        let snapshot = FoundationPlaybackSnapshot(
            entries: entries, selectedEntryID: entries[0].id,
            shuffleEnabled: false, repeatMode: .off)
        let store = FoundationPlaybackSessionStore(scope: scope, root: root)
        let record = try XCTUnwrap(store.saveRecord(snapshot, position: 1))
        XCTAssertTrue(store.saveCheckpoint(record, occurrence: entries[0].id, position: 3))
        XCTAssertEqual(try store.loadRecord()?.position, 3)
        XCTAssertFalse(store.saveCheckpoint(record, occurrence: entries[1].id, position: 7))
        XCTAssertFalse(store.saveCheckpoint(record, occurrence: entries[0].id, position: .nan))
        let refreshed = try XCTUnwrap(store.saveRecord(snapshot, position: 2))
        XCTAssertNotEqual(record.revision, refreshed.revision)
        XCTAssertEqual(try store.loadRecord()?.position, 2, "Old revision sidecar is ignored")
        XCTAssertFalse(
            FoundationPlaybackSessionStore(scope: otherScope, root: root)
                .saveCheckpoint(record, occurrence: entries[0].id, position: 7))
        let values = try store.checkpointFile.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.checkpointFile.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let cleared = await FoundationPlaybackSessionStore.clearScope(scope, root: root)
        XCTAssertTrue(cleared)
        XCTAssertFalse(store.saveCheckpoint(refreshed, occurrence: entries[0].id, position: 9))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.directory.path))
    }

    func testLocalSessionEnvelopeRejectsForeignUnknownAndOversizeWithoutDeletingSavedQueue()
        async throws
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = FoundationQueueEntry(item: track)
        let snapshot = FoundationPlaybackSnapshot(
            entries: [entry], selectedEntryID: entry.id, shuffleEnabled: false, repeatMode: .off)
        let store = FoundationPlaybackSessionStore(scope: "synthetic-a", root: root)
        _ = try XCTUnwrap(store.saveRecord(snapshot, position: 1))
        let saved = try Data(contentsOf: store.file)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        let replacements: [[String: Any]] = [
            ["version": 99], ["localSessionVersion": 99],
            ["localSessionScope": "synthetic-b"], ["localSessionPosition": -1],
        ]
        for replacement in replacements {
            var invalid = object
            for (key, value) in replacement { invalid[key] = value }
            try JSONSerialization.data(withJSONObject: invalid).write(to: store.file)
            XCTAssertThrowsError(try store.loadRecord())
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.file.path))
        }
        for key in ["localSessionVersion", "localSessionScope", "localSessionRevision"] {
            var incomplete = object
            incomplete.removeValue(forKey: key)
            try JSONSerialization.data(withJSONObject: incomplete).write(to: store.file)
            XCTAssertThrowsError(try store.loadRecord(), "Incomplete local record: \(key)")
        }
        try saved.write(to: store.file)
        try Data("invalid checkpoint".utf8).write(to: store.checkpointFile)
        XCTAssertEqual(try store.loadRecord()?.position, 1)
        XCTAssertEqual(try store.loadRecord()?.checkpointFailed, true)
        let legacy = try JSONEncoder().encode(snapshot)
        try legacy.write(to: store.file)
        let loaded = try XCTUnwrap(store.loadRecord())
        XCTAssertTrue(loaded.wasLegacy)
        XCTAssertNil(loaded.position)
        XCTAssertEqual(loaded.snapshot.entries.map(\.id), [entry.id])
        try Data(repeating: 32, count: FoundationPlaybackSessionStore.maximumBytes + 1)
            .write(to: store.file)
        XCTAssertThrowsError(try store.loadRecord())
        try saved.write(to: store.file)
        var huge = track
        huge.title = String(repeating: "T", count: FoundationPlaybackSessionStore.maximumBytes)
        let enormous = FoundationPlaybackSnapshot(
            entries: [FoundationQueueEntry(id: entry.id, item: huge)], selectedEntryID: entry.id,
            shuffleEnabled: false, repeatMode: .off)
        XCTAssertNil(store.saveRecord(enormous, position: 3))
        XCTAssertEqual(try Data(contentsOf: store.file), saved)
    }

    func testLocalRecordRemainsReadableAndRewritableByTheUnchangedLegacySnapshotCodec()
        async throws
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let entries = [FoundationQueueEntry(item: track), FoundationQueueEntry(item: track)]
        let snapshot = FoundationPlaybackSnapshot(
            entries: entries, selectedEntryID: entries[1].id,
            shuffleEnabled: true, repeatMode: .all)
        let store = FoundationPlaybackSessionStore(scope: "synthetic-a", root: root)
        let record = try XCTUnwrap(store.saveRecord(snapshot, position: 3))
        XCTAssertTrue(store.saveCheckpoint(record, occurrence: entries[1].id, position: 4))
        let bytes = try Data(contentsOf: store.file)
        // This decoder/encoder is the actual unchanged 0.7 queue implementation,
        // rather than a second schema or a test imitation of an old client.
        let oldClient = try JSONDecoder().decode(FoundationPlaybackSnapshot.self, from: bytes)
        XCTAssertTrue(oldClient.isValid)
        XCTAssertEqual(oldClient.entries.map(\.id), entries.map(\.id))
        XCTAssertEqual(oldClient.selectedEntryID, entries[1].id)
        XCTAssertTrue(oldClient.shuffleEnabled)
        XCTAssertEqual(oldClient.repeatMode, .all)
        let oldBytes = try JSONEncoder().encode(oldClient)
        let oldObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: oldBytes) as? [String: Any])
        XCTAssertFalse(oldObject.keys.contains(where: { $0.hasPrefix("localSession") }))
        try oldBytes.write(to: store.file, options: .atomic)
        let reloaded = try XCTUnwrap(store.loadRecord())
        XCTAssertTrue(reloaded.wasLegacy)
        XCTAssertNil(reloaded.position, "An old-client rewrite retires its orphaned local sidecar")
        XCTAssertEqual(reloaded.snapshot.entries.map(\.id), entries.map(\.id))
    }

    private func requirePlayerTaskCompletion(
        _ task: Task<Void, Never>?, name: String, cleanup: @MainActor () async -> Void
    ) async -> Bool {
        guard let task else { return true }
        let finished = XCTestExpectation(description: name)
        let observer = Task {
            await task.value
            finished.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            task.cancel()
            await cleanup()
            observer.cancel()
            XCTFail("\(name) did not finish within 5 seconds")
            return false
        }
        return true
    }

    func testResolutionErrorsKeepCredentialSentinelsOutOfFailureUIAndJournal() async throws {
        let token = "synthetic-error-credential-25"
        let url = try XCTUnwrap(
            URL(string: "https://playback-error.invalid/audio/master.m3u8?ApiKey=\(token)"))
        let underlying = NSError(
            domain: "synthetic-private-domain-25", code: 1,
            userInfo: [NSLocalizedDescriptionKey: url.absoluteString])
        let errors: [Error] = [
            URLError(
                .timedOut,
                userInfo: [
                    NSURLErrorFailingURLErrorKey: url,
                    NSLocalizedDescriptionKey: token,
                    NSUnderlyingErrorKey: underlying,
                ]),
            underlying,
        ]
        #if DEBUG
            #if FOUNDATION_ISOLATED_TEST_HOST
                // Exercise the actual diagnostic writer with disposable storage while
                // the isolation host's shared journal remains permanently inert.
                let journalFile = FileManager.default.temporaryDirectory
                    .appendingPathComponent("player-failure-journal-" + UUID().uuidString)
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
        for error in errors {
            let player = FoundationPlayer(
                resolve: { _ in throw error },
                makeItem: { _ in
                    XCTFail("Resolution failure must not install a native item")
                    return AVPlayerItem(asset: AVMutableComposition())
                },
                activateSession: {}, deactivateSession: {}, diagnostic: diagnostic,
                startPlayback: { _ in })
            defer { player.stop() }
            player.setQueue([track], selectedIndex: 0)
            let occurrence = try XCTUnwrap(player.selectedEntryID)
            await player.selectionTask?.value
            XCTAssertEqual(player.state, .failed)
            XCTAssertFalse(player.wantsPlayback)
            XCTAssertNil(player.nativePlayer.currentItem)
            XCTAssertEqual(player.selectedEntryID, occurrence)
            XCTAssertEqual(player.queue.map(\.item), [track])
            let message = try XCTUnwrap(player.errorMessage)
            XCTAssertEqual(message, "Playback failed. Select a track to try again.")
            for sentinel in [
                token, url.absoluteString, "playback-error.invalid", underlying.domain,
            ] {
                XCTAssertFalse(message.contains(sentinel))
            }
            #if DEBUG
                #if FOUNDATION_ISOLATED_TEST_HOST
                    XCTAssertFalse(FoundationJournal.shared.isEnabled)
                    XCTAssertEqual(FoundationJournal.shared.snapshot(), "")
                #endif
                // Normal hosts retain the production projection. Neither host clears
                // or reconfigures the shared journal.
                XCTAssertTrue(journalOwner.isEnabled)
                let journal = journalOwner.snapshot()
                let category = error is URLError ? "timeout" : "other"
                XCTAssertTrue(journal.contains("player.failure.resolution." + category))
                for sentinel in [
                    token, url.absoluteString, "playback-error.invalid", underlying.domain,
                ] {
                    XCTAssertFalse(journal.contains(sentinel))
                }
            #endif
        }
    }

    func testPlaybackProtectionFollowsLoadingPauseFailureAndStop() async throws {
        let resources = PlaybackResourceProbe()
        let player = FoundationPlayer(
            resolve: { _ in throw URLError(.unknown) },
            resolveResource: { _ in try await resources.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
        var observed: [(Bool, UInt)] = []
        player.observePlaybackProtection { observed.append(($0, $1)) }
        XCTAssertEqual(observed.last?.0, false)
        player.setQueue([track], selectedIndex: 0)
        try await resources.waitForCalls(1)
        XCTAssertEqual(observed.last?.0, true)
        player.pause()
        XCTAssertEqual(observed.last?.0, false)
        await resources.fail(0)
        guard
            await requirePlayerTaskCompletion(
                player.selectionTask, name: "player.selectionTask?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        XCTAssertEqual(observed.last?.0, false)
        player.stop()
        XCTAssertEqual(observed.last?.0, false)
        XCTAssertEqual(observed.map(\.1), observed.map(\.1).sorted())
    }

    func testOfflineModeRetiresPendingNaturalSuccessorEvenWhenLocalItemIsRetained() async throws {
        let resources = PlaybackResourceProbe()
        let player = FoundationPlayer(
            resolve: { _ in throw URLError(.unknown) },
            resolveResource: { _ in try await resources.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
        player.setQueue([track, track], selectedIndex: 0)
        let first = player.selectionTask
        try await resources.waitForCalls(1)
        await resources.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                first, name: "first?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        player.didReachEnd(try XCTUnwrap(player.nativePlayer.currentItem))
        let successor = player.selectionTask
        try await resources.waitForCalls(2)
        let occurrence = player.selectedEntryID
        player.enterOfflineMode()
        await resources.succeed(1, url: URL(string: "https://example.invalid/audio")!)
        guard
            await requirePlayerTaskCompletion(
                successor, name: "successor?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        try await resources.waitForReleases(2)
        XCTAssertNil(player.nativePlayer.currentItem)
        XCTAssertEqual(player.selectedEntryID, occurrence)
        XCTAssertNil(player.errorMessage)
        XCTAssertEqual(player.state, .idle)
        player.stop()
    }

    func testOfflineModePreservesInstalledLocalPlaybackAndReleasesRemoteWithoutError() async throws
    {
        for local in [true, false] {
            let resources = PlaybackResourceProbe()
            let player = FoundationPlayer(
                resolve: { _ in throw URLError(.unknown) },
                resolveResource: { _ in try await resources.resolve() },
                makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
                activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
            player.setQueue([track], selectedIndex: 0)
            let selection = player.selectionTask
            try await resources.waitForCalls(1)
            if local {
                await resources.succeed(0)
            } else {
                await resources.succeed(0, url: URL(string: "https://example.invalid/audio")!)
            }
            guard
                await requirePlayerTaskCompletion(
                    selection, name: "selection?",
                    cleanup: {
                        player.stop()
                        await resources.retireForTest()
                    })
            else { return }
            guard
                await requirePlayerTaskCompletion(
                    player.playTask, name: "player.playTask?",
                    cleanup: {
                        player.stop()
                        await resources.retireForTest()
                    })
            else { return }
            let item = try XCTUnwrap(player.nativePlayer.currentItem)
            let occurrence = player.selectedEntryID
            player.enterOfflineMode()
            if local {
                XCTAssertTrue(player.nativePlayer.currentItem === item)
            } else {
                XCTAssertNil(player.nativePlayer.currentItem)
                XCTAssertEqual(player.state, .idle)
                try await resources.waitForReleases(1)
            }
            XCTAssertNil(player.errorMessage)
            XCTAssertEqual(player.selectedEntryID, occurrence)
            XCTAssertEqual(player.queue.count, 1)
            player.stop()
        }
    }

    func testStreamingPolicyChangePreservesPendingAndInstalledLocalResource() async throws {
        let resources = PlaybackResourceProbe()
        let player = FoundationPlayer(
            resolve: { _ in throw URLError(.unknown) },
            resolveResource: { _ in try await resources.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
        player.setQueue([track], selectedIndex: 0)
        let selection = player.selectionTask
        try await resources.waitForCalls(1)
        player.invalidateRemoteItemForPolicyChange()
        XCTAssertFalse(selection?.isCancelled ?? true)
        await resources.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                selection, name: "selection?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        let item = try XCTUnwrap(player.nativePlayer.currentItem)
        player.invalidateRemoteItemForPolicyChange()
        XCTAssertTrue(player.nativePlayer.currentItem === item)
        XCTAssertNil(player.errorMessage)
        player.stop()
        try await resources.waitForReleases(1)
    }

    func testStreamingPolicyChangeDetachesRemoteItemButRetainsQueueOccurrence() async throws {
        let resources = PlaybackResourceProbe()
        let player = FoundationPlayer(
            resolve: { _ in throw URLError(.unknown) },
            resolveResource: { _ in try await resources.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
        player.setQueue([track], selectedIndex: 0)
        let selection = player.selectionTask
        try await resources.waitForCalls(1)
        await resources.succeed(0, url: URL(string: "https://example.invalid/audio")!)
        guard
            await requirePlayerTaskCompletion(
                selection, name: "selection?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        let selected = player.selectedEntryID
        player.invalidateRemoteItemForPolicyChange()
        XCTAssertNil(player.nativePlayer.currentItem)
        XCTAssertEqual(player.selectedEntryID, selected)
        XCTAssertEqual(player.queue.count, 1)
        XCTAssertEqual(player.state, .failed)
        try await resources.waitForReleases(1)
        player.play()
        let retry = player.selectionTask
        try await resources.waitForCalls(2)
        await resources.succeed(1)
        guard
            await requirePlayerTaskCompletion(
                retry, name: "retry?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        XCTAssertNotNil(player.nativePlayer.currentItem)
        player.stop()
        try await resources.waitForReleases(2)
    }

    func testResourceLeaseSurvivesNaturalHandoffAndReleasesOnceAfterReplacementAndStop()
        async throws
    {
        let resources = PlaybackResourceProbe()
        let player = FoundationPlayer(
            resolve: { _ in throw URLError(.unknown) },
            resolveResource: { _ in try await resources.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
        player.setQueue([track, track], selectedIndex: 0)
        let first = player.selectionTask
        try await resources.waitForCalls(1)
        await resources.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                first, name: "first?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        let oldItem = try XCTUnwrap(player.nativePlayer.currentItem)
        player.didReachEnd(oldItem)
        let successor = player.selectionTask
        try await resources.waitForCalls(2)
        XCTAssertTrue(player.nativePlayer.currentItem === oldItem)
        let retained = await resources.releases
        XCTAssertEqual(retained, [])
        await resources.succeed(1)
        guard
            await requirePlayerTaskCompletion(
                successor, name: "successor?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        try await resources.waitForReleases(1)
        XCTAssertFalse(player.nativePlayer.currentItem === oldItem)
        player.stop()
        player.stop()
        try await resources.waitForReleases(2)
        let released = await resources.releases
        XCTAssertEqual(released.sorted(), [0, 1])
        XCTAssertNil(player.nativePlayer.currentItem)
    }

    @MainActor
    private final class ResolverGate {
        var entries = 0
    }

    func testCancelledLateResourceCannotReplaceSelectionAndReleasesItsLease() async throws {
        let gate = ResolverGate()
        let resources = PlaybackResourceProbe()
        let player = FoundationPlayer(
            resolve: { _ in throw URLError(.unknown) },
            resolveResource: { _ in
                // The live resolver reads main-actor connectivity before the downloads gate.
                gate.entries += 1
                return try await resources.resolve()
            },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
        player.setQueue([track, track], selectedIndex: 0)
        let obsolete = player.selectionTask
        try await resources.waitForCalls(1)
        player.next()
        let current = player.selectionTask
        try await resources.waitForCalls(2)
        XCTAssertEqual(gate.entries, 2)
        await resources.succeed(1)
        guard
            await requirePlayerTaskCompletion(
                current, name: "current?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        let item = player.nativePlayer.currentItem
        await resources.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                obsolete, name: "obsolete?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        try await resources.waitForReleases(1)
        XCTAssertTrue(player.nativePlayer.currentItem === item)
        let released = await resources.releases
        XCTAssertEqual(released, [0])
        player.stop()
        try await resources.waitForReleases(2)
        let allReleased = await resources.releases
        XCTAssertEqual(allReleased.sorted(), [0, 1])
    }

    func testTeardownReleasesInstalledAndLateResolvingResources() async throws {
        let resources = PlaybackResourceProbe()
        var player: FoundationPlayer? = FoundationPlayer(
            resolve: { _ in throw URLError(.unknown) },
            resolveResource: { _ in try await resources.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
        player?.setQueue([track, track], selectedIndex: 0)
        let first = player?.selectionTask
        try await resources.waitForCalls(1)
        await resources.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                first, name: "first?",
                cleanup: {
                    player?.stop()
                    await resources.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player?.playTask, name: "player?.playTask?",
                cleanup: {
                    player?.stop()
                    await resources.retireForTest()
                })
        else { return }
        player?.didReachEnd(try XCTUnwrap(player?.nativePlayer.currentItem))
        let pending = player?.selectionTask
        try await resources.waitForCalls(2)
        weak let retired = player
        player = nil
        XCTAssertNil(retired)
        try await resources.waitForReleases(1)
        await resources.succeed(1)
        guard
            await requirePlayerTaskCompletion(
                pending, name: "pending?",
                cleanup: {
                    player?.stop()
                    await resources.retireForTest()
                })
        else { return }
        try await resources.waitForReleases(2)
        let released = await resources.releases
        XCTAssertEqual(released.sorted(), [0, 1])
    }

    func testNativeFailureDetachesItemBeforeReleasingResource() async throws {
        let resources = PlaybackResourceProbe()
        let player = FoundationPlayer(
            resolve: { _ in throw URLError(.unknown) },
            resolveResource: { _ in try await resources.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
        player.setQueue([track], selectedIndex: 0)
        let selection = player.selectionTask
        try await resources.waitForCalls(1)
        await resources.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                selection, name: "selection?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        let item = try XCTUnwrap(player.nativePlayer.currentItem)
        NotificationCenter.default.post(
            name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
        try await resources.waitForReleases(1)
        XCTAssertNil(player.nativePlayer.currentItem)
        XCTAssertEqual(player.state, .failed)
        player.stop()
        let released = await resources.releases
        XCTAssertEqual(released, [0])
    }

    func testFailedNaturalSuccessorReleasesRetainedResource() async throws {
        let resources = PlaybackResourceProbe()
        let player = FoundationPlayer(
            resolve: { _ in throw URLError(.unknown) },
            resolveResource: { _ in try await resources.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
        player.setQueue([track, track], selectedIndex: 0)
        let first = player.selectionTask
        try await resources.waitForCalls(1)
        await resources.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                first, name: "first?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        player.didReachEnd(try XCTUnwrap(player.nativePlayer.currentItem))
        let successor = player.selectionTask
        try await resources.waitForCalls(2)
        await resources.fail(1)
        guard
            await requirePlayerTaskCompletion(
                successor, name: "successor?",
                cleanup: {
                    player.stop()
                    await resources.retireForTest()
                })
        else { return }
        try await resources.waitForReleases(1)
        XCTAssertEqual(player.state, .failed)
        XCTAssertNil(player.nativePlayer.currentItem)
        player.stop()
        let released = await resources.releases
        XCTAssertEqual(released, [0])
    }

    #if os(macOS)
        func testPlayerVolumeRejectsNonfiniteClampsAndDoesNotTouchPlaybackOwnership() async throws {
            let resolution = PlayerResolutionProbe()
            var sessionCalls = 0
            let player = FoundationPlayer(
                resolve: { _ in try await resolution.resolve() },
                activateSession: { sessionCalls += 1 }, deactivateSession: { sessionCalls += 1 })
            player.setQueue([track, track], selectedIndex: 0)
            let selection = try XCTUnwrap(player.selectionTask)
            guard await resolution.waitForCalls(1) else {
                player.stop()
                XCTFail("resolution did not enter call 1 within 5 seconds")
                return
            }
            let native = player.nativePlayer
            let occurrence = player.selectedEntryID
            let queue = player.queue
            let state = player.state
            let intent = player.wantsPlayback
            let elapsed = player.elapsed
            player.playerVolume = 0.35
            XCTAssertEqual(player.playerVolume, 0.35, accuracy: 0.0001)
            for invalid in [Double.nan, .infinity, -.infinity] { player.playerVolume = invalid }
            XCTAssertEqual(player.playerVolume, 0.35, accuracy: 0.0001)
            player.playerVolume = -2
            XCTAssertEqual(player.nativePlayer.volume, 0)
            player.playerVolume = 2
            XCTAssertEqual(player.nativePlayer.volume, 1)
            player.playerVolume = 0.4
            XCTAssertTrue(player.nativePlayer === native)
            XCTAssertNil(player.nativePlayer.currentItem)
            XCTAssertEqual(player.selectedEntryID, occurrence)
            XCTAssertEqual(player.queue, queue)
            XCTAssertEqual(player.state, state)
            XCTAssertEqual(player.wantsPlayback, intent)
            XCTAssertEqual(player.elapsed, elapsed)
            XCTAssertFalse(selection.isCancelled)
            XCTAssertEqual(sessionCalls, 0)
            let count = await resolution.count
            XCTAssertEqual(count, 1)
            await resolution.fail(0)
            guard
                await requirePlayerTaskCompletion(
                    selection, name: "selection",
                    cleanup: {
                        player.stop()
                        await resolution.retireForTest()
                    })
            else { return }
            player.setQueue([track], selectedIndex: 0)
            let replacement = try XCTUnwrap(player.selectionTask)
            guard await resolution.waitForCalls(2) else {
                player.stop()
                XCTFail("resolution did not enter call 2 within 5 seconds")
                return
            }
            XCTAssertEqual(player.playerVolume, 0.4, accuracy: 0.0001)
            await resolution.fail(1)
            guard
                await requirePlayerTaskCompletion(
                    replacement, name: "replacement",
                    cleanup: {
                        player.stop()
                        await resolution.retireForTest()
                    })
            else { return }
        }
    #endif

    func testDiagnosticTonesAreBoundedDistinctPCMWithoutArtwork() throws {
        let items = FoundationTestTones.items
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(Set(items.map(\.id)).count, 3)
        var payloads: [Data] = []
        for index in items.indices {
            let item = items[index]
            XCTAssertNil(item.album)
            XCTAssertNil(item.primaryImageTag)
            XCTAssertNil(item.isFavorite)
            let data = FoundationTestTones.wave(index: index)
            XCTAssertEqual(data.count, 44 + 22_050 * 8 * 2)
            XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
            let samples = stride(from: 44, to: data.count, by: 2).map {
                Int(Int16(bitPattern: UInt16(data[$0]) | UInt16(data[$0 + 1]) << 8))
            }
            XCTAssertGreaterThan(samples.map { abs($0) }.max() ?? 0, 2_000)
            XCTAssertLessThanOrEqual(samples.map { abs($0) }.max() ?? 0, 2_622)
            XCTAssertEqual(samples.first, 0)
            XCTAssertEqual(samples.last, 0)
            payloads.append(data)
        }
        XCTAssertNotEqual(payloads[0], payloads[1])
        XCTAssertNotEqual(payloads[1], payloads[2])
        XCTAssertNil(try FoundationTestTones.resolve(track))
    }

    func testDiagnosticNativeQueueCompletesEveryOccurrenceWithoutManualAdvance() async throws {
        let player = FoundationPlayer(
            resolve: { item in
                guard let url = try FoundationTestTones.resolve(item) else {
                    throw URLError(.unsupportedURL)
                }
                return url
            }, activateSession: {}, deactivateSession: {})
        player.nativePlayer.volume = 0  // Automated evidence is native completion, not audibility.
        defer { player.stop() }
        let ended = XCTestExpectation(description: "Three native tone items finish")
        var selections: [UUID] = []
        let selection = player.$selectedEntryID.compactMap { $0 }.sink { selections.append($0) }
        let state = player.$state.filter { $0 == .ended }.first().sink { _ in ended.fulfill() }
        defer {
            selection.cancel()
            state.cancel()
        }
        player.setQueue(FoundationTestTones.items, selectedIndex: 0)
        let expected = player.queue.map(\.id)
        let result = await XCTWaiter.fulfillment(of: [ended], timeout: 40)
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(selections, expected)
        XCTAssertFalse(player.wantsPlayback)
    }

    func testPauseDuringActivationSuppressesLateNativeStart() async {
        let session = SessionOperationProbe()
        var starts = 0
        let player = FoundationPlayer(
            resolve: { _ in URL(fileURLWithPath: "/synthetic") },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: { try await session.run("activate") }, deactivateSession: {},
            startPlayback: { _ in starts += 1 })
        var protected = false
        player.observePlaybackProtection {
            protected = $0
            _ = $1
        }
        player.setQueue([track], selectedIndex: 0)
        guard await session.waitForCalls(1) else {
            player.stop()
            XCTFail("session did not enter call 1 within 5 seconds")
            return
        }
        let activation = player.playTask
        XCTAssertTrue(protected)
        player.pause()
        XCTAssertFalse(protected)
        await session.finish(0)
        guard
            await requirePlayerTaskCompletion(
                activation, name: "activation?",
                cleanup: {
                    player.stop()
                    await session.retireForTest()
                })
        else { return }
        XCTAssertFalse(protected)
        XCTAssertEqual(starts, 0)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertEqual(player.state, .paused)
        player.stop()
        guard
            await requirePlayerTaskCompletion(
                player.sessionTask, name: "player.sessionTask?",
                cleanup: {
                    player.stop()
                    await session.retireForTest()
                })
        else { return }
    }

    func testStopThenNewSelectionSerializesActivationDeactivationAndStart() async {
        let session = SessionOperationProbe()
        var starts = 0
        let player = FoundationPlayer(
            resolve: { _ in URL(fileURLWithPath: "/synthetic") },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: { try await session.run("activate") },
            deactivateSession: { try await session.run("deactivate") },
            startPlayback: { _ in starts += 1 })
        player.setQueue([track], selectedIndex: 0)
        guard await session.waitForCalls(1) else {
            player.stop()
            XCTFail("session did not enter call 1 within 5 seconds")
            return
        }
        player.stop()
        player.setQueue([track], selectedIndex: 0)
        let selected = player.selectedEntryID
        await session.finish(0)
        guard await session.waitForCalls(2) else {
            player.stop()
            XCTFail("session did not enter call 2 within 5 seconds")
            return
        }
        let beforeDeactivation = await session.events
        XCTAssertEqual(beforeDeactivation, ["activate", "deactivate"])
        XCTAssertEqual(starts, 0)
        await session.finish(1)
        guard await session.waitForCalls(3) else {
            player.stop()
            XCTFail("session did not enter call 3 within 5 seconds")
            return
        }
        let activation = player.playTask
        await session.finish(2)
        guard
            await requirePlayerTaskCompletion(
                activation, name: "activation?",
                cleanup: {
                    player.stop()
                    await session.retireForTest()
                })
        else { return }
        let events = await session.events
        XCTAssertEqual(events, ["activate", "deactivate", "activate"])
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(player.selectedEntryID, selected)
        player.stop()
        guard await session.waitForCalls(4) else {
            player.stop()
            XCTFail("session did not enter call 4 within 5 seconds")
            return
        }
        await session.finish(3)
        guard
            await requirePlayerTaskCompletion(
                player.sessionTask, name: "player.sessionTask?",
                cleanup: {
                    player.stop()
                    await session.retireForTest()
                })
        else { return }
    }

    func testRetiringPlayerDeactivationPrecedesNewAccountOwnerActivation() async {
        let session = SessionOperationProbe()
        var oldStarts = 0
        var newStarts = 0
        let oldPlayer = FoundationPlayer(
            resolve: { _ in URL(fileURLWithPath: "/synthetic") },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: { try await session.run("oldActivate") },
            deactivateSession: { try await session.run("oldDeactivate") },
            startPlayback: { _ in oldStarts += 1 })
        let newPlayer = FoundationPlayer(
            resolve: { _ in URL(fileURLWithPath: "/synthetic") },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: { try await session.run("newActivate") }, deactivateSession: {},
            startPlayback: { _ in newStarts += 1 })
        oldPlayer.setQueue([track], selectedIndex: 0)
        guard await session.waitForCalls(1) else {
            oldPlayer.stop()
            newPlayer.stop()
            XCTFail("session did not enter call 1 within 5 seconds")
            return
        }
        oldPlayer.stop()
        newPlayer.setQueue([track], selectedIndex: 0)
        await session.finish(0)
        guard await session.waitForCalls(2) else {
            oldPlayer.stop()
            newPlayer.stop()
            XCTFail("session did not enter call 2 within 5 seconds")
            return
        }
        XCTAssertEqual(newStarts, 0)
        await session.finish(1)
        guard await session.waitForCalls(3) else {
            oldPlayer.stop()
            newPlayer.stop()
            XCTFail("session did not enter call 3 within 5 seconds")
            return
        }
        let activation = newPlayer.playTask
        await session.finish(2)
        guard
            await requirePlayerTaskCompletion(
                activation, name: "activation?",
                cleanup: {
                    oldPlayer.stop()
                    newPlayer.stop()
                    await session.retireForTest()
                })
        else { return }
        let events = await session.events
        XCTAssertEqual(events, ["oldActivate", "oldDeactivate", "newActivate"])
        XCTAssertEqual(oldStarts, 0)
        XCTAssertEqual(newStarts, 1)
        newPlayer.stop()
        guard
            await requirePlayerTaskCompletion(
                newPlayer.sessionTask, name: "newPlayer.sessionTask?",
                cleanup: {
                    oldPlayer.stop()
                    newPlayer.stop()
                    await session.retireForTest()
                })
        else { return }
    }

    func testNativeRateDiagnosticDropsUnrecognizedPayloads() {
        XCTAssertEqual(FoundationPlayer.rateCategory(nil), "absent")
        XCTAssertEqual(FoundationPlayer.rateCategory("private payload"), "other")
        XCTAssertEqual(
            FoundationPlayer.rateCategory(
                AVPlayer.RateDidChangeReason.audioSessionInterrupted.rawValue), "interrupted")
        XCTAssertEqual(
            FoundationPlayer.rateCategory(AVPlayer.RateDidChangeReason.appBackgrounded.rawValue),
            "backgrounded")
        XCTAssertEqual(
            FoundationPlayer.rateCategory(AVPlayer.RateDidChangeReason.setRateFailed.rawValue),
            "rejected")
    }

    #if DEBUG && os(iOS)
        func testSessionDiagnosticCategoriesDiscardUnknownPayloads() {
            XCTAssertEqual(FoundationPlayer.routeCategory(nil), "unknown")
            XCTAssertEqual(FoundationPlayer.routeCategory(UInt.max), "unknown")
            XCTAssertEqual(
                FoundationPlayer.routeCategory(
                    AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue), "unavailable")
            XCTAssertEqual(
                FoundationPlayer.routeCategory(AVAudioSession.RouteChangeReason.override.rawValue),
                "override")
            XCTAssertEqual(FoundationPlayer.deactivationCategory(.app), "app")
            XCTAssertEqual(FoundationPlayer.deactivationCategory(.system), "system")
            XCTAssertEqual(FoundationPlayer.interruptionCategory(nil), "absent")
            XCTAssertEqual(
                FoundationPlayer.interruptionCategory(.routeDisconnected), "routeDisconnected")
            XCTAssertEqual(FoundationPlayer.resumptionCategory(nil), "absent")
            XCTAssertEqual(FoundationPlayer.resumptionCategory(.shouldResume), "recommended")
            XCTAssertEqual(FoundationPlayer.resumptionCategory(.shouldNotResume), "notRecommended")
        }

        func testDiagnosticRouteNotificationDoesNotChangePlaybackIntent() async {
            let player = FoundationPlayer(
                resolve: { _ in URL(fileURLWithPath: "/synthetic") },
                makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
                activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
            player.setQueue([track], selectedIndex: 0)
            await player.selectionTask?.value
            await player.playTask?.value
            let before = player.wantsPlayback
            NotificationCenter.default.post(
                name: AVAudioSession.routeChangeNotification,
                object: AVAudioSession.sharedInstance(),
                userInfo: [
                    AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason
                        .oldDeviceUnavailable.rawValue
                ])
            XCTAssertEqual(player.wantsPlayback, before)
            player.stop()
        }
    #endif

    #if os(iOS)
        func testSystemInterruptionDuringActivationCannotStartAudio() async {
            let session = SessionOperationProbe()
            var starts = 0
            let player = FoundationPlayer(
                resolve: { _ in URL(fileURLWithPath: "/synthetic") },
                makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
                activateSession: { try await session.run("activate") }, deactivateSession: {},
                startPlayback: { _ in starts += 1 })
            player.setQueue([track], selectedIndex: 0)
            guard await session.waitForCalls(1) else {
                player.stop()
                XCTFail("session did not enter call 1 within 5 seconds")
                return
            }
            let activation = player.playTask
            player.didDeactivateAudioSession(source: .system)
            await session.finish(0)
            guard
                await requirePlayerTaskCompletion(
                    activation, name: "activation?",
                    cleanup: {
                        player.stop()
                        await session.retireForTest()
                    })
            else { return }
            XCTAssertEqual(starts, 0)
            XCTAssertFalse(player.wantsPlayback)
            player.stop()
            guard
                await requirePlayerTaskCompletion(
                    player.sessionTask, name: "player.sessionTask?",
                    cleanup: {
                        player.stop()
                        await session.retireForTest()
                    })
            else { return }
        }
    #endif

    #if os(iOS)
        private func sessionDenialPlayer(_ probe: SessionDenialProbe) -> FoundationPlayer {
            FoundationPlayer(
                resolve: { _ in URL(fileURLWithPath: "/synthetic") },
                makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
                activateSession: { try probe.activate() }, deactivateSession: {},
                startPlayback: { _ in probe.starts += 1 })
        }

        private func finishSessionSelection(_ player: FoundationPlayer) async -> Bool {
            guard
                await requirePlayerTaskCompletion(
                    player.selectionTask, name: "session selection", cleanup: { player.stop() }
                )
            else { return false }
            guard
                await requirePlayerTaskCompletion(
                    player.playTask, name: "session activation", cleanup: { player.stop() }
                )
            else { return false }
            return true
        }

        func testTemporarySessionDenialResumesSameItemOnceAndRetainsProtection() async throws {
            let probe = SessionDenialProbe()
            let player = sessionDenialPlayer(probe)
            var protected = false
            player.observePlaybackProtection { value, _ in protected = value }
            player.setQueue([track], selectedIndex: 0)
            guard await finishSessionSelection(player) else { return }
            let item = try XCTUnwrap(player.nativePlayer.currentItem)
            let occurrence = player.selectedEntryID
            XCTAssertEqual(player.state, .waiting)
            XCTAssertTrue(player.wantsPlayback)
            XCTAssertTrue(protected)
            XCTAssertNil(player.errorMessage)
            player.didReceiveSessionResumption(.shouldResume)
            player.didReceiveSessionResumption(.shouldResume)
            await player.playTask?.value
            XCTAssertEqual(probe.calls, 2)
            XCTAssertEqual(probe.starts, 1)
            XCTAssertEqual(player.selectedEntryID, occurrence)
            XCTAssertTrue(player.nativePlayer.currentItem === item)
            player.stop()
            await player.sessionTask?.value
        }

        func testSessionRecommendationCannotRevivePausedStoppedOrReplacedSelection() async {
            for action in 0..<3 {
                let probe = SessionDenialProbe()
                let player = sessionDenialPlayer(probe)
                player.setQueue([track, track], selectedIndex: 0)
                guard await finishSessionSelection(player) else { return }
                if action == 0 { player.pause() }
                if action == 1 { player.stop() }
                if action == 2 {
                    player.next()
                    guard await finishSessionSelection(player) else { return }
                }
                let calls = probe.calls
                let starts = probe.starts
                player.didReceiveSessionResumption(.shouldResume)
                await player.playTask?.value
                XCTAssertEqual(probe.calls, calls)
                XCTAssertEqual(probe.starts, starts)
                if action != 2 { XCTAssertFalse(player.wantsPlayback) }
                player.stop()
                await player.sessionTask?.value
            }
        }

        func testSecondTemporarySessionDenialIsTerminalUntilFreshExplicitPlay() async {
            let probe = SessionDenialProbe()
            probe.denials = 2
            let player = sessionDenialPlayer(probe)
            player.setQueue([track], selectedIndex: 0)
            guard await finishSessionSelection(player) else { return }
            player.didReceiveSessionResumption(.shouldResume)
            await player.playTask?.value
            XCTAssertEqual(player.state, .failed)
            player.didReceiveSessionResumption(.shouldResume)
            await player.playTask?.value
            XCTAssertEqual(probe.calls, 2)
            XCTAssertEqual(probe.starts, 0)
            player.play()
            guard await finishSessionSelection(player) else { return }
            XCTAssertEqual(probe.calls, 3)
            XCTAssertEqual(probe.starts, 1)
            player.stop()
            await player.sessionTask?.value
        }

        func testDeniedAlbumStartWaitsForFreshRecommendationAndResumesInstalledOccurrence()
            async
            throws
        {
            let probe = SessionDenialProbe()
            probe.error = NSError(
                domain: NSOSStatusErrorDomain,
                code: AVAudioSession.ErrorCode.cannotStartPlaying.rawValue)
            let player = sessionDenialPlayer(probe)
            // A prior recommendation cannot authorize this album's later start.
            player.didReceiveSessionResumption(.shouldResume)
            player.setQueue([track, track, track], selectedIndex: 0)
            guard await finishSessionSelection(player) else { return }
            let item = try XCTUnwrap(player.nativePlayer.currentItem)
            let occurrence = player.selectedEntryID
            XCTAssertEqual(player.state, .waiting)
            XCTAssertTrue(player.wantsPlayback)
            XCTAssertNil(player.errorMessage)
            XCTAssertEqual(probe.calls, 1)
            XCTAssertEqual(probe.starts, 0)
            player.didReceiveSessionResumption(.shouldResume)
            await player.playTask?.value
            XCTAssertEqual(probe.calls, 2)
            XCTAssertEqual(probe.starts, 1)
            XCTAssertEqual(player.selectedEntryID, occurrence)
            XCTAssertTrue(player.nativePlayer.currentItem === item)
            XCTAssertEqual(player.queue.count, 3)
            player.didReceiveSessionResumption(.shouldResume)
            XCTAssertEqual(probe.calls, 2)
            player.stop()
            await player.sessionTask?.value
        }

        func testStartNotAllowedRecommendationHonorsCancellationAndSecondDenial() async {
            for action in 0..<5 {
                let probe = SessionDenialProbe()
                probe.error = NSError(
                    domain: NSOSStatusErrorDomain,
                    code: AVAudioSession.ErrorCode.cannotStartPlaying.rawValue)
                probe.denials = 2
                let player = sessionDenialPlayer(probe)
                player.setQueue([track, track], selectedIndex: 0)
                guard await finishSessionSelection(player) else { return }
                if action == 0 { player.pause() }
                if action == 1 { player.stop() }
                if action == 2 {
                    player.next()
                    guard await finishSessionSelection(player) else { return }
                    player.pause()
                }
                if action == 3 { player.didReceiveSessionResumption(.shouldNotResume) }
                let calls = probe.calls
                player.didReceiveSessionResumption(.shouldResume)
                await player.playTask?.value
                if action == 4 {
                    XCTAssertEqual(probe.calls, calls + 1)
                    XCTAssertEqual(player.state, .failed)
                } else {
                    XCTAssertEqual(probe.calls, calls)
                    XCTAssertFalse(player.wantsPlayback)
                }
                player.didReceiveSessionResumption(.shouldResume)
                XCTAssertEqual(probe.starts, 0)
                player.stop()
                await player.sessionTask?.value
            }
        }

        func testUnknownSessionErrorsAndWrongDomainAreTerminal() async {
            for error in [
                NSError(
                    domain: NSOSStatusErrorDomain,
                    code: AVAudioSession.ErrorCode.mediaServicesFailed.rawValue),
                NSError(
                    domain: "synthetic-private-domain",
                    code: AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue),
                NSError(
                    domain: "synthetic-private-domain",
                    code: AVAudioSession.ErrorCode.cannotStartPlaying.rawValue),
            ] {
                let probe = SessionDenialProbe()
                probe.error = error
                let player = sessionDenialPlayer(probe)
                player.setQueue([track], selectedIndex: 0)
                guard await finishSessionSelection(player) else { return }
                XCTAssertEqual(player.state, .failed)
                player.didReceiveSessionResumption(.shouldResume)
                await player.playTask?.value
                XCTAssertEqual(probe.calls, 1)
                player.stop()
                await player.sessionTask?.value
            }
        }

        func testOldRecommendationDoesNotAuthorizeNewDenialAndSuppressionCancelsIt() async {
            let probe = SessionDenialProbe()
            let player = sessionDenialPlayer(probe)
            player.didReceiveSessionResumption(.shouldResume)
            player.setQueue([track], selectedIndex: 0)
            guard await finishSessionSelection(player) else { return }
            XCTAssertEqual(player.state, .waiting)
            XCTAssertEqual(probe.calls, 1)
            player.didReceiveSessionResumption(.shouldNotResume)
            player.didReceiveSessionResumption(.shouldResume)
            await player.playTask?.value
            XCTAssertFalse(player.wantsPlayback)
            XCTAssertEqual(probe.calls, 1)
            player.stop()
            await player.sessionTask?.value
        }

        func testRecommendationDuringActivationIsAppliedAfterTemporaryDenial() async {
            let probe = SessionDenialProbe()
            let player = sessionDenialPlayer(probe)
            probe.beforeDenial = { [weak player] in
                player?.didReceiveSessionResumption(.shouldResume)
            }
            player.setQueue([track], selectedIndex: 0)
            guard await finishSessionSelection(player) else { return }
            await player.playTask?.value
            XCTAssertEqual(probe.calls, 2)
            XCTAssertEqual(probe.starts, 1)
            player.stop()
            await player.sessionTask?.value
        }

        func testTemporaryActivationResultAfterPauseOrReplacementCannotRestoreOldRequest() async {
            for replace in [false, true] {
                let activation = SessionOperationProbe()
                var starts = 0
                var calls = 0
                let player = FoundationPlayer(
                    resolve: { _ in URL(fileURLWithPath: "/synthetic") },
                    makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
                    activateSession: {
                        calls += 1
                        if calls == 1 {
                            try await activation.run("activate")
                            throw NSError(
                                domain: NSOSStatusErrorDomain,
                                code: AVAudioSession.ErrorCode.siriIsRecording.rawValue)
                        }
                    }, deactivateSession: {}, startPlayback: { _ in starts += 1 })
                player.setQueue([track, track], selectedIndex: 0)
                guard await activation.waitForCalls(1) else {
                    player.stop()
                    XCTFail("activation did not enter call 1 within 5 seconds")
                    return
                }
                let obsolete = player.playTask
                if replace { player.next() } else { player.pause() }
                player.didReceiveSessionResumption(.shouldResume)
                await activation.finish(0)
                guard
                    await requirePlayerTaskCompletion(
                        obsolete, name: "obsolete?",
                        cleanup: {
                            player.stop()
                            await activation.retireForTest()
                        })
                else { return }
                guard await finishSessionSelection(player) else { return }
                XCTAssertNotEqual(player.state, .failed)
                XCTAssertEqual(starts, replace ? 1 : 0)
                XCTAssertEqual(calls, replace ? 2 : 1)
                player.stop()
                guard
                    await requirePlayerTaskCompletion(
                        player.sessionTask, name: "player.sessionTask?",
                        cleanup: {
                            player.stop()
                            await activation.retireForTest()
                        })
                else { return }
            }
        }

        func testNativeFailureWhileSessionDeferredRemainsTerminal() async throws {
            let probe = SessionDenialProbe()
            let player = sessionDenialPlayer(probe)
            player.setQueue([track], selectedIndex: 0)
            guard await finishSessionSelection(player) else { return }
            let item = try XCTUnwrap(player.nativePlayer.currentItem)
            let failed = expectation(description: "Native item failed")
            let subscription = player.$state.filter { $0 == .failed }.first().sink { _ in
                failed.fulfill()
            }
            NotificationCenter.default.post(
                name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            await fulfillment(of: [failed], timeout: 2)
            subscription.cancel()
            player.didReceiveSessionResumption(.shouldResume)
            await player.playTask?.value
            XCTAssertEqual(player.state, .failed)
            XCTAssertEqual(probe.calls, 1)
            XCTAssertEqual(probe.starts, 0)
            XCTAssertNil(player.nativePlayer.currentItem)
            player.stop()
            await player.sessionTask?.value
        }

        func testSessionErrorDiagnosticsAllowOnlyKnownDomainAndCategory() {
            for code in [
                AVAudioSession.ErrorCode.siriIsRecording,
                .insufficientPriority, .cannotInterruptOthers, .cannotStartPlaying,
            ] {
                for domain in [NSOSStatusErrorDomain, "AVAudioSessionErrorDomain"] {
                    XCTAssertNotEqual(
                        FoundationPlayer.sessionActivationCategory(
                            NSError(domain: domain, code: code.rawValue)), "other")
                }
            }
            XCTAssertEqual(FoundationPlayer.sessionErrorDomain("private-value"), "other")
        }
    #endif

    func testObsoleteActivationFailureCannotFailReplacementSelection() async {
        let session = SessionOperationProbe()
        var starts = 0
        let player = FoundationPlayer(
            resolve: { _ in URL(fileURLWithPath: "/synthetic") },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: { try await session.run("activate") }, deactivateSession: {},
            startPlayback: { _ in starts += 1 })
        player.setQueue([track, track], selectedIndex: 0)
        guard await session.waitForCalls(1) else {
            player.stop()
            XCTFail("session did not enter call 1 within 5 seconds")
            return
        }
        player.next()
        await session.finish(0, failing: true)
        guard await session.waitForCalls(2) else {
            player.stop()
            XCTFail("session did not enter call 2 within 5 seconds")
            return
        }
        XCTAssertNotEqual(player.state, .failed)
        let activation = player.playTask
        await session.finish(1, failing: true)
        guard
            await requirePlayerTaskCompletion(
                activation, name: "activation?",
                cleanup: {
                    player.stop()
                    await session.retireForTest()
                })
        else { return }
        XCTAssertEqual(player.state, .failed)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertEqual(starts, 0)
        player.stop()
        guard
            await requirePlayerTaskCompletion(
                player.sessionTask, name: "player.sessionTask?",
                cleanup: {
                    player.stop()
                    await session.retireForTest()
                })
        else { return }
    }

    private func player(_ resolver: PlayerResolutionProbe) -> FoundationPlayer {
        FoundationPlayer(
            resolve: { _ in try await resolver.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in }
        )
    }

    func testNativeSilentWAVPublishesPlayingAndStopReleasesItem() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        try Self.silentWAV().write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }

        // Real native item construction, loading and play; only audio-session
        // configuration is bypassed. PCM samples are all zero (digital silence).
        let player = FoundationPlayer(
            resolve: { _ in file }, activateSession: {}, deactivateSession: {}
        )
        defer { player.stop() }
        let playing = XCTestExpectation(description: "Native player publishes playing")
        let subscription = player.$state.filter { $0 == .playing }.first().sink { _ in
            playing.fulfill()
        }
        defer { subscription.cancel() }

        player.setQueue([track], selectedIndex: 0)
        XCTAssertEqual(player.state, .loading)
        XCTAssertNotEqual(player.state, .playing)
        let result = await XCTWaiter.fulfillment(of: [playing], timeout: 10)
        XCTAssertEqual(result, .completed, "Native silent playback did not reach playing")
        XCTAssertEqual(player.nativePlayer.timeControlStatus, .playing)
        XCTAssertEqual(player.nativePlayer.currentItem?.status, .readyToPlay)
        player.togglePlayback()
        await player.playTask?.value
        let entryID = try XCTUnwrap(player.selectedEntryID)
        for target in [2.0, 0.5, 4.0] {
            let landed = XCTestExpectation(description: "Native seek publishes requested position")
            let positionSubscription = player.$elapsed.filter { abs($0 - target) < 0.1 }.first()
                .sink { _ in
                    landed.fulfill()
                }
            player.seek(to: target, entryID: entryID)
            let seekResult = await XCTWaiter.fulfillment(of: [landed], timeout: 5)
            positionSubscription.cancel()
            XCTAssertEqual(seekResult, .completed)
            XCTAssertEqual(player.nativePlayer.currentTime().seconds, target, accuracy: 0.1)
            XCTAssertEqual(player.state, .paused)
        }
        let restarted = XCTestExpectation(description: "Previous restarts current occurrence")
        let restartSubscription = player.$elapsed.filter { $0 < 0.1 }.first().sink { _ in
            restarted.fulfill()
        }
        player.previous()
        let restartResult = await XCTWaiter.fulfillment(of: [restarted], timeout: 5)
        restartSubscription.cancel()
        XCTAssertEqual(restartResult, .completed)
        XCTAssertEqual(player.selectedEntryID, entryID)
        XCTAssertEqual(player.state, .paused)
        player.stop()
        XCTAssertEqual(player.state, .idle)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertNil(player.nativePlayer.currentItem)
    }

    #if os(iOS)
        func testSystemDeactivationPausesNativePlaybackAndRetainsItem() async throws {
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
            try Self.silentWAV().write(to: file, options: .atomic)
            defer { try? FileManager.default.removeItem(at: file) }
            let player = FoundationPlayer(
                resolve: { _ in file }, activateSession: {}, deactivateSession: {})
            defer { player.stop() }
            let playing = XCTestExpectation(description: "Native playback started")
            let subscription = player.$state.filter { $0 == .playing }.first().sink { _ in
                playing.fulfill()
            }
            defer { subscription.cancel() }
            player.setQueue([track], selectedIndex: 0)
            let result = await XCTWaiter.fulfillment(of: [playing], timeout: 10)
            XCTAssertEqual(result, .completed)
            let item = try XCTUnwrap(player.nativePlayer.currentItem)
            let selected = player.selectedEntryID

            player.didDeactivateAudioSession(source: .system)

            XCTAssertFalse(player.wantsPlayback)
            XCTAssertEqual(player.state, .paused)
            XCTAssertEqual(player.nativePlayer.rate, 0)
            XCTAssertTrue(player.nativePlayer.currentItem === item)
            XCTAssertEqual(player.selectedEntryID, selected)
        }

        func testSystemDeactivationBeforeResolutionPreventsLateAutomaticStart() async {
            let resolver = PlayerResolutionProbe()
            var starts = 0
            let player = FoundationPlayer(
                resolve: { _ in try await resolver.resolve() },
                makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
                activateSession: {}, deactivateSession: {}, startPlayback: { _ in starts += 1 })
            defer { player.stop() }
            player.setQueue([track], selectedIndex: 0)
            let selection = player.selectionTask
            guard await resolver.waitForCalls(1) else {
                XCTFail("resolver did not enter call 1 within 5 seconds")
                return
            }

            player.didDeactivateAudioSession(source: .system)
            await resolver.succeed(0)
            guard
                await requirePlayerTaskCompletion(
                    selection, name: "selection?",
                    cleanup: {
                        player.stop()
                        await resolver.retireForTest()
                    })
            else { return }
            guard
                await requirePlayerTaskCompletion(
                    player.playTask, name: "player.playTask?",
                    cleanup: {
                        player.stop()
                        await resolver.retireForTest()
                    })
            else { return }

            XCTAssertFalse(player.wantsPlayback)
            XCTAssertEqual(player.state, .paused)
            XCTAssertNotNil(player.nativePlayer.currentItem)
            XCTAssertEqual(starts, 0)
        }

        func testLateAppDeactivationDoesNotPauseNewSelection() async throws {
            let resolver = PlayerResolutionProbe()
            let player = player(resolver)
            defer { player.stop() }
            player.setQueue([track], selectedIndex: 0)
            let oldSelection = player.selectionTask
            guard await resolver.waitForCalls(1) else {
                XCTFail("resolver did not enter call 1 within 5 seconds")
                return
            }
            player.stop()
            player.setQueue([track], selectedIndex: 0)
            let newSelection = player.selectionTask
            guard await resolver.waitForCalls(2) else {
                XCTFail("resolver did not enter call 2 within 5 seconds")
                return
            }

            player.didDeactivateAudioSession(source: .app)
            XCTAssertTrue(player.wantsPlayback)
            await resolver.succeed(0)
            guard
                await requirePlayerTaskCompletion(
                    oldSelection, name: "oldSelection?",
                    cleanup: {
                        player.stop()
                        await resolver.retireForTest()
                    })
            else { return }
            guard
                await requirePlayerTaskCompletion(
                    player.playTask, name: "player.playTask?",
                    cleanup: {
                        player.stop()
                        await resolver.retireForTest()
                    })
            else { return }
            XCTAssertNil(player.nativePlayer.currentItem)
            await resolver.succeed(1)
            guard
                await requirePlayerTaskCompletion(
                    newSelection, name: "newSelection?",
                    cleanup: {
                        player.stop()
                        await resolver.retireForTest()
                    })
            else { return }
            guard
                await requirePlayerTaskCompletion(
                    player.playTask, name: "player.playTask?",
                    cleanup: {
                        player.stop()
                        await resolver.retireForTest()
                    })
            else { return }
            let item = try XCTUnwrap(player.nativePlayer.currentItem)
            player.didDeactivateAudioSession(source: .app)
            XCTAssertTrue(player.wantsPlayback)
            XCTAssertTrue(player.nativePlayer.currentItem === item)
        }
    #endif

    func testRejectedStartResumesSameItemWithOneToggleAndIgnoresLateFailure() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        try Self.silentWAV().write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }
        let resolver = PlayerResolutionProbe()
        var starts = 0
        var activations = 0
        let player = FoundationPlayer(
            resolve: { _ in try await resolver.resolve() },
            makeItem: { _ in AVPlayerItem(url: file) },
            activateSession: { activations += 1 }, deactivateSession: {},
            startPlayback: { native in
                starts += 1
                if starts > 1 {
                    // A prior rejection arrives inside the newer native start, before rate changes.
                    NotificationCenter.default.post(
                        name: AVPlayer.rateDidChangeNotification, object: native,
                        userInfo: [
                            AVPlayer.rateDidChangeReasonKey: AVPlayer.RateDidChangeReason
                                .setRateFailed.rawValue
                        ])
                    native.play()
                }
            })
        defer { player.stop() }
        player.setQueue([track], selectedIndex: 0)
        let selection = player.selectionTask
        guard await resolver.waitForCalls(1) else {
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                selection, name: "selection?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        let item = try XCTUnwrap(player.nativePlayer.currentItem)
        let occurrence = player.selectedEntryID
        let ready = XCTestExpectation(description: "Real item becomes ready without native start")
        let observation = item.observe(\.status, options: [.initial, .new]) { item, _ in
            if item.status == .readyToPlay { ready.fulfill() }
        }
        defer { observation.invalidate() }
        let readiness = await XCTWaiter.fulfillment(of: [ready], timeout: 10)
        XCTAssertEqual(readiness, .completed)
        // Readiness plus paused alone is not proof that the requested start was rejected.
        XCTAssertTrue(player.wantsPlayback)
        Self.postRateFailure(player)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertEqual(player.state, .paused)
        XCTAssertTrue(player.nativePlayer.currentItem === item)

        let playing = XCTestExpectation(description: "One toggle resumes the retained native item")
        let subscription = player.$state.filter { $0 == .playing }.first().sink { _ in
            playing.fulfill()
        }
        defer { subscription.cancel() }
        player.togglePlayback()
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertGreaterThan(player.nativePlayer.rate, 0)
        // Delivered before any queued KVO task runs: a newer waiting/playing request wins.
        Self.postRateFailure(player)
        XCTAssertTrue(player.wantsPlayback)
        player.play()
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(activations, 2)
        let playback = await XCTWaiter.fulfillment(of: [playing], timeout: 10)
        XCTAssertEqual(playback, .completed)
        XCTAssertTrue(player.nativePlayer.currentItem === item)
        XCTAssertEqual(player.selectedEntryID, occurrence)
        let resolutions = await resolver.count
        XCTAssertEqual(resolutions, 1)

        player.pause()
        player.pause()
        Self.postRateFailure(player)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertEqual(player.state, .paused)
        XCTAssertEqual(starts, 2)
    }

    func testOldRateFailureCannotCancelReplacementResolutionOrExplicitPause() async {
        let resolver = PlayerResolutionProbe()
        var starts = 0
        let player = FoundationPlayer(
            resolve: { _ in try await resolver.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in starts += 1 })
        defer { player.stop() }
        player.setQueue([track, track], selectedIndex: 0)
        let oldSelection = player.selectionTask
        guard await resolver.waitForCalls(1) else {
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        player.next()
        let replacement = player.selectionTask
        guard await resolver.waitForCalls(2) else {
            XCTFail("resolver did not enter call 2 within 5 seconds")
            return
        }
        Self.postRateFailure(player)
        XCTAssertTrue(player.wantsPlayback)
        XCTAssertEqual(player.state, .loading)
        player.play()
        await player.playTask?.value
        player.pause()
        Self.postRateFailure(player)
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                oldSelection, name: "oldSelection?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertNil(player.nativePlayer.currentItem)
        await resolver.succeed(1)
        guard
            await requirePlayerTaskCompletion(
                replacement, name: "replacement?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertEqual(player.state, .paused)
        XCTAssertEqual(starts, 0)
    }

    func testImmediateNativeRejectionFinishesIntentWithoutAutomaticRetry() async throws {
        let resolver = PlayerResolutionProbe()
        var starts = 0
        let player = FoundationPlayer(
            resolve: { _ in try await resolver.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {},
            startPlayback: { native in
                starts += 1
                NotificationCenter.default.post(
                    name: AVPlayer.rateDidChangeNotification, object: native,
                    userInfo: [
                        AVPlayer.rateDidChangeReasonKey: AVPlayer.RateDidChangeReason.setRateFailed
                            .rawValue
                    ])
            })
        defer { player.stop() }
        player.setQueue([track], selectedIndex: 0)
        let selection = player.selectionTask
        guard await resolver.waitForCalls(1) else {
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                selection, name: "selection?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        let item = try XCTUnwrap(player.nativePlayer.currentItem)
        await Task.yield()
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertEqual(player.state, .paused)
        XCTAssertEqual(starts, 1)
        player.play()
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertEqual(starts, 2)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertTrue(player.nativePlayer.currentItem === item)
        let resolutions = await resolver.count
        XCTAssertEqual(resolutions, 1)
    }

    private static func postRateFailure(_ player: FoundationPlayer) {
        NotificationCenter.default.post(
            name: AVPlayer.rateDidChangeNotification, object: player.nativePlayer,
            userInfo: [
                AVPlayer.rateDidChangeReasonKey: AVPlayer.RateDidChangeReason.setRateFailed.rawValue
            ])
    }

    static func silentWAV(seconds: UInt32 = 6) -> Data {
        // 8 kHz, mono, signed 16-bit little-endian PCM.
        let byteCount: UInt32 = 8_000 * seconds * 2
        var data = Data()
        func append16(_ value: UInt16) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        func append32(_ value: UInt32) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        append32(36 + byteCount)
        data.append(contentsOf: "WAVEfmt ".utf8)
        append32(16)
        append16(1)
        append16(1)
        append32(8_000)
        append32(16_000)
        append16(2)
        append16(16)
        data.append(contentsOf: "data".utf8)
        append32(byteCount)
        data.append(Data(repeating: 0, count: Int(byteCount)))
        return data
    }

    func testLatestSelectionRejectsCancelledLateResolution() async {
        let resolver = PlayerResolutionProbe()
        let player = player(resolver)
        player.setQueue([track, track], selectedIndex: 0)
        let obsolete = player.selectionTask
        guard await resolver.waitForCalls(1) else {
            player.stop()
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        player.select(player.queue[1].id)
        let current = player.selectionTask
        guard await resolver.waitForCalls(2) else {
            player.stop()
            XCTFail("resolver did not enter call 2 within 5 seconds")
            return
        }
        await resolver.succeed(1)
        guard
            await requirePlayerTaskCompletion(
                current, name: "current?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        let installed = player.nativePlayer.currentItem
        await resolver.succeed(0)  // Deliberately ignores task cancellation.
        guard
            await requirePlayerTaskCompletion(
                obsolete, name: "obsolete?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertNotNil(installed)
        XCTAssertTrue(player.nativePlayer.currentItem === installed)
        XCTAssertEqual(player.selectedEntryID, player.queue[1].id)
        XCTAssertNotEqual(player.state, .playing)
        player.stop()
    }

    func testQueueReplacementDuringLoadRejectsOldCompletion() async {
        let resolver = PlayerResolutionProbe()
        let player = player(resolver)
        player.setQueue([track], selectedIndex: 0)
        let obsolete = player.selectionTask
        let oldID = player.selectedEntryID
        guard await resolver.waitForCalls(1) else {
            player.stop()
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        player.setQueue([track], selectedIndex: 0)
        let current = player.selectionTask
        guard await resolver.waitForCalls(2) else {
            player.stop()
            XCTFail("resolver did not enter call 2 within 5 seconds")
            return
        }
        XCTAssertNotEqual(player.selectedEntryID, oldID)
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                obsolete, name: "obsolete?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertNil(player.nativePlayer.currentItem)
        await resolver.succeed(1)
        guard
            await requirePlayerTaskCompletion(
                current, name: "current?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertNotNil(player.nativePlayer.currentItem)
        player.stop()
    }

    func testDuplicateOccurrencesAndBoundaryRequestBudget() async {
        let resolver = PlayerResolutionProbe()
        let player = player(resolver)
        player.setQueue([track, track], selectedIndex: 0)
        let first = player.selectionTask
        guard await resolver.waitForCalls(1) else {
            player.stop()
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        XCTAssertNotEqual(player.queue[0].id, player.queue[1].id)
        XCTAssertEqual(player.queue[0].item, player.queue[1].item)
        player.previous()
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                first, name: "first?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        player.next()
        let second = player.selectionTask
        guard await resolver.waitForCalls(2) else {
            player.stop()
            XCTFail("resolver did not enter call 2 within 5 seconds")
            return
        }
        XCTAssertNil(player.nativePlayer.currentItem)  // Old item gone before resolution.
        player.next()
        await resolver.succeed(1)
        guard
            await requirePlayerTaskCompletion(
                second, name: "second?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        let count = await resolver.count
        XCTAssertEqual(count, 2)
        XCTAssertEqual(player.selectedEntryID, player.queue[1].id)
        player.previous()
        let previous = player.selectionTask
        guard await resolver.waitForCalls(3) else {
            player.stop()
            XCTFail("resolver did not enter call 3 within 5 seconds")
            return
        }
        await resolver.succeed(2)
        guard
            await requirePlayerTaskCompletion(
                previous, name: "previous?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertEqual(player.selectedEntryID, player.queue[0].id)
        player.stop()
    }

    func testStopAndInvalidQueueCannotInstallPendingItem() async {
        let resolver = PlayerResolutionProbe()
        let player = player(resolver)
        player.setQueue([track], selectedIndex: 0)
        let obsolete = player.selectionTask
        guard await resolver.waitForCalls(1) else {
            player.stop()
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        player.stop()
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                obsolete, name: "obsolete?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertEqual(player.state, .idle)
        XCTAssertEqual(player.selectedEntryID, player.queue[0].id)
        XCTAssertNil(player.nativePlayer.currentItem)
        player.setQueue([], selectedIndex: 0)
        player.next()
        player.previous()
        player.select(UUID())
        let count = await resolver.count
        XCTAssertEqual(count, 1)
    }

    func testStopThenPlayResolvesRetainedOccurrenceFresh() async {
        let resolver = PlayerResolutionProbe()
        let player = player(resolver)
        player.setQueue([track], selectedIndex: 0)
        let obsolete = player.selectionTask
        let selected = player.selectedEntryID
        guard await resolver.waitForCalls(1) else {
            player.stop()
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        player.stop()
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertEqual(player.selectedEntryID, selected)
        player.togglePlayback()
        await player.playTask?.value
        let restarted = player.selectionTask
        guard await resolver.waitForCalls(2) else {
            player.stop()
            XCTFail("resolver did not enter call 2 within 5 seconds")
            return
        }
        XCTAssertTrue(player.wantsPlayback)
        XCTAssertEqual(player.state, .loading)
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                obsolete, name: "obsolete?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertNil(player.nativePlayer.currentItem)
        await resolver.succeed(1)
        guard
            await requirePlayerTaskCompletion(
                restarted, name: "restarted?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertNotNil(player.nativePlayer.currentItem)
        XCTAssertEqual(player.selectedEntryID, selected)
        let count = await resolver.count
        XCTAssertEqual(count, 2)
        player.stop()
    }

    func testPauseButtonIntentDuringResolutionPreventsAutomaticPlay() async {
        let resolver = PlayerResolutionProbe()
        let player = player(resolver)
        player.setQueue([track], selectedIndex: 0)
        let selection = player.selectionTask
        guard await resolver.waitForCalls(1) else {
            player.stop()
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        XCTAssertTrue(player.wantsPlayback)
        XCTAssertEqual(player.state, .loading)
        player.togglePlayback()
        await player.playTask?.value
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertEqual(player.state, .paused)
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                selection, name: "selection?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertEqual(player.state, .paused)
        player.stop()
    }

    func testFailureNeedsExplicitSelectionAndCanRecover() async {
        let resolver = PlayerResolutionProbe()
        let player = player(resolver)
        player.setQueue([track], selectedIndex: 0)
        let failed = player.selectionTask
        guard await resolver.waitForCalls(1) else {
            player.stop()
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        await resolver.fail(0)
        guard
            await requirePlayerTaskCompletion(
                failed, name: "failed?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertEqual(player.state, .failed)
        XCTAssertNotNil(player.errorMessage)
        player.togglePlayback()  // Explicit Play re-resolves a failed selection.
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        let recovery = player.selectionTask
        guard await resolver.waitForCalls(2) else {
            player.stop()
            XCTFail("resolver did not enter call 2 within 5 seconds")
            return
        }
        await resolver.succeed(1)
        guard
            await requirePlayerTaskCompletion(
                recovery, name: "recovery?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertNil(player.errorMessage)
        XCTAssertNotNil(player.nativePlayer.currentItem)
        XCTAssertNotEqual(player.state, .playing)
        player.stop()
    }

    func testNaturalHandoffRetainsItemAndPendingCommandsDoNotReplayIt() async throws {
        let resolver = PlayerResolutionProbe()
        var starts = 0
        let player = FoundationPlayer(
            resolve: { _ in try await resolver.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in starts += 1 })
        defer { player.stop() }
        player.setQueue([track, track], selectedIndex: 0)
        let first = player.selectionTask
        guard await resolver.waitForCalls(1) else {
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                first, name: "first?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        let oldItem = try XCTUnwrap(player.nativePlayer.currentItem)
        XCTAssertEqual(player.nativePlayer.actionAtItemEnd, .none)
        player.didReachEnd(oldItem)
        let successor = player.selectionTask
        guard await resolver.waitForCalls(2) else {
            XCTFail("resolver did not enter call 2 within 5 seconds")
            return
        }
        XCTAssertTrue(player.nativePlayer.currentItem === oldItem)
        let startCount = starts
        player.play()
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        player.play()
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        player.didReachEnd(oldItem)
        XCTAssertEqual(starts, startCount)
        player.pause()
        await resolver.succeed(1)
        guard
            await requirePlayerTaskCompletion(
                successor, name: "successor?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertFalse(player.nativePlayer.currentItem === oldItem)
        XCTAssertFalse(player.wantsPlayback)
        XCTAssertEqual(starts, startCount)
        let resolutions = await resolver.count
        XCTAssertEqual(resolutions, 2)
    }

    func testPreviousDuringNaturalHandoffDiscardsOldEventsAndLateSuccessor() async throws {
        let resolver = PlayerResolutionProbe()
        let player = player(resolver)
        defer { player.stop() }
        player.setQueue([track, track], selectedIndex: 0)
        let firstID = player.queue[0].id
        let first = player.selectionTask
        guard await resolver.waitForCalls(1) else {
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                first, name: "first?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        let oldItem = try XCTUnwrap(player.nativePlayer.currentItem)
        player.didReachEnd(oldItem)
        let successor = player.selectionTask
        guard await resolver.waitForCalls(2) else {
            XCTFail("resolver did not enter call 2 within 5 seconds")
            return
        }
        #if DEBUG
            let failedEndProcessed = XCTestExpectation(
                description: "old failed-end event processed")
            let failedEndToken = UUID()
            player.failedEndProcessedForTesting = { item, token in
                if item === oldItem && token == failedEndToken { failedEndProcessed.fulfill() }
            }
            defer { player.failedEndProcessedForTesting = nil }
        #endif
        Self.postRateFailure(player)
        #if DEBUG
            NotificationCenter.default.post(
                name: AVPlayerItem.failedToPlayToEndTimeNotification, object: oldItem,
                userInfo: [FoundationPlayer.failedEndTestTokenKey: failedEndToken])
        #else
            NotificationCenter.default.post(
                name: AVPlayerItem.failedToPlayToEndTimeNotification, object: oldItem)
        #endif
        #if DEBUG
            guard await XCTWaiter.fulfillment(of: [failedEndProcessed], timeout: 5) == .completed
            else {
                player.stop()
                await resolver.retireForTest()
                XCTFail("Old failed-end event did not finish processing within 5 seconds")
                return
            }
        #else
            await Task.yield()
        #endif
        XCTAssertTrue(player.wantsPlayback)
        XCTAssertEqual(player.state, .loading)
        player.previous()
        let replacement = player.selectionTask
        guard await resolver.waitForCalls(3) else {
            XCTFail("resolver did not enter call 3 within 5 seconds")
            return
        }
        XCTAssertEqual(player.selectedEntryID, firstID)
        XCTAssertNil(player.nativePlayer.currentItem)
        await resolver.succeed(1)
        guard
            await requirePlayerTaskCompletion(
                successor, name: "successor?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertNil(player.nativePlayer.currentItem)
        await resolver.succeed(2)
        guard
            await requirePlayerTaskCompletion(
                replacement, name: "replacement?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertNotNil(player.nativePlayer.currentItem)
        XCTAssertEqual(player.selectedEntryID, firstID)
    }

    func testStoppedNaturalHandoffRejectsLateResolution() async throws {
        let resolver = PlayerResolutionProbe()
        let player = player(resolver)
        player.setQueue([track, track], selectedIndex: 0)
        let first = player.selectionTask
        guard await resolver.waitForCalls(1) else {
            player.stop()
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                first, name: "first?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        player.didReachEnd(try XCTUnwrap(player.nativePlayer.currentItem))
        let successor = player.selectionTask
        guard await resolver.waitForCalls(2) else {
            player.stop()
            XCTFail("resolver did not enter call 2 within 5 seconds")
            return
        }
        player.stop()
        await resolver.succeed(1)
        guard
            await requirePlayerTaskCompletion(
                successor, name: "successor?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertNil(player.nativePlayer.currentItem)
        XCTAssertEqual(player.state, .idle)
        XCTAssertFalse(player.wantsPlayback)
    }

    func testFailedNaturalHandoffReleasesExhaustedItem() async throws {
        let resolver = PlayerResolutionProbe()
        let player = player(resolver)
        defer { player.stop() }
        player.setQueue([track, track], selectedIndex: 0)
        let first = player.selectionTask
        guard await resolver.waitForCalls(1) else {
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                first, name: "first?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        player.didReachEnd(try XCTUnwrap(player.nativePlayer.currentItem))
        let successor = player.selectionTask
        guard await resolver.waitForCalls(2) else {
            XCTFail("resolver did not enter call 2 within 5 seconds")
            return
        }
        await resolver.fail(1)
        guard
            await requirePlayerTaskCompletion(
                successor, name: "successor?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertNil(player.nativePlayer.currentItem)
        XCTAssertEqual(player.state, .failed)
        XCTAssertFalse(player.wantsPlayback)
    }

    func testNaturalEndAdvancesOnceAndStaleEndIsIgnored() async throws {
        let resolver = PlayerResolutionProbe()
        let player = player(resolver)
        player.setQueue([track, track], selectedIndex: 0)
        let first = player.selectionTask
        guard await resolver.waitForCalls(1) else {
            player.stop()
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                first, name: "first?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        let oldItem = try XCTUnwrap(player.nativePlayer.currentItem)
        player.didReachEnd(oldItem)
        let second = player.selectionTask
        guard await resolver.waitForCalls(2) else {
            player.stop()
            XCTFail("resolver did not enter call 2 within 5 seconds")
            return
        }
        player.didReachEnd(oldItem)
        await resolver.succeed(1)
        guard
            await requirePlayerTaskCompletion(
                second, name: "second?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        let lastItem = try XCTUnwrap(player.nativePlayer.currentItem)
        player.didReachEnd(lastItem)
        XCTAssertEqual(player.state, .ended)
        let count = await resolver.count
        XCTAssertEqual(count, 2)
        player.stop()
    }
    func testReplacementPreservesHistoryAndCurrentButDiscardsOldUpcoming() async {
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        let items = (0..<5).map {
            FoundationItem(
                id: "synthetic-\($0)", title: "", subtitle: "", kind: .track, duration: nil)
        }
        player.enqueue(Array(items.prefix(3)), position: .last)
        player.select(player.queue[1].id)
        await player.selectionTask?.value
        let old = player.persistedQueue
        player.setQueue(Array(items.suffix(2)), selectedIndex: 0)
        await player.selectionTask?.value
        XCTAssertEqual(player.history, Array(old.prefix(2)))
        XCTAssertEqual(
            player.queue.map(\.item.id), [items[0], items[1], items[3], items[4]].map(\.id))
        XCTAssertEqual(player.upcoming.map(\.item.id), [items[4].id])
        XCTAssertFalse(player.queue.contains { $0.id == old[2].id })
        player.previous()
        XCTAssertEqual(player.selectedEntryID, old[1].id)
        await player.selectionTask?.value
        player.stop()
    }

    func testReplacementOfIdenticalTrackCreatesOccurrenceAndRoundTripsHistory() async {
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        player.setQueue([track], selectedIndex: 0)
        await player.selectionTask?.value
        let first = player.selectedEntryID
        player.setQueue([track], selectedIndex: 0)
        await player.selectionTask?.value
        XCTAssertEqual(player.queue.count, 2)
        XCTAssertEqual(player.history.first?.id, first)
        XCTAssertNotEqual(player.selectedEntryID, first)
        let restored = FoundationPlayer(resolve: { _ in throw CancellationError() })
        restored.restoreSession(FoundationPlaybackSnapshot(player: player))
        XCTAssertEqual(restored.persistedQueue, player.persistedQueue)
        XCTAssertEqual(restored.history, player.history)
        XCTAssertEqual(restored.selectedEntryID, player.selectedEntryID)
        XCTAssertEqual(restored.state, .paused)
        XCTAssertNil(restored.selectionTask)
        player.stop()
    }

    func testReplacementSelectsNewOccurrenceWhenHistoryContainsAlternativeCopy() async {
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        player.configureTrackProjection {
            FoundationAlbumTrackPolicy.visibleTracks($0, showDuplicates: false)
        }
        var original = track
        original.title = "Synthetic track"
        original.trackNumber = 1
        original.album = FoundationItemReference(id: "album", title: "")
        var alternative = FoundationItem(
            id: "alternative", title: original.title, subtitle: "", kind: .track, duration: nil)
        alternative.trackNumber = original.trackNumber
        alternative.album = original.album
        player.setQueue([original], selectedIndex: 0)
        await player.selectionTask?.value
        let prior = player.selectedEntryID
        player.setQueue([alternative], selectedIndex: 0)
        await player.selectionTask?.value
        XCTAssertEqual(player.persistedQueue.map(\.item.id), [original.id, alternative.id])
        XCTAssertEqual(player.history.first?.id, prior)
        XCTAssertEqual(
            player.queue.first { $0.id == player.selectedEntryID }?.item.id, alternative.id)
        XCTAssertNotEqual(player.selectedEntryID, prior)
        let restored = FoundationPlayer(resolve: { _ in throw CancellationError() })
        restored.configureTrackProjection {
            FoundationAlbumTrackPolicy.visibleTracks($0, showDuplicates: false)
        }
        restored.restoreSession(FoundationPlaybackSnapshot(player: player))
        XCTAssertEqual(restored.selectedEntryID, player.selectedEntryID)
        XCTAssertEqual(restored.persistedQueue, player.persistedQueue)
        XCTAssertEqual(
            restored.queue.first { $0.id == restored.selectedEntryID }?.item.id, alternative.id)
        XCTAssertNil(restored.selectionTask)
        player.stop()
    }

    func testReplacementWithShuffleKeepsNewSelectionIndexAndRetainedPrefix() async {
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        player.enqueue([track, track, track], position: .last)
        player.select(player.queue[1].id)
        await player.selectionTask?.value
        let retained = Array(player.persistedQueue.prefix(2))
        player.setShuffle(true)
        let items = (0..<5).map {
            FoundationItem(id: "new-\($0)", title: "", subtitle: "", kind: .track, duration: nil)
        }
        player.setQueue(items, selectedIndex: 2)
        await player.selectionTask?.value
        XCTAssertEqual(Array(player.persistedQueue.prefix(2)), retained)
        XCTAssertEqual(
            Array(player.queue.dropFirst(2).prefix(1)).map(\.item.id), [items[2].id])
        XCTAssertEqual(player.history, retained)
        XCTAssertEqual(player.queue.first { $0.id == player.selectedEntryID }?.item.id, items[2].id)
        XCTAssertEqual(Set(player.upcoming.map(\.item.id)), Set(items.suffix(2).map(\.id)))
        player.stop()
    }

    func testTappedThirdTrackDoesNotInventHistoryForInitialOrReplacementPlay() async {
        for shuffled in [false, true] {
            for replacing in [false, true] {
                let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
                var retained: [FoundationQueueEntry] = []
                if replacing {
                    player.enqueue([track, track, track], position: .last)
                    player.select(player.queue[1].id)
                    await player.selectionTask?.value
                    retained = Array(player.persistedQueue.prefix(2))
                }
                player.setShuffle(shuffled)
                let album = (1...5).map {
                    FoundationItem(
                        id: "album-\($0)", title: "", subtitle: "", kind: .track, duration: nil)
                }
                player.setQueue(album, selectedIndex: 2)
                await player.selectionTask?.value
                XCTAssertEqual(player.history, retained)
                XCTAssertEqual(player.persistedQueue.count, retained.count + 3)
                XCTAssertEqual(
                    player.queue.first { $0.id == player.selectedEntryID }?.item.id, album[2].id)
                XCTAssertEqual(Set(player.upcoming.map(\.item.id)), Set(album.suffix(2).map(\.id)))
                XCTAssertTrue(
                    Set(player.persistedQueue.map(\.item.id)).isDisjoint(
                        with: Set(album.prefix(2).map(\.id))))
                if !shuffled {
                    XCTAssertEqual(player.upcoming.map(\.item.id), album.suffix(2).map(\.id))
                }
                player.previous()
                XCTAssertEqual(player.selectedEntryID, retained.last?.id ?? player.queue.first?.id)
                await player.selectionTask?.value
                player.stop()
            }
        }
    }

    func testInvalidNonemptyReplacementLeavesPendingSelectionUntouchedAndEmptyClears() async {
        let resolver = PlayerResolutionProbe()
        let player = player(resolver)
        player.setQueue([track], selectedIndex: 0)
        let pending = player.selectionTask
        guard await resolver.waitForCalls(1) else {
            player.stop()
            XCTFail("resolver did not enter call 1 within 5 seconds")
            return
        }
        let original = player.persistedQueue
        let selected = player.selectedEntryID
        player.setQueue([track], selectedIndex: 1)
        player.setQueue([track], selectedIndex: -1)
        player.setQueue(
            [
                FoundationItem(id: "album", title: "", subtitle: "", kind: .album, duration: nil)
            ], selectedIndex: 0)
        XCTAssertEqual(player.persistedQueue, original)
        XCTAssertEqual(player.selectedEntryID, selected)
        XCTAssertFalse(pending?.isCancelled ?? true)
        player.setQueue([], selectedIndex: 0)
        XCTAssertTrue(pending?.isCancelled ?? false)
        XCTAssertTrue(player.persistedQueue.isEmpty)
        XCTAssertNil(player.selectedEntryID)
        XCTAssertEqual(player.state, .idle)
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                pending, name: "pending?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertNil(player.nativePlayer.currentItem)
        player.stop()
    }

    func testClearHistoryPreservesCurrentResolutionUpcomingModesAndRestoration() async throws {
        let resolver = PlayerResolutionProbe()
        let player = FoundationPlayer(resolve: { _ in try await resolver.resolve() })
        player.enqueue(Array(repeating: track, count: 6), position: .last)
        player.select(player.queue[2].id)
        let selection = player.selectionTask
        try await resolver.waitForCalls(1, timeout: .seconds(5))
        player.setShuffle(true)
        player.setRepeat(.all)
        let current = player.selectedEntryID
        let upcoming = player.upcoming
        let intent = player.wantsPlayback
        let state = player.state
        var changes = 0
        let subscription = player.sessionChanged.sink { changes += 1 }
        player.clearHistory()
        XCTAssertTrue(player.history.isEmpty)
        XCTAssertEqual(player.queue.map(\.id), [try XCTUnwrap(current)] + upcoming.map(\.id))
        XCTAssertEqual(player.selectedEntryID, current)
        XCTAssertEqual(player.upcoming, upcoming)
        XCTAssertEqual(player.wantsPlayback, intent)
        XCTAssertEqual(player.state, state)
        XCTAssertTrue(player.shuffleEnabled)
        XCTAssertEqual(player.repeatMode, .all)
        XCTAssertFalse(selection?.isCancelled ?? true)
        XCTAssertEqual(changes, 1)
        player.clearHistory()
        XCTAssertEqual(changes, 1)
        let restored = FoundationPlayer(resolve: { _ in throw CancellationError() })
        restored.restoreSession(FoundationPlaybackSnapshot(player: player))
        XCTAssertEqual(restored.queue, player.queue)
        XCTAssertTrue(restored.history.isEmpty)
        XCTAssertEqual(restored.selectedEntryID, current)
        XCTAssertEqual(restored.upcoming, upcoming)
        XCTAssertEqual(restored.repeatMode, .all)
        XCTAssertTrue(restored.shuffleEnabled)
        withExtendedLifetime(subscription) {}
        await resolver.fail(0)
        guard
            await requirePlayerTaskCompletion(
                selection, name: "selection?",
                cleanup: {
                    player.stop()
                    restored.stop()
                    await resolver.retireForTest()
                })
        else { return }
        player.stop()
        restored.stop()
    }

    func testClearHistoryWithoutCurrentDoesNotDiscardQueue() {
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        player.clearHistory()
        XCTAssertTrue(player.queue.isEmpty)
        XCTAssertNil(player.selectedEntryID)
        XCTAssertEqual(player.state, .idle)
    }

    func testUpcomingEditsPreserveCurrentHistoryDuplicatesAndRejectStaleDrag() async throws {
        let resolver = PlayerResolutionProbe()
        let player = FoundationPlayer(resolve: { _ in try await resolver.resolve() })
        player.enqueue(Array(repeating: track, count: 6), position: .last)
        player.select(player.queue[2].id)
        let selection = player.selectionTask
        try await resolver.waitForCalls(1, timeout: .seconds(5))
        let original = player.queue
        player.removeUpcoming(original[0].id)
        player.moveQueuedEntry(original[1].id, position: .last)
        player.reorderUpcoming([original[2].id], before: nil)
        XCTAssertEqual(player.queue, original)
        player.reorderUpcoming([original[4].id, original[5].id], before: original[3].id)
        XCTAssertEqual(player.queue.map(\.id), [0, 1, 2, 4, 5, 3].map { original[$0].id })
        XCTAssertEqual(player.selectedEntryID, original[2].id)
        XCTAssertFalse(selection?.isCancelled ?? true)
        player.removeUpcoming(original[4].id)
        let edited = player.queue
        player.reorderUpcoming([original[4].id], before: nil)
        XCTAssertEqual(player.queue, edited)
        XCTAssertEqual(Set(player.queue.map(\.id)).count, 5)
        await resolver.fail(0)
        guard
            await requirePlayerTaskCompletion(
                selection, name: "selection?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
    }

    func testShuffleKeepsCurrentHistoryAndDisablingKeepsExplicitOrder() async {
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        player.enqueue(Array(repeating: track, count: 8), position: .last)
        player.select(player.queue[2].id)
        let prefix = Array(player.queue.prefix(3))
        let upcomingIDs = Set(player.upcoming.map(\.id))
        player.setShuffle(true)
        XCTAssertEqual(Array(player.queue.prefix(3)), prefix)
        XCTAssertEqual(Set(player.upcoming.map(\.id)), upcomingIDs)
        let moved = player.upcoming[0].id
        player.reorderUpcoming([moved], before: nil)
        let explicitOrder = player.queue
        player.setShuffle(false)
        XCTAssertEqual(player.queue, explicitOrder)
        await player.selectionTask?.value
    }

    func testSessionRoundTripRestoresPausedWithoutResolvingOrPosition() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = FoundationPlayer(resolve: { _ in throw CancellationError() })
        var contextualTrack = track
        contextualTrack.album = FoundationItemReference(id: "synthetic-album", title: "Album")
        contextualTrack.artist = FoundationItemReference(id: "synthetic-artist", title: "Artist")
        contextualTrack.genres = [FoundationItemReference(id: "synthetic-genre", title: "Genre")]
        contextualTrack.isFavorite = true
        contextualTrack.playCount = 2
        source.enqueue([contextualTrack, contextualTrack, contextualTrack], position: .last)
        source.select(source.queue[1].id)
        source.setShuffle(true)
        source.setRepeat(.all)
        await source.selectionTask?.value
        let store = FoundationPlaybackSessionStore(scope: "synthetic-a", root: root)
        XCTAssertTrue(store.save(FoundationPlaybackSnapshot(player: source)))
        let values = try store.file.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.file.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertNil(
            try FoundationPlaybackSessionStore(scope: "synthetic-b", root: root).load())
        let snapshot = try XCTUnwrap(try store.load())
        let resolver = PlayerResolutionProbe()
        var activationCalls = 0
        let restored = FoundationPlayer(
            resolve: { _ in try await resolver.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: { activationCalls += 1 }, deactivateSession: {},
            startPlayback: { _ in })
        restored.restoreSession(snapshot)
        XCTAssertEqual(restored.queue, source.queue)
        XCTAssertEqual(restored.selectedEntryID, source.selectedEntryID)
        XCTAssertEqual(restored.repeatMode, .all)
        XCTAssertTrue(restored.shuffleEnabled)
        XCTAssertEqual(restored.state, .paused)
        XCTAssertFalse(restored.wantsPlayback)
        XCTAssertNil(restored.selectionTask)
        XCTAssertNil(restored.nativePlayer.currentItem)
        XCTAssertEqual(restored.elapsed, 0)
        XCTAssertEqual(activationCalls, 0)
        let callsBeforePlay = await resolver.count
        XCTAssertEqual(callsBeforePlay, 0)
        restored.play()
        let selection = restored.selectionTask
        try await resolver.waitForCalls(1, timeout: .seconds(5))
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                selection, name: "selection?",
                cleanup: {
                    source.stop()
                    restored.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                restored.playTask, name: "restored.playTask?",
                cleanup: {
                    source.stop()
                    restored.stop()
                    await resolver.retireForTest()
                })
        else { return }
        XCTAssertEqual(restored.selectedEntryID, snapshot.selectedEntryID)
        XCTAssertEqual(restored.elapsed, 0)
        XCTAssertEqual(activationCalls, 1)
        restored.stop()
        XCTAssertTrue(
            FoundationPlaybackSessionStore.clear(retaining: "synthetic-a", root: root))
        XCTAssertNotNil(try store.load())
        XCTAssertTrue(FoundationPlaybackSessionStore.clear(root: root))
        XCTAssertNil(try store.load())
    }

    func testMalformedSessionAndOldAccountMetadataAreRejectedOrCleared() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        player.setQueue([track, track], selectedIndex: 0)
        await player.selectionTask?.value
        let snapshot = FoundationPlaybackSnapshot(player: player)
        let data = try JSONEncoder().encode(snapshot)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var entries = try XCTUnwrap(object["entries"] as? [[String: Any]])
        entries[1]["id"] = entries[0]["id"]
        object["entries"] = entries
        let store = FoundationPlaybackSessionStore(scope: "synthetic-a", root: root)
        XCTAssertTrue(store.save(snapshot))
        try JSONSerialization.data(withJSONObject: object).write(to: store.file, options: .atomic)
        XCTAssertThrowsError(try store.load())
        try Data("invalid".utf8).write(to: store.file, options: .atomic)
        XCTAssertThrowsError(try store.load())
        XCTAssertTrue(store.save(snapshot))
        XCTAssertTrue(
            FoundationPlaybackSessionStore.clear(retaining: "synthetic-b", root: root))
        XCTAssertNil(try store.load())
    }

    func testSessionCleanupFailurePreventsSignInRequest() async {
        var authenticationCalls = 0
        do {
            _ = try await FoundationSignInPolicy.authenticate(
                clearPins: { true }, clearPlaybackSessions: { false },
                signIn: {
                    authenticationCalls += 1
                    throw CancellationError()
                })
            XCTFail("Cleanup failure must prevent authentication")
        } catch {
            XCTAssertTrue(error is FoundationPlaybackSessionStore.StorageError)
        }
        XCTAssertEqual(authenticationCalls, 0)
    }

    func testPendingResolutionWithoutNativeItemRetainsLoadingAndPausedIntent() async throws {
        let resolver = PlayerResolutionProbe()
        let player = FoundationPlayer(resolve: { _ in try await resolver.resolve() })
        player.setQueue([track], selectedIndex: 0)
        let selection = player.selectionTask
        try await resolver.waitForCalls(1, timeout: .seconds(5))
        XCTAssertNil(player.nativePlayer.currentItem)
        XCTAssertEqual(player.state, .loading)
        player.pause()
        XCTAssertEqual(player.state, .paused)
        player.play()
        XCTAssertEqual(player.state, .loading)
        XCTAssertFalse(selection?.isCancelled ?? true)
        await resolver.fail(0)
        guard
            await requirePlayerTaskCompletion(
                selection, name: "selection?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
    }

    func testSessionStorageFailuresAreTruthful() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root)
        let player = FoundationPlayer(resolve: { _ in throw CancellationError() })
        let store = FoundationPlaybackSessionStore(scope: "synthetic", root: root)
        XCTAssertFalse(store.save(FoundationPlaybackSnapshot(player: player)))
        XCTAssertFalse(FoundationPlaybackSessionStore.clear(root: root))
    }

    func testRepeatOneUsesSameOccurrenceAtNaturalEndButNextAdvancesAndAllWraps() async throws {
        let resolver = PlayerResolutionProbe()
        let player = FoundationPlayer(
            resolve: { _ in try await resolver.resolve() },
            makeItem: { _ in AVPlayerItem(asset: AVMutableComposition()) },
            activateSession: {}, deactivateSession: {}, startPlayback: { _ in })
        player.setQueue([track, track], selectedIndex: 0)
        let first = player.selectedEntryID
        let initial = player.selectionTask
        try await resolver.waitForCalls(1, timeout: .seconds(5))
        await resolver.succeed(0)
        guard
            await requirePlayerTaskCompletion(
                initial, name: "initial?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        player.setRepeat(.one)
        player.didReachEnd(try XCTUnwrap(player.nativePlayer.currentItem))
        let repeated = player.selectionTask
        try await resolver.waitForCalls(2, timeout: .seconds(5))
        XCTAssertEqual(player.selectedEntryID, first)
        await resolver.succeed(1)
        guard
            await requirePlayerTaskCompletion(
                repeated, name: "repeated?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        player.next()
        let second = player.selectionTask
        try await resolver.waitForCalls(3, timeout: .seconds(5))
        XCTAssertNotEqual(player.selectedEntryID, first)
        await resolver.succeed(2)
        guard
            await requirePlayerTaskCompletion(
                second, name: "second?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        player.setRepeat(.all)
        XCTAssertTrue(player.canAdvance)
        player.didReachEnd(try XCTUnwrap(player.nativePlayer.currentItem))
        let wrapped = player.selectionTask
        try await resolver.waitForCalls(4, timeout: .seconds(5))
        XCTAssertEqual(player.selectedEntryID, first)
        await resolver.succeed(3)
        guard
            await requirePlayerTaskCompletion(
                wrapped, name: "wrapped?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        guard
            await requirePlayerTaskCompletion(
                player.playTask, name: "player.playTask?",
                cleanup: {
                    player.stop()
                    await resolver.retireForTest()
                })
        else { return }
        player.stop()
    }

}

private actor PlayerResolutionProbe {
    private var pending: [Int: CheckedContinuation<URL, Error>] = [:]
    private var retired = false
    private(set) var count = 0

    func resolve() async throws -> URL {
        guard !retired else { throw CancellationError() }
        return try await withCheckedThrowingContinuation { continuation in
            pending[count] = continuation
            count += 1
        }
    }

    func waitForCalls(_ target: Int) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while count < target && !Task.isCancelled && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard count >= target && !Task.isCancelled else {
            retireHeld()
            return false
        }
        return true
    }

    private struct WaitTimeout: Error {}

    private func retireHeld() {
        retired = true
        let held = Array(pending.values)
        pending.removeAll()
        for continuation in held { continuation.resume(throwing: CancellationError()) }
    }

    func waitForCalls(_ target: Int, timeout: Duration) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        do {
            while count < target {
                guard clock.now < deadline else { throw WaitTimeout() }
                try await Task.sleep(for: .milliseconds(10))
            }
        } catch {
            retireHeld()
            throw error
        }
    }

    func retireForTest() { retireHeld() }

    func succeed(_ index: Int) {
        // Factory ignores this local URL; tests never load a file or remote asset.
        pending.removeValue(forKey: index)?.resume(returning: URL(fileURLWithPath: "/synthetic"))
    }

    func fail(_ index: Int) {
        pending.removeValue(forKey: index)?.resume(throwing: CancellationError())
    }
}

private actor SessionOperationProbe {
    private var pending: [Int: CheckedContinuation<Void, Error>] = [:]
    private var retired = false
    private(set) var events: [String] = []

    func run(_ event: String) async throws {
        guard !retired else { throw CancellationError() }
        try await withCheckedThrowingContinuation { continuation in
            pending[events.count] = continuation
            events.append(event)
        }
    }

    func waitForCalls(_ count: Int) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while events.count < count && !Task.isCancelled && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard events.count >= count && !Task.isCancelled else {
            retireForTest()
            return false
        }
        return true
    }

    func retireForTest() {
        retired = true
        let held = Array(pending.values)
        pending.removeAll()
        for continuation in held { continuation.resume(throwing: CancellationError()) }
    }

    func finish(_ index: Int, failing: Bool = false) {
        if failing {
            pending.removeValue(forKey: index)?.resume(throwing: URLError(.unknown))
        } else {
            pending.removeValue(forKey: index)?.resume()
        }
    }
}

/// Test-only PCM fixtures exercise the native queue without contacting the provider.
enum FoundationTestTones {
    static let sampleRate = 22_050
    static let duration = 8.0
    static let items = (0..<3).map { index in
        FoundationItem(
            id: "foundation-diagnostic-tone-\(index)", title: "Diagnostic tone \(index + 1)",
            subtitle: "Local audio · no streaming", kind: .track, duration: duration)
    }

    /// Resolve only the exact synthetic test items.
    static func resolve(_ item: FoundationItem) throws -> URL? {
        guard let index = items.firstIndex(of: item) else { return nil }
        try Task.checkCancellation()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("foundation-diagnostic-tones-v1", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("tone-\(index).wav")
        if !FileManager.default.fileExists(atPath: file.path) {
            try wave(index: index).write(to: file, options: .atomic)
        }
        try Task.checkCancellation()
        return file
    }

    /// Mono 16-bit PCM at eight percent peak, with short fades to avoid edge clicks.
    /// Fixed inputs bound all three temporary files to approximately one megabyte total.
    static func wave(index: Int) -> Data {
        precondition((0..<3).contains(index))
        let frames = Int(Double(sampleRate) * duration)
        let bytes = UInt32(frames * 2)
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        append(bytes + 36)
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(bytes)
        let frequency = [330.0, 440.0, 660.0][index]
        for frame in 0..<frames {
            let fade = min(1, Double(min(frame, frames - 1 - frame)) / 441)
            let phase = 2 * Double.pi * frequency * Double(frame) / Double(sampleRate)
            append(Int16(sin(phase) * fade * 0.08 * Double(Int16.max)))
        }
        return data
    }
}

/// A deliberately cancellation-insensitive resolver exercises late lease ownership.
private actor PlaybackResourceProbe {
    private var calls = 0
    private var retired = false
    private var pending: [Int: CheckedContinuation<FoundationPlaybackResource, Error>] = [:]
    private(set) var releases: [Int] = []

    func resolve() async throws -> FoundationPlaybackResource {
        guard !retired else { throw CancellationError() }
        let index = calls
        calls += 1
        return try await withCheckedThrowingContinuation { pending[index] = $0 }
    }

    func succeed(_ index: Int, url: URL = URL(fileURLWithPath: "/synthetic")) {
        pending.removeValue(forKey: index)?.resume(
            returning: FoundationPlaybackResource(url: url) {
                await self.recordRelease(index)
            })
    }

    func fail(_ index: Int) {
        pending.removeValue(forKey: index)?.resume(throwing: URLError(.cannotOpenFile))
    }

    private func recordRelease(_ index: Int) { releases.append(index) }

    private func retireHeld() {
        retired = true
        let held = Array(pending.values)
        pending.removeAll()
        for continuation in held { continuation.resume(throwing: CancellationError()) }
    }

    func retireForTest() { retireHeld() }

    func waitForCalls(_ count: Int) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        do {
            while calls < count {
                guard clock.now < deadline else { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(10))
            }
        } catch {
            retireHeld()
            throw error
        }
    }

    func waitForReleases(_ count: Int) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        do {
            while releases.count < count {
                guard clock.now < deadline else { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(10))
            }
        } catch {
            retireHeld()
            throw error
        }
    }
}

private actor SavedSessionResolutionProbe {
    let file: URL
    private(set) var calls = 0
    private var failures: Int
    init(file: URL, failures: Int = 0) {
        self.file = file
        self.failures = failures
    }
    func resolve() throws -> URL {
        calls += 1
        if failures > 0 {
            failures -= 1
            throw URLError(.notConnectedToInternet)
        }
        return file
    }
}

@MainActor
private final class SavedSessionSeekProbe {
    let entered = XCTestExpectation(description: "Saved session reaches native seek")
    var target: Double?
    var completion: (@Sendable (Bool) -> Void)?
    var starts = 0
    var unexpectedStart: XCTestExpectation?
}

#if os(iOS)
    @MainActor
    private final class SessionDenialProbe {
        var calls = 0
        var starts = 0
        var denials = 1
        var beforeDenial: (() -> Void)?
        var error = NSError(
            domain: NSOSStatusErrorDomain,
            code: AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue)

        func activate() throws {
            calls += 1
            if denials > 0 {
                denials -= 1
                beforeDenial?()
                throw error
            }
        }
    }
#endif

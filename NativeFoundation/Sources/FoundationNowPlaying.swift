import AVFoundation
import Combine
import Foundation
import NowPlaying
import Observation

#if os(iOS)
    import UIKit
#endif

/// Account-owned system presentation. Commands operate the existing player; this owner never loads media.
@MainActor @Observable
final class FoundationNowPlaying: MediaSessionRepresentable {
    enum Command {
        case play, pause, toggle, next, previous
        case seek(Double)
        case shuffle(MediaCommand.ShuffleMode)
        case repeatMode(MediaCommand.RepeatMode)
    }
    struct Availability: Equatable {
        var play = false
        var pause = false
        var next = false
        var previous = false
        var seek = false
    }

    let id = UUID().uuidString
    private(set) var content: (any MediaContentRepresentable)?
    private(set) var playbackSnapshot: MediaPlaybackSnapshot?
    private(set) var availability = Availability()
    private(set) var entryID: UUID?
    private(set) var shuffleMode: MediaCommand.ShuffleMode = .off
    private(set) var repeatMode: MediaCommand.RepeatMode = .off
    @ObservationIgnored private let player: FoundationPlayer
    @ObservationIgnored private let snapshotClock: () -> Date
    @ObservationIgnored private let artwork: FoundationCurrentArtwork?
    @ObservationIgnored private var subscriptions: Set<AnyCancellable> = []
    @ObservationIgnored private weak var session: MediaSession<FoundationNowPlaying>?
    @ObservationIgnored private(set) var updateTask: Task<Void, Never>?
    @ObservationIgnored private(set) var primacyTask: Task<Void, Never>?
    @ObservationIgnored private let applicationPrimacyRequest: (() async throws -> Void)?
    @ObservationIgnored private var applicationPrimacyAttempted = false
    @ObservationIgnored private var systemPrimacyAttempted = false
    @ObservationIgnored private var isLive = true

    init(
        player: FoundationPlayer,
        artwork: FoundationCurrentArtwork? = nil,
        snapshotClock: @escaping () -> Date = { Date() },
        applicationPrimacyRequest: (() async throws -> Void)? = nil
    ) {
        self.player = player
        self.snapshotClock = snapshotClock
        self.artwork = artwork
        self.applicationPrimacyRequest = applicationPrimacyRequest
        Publishers.MergeMany(
            player.$queue.map { _ in () }.eraseToAnyPublisher(),
            player.$selectedEntryID.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            player.$state.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            player.$wantsPlayback.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            player.$duration.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            player.$pendingSeekPosition.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            player.$repeatMode.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            player.$shuffleEnabled.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            player.$isInterrupted.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            player.continuationPresentationChanged.eraseToAnyPublisher(),
            player.playbackPositionChanged.eraseToAnyPublisher()
        ).sink { [weak self] in self?.scheduleUpdate() }.store(in: &subscriptions)
        artwork?.$result.sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &subscriptions)
        #if os(iOS)
            NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
                .sink { [weak self] _ in
                    Task { @MainActor [weak self] in self?.requestPrimacyIfEligible() }
                }.store(in: &subscriptions)
        #endif
        refresh(timestamp: snapshotClock())
    }

    /// The account owner retains the session separately, avoiding a representation/session cycle.
    func attach(_ session: MediaSession<FoundationNowPlaying>) {
        guard isLive, self.session == nil else { return }
        self.session = session
        observePrimacyEligibility()
        requestPrimacyIfEligible()
    }

    /// Eligibility can arrive after the system observes newly published content.
    private func observePrimacyEligibility() {
        guard isLive, let session else { return }
        withObservationTracking {
            _ = session.canBecomeApplicationPrimary
            _ = session.isApplicationPrimary
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observePrimacyEligibility()
                self?.requestPrimacyIfEligible()
            }
        }
    }

    /// Coalesce Combine's will-change notifications, then read the completed player mutation.
    private func scheduleUpdate() {
        guard isLive, updateTask == nil else { return }
        updateTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.updateTask = nil
            self.refresh(timestamp: self.snapshotClock())
        }
    }

    func refresh(timestamp: Date = Date()) {
        guard isLive else { return }
        // Only ended intent rearms primacy; buffering and natural handoff retain their attempt.
        if !player.wantsPlayback || player.isInterrupted {
            applicationPrimacyAttempted = false
            systemPrimacyAttempted = false
            primacyTask?.cancel()
        }
        entryID = player.selectedEntryID
        shuffleMode = player.shuffleEnabled ? .items : .off
        switch player.repeatMode {
        case .off: repeatMode = .off
        case .all: repeatMode = .all
        case .one: repeatMode = .one
        }
        guard let index = player.queue.firstIndex(where: { $0.id == entryID }) else {
            content = nil
            playbackSnapshot = nil
            availability = Availability()
            return
        }
        let entry = player.queue[index]
        let length = player.duration > 0 ? player.duration : entry.item.duration
        content = MusicContent(
            id: entry.id.uuidString, songTitle: entry.item.title, artistName: entry.item.subtitle,
            albumName: entry.item.album?.title ?? "", type: .audio,
            duration: length.flatMap { $0.isFinite && $0 > 0 ? .finite($0) : nil },
            artwork: artwork?.artwork(for: entry.item))
        let state: MediaPlaybackSnapshot.PlaybackState
        if player.isInterrupted {
            state = .interrupted
        } else if player.pendingSeekPosition != nil {
            state = player.wantsPlayback ? .buffering : .paused
        } else {
            switch player.state {
            case .idle, .ended, .failed: state = .stopped
            case .loading, .waiting: state = .buffering
            case .paused: state = .paused
            case .playing:
                // Native rate can reach zero before the queued player-state callback.
                // A playing snapshot requires an advancing clock; never publish a zero rate.
                let rate = player.nativePlayer.rate
                state = rate.isFinite && rate != 0 ? .playing(rate: rate) : .paused
            }
        }
        let nativeTime = player.selectionTask == nil ? player.nativePlayer.currentTime().seconds : 0
        let elapsed =
            player.pendingSeekPosition
            ?? player.restoredSessionPresentationPosition
            ?? player.continuationPresentationPosition
            ?? (nativeTime.isFinite ? max(0, nativeTime) : player.elapsed)
        playbackSnapshot = MediaPlaybackSnapshot(
            state: state, elapsedTime: elapsed, timestamp: timestamp)
        availability = Availability(
            play: !player.wantsPlayback, pause: player.wantsPlayback,
            next: player.canAdvance, previous: player.canPerformNativePrevious(at: index),
            seek: player.duration > 0 && player.selectionTask == nil
                && player.nativePlayer.currentItem?.status == .readyToPlay)
        requestPrimacyIfEligible()
    }

    var commands: [MediaCommand] {
        let occurrence = entryID
        return [
            .play { [weak self] in try self?.perform(.play, entryID: occurrence) }
                .enabled(availability.play),
            .pause { [weak self] in try self?.perform(.pause, entryID: occurrence) }
                .enabled(availability.pause),
            .togglePlayPause { [weak self] in try self?.perform(.toggle, entryID: occurrence)
            }
            .enabled(availability.play || availability.pause),
            .next { [weak self] in try self?.perform(.next, entryID: occurrence) }
                .enabled(availability.next),
            .previous { [weak self] in try self?.perform(.previous, entryID: occurrence) }
                .enabled(availability.previous),
            .seekToPosition { [weak self] time in
                try self?.perform(.seek(time), entryID: occurrence)
            }.enabled(availability.seek),
            .changeShuffleMode(current: shuffleMode, supported: [.off, .items]) {
                [weak self] mode in
                try self?.perform(.shuffle(mode), entryID: occurrence)
            }.enabled(occurrence != nil),
            .changeRepeatMode(current: repeatMode, supported: [.off, .all, .one]) {
                [weak self] mode in
                try self?.perform(.repeatMode(mode), entryID: occurrence)
            }.enabled(occurrence != nil),
        ]
    }

    /// Check live ownership and occurrence again when a queued system command reaches the main actor.
    func perform(_ command: Command, entryID: UUID?) throws {
        guard isLive, let entryID, player.selectedEntryID == entryID,
            let index = player.queue.firstIndex(where: { $0.id == entryID })
        else { throw MediaSessionError.invalidState }
        switch command {
        case .play: player.play()
        case .pause: player.pause()
        case .toggle: player.togglePlayback()
        case .next:
            guard player.canAdvance else { throw MediaSessionError.invalidState }
            player.next(preservingPlaybackIntent: true)
        case .previous:
            guard player.canPerformNativePrevious(at: index) else {
                throw MediaSessionError.invalidState
            }
            player.previous(preservingPlaybackIntent: true)
        case .shuffle(let mode):
            // Collection shuffling is not supported by the occurrence-based queue.
            guard mode == .off || mode == .items else { throw MediaSessionError.invalidState }
            player.setShuffle(mode == .items)
        case .repeatMode(let mode):
            switch mode {
            case .off: player.setRepeat(.off)
            case .all: player.setRepeat(.all)
            case .one: player.setRepeat(.one)
            @unknown default: throw MediaSessionError.invalidState
            }
        case .seek(let time):
            guard time.isFinite, player.duration > 0, player.selectionTask == nil,
                player.nativePlayer.currentItem?.status == .readyToPlay
            else { throw MediaSessionError.invalidState }
            player.seek(to: time, entryID: entryID)
        }
    }

    /// Primacy is a system presentation request, never an instruction to activate audio.
    private func requestPrimacyIfEligible() {
        guard isLive, player.state == .playing, player.wantsPlayback, primacyTask == nil else {
            return
        }
        let session = session
        let application =
            !applicationPrimacyAttempted
            && (applicationPrimacyRequest != nil
                || (session?.isApplicationPrimary == false
                    && session?.canBecomeApplicationPrimary == true))
        #if os(iOS)
            let system =
                UIApplication.shared.applicationState == .active
                && session?.isSystemPrimary == false && !systemPrimacyAttempted
                && (session?.isApplicationPrimary == true || application)
        #else
            let system = false
        #endif
        guard application || system else { return }
        primacyTask = Task { [weak self, weak session] in
            defer {
                self?.primacyTask = nil
                self?.requestPrimacyIfEligible()
            }
            guard let self, self.isLive, !Task.isCancelled,
                self.player.state == .playing, self.player.wantsPlayback
            else { return }
            do {
                if application {
                    if let request = self.applicationPrimacyRequest {
                        self.applicationPrimacyAttempted = true
                        try await request()
                    } else if let session, !session.isApplicationPrimary,
                        session.canBecomeApplicationPrimary
                    {
                        self.applicationPrimacyAttempted = true
                        try await session.requestToBecomeApplicationPrimary()
                    }
                }
                guard self.isLive, !Task.isCancelled, self.player.state == .playing,
                    self.player.wantsPlayback
                else { return }
                #if os(iOS)
                    if system, let session, session.isApplicationPrimary,
                        UIApplication.shared.applicationState == .active
                    {
                        self.systemPrimacyAttempted = true
                        try await session.requestToBecomeSystemPrimary()
                    }
                #endif
            } catch {
                #if DEBUG
                    FoundationJournal.shared.record("nowPlaying.primacy outcome=unavailable")
                #endif
            }
        }
    }

    /// Disable retained command closures before the account releases its MediaSession.
    func invalidate() {
        isLive = false
        updateTask?.cancel()
        updateTask = nil
        primacyTask?.cancel()
        primacyTask = nil
        subscriptions.removeAll()
        session = nil
        content = nil
        playbackSnapshot = nil
        availability = Availability()
        entryID = nil
        shuffleMode = .off
        repeatMode = .off
    }
}

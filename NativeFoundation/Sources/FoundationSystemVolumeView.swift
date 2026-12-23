import SwiftUI

#if os(iOS)
    import MediaPlayer

    import Combine
    import AVFAudio

    /// AirPlay can lose its native slider binding on any Play, including
    /// a resume on the same destination. A pause arms one refresh on
    /// advancement. Buffering alone never rearms a consumed refresh.
    nonisolated struct FoundationVolumeHandoff {
        enum Phase { case paused, waiting, playing, stopped }
        struct Playback: Equatable {
            let entry: UUID?
            let generation: UInt64
            let phase: Phase

            @MainActor static func read(_ player: FoundationPlayer) -> Self {
                let phase: Phase
                switch player.state {
                case .failed, .idle, .ended: phase = .stopped
                default:
                    phase =
                        !player.wantsPlayback
                        ? .paused : (player.state == .playing ? .playing : .waiting)
                }
                return Self(
                    entry: player.selectedEntryID, generation: player.continuationGeneration,
                    phase: phase)
            }
        }
        private var playback: Playback?
        private var destination: Set<String> = []
        private var armed = false
        private(set) var pending: UUID?

        /// The last rendered frame is meaningful only for a resume of the
        /// same paused item on the same AirPlay destination.
        struct ResumeFrame {
            fileprivate let paused: Playback
            fileprivate let route: Set<String>

            func allows(_ next: Playback, airPlay: Set<String>, permitted: Bool) -> Bool {
                permitted && route == airPlay && paused.entry == next.entry
                    && paused.generation == next.generation
                    && (next.phase == .waiting || next.phase == .playing)
            }
        }

        func resumeFrame(
            beforePlay: Playback, airPlay: Set<String>, permitted: Bool
        ) -> ResumeFrame? {
            guard permitted, playback == beforePlay, beforePlay.phase == .paused,
                beforePlay.entry != nil, !airPlay.isEmpty, airPlay == destination
            else { return nil }
            return ResumeFrame(paused: beforePlay, route: airPlay)
        }

        mutating func observe(_ next: Playback, airPlay: Set<String>, touching: Bool) {
            defer {
                playback = next
                destination = airPlay
            }
            guard let previous = playback else {
                armed =
                    !airPlay.isEmpty && next.entry != nil
                    && (next.phase == .paused || next.phase == .waiting)
                return
            }
            guard next.entry != nil, previous.entry == next.entry,
                previous.generation == next.generation, next.phase != .stopped, !airPlay.isEmpty
            else {
                armed = false
                pending = nil
                return
            }
            if airPlay != destination {
                pending = nil
                armed = true
            }
            if next.phase == .paused { armed = true }
            if !armed || next.phase != .playing || touching {
                pending = nil
            } else if pending == nil {
                pending = UUID()
            }
        }

        mutating func consume(_ id: UUID, permitted: Bool) -> Bool {
            guard pending == id else { return false }
            pending = nil
            armed = false
            return permitted
        }
    }

    /// Preserve SwiftUI identity and native interaction. Only the leaf is
    /// replaced, after first advancement, outside the route notification stack.
    struct FoundationSystemVolumeView: UIViewRepresentable {
        let player: FoundationPlayer
        // The parent already observes the player. Give SwiftUI a value that
        // changes with transport transitions, independent of elapsed time.
        private let playback: FoundationVolumeHandoff.Playback

        init(player: FoundationPlayer) {
            self.player = player
            playback = .read(player)
        }

        func makeUIView(context: Context) -> Host {
            let host = Host(frame: .zero)
            host.configure(player, playback: playback)
            return host
        }

        func updateUIView(_ host: Host, context: Context) {
            host.configure(player, playback: playback)
        }

        static func dismantleUIView(_ host: Host, coordinator: ()) {
            host.retire()
        }

        final class Host: UIView {
            private weak var player: FoundationPlayer?
            private var slider: MPVolumeView?
            private var routeObserver: AnyCancellable?
            private var work: Task<Void, Never>?
            private var handoff = FoundationVolumeHandoff()
            private var last: FoundationVolumeHandoff.Playback?
            private var touching = false
            private let gesture = FoundationGrabberTouchObserver.ActivityRecognizer()
            #if DEBUG
                private let diagnostics = FoundationSystemVolumeDiagnostics.Coordinator()
            #endif

            private var intent: AnyCancellable?
            private var interruptions: AnyCancellable?
            private var frameContext: FoundationVolumeHandoff.ResumeFrame?
            private var still: UIView?
            private var expiry: Task<Void, Never>?
            private var settled: Task<Void, Never>?
            private let emptyMask = CALayer()

            private var canPresent: Bool {
                window?.windowScene?.activationState == .foregroundActive
                    && window?.isKeyWindow == true && !bounds.isEmpty && !touching
                    && !UIAccessibility.isVoiceOverRunning
                    && !UIAccessibility.isSwitchControlRunning
                    && !UIAccessibility.isAssistiveTouchRunning
            }

            private var airPlay: Set<String> {
                let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
                return Set(outputs.filter { $0.portType == .airPlay }.map(\.uid))
            }

            private func observeIntent() {
                // @Published delivers synchronously in willSet, before native
                // Play. A SwiftUI update can already contain the transient frame.
                intent = player?.$wantsPlayback.removeDuplicates().dropFirst().sink {
                    [weak self] play in
                    if play { self?.holdFrame() } else { self?.reveal() }
                }
                let names: [Notification.Name] = [
                    UIScene.willDeactivateNotification, UIWindow.didResignKeyNotification,
                    UIAccessibility.voiceOverStatusDidChangeNotification,
                    UIAccessibility.switchControlStatusDidChangeNotification,
                    UIAccessibility.assistiveTouchStatusDidChangeNotification,
                ]
                interruptions = Publishers.MergeMany(
                    names.map { NotificationCenter.default.publisher(for: $0) }
                ).receive(on: DispatchQueue.main).sink { [weak self] _ in
                    self?.reveal()
                }
            }

            private func holdFrame() {
                guard still == nil, let player, let slider, slider.window != nil,
                    !slider.bounds.isEmpty, slider.layer.mask == nil,
                    let context = handoff.resumeFrame(
                        beforePlay: .read(player), airPlay: airPlay, permitted: canPresent),
                    let image = slider.snapshotView(afterScreenUpdates: false)
                else { return }
                image.isUserInteractionEnabled = false
                image.isAccessibilityElement = false
                image.accessibilityElementsHidden = true
                image.frame = slider.frame
                frameContext = context
                still = image
                addSubview(image)
                // A transparent slider track would otherwise show both thumbs.
                // Mask rendering only. The actual view remains the touch target.
                slider.layer.mask = emptyMask
                expiry = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(850)) } catch { return }
                    self?.reveal()
                }
            }

            private func reveal() {
                guard let still else { return }
                expiry?.cancel()
                expiry = nil
                settled?.cancel()
                settled = nil
                frameContext = nil
                if slider?.layer.mask === emptyMask { slider?.layer.mask = nil }
                still.removeFromSuperview()
                self.still = nil
            }

            override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
                if still != nil, event?.type == .touches, bounds.contains(point) { reveal() }
                return super.hitTest(point, with: event)
            }

            override func layoutSubviews() {
                super.layoutSubviews()
                if let still, still.frame != bounds { reveal() }
            }

            func configure(_ next: FoundationPlayer, playback: FoundationVolumeHandoff.Playback) {
                if player !== next {
                    retire()
                    player = next
                    gesture.interaction = { [weak self] active in
                        self?.touching = active
                        self?.observe(force: true)
                    }
                    addGestureRecognizer(gesture)
                    mount()
                    if window != nil { begin() }
                }
                if last != playback { observe() }
                #if DEBUG
                    diagnostics.update()
                #endif
            }

            override func didMoveToWindow() {
                super.didMoveToWindow()
                stop()
                if window != nil && player != nil { begin() }
            }

            private func begin() {
                observeIntent()
                routeObserver = NotificationCenter.default.publisher(
                    for: AVAudioSession.routeChangeNotification,
                    object: AVAudioSession.sharedInstance()
                ).receive(on: DispatchQueue.main).sink { [weak self] _ in
                    self?.observe(force: true)
                }
                observe(force: true)
            }

            private func stop() {
                intent = nil
                interruptions = nil
                reveal()
                routeObserver = nil
                work?.cancel()
                work = nil
                handoff = .init()
                last = nil
            }

            func retire() {
                stop()
                player = nil
                gesture.interaction = nil
                removeGestureRecognizer(gesture)
                touching = false
                unmount()
            }

            private func unmount() {
                #if DEBUG
                    diagnostics.retire()
                #endif
                if slider?.layer.mask === emptyMask { slider?.layer.mask = nil }
                slider?.removeFromSuperview()
                slider = nil
            }

            private func mount() {
                let view = MPVolumeView(frame: bounds)
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                view.showsVolumeSlider = true
                view.tintColor = .white
                addSubview(view)
                slider = view
                #if DEBUG
                    diagnostics.attach(view)
                #endif
            }

            private func observe(force: Bool = false) {
                guard window != nil, let player else { return }
                let next = FoundationVolumeHandoff.Playback.read(player)
                guard force || last != next else { return }
                last = next
                let route = airPlay
                if let frameContext,
                    !frameContext.allows(next, airPlay: route, permitted: canPresent)
                {
                    reveal()
                }
                let previous = handoff.pending
                handoff.observe(next, airPlay: route, touching: touching)
                guard handoff.pending != previous else { return }
                work?.cancel()
                work = nil
                guard let id = handoff.pending else { return }
                work = Task { @MainActor [weak self] in
                    // One settling interval, no polling. The observed jump
                    // occurs after native Play and its Now Playing update.
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    self?.refresh(id)
                }
            }

            private func refresh(_ id: UUID) {
                guard handoff.pending == id, let player else { return }
                observe(force: true)
                guard handoff.pending == id, let last, let entry = last.entry else { return }
                work = nil
                let permitted =
                    canPresent
                    && player.isNativeContinuationPlaying(
                        generation: last.generation, occurrence: entry)
                guard handoff.consume(id, permitted: permitted) else {
                    reveal()
                    return
                }
                UIView.performWithoutAnimation {
                    unmount()
                    mount()
                    guard let still, let slider else { return }
                    guard slider.layer.mask == nil else {
                        reveal()
                        return
                    }
                    slider.layer.mask = emptyMask
                    bringSubviewToFront(still)
                    // Allow the replacement's native animation to settle.
                    // The original deadline still wins on a slow start.
                    settled = Task { @MainActor [weak self] in
                        do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
                        self?.reveal()
                    }
                }
            }
        }
    }

    #if DEBUG
        struct FoundationSystemVolumeCheckControl: View {
            @ObservedObject private var diagnostics = FoundationSystemVolumeDiagnostics.shared

            private var label: String {
                switch diagnostics.manualState {
                case .waitingForView, .ready: "Start volume check"
                case .running: "Volume check running"
                case .finished: "Volume check finished"
                }
            }

            var body: some View {
                if diagnostics.showsManualControl {
                    Button(label) { diagnostics.arm() }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity)
                        .disabled(!diagnostics.canArm)
                        .accessibilityIdentifier("diagnostic-start-volume-check")
                        .accessibilityHint(
                            "Starts a 30-second volume check for the current output.")
                }
            }
        }
    #endif
#endif

#if DEBUG && os(iOS)
    import AVFAudio
    import Combine
    import Foundation
    import MediaPlayer
    import UIKit

    /// Read-only diagnostic categories deliberately cannot carry receiver names or identifiers.
    struct FoundationSystemVolumeCapture {
        static let argument = "-diagnosticSystemVolume"
        static let manualArmArgument = "-diagnosticSystemVolumeManualArm"
        static let maximumRecords = 96
        static let maximumSeconds: TimeInterval = 30
        static let maximumBytes = 32 * 1_024

        enum Event: String, Codable, Sendable, CaseIterable {
            case created, updated, routeChanged, volumeChanged, foreground, retired
            case playRequested, pauseRequested, sessionActive, sessionInactive
        }
        enum Mode: Equatable {
            case disabled, automatic, manual

            static func select(arguments: [String], bundle: String?) -> Self {
                guard FoundationSystemVolumeCapture.enabled(arguments: arguments) else {
                    return .disabled
                }
                guard arguments.contains(FoundationSystemVolumeCapture.manualArmArgument) else {
                    return .automatic
                }
                let testing = [
                    "-foundationTesting", "-foundationDownloadsUITesting",
                    "-foundationRootLyricsRetirement", "-foundationHomePerformance",
                ]
                guard bundle == "com.chameleonenterprise.velacanto",
                    !testing.contains(where: arguments.contains)
                else { return .disabled }
                return .manual
            }
        }

        /// A process owns one capture. Before explicit manual arming there is no ingress to schedule.
        struct Arming {
            let mode: Mode
            private(set) var started: TimeInterval?
            private(set) var finished = false
            private(set) var ingress: CallbackAdmission?

            mutating func begin(
                now: TimeInterval, hasCurrentView: Bool, explicitlyArmed: Bool
            ) -> Bool {
                guard mode != .disabled, started == nil, !finished, hasCurrentView,
                    now.isFinite, now >= 0, mode == .automatic || explicitlyArmed
                else { return false }
                started = now
                ingress = .init(started: now)
                return true
            }

            mutating func finish(_ reason: End) {
                guard started != nil else { return }
                finished = true
                ingress?.close(reason)
            }
        }
        enum Reason: String, Codable, Sendable {
            case newDevice, oldDevice, category, override, wake, unavailable, configuration, unknown
            static func routeChange(_ raw: UInt?) -> Self {
                guard let raw, let value = AVAudioSession.RouteChangeReason(rawValue: raw) else {
                    return .unknown
                }
                switch value {
                case .newDeviceAvailable: return .newDevice
                case .oldDeviceUnavailable: return .oldDevice
                case .categoryChange: return .category
                case .override: return .override
                case .wakeFromSleep: return .wake
                case .noSuitableRouteForCategory: return .unavailable
                case .routeConfigurationChange: return .configuration
                case .unknown: return .unknown
                @unknown default: return .unknown
                }
            }
        }
        enum Route: String, Codable, Hashable, Sendable, CaseIterable {
            case airPlay, bluetooth, local, wired, digital, car, other
            static func classify(_ port: AVAudioSession.Port) -> Self {
                switch port {
                case .airPlay: return .airPlay
                case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE: return .bluetooth
                case .builtInSpeaker, .builtInReceiver: return .local
                case .headphones, .headsetMic, .lineOut, .usbAudio: return .wired
                case .HDMI, .displayPort, .AVB: return .digital
                case .carAudio: return .car
                default: return .other
                }
            }
        }
        enum End: String, Codable, Sendable {
            case deadline, budget, callbackBudget, explicit, invalidClock
        }
        struct Audio: Equatable, Sendable {
            let volume: Float?
            let routes: [Route]
            let outputCount: Int
            let outputsTruncated: Bool

            init(volume: Float?, ports: [AVAudioSession.Port]) {
                self.volume = volume.flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil }
                routes = Array(Set(ports.prefix(16).map(Route.classify))).sorted {
                    $0.rawValue < $1.rawValue
                }
                outputCount = min(16, ports.count)
                outputsTruncated = ports.count > 16
            }
        }
        struct Sample: Codable, Equatable, Sendable {
            let volume: Float?
            let routes: [Route]
            let outputCount: Int
            let outputsTruncated: Bool
            let attached: Bool
            let width: Int?
            let height: Int?

            init(volume: Float, ports: [AVAudioSession.Port], attached: Bool, bounds: CGSize) {
                self.init(
                    audio: Audio(volume: volume, ports: ports), attached: attached, bounds: bounds)
            }
            init(audio: Audio, attached: Bool, bounds: CGSize) {
                volume = audio.volume
                routes = audio.routes
                outputCount = audio.outputCount
                outputsTruncated = audio.outputsTruncated
                self.attached = attached
                func points(_ value: CGFloat) -> Int? {
                    guard value.isFinite, (0...16_384).contains(value) else { return nil }
                    return Int(value.rounded())
                }
                width = points(bounds.width)
                height = points(bounds.height)
            }
        }
        struct Record: Codable, Sendable {
            // Audio is latched at receipt; UI geometry is sampled when the actor processes it.
            let receivedMilliseconds: Int
            let geometrySampledMilliseconds: Int
            let view: UUID
            let event: Event
            let reason: Reason?
            let sample: Sample
            private enum CodingKeys: String, CodingKey {
                case receivedMilliseconds = "receivedMs"
                case geometrySampledMilliseconds = "geometryMs"
                case view, event, reason, sample
            }
        }

        /// Feature-specific synchronous ingress. All mutable state is protected by this lock.
        /// No callback may allocate an actor Task until it owns one of these finite tickets.
        final class CallbackAdmission: @unchecked Sendable {
            static let maximumCallbacks = 96
            struct Ticket: Sendable {
                let view: UUID
                let received: TimeInterval
                let exhaustsBudget: Bool
            }
            struct State: Sendable {
                let admitted: Int
                let view: UUID?
                let end: End?
            }
            private let lock = NSLock()
            private let started: TimeInterval
            private var admitted = 0
            private var view: UUID?
            private var end: End?

            init(started: TimeInterval) { self.started = started }
            var state: State { lock.withLock { State(admitted: admitted, view: view, end: end) } }

            func activate(view: UUID, now: TimeInterval) -> Bool {
                lock.withLock {
                    guard permits(now) else { return false }
                    self.view = view
                    return true
                }
            }
            func retire(view: UUID) {
                lock.withLock { if self.view == view { self.view = nil } }
            }
            func close(_ reason: End) {
                lock.withLock {
                    if end == nil { end = reason }
                    view = nil
                }
            }
            func admit(view: UUID, now: TimeInterval) -> Ticket? {
                lock.withLock {
                    guard self.view == view, permits(now) else { return nil }
                    admitted += 1
                    let last = admitted == Self.maximumCallbacks
                    if last {
                        end = .callbackBudget
                        self.view = nil
                    }
                    return Ticket(view: view, received: now, exhaustsBudget: last)
                }
            }
            private func permits(_ now: TimeInterval) -> Bool {
                guard end == nil else { return false }
                guard started.isFinite, now.isFinite, now >= started else {
                    end = .invalidClock
                    view = nil
                    return false
                }
                guard now - started < FoundationSystemVolumeCapture.maximumSeconds else {
                    end = .deadline
                    view = nil
                    return false
                }
                guard admitted < Self.maximumCallbacks else {
                    end = .callbackBudget
                    view = nil
                    return false
                }
                return true
            }
        }
        struct Callback: Sendable {
            let ticket: CallbackAdmission.Ticket
            let event: Event
            let reason: Reason?
            let audio: Audio
        }
        struct Envelope: Encodable, Sendable {
            let schema = 1
            let capture: UUID
            let end: End
            let records: [Record]
        }

        let id = UUID()
        let started: TimeInterval
        private(set) var records: [Record] = []
        private(set) var currentView: UUID?
        private(set) var end: End?
        private var lastGeometry: (attached: Bool, width: Int?, height: Int?)?
        private var lastRecordedTime: TimeInterval?

        init(started: TimeInterval) { self.started = started }
        static func enabled(arguments: [String]) -> Bool { arguments.contains(argument) }

        mutating func begin(view: UUID, sample: Sample, now: TimeInterval) {
            guard permits(now) else { return }
            currentView = view
            lastGeometry = nil
            append(view: view, event: .created, sample: sample, now: now)
        }

        mutating func append(
            view: UUID, event: Event, reason: Reason? = nil, sample: Sample, now: TimeInterval,
            received: TimeInterval? = nil
        ) {
            guard currentView == view, permits(now) else { return }
            let received = received ?? now
            guard received.isFinite, received >= started, received <= now else {
                finish(.invalidClock)
                return
            }
            let geometry = (sample.attached, sample.width, sample.height)
            if event == .updated, let previous = lastGeometry,
                previous.attached == geometry.0, previous.width == geometry.1,
                previous.height == geometry.2
            {
                return
            }
            lastGeometry = geometry
            lastRecordedTime = now
            records.append(
                .init(
                    receivedMilliseconds: Int((received - started) * 1_000),
                    geometrySampledMilliseconds: Int((now - started) * 1_000), view: view,
                    event: event,
                    reason: reason, sample: sample))
            if records.count == Self.maximumRecords { finish(.budget) }
        }

        mutating func retire(view: UUID, sample: Sample, now: TimeInterval) {
            guard currentView == view else { return }
            append(view: view, event: .retired, sample: sample, now: now)
            currentView = nil
            lastGeometry = nil
        }

        mutating func finish(_ reason: End) {
            guard end == nil else { return }
            end = reason
            currentView = nil
        }

        mutating func encoded() -> Data? {
            guard let end else { return nil }
            let envelope = Envelope(capture: id, end: end, records: records)
            guard let data = try? JSONEncoder().encode(envelope), data.count <= Self.maximumBytes
            else { return nil }
            return data
        }

        private mutating func permits(_ now: TimeInterval) -> Bool {
            guard end == nil else { return false }
            guard started.isFinite, now.isFinite, now >= started,
                lastRecordedTime.map({ now >= $0 }) ?? true
            else {
                finish(.invalidClock)
                return false
            }
            guard now - started < Self.maximumSeconds else {
                finish(.deadline)
                return false
            }
            guard records.count < Self.maximumRecords else {
                finish(.budget)
                return false
            }
            return true
        }
    }

    /// This observer never reads private slider subviews, writes volume, or changes the audio session.
    /// One capture-wide deadline/budget survives sequential native-control presentations.
    @MainActor
    final class FoundationSystemVolumeDiagnostics: ObservableObject {
        static let shared = FoundationSystemVolumeDiagnostics()
        enum ManualState: Equatable {
            case waitingForView, ready, running, finished
        }

        @Published private(set) var manualState = ManualState.waitingForView
        private let mode: FoundationSystemVolumeCapture.Mode
        private var arming: FoundationSystemVolumeCapture.Arming
        private var capture: FoundationSystemVolumeCapture?
        private var exported = false
        private weak var view: MPVolumeView?
        private var registration: UUID?
        private var volumeObservation: NSKeyValueObservation?
        private var notifications: [NSObjectProtocol] = []
        private var deadline: Task<Void, Never>?

        private init() {
            let selected = FoundationSystemVolumeCapture.Mode.select(
                arguments: ProcessInfo.processInfo.arguments,
                bundle: Bundle.main.bundleIdentifier)
            mode = selected
            arming = .init(mode: selected)
        }

        var showsManualControl: Bool { mode == .manual }
        var canArm: Bool { mode == .manual && manualState == .ready }

        func arm() {
            guard mode == .manual, let view, let token = registration,
                view.window != nil, !view.bounds.isEmpty,
                view.bounds.width.isFinite, view.bounds.height.isFinite,
                view.bounds.width <= 16_384, view.bounds.height <= 16_384
            else { return }
            guard startCapture(explicitlyArmed: true) else { return }
            observe(view, token: token)
            updateManualState()
        }

        /// The existing in-app button supplies the same intent branch it will toggle next.
        func recordTransportRequest(wantsPlayback: Bool) {
            guard let registration, arming.started != nil else { return }
            record(registration, event: wantsPlayback ? .pauseRequested : .playRequested)
        }

        private func updateManualState() {
            guard mode == .manual else { return }
            let next: ManualState
            if arming.finished {
                next = .finished
            } else if arming.started != nil {
                next = .running
            } else {
                next = registration != nil && view != nil ? .ready : .waitingForView
            }
            if manualState != next { manualState = next }
        }

        @MainActor
        final class Coordinator {
            private var token: UUID?
            func attach(_ view: MPVolumeView) {
                token = FoundationSystemVolumeDiagnostics.shared.attach(view)
            }
            func update() {
                guard let token else { return }
                FoundationSystemVolumeDiagnostics.shared.record(token, event: .updated)
            }
            func retire() {
                guard let token else { return }
                FoundationSystemVolumeDiagnostics.shared.retire(token)
                self.token = nil
            }
        }

        private func attach(_ next: MPVolumeView) -> UUID? {
            guard mode != .disabled, !arming.finished, capture?.end == nil else { return nil }
            if let registration { retire(registration) }
            stopObservations()
            guard capture?.end == nil else { return nil }
            let token = UUID()
            view = next
            registration = token
            if mode == .automatic, arming.started == nil {
                guard startCapture(explicitlyArmed: false) else { return nil }
            }
            if arming.started != nil { observe(next, token: token) }
            updateManualState()
            return capture?.end == nil ? token : nil
        }

        private func startCapture(explicitlyArmed: Bool) -> Bool {
            let expires = ContinuousClock.now.advanced(
                by: .seconds(FoundationSystemVolumeCapture.maximumSeconds))
            let now = ProcessInfo.processInfo.systemUptime
            guard
                arming.begin(
                    now: now, hasCurrentView: registration != nil && view != nil,
                    explicitlyArmed: explicitlyArmed)
            else { return false }
            capture = .init(started: now)
            deadline = Task { [weak self] in
                do {
                    try await Task.sleep(until: expires, clock: .continuous)
                } catch { return }
                self?.finish(.deadline)
            }
            return true
        }

        private func observe(_ next: MPVolumeView, token: UUID) {
            guard registration == token, let ingress = arming.ingress else {
                finish(.invalidClock)
                return
            }
            guard ingress.activate(view: token, now: ProcessInfo.processInfo.systemUptime) else {
                finish(ingress.state.end ?? .invalidClock)
                return
            }
            let session = AVAudioSession.sharedInstance()
            capture?.begin(
                view: token, sample: sample(session, next),
                now: ProcessInfo.processInfo.systemUptime)
            exportIfFinished()
            guard capture?.end == nil else { return }
            volumeObservation = session.observe(\.outputVolume, options: [.initial, .new]) {
                [weak self] observed, change in
                let received = ProcessInfo.processInfo.systemUptime
                guard let ticket = ingress.admit(view: token, now: received) else { return }
                let payload = FoundationSystemVolumeCapture.Callback(
                    ticket: ticket,
                    event: .volumeChanged, reason: nil,
                    audio: .init(
                        volume: change.newValue,
                        ports: observed.currentRoute.outputs.prefix(17).map(\.portType)))
                Task { @MainActor [weak self] in self?.record(payload) }
            }
            notifications.append(
                NotificationCenter.default.addObserver(
                    forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
                ) { [weak self] notification in
                    let received = ProcessInfo.processInfo.systemUptime
                    guard let ticket = ingress.admit(view: token, now: received) else { return }
                    let reason = FoundationSystemVolumeCapture.Reason.routeChange(
                        (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?
                            .uintValue)
                    let source = AVAudioSession.sharedInstance()
                    let payload = FoundationSystemVolumeCapture.Callback(
                        ticket: ticket,
                        event: .routeChanged, reason: reason,
                        audio: .init(
                            volume: source.outputVolume,
                            ports: source.currentRoute.outputs.prefix(17).map(\.portType)))
                    Task { @MainActor [weak self] in self?.record(payload) }
                })
            notifications.append(
                NotificationCenter.default.addObserver(
                    forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
                ) { [weak self] _ in
                    let received = ProcessInfo.processInfo.systemUptime
                    guard let ticket = ingress.admit(view: token, now: received) else { return }
                    let source = AVAudioSession.sharedInstance()
                    let payload = FoundationSystemVolumeCapture.Callback(
                        ticket: ticket,
                        event: .foreground, reason: nil,
                        audio: .init(
                            volume: source.outputVolume,
                            ports: source.currentRoute.outputs.prefix(17).map(\.portType)))
                    Task { @MainActor [weak self] in self?.record(payload) }
                })
            // These are public session lifecycle notifications, not activate() call completions.
            let sessionEvents: [(Notification.Name, FoundationSystemVolumeCapture.Event)] = [
                (AVAudioSession.didBecomeActiveNotification, .sessionActive),
                (AVAudioSession.didBecomeInactiveNotification, .sessionInactive),
            ]
            for (name, event) in sessionEvents {
                notifications.append(
                    NotificationCenter.default.addObserver(
                        forName: name, object: session, queue: .main
                    ) { [weak self] _ in
                        let received = ProcessInfo.processInfo.systemUptime
                        guard let ticket = ingress.admit(view: token, now: received) else { return }
                        let source = AVAudioSession.sharedInstance()
                        let payload = FoundationSystemVolumeCapture.Callback(
                            ticket: ticket, event: event, reason: nil,
                            audio: .init(
                                volume: source.outputVolume,
                                ports: source.currentRoute.outputs.prefix(17).map(\.portType)))
                        Task { @MainActor [weak self] in self?.record(payload) }
                    })
            }
        }

        private func sample(_ session: AVAudioSession, _ view: MPVolumeView)
            -> FoundationSystemVolumeCapture.Sample
        {
            .init(
                volume: session.outputVolume,
                ports: session.currentRoute.outputs.prefix(17).map(\.portType),
                attached: view.window != nil, bounds: view.bounds.size)
        }

        private func record(
            _ token: UUID, event: FoundationSystemVolumeCapture.Event,
            reason: FoundationSystemVolumeCapture.Reason? = nil
        ) {
            guard registration == token, let view, arming.started != nil, capture?.end == nil else {
                return
            }
            capture?.append(
                view: token, event: event, reason: reason,
                sample: sample(AVAudioSession.sharedInstance(), view),
                now: ProcessInfo.processInfo.systemUptime)
            exportIfFinished()
        }

        private func record(_ payload: FoundationSystemVolumeCapture.Callback) {
            if registration == payload.ticket.view, let view, capture?.end == nil {
                capture?.append(
                    view: payload.ticket.view, event: payload.event, reason: payload.reason,
                    sample: .init(
                        audio: payload.audio, attached: view.window != nil, bounds: view.bounds.size
                    ),
                    now: ProcessInfo.processInfo.systemUptime, received: payload.ticket.received)
                exportIfFinished()
            }
            if payload.ticket.exhaustsBudget { finish(.callbackBudget) }
        }

        private func retire(_ token: UUID) {
            guard registration == token else { return }
            arming.ingress?.retire(view: token)
            if arming.started != nil, let view {
                capture?.retire(
                    view: token, sample: sample(AVAudioSession.sharedInstance(), view),
                    now: ProcessInfo.processInfo.systemUptime)
            }
            stopObservations()
            registration = nil
            view = nil
            exportIfFinished()
            updateManualState()
        }

        private func stopObservations() {
            volumeObservation?.invalidate()
            volumeObservation = nil
            for observer in notifications { NotificationCenter.default.removeObserver(observer) }
            notifications = []
        }

        private func finish(_ reason: FoundationSystemVolumeCapture.End) {
            let reason = arming.ingress?.state.end ?? reason
            arming.finish(reason)
            capture?.finish(reason)
            exportIfFinished()
        }

        private func exportIfFinished() {
            guard !exported, capture?.end != nil else { return }
            exported = true
            arming.finish(capture?.end ?? .explicit)
            deadline?.cancel()
            deadline = nil
            stopObservations()
            registration = nil
            view = nil
            updateManualState()
            guard let data = capture?.encoded(), let json = String(data: data, encoding: .utf8)
            else { return }
            // One bounded existing-private-journal write, outside the observed UI path.
            Task.detached(priority: .utility) {
                FoundationJournal.shared.record("volumeDiagnostic " + json)
            }
        }
    }
#endif

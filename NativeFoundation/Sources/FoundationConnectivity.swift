import Combine
import Foundation
import Network

/// Advisory presentation state; an explicit normal request can override a stale path observation.
@MainActor
final class FoundationConnectivity: ObservableObject {
    enum Status: Equatable { case checking, available, connecting, unavailable, restricted }
    @Published private(set) var status: Status = .checking
    @Published private(set) var localOnly = false
    @Published private(set) var offlineMode = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var retryFailure: FoundationLibraryError?
    @Published private(set) var isRetrying = false
    @Published private(set) var successfulRetryRevision = 0
    var hasConnectionIssue: Bool { !localOnly && status == .available && statusMessage != nil }
    @Published private(set) var usesWiFiOrWired = false
    @Published private(set) var usesCellular = false
    var isConnected: Bool { !offlineMode && status == .available }
    var recoveryTitle: String {
        switch retryFailure {
        case .authentication: "Account Access Needed"
        case .secureConnection: "Secure Connection Failed"
        case .credentials: "Saved Sign-In Unavailable"
        case .invalidServer: "Server Address Needed"
        case .invalidResponse: "Unsupported Server Response"
        default: "No Connection"
        }
    }
    var recoverySymbol: String {
        switch retryFailure {
        case .authentication: "person.crop.circle.badge.exclamationmark"
        case .secureConnection: "lock.shield"
        case .credentials: "key"
        case .invalidServer: "server.rack"
        case .invalidResponse: "exclamationmark.triangle"
        default: "wifi.exclamationmark"
        }
    }
    var streamingPath: FoundationStreamingPath {
        guard isLive else { return FoundationStreamingPath() }
        return FoundationStreamingPath(
            isAvailable: observation?.status == .available,
            usesWiFiOrWired: observation?.wifi ?? false,
            usesCellular: observation?.cellular ?? false,
            isExpensive: observation?.expensive ?? false,
            isConstrained: observation?.constrained ?? false)
    }
    private var monitor: NWPathMonitor?
    private var settleTask: Task<Void, Never>?
    private var generation: UInt = 0
    private var isLive = true
    private let settleDuration: Duration
    private let retry: @Sendable () async throws -> Void
    private var observation: Observation?
    private struct Observation: Equatable {
        let status: Status
        let wifi: Bool
        let cellular: Bool
        let expensive: Bool
        let constrained: Bool
    }

    init(
        offlineMode: Bool = false, monitorConnectivity: Bool = true,
        settleDuration: Duration = .milliseconds(500),
        retry: @escaping @Sendable () async throws -> Void
    ) {
        self.offlineMode = offlineMode
        self.localOnly = offlineMode
        self.retry = retry
        self.settleDuration = settleDuration
        if monitorConnectivity {
            let monitor = NWPathMonitor()
            self.monitor = monitor
            monitor.pathUpdateHandler = { [weak self] path in
                let status: Status
                switch path.status {
                case .satisfied: status = .available
                case .requiresConnection: status = .connecting
                case .unsatisfied:
                    status = path.unsatisfiedReason == .notAvailable ? .unavailable : .restricted
                @unknown default: status = .checking
                }
                let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
                let cellular = path.usesInterfaceType(.cellular)
                let expensive = path.isExpensive
                let constrained = path.isConstrained
                Task { @MainActor [weak self] in
                    self?.update(
                        status: status, wifiOrWired: wifi, cellular: cellular,
                        expensive: expensive, constrained: constrained)
                }
            }
            monitor.start(queue: DispatchQueue(label: "Velacanto.Connectivity"))
        }
    }

    isolated deinit {
        monitor?.cancel()
        settleTask?.cancel()
    }

    func update(
        status: Status, wifiOrWired: Bool, cellular: Bool,
        expensive: Bool = false, constrained: Bool = false
    ) {
        guard isLive else { return }
        let next = Observation(
            status: status, wifi: wifiOrWired, cellular: cellular,
            expensive: expensive, constrained: constrained)
        guard observation != next else { return }
        let connectionChanged =
            observation?.status != status || observation?.wifi != wifiOrWired
            || observation?.cellular != cellular
        observation = next
        // Cost-only updates affect the next resource without restarting path settling or retries.
        guard connectionChanged else { return }
        generation &+= 1
        settleTask?.cancel()
        usesWiFiOrWired = wifiOrWired
        usesCellular = cellular
        if status == .unavailable || status == .restricted {
            let epoch = generation
            let delay = settleDuration
            settleTask = Task { [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, self.isLive, self.generation == epoch else { return }
                self.publish(status)
            }
        } else {
            publish(status)
        }
    }

    private func publish(_ next: Status) {
        status = next
        retryFailure = nil
        localOnly = offlineMode || next == .unavailable || next == .restricted
        switch next {
        case .checking: statusMessage = "Checking connection…"
        case .connecting: statusMessage = "Connecting. Downloaded music remains available."
        case .available: statusMessage = nil
        case .unavailable:
            statusMessage =
                "Offline. Downloaded music is in Library."
        case .restricted:
            statusMessage =
                "Network access is restricted. Downloaded music is in Library."
        }
    }

    func setOfflineMode(_ enabled: Bool) {
        guard isLive, offlineMode != enabled else { return }
        generation &+= 1
        settleTask?.cancel()
        offlineMode = enabled
        // Reapply the actual observed path; manual mode never fabricates a radio failure.
        publish(observation?.status ?? status)
    }

    func retryOnline() async {
        guard isLive, !offlineMode, !isRetrying, !Task.isCancelled else { return }
        isRetrying = true
        defer { isRetrying = false }
        let epoch = generation
        do {
            try await retry()
            guard isLive, epoch == generation, !Task.isCancelled else { return }
            settleTask?.cancel()
            publish(.available)
            successfulRetryRevision += 1
        } catch {
            guard isLive, epoch == generation, !Task.isCancelled else { return }
            let failure = FoundationLibraryError.category(error)
            guard failure != .cancelled else { return }
            retryFailure = failure
            switch failure {
            case .authentication:
                statusMessage =
                    "Sign in again or check your account permissions. Downloaded music is in Library."
            case .secureConnection:
                statusMessage =
                    "A secure connection could not be established. Check the server address and connection. Downloaded music is in Library."
            case .credentials, .invalidServer, .invalidResponse:
                statusMessage = failure.localizedDescription + " Downloaded music is in Library."
            default:
                statusMessage = "Server unavailable. Downloaded music is in Library."
            }
        }
    }

    func invalidate() {
        isLive = false
        generation &+= 1
        monitor?.cancel()
        settleTask?.cancel()
    }
}

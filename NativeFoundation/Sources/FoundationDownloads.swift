import Combine
import Darwin
import Foundation
import ImageIO
import Network

#if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst) && !DEBUG && !FOUNDATION_ISOLATED_TEST_HOST
    import UIKit
#endif

nonisolated enum FoundationDownloadState: String, Sendable {
    case queued, expanding, waitingForWiFi, downloading, ready, cancelled, failed
}

nonisolated enum FoundationDownloadAvailability: Equatable, Sendable {
    case unavailable
    case partial(ready: Int, total: Int)
    case ready
}

struct FoundationDownloadOwner: Identifiable {
    let id: String
    // In-memory identity rejects results from removed owners or newer explicit reacquisition.
    var reconciliationIdentity = UUID()
    // Never persisted or copied into a replacement owner.
    var lastOriginalFailure: FoundationDownloadError? = nil
    var item: FoundationItem
    var tracks: [FoundationItem]
    var state: FoundationDownloadState
    var requestedQuality: FoundationDownloadQuality = .original
    var systemManaged = false
    var activeTrackID: String? = nil
    var activeTrackProgress: Double? = nil
    var progress: Double = 0
    var availability: FoundationDownloadAvailability = .unavailable
    var status: String {
        switch state {
        case .queued: "Waiting"
        case .expanding: "Reading tracks"
        case .waitingForWiFi: "Waiting for Wi-Fi"
        case .downloading: "Downloading"
        case .ready:
            switch availability {
            case .ready: "On Device"
            case .partial: "Partially On Device"
            case .unavailable: "No tracks On Device"
            }
        case .cancelled:
            if item.kind == .track && systemManaged && requestedQuality == .original
                && FoundationDownloadOptions.supportsManagedOriginal
            {
                "Paused. Keep VelaCanto open and choose Retry Download from the song menu."
            } else {
                "Cancelled — downloaded tracks are retained"
            }
        case .failed: "Download incomplete — retry when ready"
        }
    }
}

/// One account owns download intent, native transfers, snapshots and playback leases.
@MainActor
final class FoundationDownloads: ObservableObject {
    typealias Transfer =
        @Sendable (
            FoundationDownloadSource, URL, Bool,
            @escaping @Sendable (Int64, Int64?) -> Void
        ) async throws -> Void
    typealias ConvertedTransfer =
        @Sendable (
            FoundationDownloadConversionProposal, URL, Bool,
            @escaping @Sendable (Int64, Int64?) -> Void
        ) async throws -> FoundationVerifiedConvertedDownload
    typealias NativeTransfer =
        @Sendable (
            FoundationNativeDownloadProposal, FoundationNativeAllocationStore, Bool,
            @escaping FoundationDownloadTransport.Progress
        ) async throws -> FoundationDownloadManifest.File
    typealias NativeRetirement = @Sendable (Set<String>, URL) async -> Set<String>

    /// Only durable sign-out supplies this operation-bound recovery. A restored
    /// receipt alone never authorizes deletion or establishes native finality.
    struct SignOutNativeRecovery {
        let operation: UUID
        let current: @MainActor @Sendable () async -> Bool
        let retireAllocated:
            @MainActor @Sendable (
                FoundationNativeAllocationStore,
                FoundationScopedAccountRemoval.ColdAllocatedCandidate
            ) async -> Bool
    }
    typealias FileVerifier =
        @Sendable ([String: FoundationDownloadManifest.File], URL) async throws
        -> [String: FoundationDownloadManifest.File]

    struct OptionsRequest: Identifiable {
        enum Action {
            case download, downloadAgain, existingOriginalAgain, preferencesOnly, retryOriginal
        }
        let id = UUID()
        let item: FoundationItem
        let initial: FoundationDownloadOptions
        let action: Action
        let ownerIdentity: UUID?
        var issue: FoundationDownloadError? = nil
        var previousOriginalFailure: FoundationDownloadError? = nil
        var canAssessSong: Bool {
            initial.requestsManagedOriginal && item.kind == .track && action != .preferencesOnly
        }

        var hasOneTimeAlternatives: Bool {
            initial.requestsManagedOriginal && !requiresNewRequest
        }

        var requiresNewRequest: Bool {
            // Generic Save always changes preferences only for a retained owner.
            action == .preferencesOnly || action == .existingOriginalAgain
                || action == .retryOriginal
        }
    }

    // Explicit single-song Download, new Download Again and qualified Retry only.
    // They are foreground-only and never restored from the manifest.
    struct PendingOriginal: Identifiable {
        let request: OptionsRequest
        let revision: UInt
        let epoch: UInt
        var id: UUID { request.id }
    }

    @Published private(set) var pendingOriginals: [PendingOriginal] = []
    @Published private var originalAdmissionSuspended = false
    @Published private var interruptedOriginalIdentity: UUID?
    private var originalCheck: Task<Void, Never>?
    private var checkingOriginalID: UUID?
    private let downloadOptionsRevision: @MainActor () -> UInt
    #if DEBUG
        // The isolated observer exercises the commit boundary without a permit,
        // a delivery, a media request or access to a real transfer owner.
        var isolatedOriginalCommit: ((OriginalAssessment) -> Bool)?
    #endif

    private var automaticOriginalAvailable: Bool {
        guard !originalAdmissionSuspended else { return false }
        #if DEBUG
            if originalRoot != nil, nativeTransfer != nil, isolatedOriginalCommit != nil {
                return true
            }
        #endif
        #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst) && !DEBUG && !FOUNDATION_ISOLATED_TEST_HOST
            return isManagedOriginalApp && UIApplication.shared.applicationState == .active
        #else
            return false
        #endif
    }

    private func matchesOriginalPreference(_ pending: PendingOriginal) -> Bool {
        // The quality reader refreshes both values. The revision catches a change
        // away from this pair and back while a metadata check was suspended.
        requestedQuality() == .original && systemManagedDownloads()
            && pending.revision == downloadOptionsRevision() && pending.epoch == generation
    }

    private func currentRequest(_ id: UUID) -> OptionsRequest? {
        if let request = optionsRequest, request.id == id { return request }
        guard checkingOriginalID == id, let first = pendingOriginals.first, first.id == id
        else { return nil }
        return first.request
    }

    /// Keep the acquisition failure with the request, independent of the owner's
    /// general status message. Never pass raw server or media errors to the view.
    static func originalFailure(_ error: Error) -> FoundationDownloadError {
        if let known = error as? FoundationDownloadError {
            if known == .cleanup { return .originalProblem(.receipt) }
            return known
        }
        if let binding = error as? FoundationJellyfinLibrary.ManagedOriginalBinding.Failure {
            switch binding {
            case .changed, .substituted, .stale: return .originalProblem(.changed)
            case .unauthorized: return .originalProblem(.metadata)
            default: return .response
            }
        }
        if let refusal = error as? FoundationManagedOriginalFLAC.Failure {
            switch refusal {
            case .duration: return .originalProblem(.timing)
            case .profile, .candidate: return .unsupportedManagedOriginalSource
            default: return .originalProblem(.verification)
            }
        }
        if error is FoundationManagedOriginalFLAC.PCMFailure {
            return .originalProblem(.verification)
        }
        if error is URLError { return .network }
        return .originalProblem(.processing)
    }

    private func originalBlock(_ item: FoundationItem) -> FoundationDownloadError {
        let track = item.id
        if isExcluded(track) { return .originalProblem(.excluded) }
        if quarantinedNativeTrackIDs.contains(track) || hasPendingNativeCleanup
            || manifest.removedOriginals?.values.contains(where: { $0.track == track }) == true
        {
            return .originalProblem(.receipt)
        }
        if pendingDeletion.contains(track) { return .originalProblem(.removing) }
        if (leases[track] ?? 0) > 0 { return .originalProblem(.leased) }
        if isLoading { return .originalProblem(.inventory) }
        if activeOwner == ownerID(item) { return .originalProblem(.active) }
        if !liveNativeSessions.isEmpty || !settlingNativeSessions.isEmpty {
            return .originalProblem(.settling)
        }
        if let problem = originalDrainBlock(for: track) { return .originalProblem(problem) }
        if let file = manifest.files[track] {
            return .originalProblem(file.nativePackage == nil ? .file : .package)
        }
        if requestedQuality() != .original || !systemManagedDownloads() {
            return .originalProblem(.settings)
        }
        if !automaticOriginalAvailable { return .originalProblem(.unavailable) }
        return .originalProblem(.existing)
    }

    func hasAppFile(_ item: FoundationItem) -> Bool {
        guard item.kind == .track, isReady(item), let file = manifest.files[item.id] else {
            return false
        }
        return file.nativePackage == nil
    }

    private func retainedOriginalBlocksNewStorage(_ item: FoundationItem) -> Bool {
        guard item.kind == .track, automaticOriginalAvailable,
            manifest.files[item.id] != nil, !isExcluded(item.id),
            requestedQuality() == .original, systemManagedDownloads()
        else { return false }
        // A stored app file can belong to several collections. Only explicit
        // removal can free it. Never convert an existing file in place.
        errorMessage = originalBlock(item).errorDescription
        return true
    }

    // A retired unpublished package stays recorded for account removal. Only
    // the exact completed session can pass the separate on-disk drain check.
    private func originalDrainBlock(for track: String) -> FoundationDownloadError.OriginalProblem? {
        for (id, proof) in retiredOriginals {
            guard knownNativeSessions.contains(id), !consumedNoFactorySessions.contains(id),
                proof.package.sessionIdentifier == id, !proof.trackID.isEmpty
            else { return .otherSession }
            if proof.trackID == track,
                !drainedNativeSessions.contains(id) || originalDrainWrites[id] == nil
            {
                return .previousSession
            }
        }
        return nil
    }

    private func retryMediaIsClear(_ track: String, enqueue: Bool = false) -> Bool {
        manifest.files[track] == nil && !readyFileIDs.contains(track)
            && !isExcluded(track) && !quarantinedNativeTrackIDs.contains(track)
            && !pendingDeletion.contains(track) && (leases[track] ?? 0) == 0
            // Queueing behind another worker grants nothing. All actual checks
            // repeat with enqueue=false once the worker is idle.
            && ((enqueue && worker != nil)
                || (!hasPendingNativeCleanup && liveNativeSessions.isEmpty
                    && settlingNativeSessions.isEmpty))
            && originalDrainBlock(for: track) == nil
            && !accountClearInProgress && !pendingClear && !isLoading
            && manifest.removedOriginals?.values.contains(where: { $0.track == track }) != true
    }

    private func eligibleOriginalRetry(_ request: OptionsRequest, enqueue: Bool = false) -> Bool {
        let item = request.item
        let id = ownerID(item)
        guard request.action == .retryOriginal, request.canAssessSong,
            admitsAccountWork, storageUsable, !resetting, allowNativeCleanup,
            activeOwner != id, paused.contains(id), !reacquiring.contains(id),
            originalDeliveries[id] == nil, retryMediaIsClear(item.id, enqueue: enqueue),
            let owner = owners.first(where: { $0.id == id }),
            owner.reconciliationIdentity == request.ownerIdentity,
            owner.state == .failed || owner.state == .cancelled,
            owner.systemManaged, owner.requestedQuality == .original,
            owner.item.kind == .track, owner.item.id == item.id,
            owner.tracks.count <= 1, !expanded.contains(id) || owner.tracks.count == 1,
            owner.tracks.allSatisfy({ $0.kind == .track && $0.id == item.id }),
            let library = library as? FoundationJellyfinLibrary,
            library.catalogAccountIdentity == accountScope,
            library.acceptsOriginalOwner(owner.item),
            !projectTracks([owner.item], nil).isEmpty
        else { return false }
        return true
    }

    /// Menu projection only. Revalidate every withdrawal from disk at both
    /// assessment boundaries. A retained owner is never itself a grant.
    func canDownloadRemovedOriginal(_ item: FoundationItem) -> Bool {
        let track = item.id
        let id = ownerID(item)
        guard item.kind == .track, automaticOriginalAvailable, isExcluded(track),
            admitsAccountWork, storageUsable, !resetting, allowNativeCleanup,
            !accountClearInProgress, !pendingClear, !isLoading,
            manifest.files[track] == nil, !readyFileIDs.contains(track),
            !quarantinedNativeTrackIDs.contains(track), !pendingDeletion.contains(track),
            (leases[track] ?? 0) == 0, activeOwner != id, originalDeliveries[id] == nil,
            !paused.contains(id), expanded.contains(id), !reacquiring.contains(id),
            let owner = owners.first(where: { $0.id == id }),
            owner.item.kind == .track, owner.item.id == track, owner.state == .ready,
            owner.systemManaged, owner.requestedQuality == .original,
            owner.tracks.count == 1, owner.tracks.first?.kind == .track,
            owner.tracks.first?.id == track,
            manifest.removedOriginals?.values.contains(where: { $0.track == track }) == true,
            !owners.contains(where: { other in
                other.id != id && other.tracks.contains(where: { $0.id == track })
            }),
            let library = library as? FoundationJellyfinLibrary,
            library.catalogAccountIdentity == accountScope,
            library.acceptsOriginalOwner(item), library.acceptsOriginalOwner(owner.item),
            !projectTracks([item], nil).isEmpty, !projectTracks([owner.item], nil).isEmpty
        else { return false }
        return true
    }

    private func eligibleRemovedOriginal(_ request: OptionsRequest, enqueue: Bool = false) -> Bool {
        guard request.action == .existingOriginalAgain, request.canAssessSong,
            canDownloadRemovedOriginal(request.item),
            owners.first(where: { $0.id == ownerID(request.item) })?.reconciliationIdentity
                == request.ownerIdentity,
            originalDrainBlock(for: request.item.id) == nil,
            (enqueue && worker != nil)
                || (!hasPendingNativeCleanup && liveNativeSessions.isEmpty
                    && settlingNativeSessions.isEmpty)
        else { return false }
        return true
    }

    private func recheckRetry(_ pending: PendingOriginal) async throws {
        let request = pending.request
        let withdrawn = request.action == .existingOriginalAgain
        guard request.action == .retryOriginal || withdrawn else { return }
        let revision = manifestRevision
        let pins = retiredOriginals.mapValues { $0.pin }
        let terminals = terminalNativeFinalitySessions.intersection(knownNativeSessions)
            .intersection(drainedNativeSessions).subtracting(consumedNoFactorySessions)
        for id in pins.keys where retiredOriginals[id]?.trackID == request.item.id {
            guard let write = originalDrainWrites[id], await write.value else {
                throw FoundationDownloadError.cleanup
            }
        }
        guard !Task.isCancelled, revision == manifestRevision,
            eligibleOriginalRetry(request) || eligibleRemovedOriginal(request),
            await FoundationScopedAccountRemoval.retryInventoryIsClear(
                directory: directory, expected: manifest, ownerID: ownerID(request.item),
                trackID: request.item.id, retiredPins: pins, finalizedTerminals: terminals,
                reacquiringWithdrawal: withdrawn, resolve: nativeResolution),
            !Task.isCancelled, revision == manifestRevision,
            pins == retiredOriginals.mapValues({ $0.pin }),
            terminals.isSubset(
                of: terminalNativeFinalitySessions.intersection(knownNativeSessions)
                    .intersection(drainedNativeSessions).subtracting(consumedNoFactorySessions)),
            automaticOriginalAvailable, matchesOriginalPreference(pending),
            optionsRequest == nil, checkingOriginalID == request.id,
            currentChoice(request)
        else { throw FoundationDownloadError.cleanup }
    }

    /// Resume the same owner. Neither its reconciliation identity nor any
    /// exclusion is rewritten, even if committing the resumed state fails.
    private func resumeOriginal(
        _ request: OptionsRequest, delivery: FoundationNativeDownloadTransport.OriginalDelivery
    ) -> Bool {
        let id = delivery.intent.ownerID
        guard eligibleOriginalRetry(request),
            let index = owners.firstIndex(where: { $0.id == id }),
            owners[index].reconciliationIdentity == delivery.intent.ownerIdentity,
            paused.remove(id) != nil
        else { return false }
        let previous = manifest
        do {
            try save()
        } catch {
            manifest = previous
            paused.insert(id)
            reportStorageFailure()
            return false
        }
        dismissOriginalInterruption(owners[index].reconciliationIdentity)
        originalDeliveries[id] = delivery
        owners[index].state = .queued
        errorMessage = nil
        schedule()
        return true
    }

    private func queueOriginal(_ request: OptionsRequest) -> Bool {
        guard request.canAssessSong, automaticOriginalAvailable,
            (request.hasOneTimeAlternatives && request.ownerIdentity == nil)
                || eligibleOriginalRetry(request, enqueue: true)
                || (eligibleRemovedOriginal(request, enqueue: true)
                    && requestedQuality() == .original && systemManagedDownloads())
        else { return false }
        if pendingOriginals.contains(where: { $0.request.item.id == request.item.id }) {
            return true
        }
        if optionsRequest?.item.id == request.item.id && optionsRequest?.item.kind == .track {
            return true
        }
        pendingOriginals.append(
            PendingOriginal(
                request: request, revision: downloadOptionsRevision(), epoch: generation))
        scheduleOriginalCheck()
        return true
    }

    func cancelOriginalCheck(_ id: UUID) {
        if checkingOriginalID == id { originalCheck?.cancel() }
        pendingOriginals.removeAll { $0.id == id }
        scheduleOriginalCheck()
    }

    private func clearOriginalChecks() {
        originalCheck?.cancel()
        if !pendingOriginals.isEmpty { pendingOriginals.removeAll() }
    }

    private func scheduleOriginalCheck() {
        // Keep the user's choice pending until the worker can take it. A
        // capability must not wait behind unrelated work in the owner queue.
        guard !originalAdmissionSuspended, worker == nil,
            originalCheck == nil, let first = pendingOriginals.first,
            optionsRequest == nil, originalDeliveries.isEmpty, admitsAccountWork,
            !resetting, !isLoading, allowed, !playbackProtected
        else { return }
        checkingOriginalID = first.id
        originalCheck = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.checkingOriginalID = nil
                self.originalCheck = nil
                self.finishHandoffWorkIfIdle()
                self.scheduleOriginalCheck()
            }
            guard !Task.isCancelled, self.optionsRequest == nil, self.worker == nil,
                self.pendingOriginals.first?.id == first.id, self.originalDeliveries.isEmpty
            else { return }
            await self.processOriginal(first)
        }
    }

    private func processOriginal(_ first: PendingOriginal) async {
        let request = first.request
        if request.action == .retryOriginal, automaticOriginalAvailable,
            matchesOriginalPreference(first), !eligibleOriginalRetry(request),
            let owner = owners.first(where: { $0.id == ownerID(request.item) }),
            owner.reconciliationIdentity == request.ownerIdentity, paused.contains(owner.id),
            !projectTracks([owner.item], nil).isEmpty
        {
            optionsRequest = OptionsRequest(
                item: owner.item, initial: request.initial, action: .preferencesOnly,
                ownerIdentity: owner.reconciliationIdentity, issue: originalBlock(owner.item),
                previousOriginalFailure: owner.lastOriginalFailure)
            pendingOriginals.removeAll { $0.id == request.id }
            return
        }
        guard automaticOriginalAvailable, matchesOriginalPreference(first),
            currentChoice(request), manifest.files[request.item.id] == nil,
            !quarantinedNativeTrackIDs.contains(request.item.id)
        else {
            pendingOriginals.removeAll { $0.id == request.id }
            return
        }
        var committed = false
        var issue = FoundationDownloadError.originalProblem(.admission)
        do {
            try await recheckRetry(first)
            let checked = try await assessPendingOriginal(requestID: request.id)
            try await recheckRetry(first)
            guard !Task.isCancelled, optionsRequest == nil, worker == nil else { return }
            if matchesOriginalPreference(first), automaticOriginalAvailable,
                canConfirmNewOriginal(checked)
            {
                #if DEBUG
                    if originalRoot != nil, nativeTransfer != nil, let isolatedOriginalCommit {
                        committed = isolatedOriginalCommit(checked)
                    }
                #endif
                #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst) && !DEBUG && !FOUNDATION_ISOLATED_TEST_HOST
                    if isManagedOriginalApp { committed = commitManagedOriginal(checked) }
                #endif
            }
        } catch {
            issue = Self.originalFailure(error)
        }
        guard !Task.isCancelled, pendingOriginals.first?.id == request.id else { return }
        if !committed {
            guard optionsRequest == nil else { return }
            if automaticOriginalAvailable, matchesOriginalPreference(first), currentChoice(request),
                manifest.files[request.item.id] == nil,
                !quarantinedNativeTrackIDs.contains(request.item.id)
            {
                if request.action == .retryOriginal {
                    optionsRequest = OptionsRequest(
                        item: request.item, initial: request.initial, action: .preferencesOnly,
                        ownerIdentity: request.ownerIdentity, issue: issue,
                        previousOriginalFailure: owners.first {
                            $0.reconciliationIdentity == request.ownerIdentity
                                && $0.id == ownerID(request.item)
                        }?.lastOriginalFailure)
                } else {
                    var failed = request
                    failed.issue = issue
                    optionsRequest = failed
                }
            }
        }
        pendingOriginals.removeAll { $0.id == request.id }
    }

    @Published private(set) var optionsRequest: OptionsRequest? {
        didSet { if optionsRequest == nil { scheduleOriginalCheck() } }
    }
    private var resolvingOptionsOwner: String?
    /// Production native acquisition is iOS-only. An injected transfer represents
    /// the explicit synthetic backend used by portable ownership/lifecycle tests.
    private var systemManagementAvailable: Bool {
        #if os(iOS)
            true
        #else
            nativeTransfer != nil
        #endif
    }

    private var optionsRequiredMessage: String {
        systemManagementAvailable
            ? "Original downloads in system Storage are unavailable. Choose Original files or AAC in New Download Options before downloading."
            : "System-managed downloads are not supported on this Mac. Choose file storage in New Download Options before downloading."
    }

    @Published private(set) var owners: [FoundationDownloadOwner] = [] {
        // Raw requested-group membership belongs to this exact owner value,
        // including element writeback, removal, replacement and write rollback.
        didSet {
            derivedMembershipMemo.removeAll()
            artworkReferences.removeAll()
        }
    }
    private var derivedMembershipMemo: [DerivedMembershipKey: [FoundationItem]] = [:]
    @Published private(set) var allowsCellular = false
    @Published private(set) var isLoading = false {
        didSet {
            if isLoading != oldValue { offlineTrackCatalogRevision &+= 1 }
            if !isLoading { scheduleOriginalCheck() }
        }
    }
    @Published private(set) var storageBytes: Int64 = 0
    @Published private(set) var errorMessage: String?
    @Published private(set) var artworkRevision: UInt = 0
    @Published private(set) var catalogRevision: UInt = 0
    @Published private(set) var verifiedReadyRevision: UInt = 0
    /// Changes only when the playable owner projection or its availability can change.
    @Published private(set) var offlineTrackCatalogRevision: UInt = 0
    @Published private(set) var isPreparingOfflinePlaylists = false
    @Published private(set) var offlinePlaylistPreparationMessage: String?
    private var library: any FoundationLibrary
    private let accountScope: String
    private let projectTracks: @MainActor ([FoundationItem], String?) -> [FoundationItem]
    private let observeTracks: @MainActor ([FoundationItem], String?) -> Void
    private let directory: URL
    private let transfer: Transfer
    private let convertedTransfer: ConvertedTransfer
    private let requestedQuality: @MainActor () -> FoundationDownloadQuality
    private let systemManagedDownloads: @MainActor () -> Bool
    private let originalRoot: URL?
    // Only live explicit owners can hold a capability. Never encode or publish it.
    private var originalDeliveries: [String: FoundationNativeDownloadTransport.OriginalDelivery] =
        [:]
    {
        didSet { if originalDeliveries.isEmpty { scheduleOriginalCheck() } }
    }
    private let nativeTransfer: NativeTransfer?
    private let nativeTransferProvesFinality: Bool
    private let nativeRetirement: NativeRetirement?
    private let allowNativeCleanup: Bool
    private let verifyReacquisitionFiles: FileVerifier
    private let verifyInventoryFiles: FileVerifier
    private var manifest = FoundationDownloadManifest()
    private var manifestRevision: UInt = 0
    private var collectionModels: [String: FoundationBrowseModel] = [:]
    private var paused: Set<String> = []
    private var expanded: Set<String> = [] {
        didSet { artworkReferences.removeAll() }
    }
    private var reacquiring: Set<String> = []
    private var leases: [String: Int] = [:]
    private var pendingDeletion: Set<String> = []
    private var quarantinedNativeTrackIDs: Set<String> = []
    private let nativeResolution:
        @Sendable (FoundationNativeDownloadPackage, String) ->
            FoundationNativeDownloadPackage.Resolution
    private var readyFileIDs: Set<String> = [] {
        didSet {
            if readyFileIDs != oldValue { verifiedReadyRevision &+= 1 }
        }
    }
    private(set) var artworkTask: Task<Void, Never>?
    private var attemptedArtwork: Set<String> = []
    private var artworkDeferredForPlayback = false
    #if DEBUG
        private(set) var offlineArtworkScansForTesting = 0
    #endif
    private var worker: Task<Void, Never>?
    private var inventoryTask: Task<Void, Never>?
    #if DEBUG
        var inventoryTaskForTesting: Task<Void, Never>? { inventoryTask }
        /// Fence this synthetic owner and acknowledge its current four owned tasks.
        /// Does not delete storage that another fixture owner still uses.
        func retireOwnedFixtureTasksForTesting() async {
            invalidate()
            let tasks = [artworkTask, worker, syncTask, inventoryTask].compactMap { $0 }
            for task in tasks { await task.value }
        }
        var backgroundSessionJoinEnteredForTesting:
            (@MainActor (String, ContinuousClock.Instant) -> Void)?
        var backgroundSessionReconcileReturnedForTesting:
            (@MainActor (String, ContinuousClock.Instant) -> Void)?
    #endif
    private var resetting = false
    private var syncTask: Task<Void, Never>?
    private var syncPending = false
    private var offlinePreparationPending = false
    private var transferRevision: UInt = 0
    private var activeOwner: String?
    private var monitor: NWPathMonitor?
    private var connected = false
    private var wifi = false
    private var isLive = true {
        didSet { if isLive != oldValue { offlineTrackCatalogRevision &+= 1 } }
    }
    private var handoffAdmission: UUID?
    private var handoffOriginalLibrary: (any FoundationLibrary)?
    private var deferredAllowsCellular: Bool?
    private var deferredReconciliation = false
    private var deferredPresentationRefresh = false
    private var generation: UInt = 0
    private var pendingClear = false
    private var leaseWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var handoffLeaseWaiterID: UUID?
    private var handoffOperations: Set<UUID> = []
    private var handoffOperationsWaiter: (UUID, CheckedContinuation<Bool, Never>)?
    private var handoffWorkWaiter: (UUID, CheckedContinuation<Bool, Never>)?
    private let leaseWaitStarted: (() -> Void)?
    #if DEBUG
        /// Optional acknowledgement for a synthetic progress callback after its actor-side guard.
        var progressCallbackSettledForTesting: (() -> Void)?
    #endif
    private var storageUsable = true {
        didSet { if storageUsable != oldValue { offlineTrackCatalogRevision &+= 1 } }
    }
    // Admission comes only from this account's loaded manifest or a live acquisition.
    private var knownNativeSessions: Set<String> = []
    private var retiredOriginals: [String: FoundationNativeDownloadTransport.RetiredOriginal] = [:]
    private var consumedNoFactorySessions: Set<String> = []
    // Only this retired owner's actual scoped-removal outcome can release a
    // native claim before its account transaction finishes. Bounded by known IDs.
    private var removedNativeSessionOperations: [String: UUID] = [:]
    private struct ConsumedAllocatedSignOutProof {
        let finality: FoundationNativeAllocationStore.Receipt.ColdSignOutProof
        let package: FoundationNativeDownloadPackage
    }
    // Bounded by this retired owner's known allocations. Entries are admitted only
    // from exact tombstones actually unlinked by its scoped removal worker.
    private var consumedAllocatedSignOutProofs: [String: ConsumedAllocatedSignOutProof] = [:]
    private var accountClearInProgress = false
    private var finalizedNativeSessions: Set<String> = []
    private var terminalNativeFinalitySessions: Set<String> = []
    private var inventoryRetiredNativeSessions: Set<String> = []
    private let nativeInventoryRetired: @MainActor (Set<String>) -> Void
    private var liveNativeSessions: Set<String> = []
    private var settlingNativeSessions: Set<String> = []
    private var drainedNativeSessions: Set<String> = []
    private var nativeSessionWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    init(
        scope: String, library: any FoundationLibrary, root: URL? = nil,
        transfer: Transfer? = nil, monitorConnectivity: Bool = true,
        convertedTransfer: ConvertedTransfer? = nil,
        requestedQuality: @escaping @MainActor () -> FoundationDownloadQuality = { .original },
        systemManagedDownloads: @escaping @MainActor () -> Bool = { false },
        downloadOptionsRevision: @escaping @MainActor () -> UInt = { 0 },
        nativeTransfer: NativeTransfer? = nil,
        nativeRetirement: NativeRetirement? = nil,
        allowNativeCleanup: Bool = true,
        leaseWaitStarted: (() -> Void)? = nil,
        nativeResolution:
            @escaping @Sendable (FoundationNativeDownloadPackage, String) ->
            FoundationNativeDownloadPackage.Resolution = { $0.resolution(scope: $1) },
        verifyReacquisitionFiles: FileVerifier? = nil,
        verifyInventoryFiles: FileVerifier? = nil,
        nativeInventoryRetired: @escaping @MainActor (Set<String>) -> Void = { _ in },
        observeTracks: @escaping @MainActor ([FoundationItem], String?) -> Void = { _, _ in },
        projectTracks: @escaping @MainActor ([FoundationItem], String?) -> [FoundationItem] = {
            items, _ in items
        }
    ) {
        self.library = library
        self.nativeInventoryRetired = nativeInventoryRetired
        self.accountScope = scope
        self.originalRoot = root
        self.requestedQuality = requestedQuality
        self.systemManagedDownloads = systemManagedDownloads
        self.downloadOptionsRevision = downloadOptionsRevision
        self.nativeTransferProvesFinality = nativeTransfer == nil
        self.nativeTransfer = nativeTransfer
        self.nativeResolution = nativeResolution
        self.allowNativeCleanup = allowNativeCleanup
        self.leaseWaitStarted = leaseWaitStarted
        self.nativeRetirement = nativeRetirement
        self.convertedTransfer =
            convertedTransfer ?? { proposal, target, cellular, progress in
                try await FoundationConvertedDownload.transfer(
                    proposal: proposal, to: target, allowsCellular: cellular, progress: progress)
            }
        self.projectTracks = projectTracks
        self.observeTracks = observeTracks
        self.verifyReacquisitionFiles =
            verifyReacquisitionFiles ?? { files, directory in
                try await FoundationDownloadStorage.verifiedFiles(files, directory: directory)
            }
        self.verifyInventoryFiles =
            verifyInventoryFiles ?? { files, directory in
                try await FoundationDownloadStorage.verifiedFiles(files, directory: directory)
            }
        directory = FoundationDownloadStorage.directory(scope: scope, root: root)
        self.transfer =
            transfer ?? { source, target, cellular, progress in
                try await FoundationDownloadTransport.transfer(
                    source: source, to: target, allowsCellular: cellular, progress: progress)
            }
        do {
            try FoundationDownloadStorage.prepare(directory)
            manifest = try FoundationDownloadStorage.load(directory: directory)
            knownNativeSessions = manifest.nativePendingSessions ?? []
            knownNativeSessions.formUnion(
                manifest.allocationEntries.compactMap { $0.value.nativePackage?.sessionIdentifier })
            allowsCellular = manifest.allowsCellular
            for saved in manifest.owners {
                if saved.paused { paused.insert(saved.id) }
                if saved.expanded { expanded.insert(saved.id) }
                if saved.reacquiresExcludedTracks == true { reacquiring.insert(saved.id) }
                owners.append(
                    FoundationDownloadOwner(
                        id: saved.id, item: saved.item.item, tracks: saved.tracks.map(\.item),
                        state: saved.paused ? .cancelled : .queued,
                        requestedQuality: saved.requestedQuality ?? .original,
                        systemManaged: saved.systemManaged ?? false))
            }
            replayObservedTracks()
            if manifest.files.isEmpty && (manifest.artwork?.isEmpty ?? true)
                && (manifest.nativePendingSessions?.isEmpty ?? true)
            {
                try finishInventory()
            } else {
                beginInventory()
            }
        } catch {
            storageUsable = false
            errorMessage =
                "Downloaded storage could not be read safely. Remove downloaded storage before retrying."
        }
        refreshBytes()
        if monitorConnectivity {
            let monitor = NWPathMonitor()
            self.monitor = monitor
            monitor.pathUpdateHandler = { [weak self] path in
                let connected = path.status == .satisfied
                let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
                Task { @MainActor [weak self] in
                    self?.receiveConnectivity(connected: connected, wifi: wifi)
                }
            }
            monitor.start(queue: DispatchQueue(label: "Velacanto.DownloadConnectivity"))
        }
    }

    isolated deinit {
        originalCheck?.cancel()
        artworkTask?.cancel()
        worker?.cancel()
        syncTask?.cancel()
        inventoryTask?.cancel()
        monitor?.cancel()
    }

    #if FOUNDATION_ISOLATED_TEST_HOST
        var isolatedBackgroundProofDelay: (@Sendable () async -> Void)?
        var isolatedNoFactoryCheckpoint: FoundationScopedAccountRemoval.NoFactoryCheckpoint?
        var isolatedAfterAccountRemoval: (@MainActor () async -> Void)?
        var isolatedAllocatedRetirement:
            (@Sendable (FoundationNativeAllocationStore) throws -> Void)?

        func isolatedRecordNativeFinality(_ identifier: String) {
            if knownNativeSessions.contains(identifier) {
                finalizedNativeSessions.insert(identifier)
            }
        }

        func isolatedTrackTerminalNativeSession(_ identifier: String, finalized: Bool) {
            knownNativeSessions.insert(identifier)
            if finalized { terminalNativeFinalitySessions.insert(identifier) }
        }

        /// Exercises the exact track lease/release bookkeeping without resolving a
        /// synthetic bookmark or declaring the fake package ready for playback.
        func isolatedAcquireNativePlaybackLease(trackID: String) throws
            -> FoundationPlaybackResource
        {
            guard admitsAccountWork, let package = manifest.files[trackID]?.nativePackage,
                knownNativeSessions.contains(package.sessionIdentifier)
            else { throw FoundationDownloadError.cleanup }
            return leasedResource(url: package.nativeURL, trackID: trackID)
        }

        func isolatedSeedAllocatedFile(trackID: String, file: FoundationDownloadManifest.File)
            throws
        {
            guard let package = file.nativePackage, manifest.files[trackID] == nil else {
                throw FoundationDownloadError.cleanup
            }
            manifest.files[trackID] = file
            knownNativeSessions.insert(package.sessionIdentifier)
            try save()
        }
    #endif

    private var originalDrainWrites: [String: Task<Bool, Never>] = [:]

    private func commitOriginalDrain(_ identifier: String) {
        guard knownNativeSessions.contains(identifier), drainedNativeSessions.contains(identifier),
            let proof = retiredOriginals[identifier], originalDrainWrites[identifier] == nil,
            !consumedNoFactorySessions.contains(identifier)
        else { return }
        let directory = directory
        originalDrainWrites[identifier] = Task.detached(priority: .utility) {
            do {
                try FoundationScopedAccountRemoval.publishDrain(directory: directory, proof: proof)
                return true
            } catch {
                return false
            }
        }
    }

    private func joinOriginalDrains() async {
        for id in retiredOriginals.keys { commitOriginalDrain(id) }
        for (id, task) in originalDrainWrites {
            if !(await task.value) { originalDrainWrites.removeValue(forKey: id) }
        }
    }

    func recordBackgroundSessionDrain(_ identifier: String) {
        if knownNativeSessions.contains(identifier) { drainedNativeSessions.insert(identifier) }
        if !resetting && !accountClearInProgress { commitOriginalDrain(identifier) }
    }

    func backgroundSessionHasDrained(_ identifier: String) -> Bool {
        drainedNativeSessions.contains(identifier)
    }

    /// A restored manifest alone does not make a background identifier belong to a
    /// newly opened owner. Only this process's live or finalized transport does.
    func allowsUnrepresentedSessionObservation(_ identifier: String, operation: UUID?) -> Bool {
        if let removed = removedNativeSessionOperations[identifier] { return removed == operation }
        return !knownNativeSessions.contains(identifier) && !liveNativeSessions.contains(identifier)
    }

    /// A saved completed allocation may be observed without claiming its task or
    /// changing availability. Existing app routing excludes account/native recovery.
    func completedNativeSessionForObservation(
        _ identifier: String, allowRetiredOwner: Bool = false
    ) -> FoundationScopedAccountRemoval.CompletedNativeSession? {
        guard isLive || allowRetiredOwner, storageUsable, !isLoading, !resetting,
            !accountClearInProgress, handoffAdmission == nil, inventoryTask == nil,
            knownNativeSessions.contains(identifier),
            !ownsNativeSessionInCurrentProcess(identifier),
            !liveNativeSessions.contains(identifier), !settlingNativeSessions.contains(identifier),
            manifest.nativePendingSessions?.contains(identifier) != true,
            let file = manifest.allocationEntries.first(where: {
                $0.value.nativePackage?.sessionIdentifier == identifier
            }),
            let package = file.value.nativePackage
        else { return nil }
        return .init(trackID: file.key, package: package)
    }

    func allowsRetiredSessionObservation(_ identifier: String) -> Bool {
        !accountClearInProgress && !resetting && !isLoading && inventoryTask == nil
            && !liveNativeSessions.contains(identifier)
            && !settlingNativeSessions.contains(identifier)
    }

    func ownsNativeSessionInCurrentProcess(_ identifier: String) -> Bool {
        liveNativeSessions.contains(identifier) || finalizedNativeSessions.contains(identifier)
            || inventoryRetiredNativeSessions.contains(identifier)
            || retiredOriginals[identifier] != nil
    }

    /// Reuse the live account owner; never create a second session for its task or inventory.
    func reconcileBackgroundSession(_ identifier: String, allowRetiredOwner: Bool = false) async
        -> Bool
    {
        #if DEBUG
            defer { backgroundSessionReconcileReturnedForTesting?(identifier, .now) }
        #endif
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: identifier)
        guard isLive || allowRetiredOwner, knownNativeSessions.contains(identifier),
            store.validSession
        else {
            return false
        }
        let epoch = generation
        if liveNativeSessions.contains(identifier) {
            await withCheckedContinuation { continuation in
                nativeSessionWaiters[identifier, default: []].append(continuation)
                #if DEBUG
                    backgroundSessionJoinEnteredForTesting?(identifier, .now)
                #endif
            }
        } else if let inventoryTask {
            await inventoryTask.value
        }
        guard isLive || allowRetiredOwner, generation == epoch,
            drainedNativeSessions.contains(identifier)
        else { return false }
        let directory = directory
        let revision = manifestRevision
        let original = retiredOriginals[identifier]
        if original != nil {
            guard let write = originalDrainWrites[identifier], await write.value,
                !accountClearInProgress, !resetting, generation == epoch,
                knownNativeSessions.contains(identifier), manifestRevision == revision,
                !consumedNoFactorySessions.contains(identifier)
            else { return false }
        }
        let finalized = finalizedNativeSessions.contains(identifier)
        #if FOUNDATION_ISOLATED_TEST_HOST
            let proofDelay = isolatedBackgroundProofDelay
        #endif
        let proof = Task.detached(priority: .utility) {
            #if FOUNDATION_ISOLATED_TEST_HOST
                await proofDelay?()
            #endif
            guard !Task.isCancelled,
                let latest = try? FoundationDownloadStorage.load(directory: directory),
                latest.nativePendingSessions?.contains(identifier) != true,
                let receipt = try? store.load(),
                FoundationDownloadStorage.synchronizeManifest(directory: directory)
            else { return false }
            if original != nil || receipt.unpublishedOriginal == true {
                return receipt.unpublishedOriginal == true && receipt.hasProvenRetirement
                    && latest.allocationEntries.allSatisfy {
                        $0.value.nativePackage?.sessionIdentifier != identifier
                    }
                    && FoundationScopedAccountRemoval.drainStillBound(
                        store, expected: original?.pin)
            }
            if receipt.retired == true { return receipt.hasProvenRetirement }
            // Live finality is instance-owned and is not inferred across relaunch.
            guard finalized, receipt.completionAttempted == true,
                let trackID = receipt.trackID, let recorded = receipt.package,
                let persisted = latest.allocationFile(trackID, session: identifier)?.nativePackage
            else { return false }
            return recorded.sessionIdentifier == identifier
                && persisted.sessionIdentifier == identifier
                && recorded.nativeURL == persisted.nativeURL
                && recorded.bookmark == persisted.bookmark
                && recorded.namespaceBookmark == persisted.namespaceBookmark
        }
        let reconciled = await withTaskCancellationHandler {
            await proof.value
        } onCancel: {
            proof.cancel()
        }
        if original != nil {
            guard !accountClearInProgress, !resetting, knownNativeSessions.contains(identifier),
                !consumedNoFactorySessions.contains(identifier),
                originalDrainWrites[identifier] != nil
            else { return false }
        }
        return reconciled && !Task.isCancelled && (isLive || allowRetiredOwner)
            && generation == epoch && manifestRevision == revision
            && drainedNativeSessions.contains(identifier)
    }

    private func finishNativeSession(_ identifier: String) {
        liveNativeSessions.remove(identifier)
        let waiters = nativeSessionWaiters.removeValue(forKey: identifier) ?? []
        for waiter in waiters { waiter.resume() }
    }

    private func finishSettlingNativeSessions() {
        // schedule() retains one worker until run() returns. Its sequential acquisition
        // and catch cannot interleave another worker's failed session publication.
        let settled = settlingNativeSessions
        settlingNativeSessions.removeAll()
        for identifier in settled { finishNativeSession(identifier) }
    }

    /// Headless recovery reads one authenticated account's exact pending record. It does
    /// not construct a library/player, open a catalog, or schedule an acquisition.
    static func reconcileBackgroundSession(
        _ identifier: String, scope: String, root: URL? = nil,
        retirement: NativeRetirement? = nil,
        mayCommit: @escaping @MainActor @Sendable () -> Bool
    ) async -> Bool {
        let directory = FoundationDownloadStorage.directory(scope: scope, root: root)
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: identifier)
        guard mayCommit(), store.validSession,
            let manifest = try? FoundationDownloadStorage.load(directory: directory),
            let initialReceipt = try? store.load()
        else { return false }
        if initialReceipt.unpublishedOriginal == true
            || FoundationScopedAccountRemoval.hasDrainMarker(store)
        {
            // This task has already reached finality. Never create another
            // native session, even if either independent proof is unavailable.
            guard initialReceipt.unpublishedOriginal == true, initialReceipt.hasProvenRetirement,
                let pin = await FoundationScopedAccountRemoval.boundDrain(store),
                !Task.isCancelled, mayCommit(),
                var latest = try? FoundationDownloadStorage.load(directory: directory),
                latest.allocationEntries.allSatisfy({
                    $0.value.nativePackage?.sessionIdentifier != identifier
                }
                ),
                latest.nativePendingSessions?.contains(identifier)
                    == manifest.nativePendingSessions?.contains(identifier)
            else { return false }
            if latest.nativePendingSessions?.remove(identifier) != nil {
                do { try FoundationDownloadStorage.save(latest, directory: directory) } catch {
                    return false
                }
            }
            let durable = await FoundationScopedAccountRemoval.boundDrain(store, synchronize: true)
            return durable == pin && !Task.isCancelled && mayCommit()
        }
        if manifest.nativePendingSessions?.contains(identifier) == true {
            let retired: Set<String>
            if let retirement {
                retired = await retirement([identifier], directory)
            } else {
                retired = await FoundationNativeDownloadTransport.retireInterruptedSessions(
                    [identifier], directory: directory, mayRetire: mayCommit)
            }
            guard retired.contains(identifier), mayCommit(),
                let receipt = try? store.load(), receipt.hasProvenRetirement,
                var latest = try? FoundationDownloadStorage.load(directory: directory),
                latest.nativePendingSessions?.contains(identifier) == true
            else { return false }
            latest.nativePendingSessions?.remove(identifier)
            do { try FoundationDownloadStorage.save(latest, directory: directory) } catch {
                return false
            }
        } else if !initialReceipt.hasProvenRetirement {
            return false
        }
        let synchronization = Task.detached(priority: .utility) {
            FoundationDownloadStorage.synchronizeManifest(directory: directory)
        }
        let durable = await withTaskCancellationHandler {
            await synchronization.value
        } onCancel: {
            synchronization.cancel()
        }
        return durable && !Task.isCancelled && mayCommit()
    }

    /// No suspension between this last identity check and restoring readiness.
    /// A fresh package, including one on the same track, needs its own inspection.
    private func acceptsVerifiedOriginal(
        _ verified: FoundationDownloadManifest.File, for id: String,
        snapshot: FoundationDownloadManifest.File?
    ) -> Bool {
        let current = manifest.files[id]
        guard
            verified.requiresOriginalCheck || snapshot?.requiresOriginalCheck == true
                || current?.requiresOriginalCheck == true
        else { return true }
        guard verified == snapshot, verified == current, let package = verified.nativePackage,
            manifest.nativePendingSessions?.contains(package.sessionIdentifier) != true,
            (try? verified.originalReceipt(trackID: id, directory: directory)) != nil
        else { return false }
        return nativeResolution(package, directory.lastPathComponent).url != nil
    }

    private func beginInventory(
        recoveringRemovalFailure: Bool = false, nativeRetirementAlreadyJoined: Bool = false
    ) {
        isLoading = true
        let files = manifest.files
        let artwork = manifest.artwork ?? [:]
        let directory = directory
        let verifier = verifyInventoryFiles
        let epoch = generation
        let pendingNative = manifest.nativePendingSessions ?? []
        let pendingLeaseDeletions = recoveringRemovalFailure ? pendingDeletion : []
        let retireNative = nativeRetirement
        inventoryTask = Task { [weak self] in
            guard let self else { return }
            // Keep this owner and its registered inventory task alive through native
            // retirement; lifecycle transitions must join this task before readmission.
            defer {
                self.inventoryTask = nil
                self.finishHandoffWorkIfIdle()
            }
            do {
                // Recovery can run while a previously issued playback resource remains
                // in use. Keep native authority pending until that resource is released.
                let hasPlaybackLease = self.leases.values.contains(where: { $0 > 0 })
                var drained: Set<String> = []
                if !pendingNative.isEmpty && !hasPlaybackLease && !nativeRetirementAlreadyJoined {
                    drained = try await FoundationScopedAccountRemoval.drainedOriginals(
                        pendingNative, directory: directory)
                    guard self.isLive, self.generation == epoch, !Task.isCancelled,
                        files.values.allSatisfy({ file in
                            guard let package = file.nativePackage else { return true }
                            return !drained.contains(package.sessionIdentifier)
                        })
                    else { throw FoundationDownloadError.cleanup }
                }
                let outstanding = pendingNative.subtracting(drained)
                let retired: Set<String>
                if hasPlaybackLease || nativeRetirementAlreadyJoined {
                    // Failed Remove All has already joined its one scoped attempt.
                    // Recovery re-verifies retained files without opening it again.
                    retired = []
                } else if !drained.isEmpty && outstanding.isEmpty {
                    retired = drained
                } else if let retireNative {
                    retired = await retireNative(outstanding, directory).union(drained)
                } else {
                    retired = await FoundationNativeDownloadTransport.retireInterruptedSessions(
                        outstanding, directory: directory,
                        mayRetire: { [weak self] in
                            guard let self else { return false }
                            return self.isLive && self.generation == epoch
                        }
                    ).union(drained)
                }
                var verified = try await verifier(files, directory)
                let verifiedArtwork = try await verifier(artwork.mapValues(\.file), directory)
                if !drained.isEmpty {
                    guard
                        try await FoundationScopedAccountRemoval.drainedOriginals(
                            drained, directory: directory) == drained
                    else { throw FoundationDownloadError.cleanup }
                }
                guard self.isLive, self.generation == epoch, !Task.isCancelled else { return }
                let provenRetired = Set(
                    retired.filter { identifier in
                        let store = FoundationNativeAllocationStore(
                            directory: directory, sessionIdentifier: identifier)
                        return (try? store.load().hasProvenRetirement) == true
                    })
                self.manifest.nativePendingSessions = pendingNative.subtracting(retired)
                self.manifest.artwork = artwork.filter { verifiedArtwork[$0.key] != nil }
                // The artwork and retirement checks can suspend after audio verification.
                // Do not restore an earlier Original or transfer its verdict to a replacement.
                let latest = self.manifest.files
                for (id, file) in verified
                where !self.acceptsVerifiedOriginal(file, for: id, snapshot: files[id]) {
                    verified.removeValue(forKey: id)
                }
                self.manifest.files = verified
                for (id, file) in latest
                where (file.nativePackage != nil || file.requiresOriginalCheck)
                    && verified[id] == nil
                {
                    guard let package = file.nativePackage else {
                        self.manifest.files[id] = file
                        self.quarantinedNativeTrackIDs.insert(id)
                        continue
                    }
                    switch self.nativeResolution(package, directory.lastPathComponent) {
                    case .provenMissing:
                        self.recordTrackRemoval([id])
                        do {
                            try self.manifest.withdraw(id, file: file, directory: directory)
                        } catch {
                            self.manifest.files[id] = file
                            self.quarantinedNativeTrackIDs.insert(id)
                        }
                    case .available, .unverifiable:
                        // Eligibility/protection failure is not deletion. Retain authority;
                        // block only this resource, never all other verified downloads.
                        self.manifest.files[id] = file
                        self.quarantinedNativeTrackIDs.insert(id)
                    }
                }
                for session in self.manifest.nativePendingSessions ?? [] {
                    let store = FoundationNativeAllocationStore(
                        directory: directory, sessionIdentifier: session)
                    if let receipt = try? store.load(), let trackID = receipt.trackID {
                        self.quarantinedNativeTrackIDs.insert(trackID)
                    }
                }
                if !(self.manifest.nativePendingSessions?.isEmpty ?? true)
                    || !self.quarantinedNativeTrackIDs.isEmpty
                {
                    self.errorMessage =
                        "Some system downloads could not be verified. Other downloads remain available."
                }
                self.isLoading = false
                if recoveringRemovalFailure {
                    // Destructive cleanup may have partially succeeded. Publish only
                    // freshly verified retained resources before restoring availability.
                    // Do not run a general collector or schedule transfers from recovery.
                    self.readyFileIDs = Set(self.manifest.files.keys)
                        .intersection(self.retainedTrackIDs)
                        .subtracting(self.quarantinedNativeTrackIDs)
                    try self.save()
                    self.knownNativeSessions.subtract(drained)
                    self.inventoryRetiredNativeSessions.formUnion(
                        provenRetired.subtracting(drained))
                    self.nativeInventoryRetired(provenRetired)
                    self.storageUsable = true
                    // A lease may have released while verification held isLoading.
                    // Service only its prior deletion intent, with fresh verification
                    // and the existing per-file ownership/removal checks.
                    let released = pendingLeaseDeletions.filter {
                        self.pendingDeletion.contains($0) && (self.leases[$0] ?? 0) == 0
                            && verified[$0] != nil && !self.quarantinedNativeTrackIDs.contains($0)
                    }
                    if !released.isEmpty { self.collectUnusedFiles(only: released) }
                    self.refreshStates()
                    self.refreshBytes()
                    self.artworkRevision &+= 1
                    self.errorMessage =
                        hasPlaybackLease && !pendingNative.isEmpty
                        ? "Some downloads are still in use. Stop playback, then try Remove All Downloads again."
                        : "Some downloads could not be removed. Verified downloads remain available."
                    self.inventoryTask = nil
                    return
                }
                try self.finishInventory()
                self.knownNativeSessions.subtract(drained)
                self.inventoryRetiredNativeSessions.formUnion(provenRetired.subtracting(drained))
                self.inventoryTask = nil
                self.nativeInventoryRetired(provenRetired)
                self.scheduleArtwork()
                self.schedule()
                if self.syncPending || self.offlinePreparationPending {
                    self.startSynchronization()
                }
            } catch {
                guard self.isLive, self.generation == epoch else { return }
                self.inventoryTask = nil
                self.isLoading = false
                self.storageUsable = false
                self.errorMessage =
                    "Downloaded storage could not be verified. Remove All Downloads to recover."
            }
        }
    }

    private func finishInventory() throws {
        readyFileIDs = Set(manifest.files.keys).subtracting(quarantinedNativeTrackIDs)
        let retained = Set(manifest.files.values.map(\.name))
            .union((manifest.artwork ?? [:]).values.map { $0.file.name }).union(["manifest.json"])
        for url in try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )
        where !retained.contains(url.lastPathComponent)
            && !url.lastPathComponent.hasPrefix("native-receipt-")
            && FoundationScopedAccountRemoval.markerPrefix(url.lastPathComponent) == nil
        {
            try FileManager.default.removeItem(at: url)
        }
        try save()
        refreshStates()
        collectUnusedFiles(manifestAlreadySaved: true)
        refreshBytes()
        artworkRevision &+= 1
    }

    private var admitsAccountWork: Bool { isLive && handoffAdmission == nil }
    private var allowed: Bool { handoffAdmission == nil && connected && (wifi || allowsCellular) }

    #if FOUNDATION_ISOLATED_TEST_HOST
        var isolatedWorkerTask: Task<Void, Never>? { worker }
        var isolatedManifestRevision: UInt { manifestRevision }
        func isolatedPublishRetainedArtworkRevision() { artworkRevision &+= 1 }
        var isolatedHandoffOperationsWaitStarted: (() -> Void)?
        var isolatedRemoteReleaseJoined: (@Sendable () -> Void)?
        var isolatedArtworkReadStarted: (@Sendable () async -> Void)?
        var isolatedHandoffWorkWaitStarted: (() -> Void)?
        var isolatedLibrarySession: FoundationSession? {
            (library as? FoundationJellyfinLibrary)?.session
        }
    #endif

    private func admitUserMutation() -> Bool {
        guard isLive else { return false }
        guard handoffAdmission == nil else {
            errorMessage = "Downloads are paused while account recovery finishes. Try again."
            return false
        }
        return true
    }

    /// Stops new user work; existing work is not yet drained by this prerequisite.
    func beginAccountHandoff() -> UUID? {
        guard isLive, handoffAdmission == nil, !resetting else { return nil }
        let token = UUID()
        handoffAdmission = token
        clearOriginalChecks()
        originalDeliveries.removeAll()
        optionsRequest = nil
        if syncTask != nil { deferredReconciliation = true }
        worker?.cancel()
        artworkTask?.cancel()
        syncTask?.cancel()
        return token
    }

    func accountHandoffIsCurrent(_ token: UUID) -> Bool {
        isLive && handoffAdmission == token
    }

    /// The same scoped owner can adopt refreshed credentials only after its work is drained.
    /// Existing local leases and native callback authority remain with this object.
    func rebindSameAccountLibrary(_ library: FoundationJellyfinLibrary, token: UUID) -> Bool {
        guard isLive, handoffAdmission == token, handoffOriginalLibrary == nil,
            library.catalogAccountIdentity == accountScope,
            storageUsable, !resetting, !isLoading,
            originalCheck == nil, worker == nil, artworkTask == nil, syncTask == nil,
            inventoryTask == nil,
            handoffOperations.isEmpty
        else { return false }
        handoffOriginalLibrary = self.library
        self.library = library
        generation &+= 1
        return true
    }

    /// Finalize only after the model and credentials have committed in this actor turn.
    @discardableResult
    func commitSameAccountRebind(_ token: UUID) -> Bool {
        guard isLive, handoffAdmission == token, handoffOriginalLibrary != nil else { return false }
        handoffOriginalLibrary = nil
        return cancelAccountHandoff(token)
    }

    /// Roll back only the still-current live owner's fence. Retirement cannot be reversed.
    @discardableResult
    func cancelAccountHandoff(_ token: UUID) -> Bool {
        guard isLive, handoffAdmission == token else { return false }
        if let original = handoffOriginalLibrary {
            library = original
            handoffOriginalLibrary = nil
            generation &+= 1
        }
        cancelHandoffLeaseWait()
        cancelHandoffOperationsWait()
        cancelHandoffWorkWait()
        handoffAdmission = nil
        let shouldReconcile = deferredReconciliation
        deferredReconciliation = false
        let shouldRefresh = deferredPresentationRefresh
        deferredPresentationRefresh = false
        if let deferredAllowsCellular {
            self.deferredAllowsCellular = nil
            setAllowsCellular(deferredAllowsCellular)
        } else {
            refreshStates()
            scheduleArtwork()
            schedule()
            startSynchronization()
        }
        if shouldReconcile, allowed { reconcilePlaylists() }
        if shouldRefresh { refreshPresentation() }
        return true
    }

    /// Injection seam for deterministic policy tests; native transfers also enforce cellular policy.
    func updateConnectivity(isAllowed: Bool) {
        receiveConnectivity(connected: isAllowed, wifi: isAllowed)
    }

    func updateConnectivity(isConnected: Bool, usesWiFi: Bool) {
        receiveConnectivity(connected: isConnected, wifi: usesWiFi)
    }

    private func receiveConnectivity(connected: Bool, wifi: Bool) {
        guard isLive else { return }
        if handoffAdmission != nil {
            if self.connected != connected || self.wifi != wifi { deferredReconciliation = true }
            self.connected = connected
            self.wifi = wifi
            if !connected || (!wifi && (!allowsCellular || deferredAllowsCellular == false)) {
                cancelWorkForDisallowedPath()
            }
            return
        }
        let previous = allowed
        self.connected = connected
        self.wifi = wifi
        if !allowed { cancelWorkForDisallowedPath() }
        refreshStates()
        if allowed {
            scheduleOriginalCheck()
            scheduleArtwork()
            schedule()
            if !previous { reconcilePlaylists() }
        }
    }

    private func cancelWorkForDisallowedPath() {
        originalCheck?.cancel()
        latestOriginalAssessment = nil
        if isPreparingOfflinePlaylists {
            offlinePlaylistPreparationMessage = "Connect to finish saving playlist availability."
            isPreparingOfflinePlaylists = false
        }
        worker?.cancel()
        artworkTask?.cancel()
        syncTask?.cancel()
    }

    func setAllowsCellular(_ value: Bool) {
        guard isLive, storageUsable else { return }
        if handoffAdmission != nil {
            deferredAllowsCellular = value
            if !connected || (!wifi && !value) { cancelWorkForDisallowedPath() }
            return
        }
        latestOriginalAssessment = nil
        let old = allowsCellular
        allowsCellular = value
        do { try save() } catch {
            allowsCellular = old
            reportStorageFailure()
            return
        }
        // Restart even when the new policy remains allowed so in-flight requests use it.
        worker?.cancel()
        artworkTask?.cancel()
        syncTask?.cancel()
        refreshStates()
        if allowed {
            scheduleOriginalCheck()
            scheduleArtwork()
            schedule()
            reconcilePlaylists()
        }
    }

    private func ownerID(_ item: FoundationItem) -> String {
        let kind = item.kind == .playlist ? "playlist" : item.kind == .album ? "album" : "track"
        return kind + ":" + item.id
    }

    /// Rehydrate the new actions projection when this same scoped owner is retained.
    func replayObservedTracks() {
        guard isLive, storageUsable else { return }
        for owner in owners {
            observeTracks(owner.tracks, owner.item.kind == .album ? owner.item.id : nil)
        }
        for collection in manifest.collections ?? [] {
            observeTracks(
                collection.tracks.map(\.item),
                collection.item.kind == "album" ? collection.item.id : nil)
        }
    }

    #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst) && !DEBUG && !FOUNDATION_ISOLATED_TEST_HOST
        private var isManagedOriginalApp: Bool {
            originalRoot == nil && nativeTransfer == nil && nativeRetirement == nil
                && allowNativeCleanup && !ProcessInfo.processInfo.isiOSAppOnMac
                && Bundle.main.bundleIdentifier == "com.chameleonenterprise.velacanto"
        }

        nonisolated struct ManagedOriginalConfirmation: Sendable {
            let assessment: OriginalAssessment
            fileprivate init(_ assessment: OriginalAssessment) { self.assessment = assessment }
        }

        /// Private to the explicit Download action after fresh assessment.
        private func commitManagedOriginal(_ assessment: OriginalAssessment) -> Bool {
            guard checkingOriginalID == assessment.intent.requestID,
                let first = pendingOriginals.first, first.id == checkingOriginalID,
                matchesOriginalPreference(first), optionsRequest == nil,
                FoundationDownloadOptions.supportsManagedOriginal, isManagedOriginalApp,
                UIApplication.shared.applicationState == .active,
                canConfirmNewOriginal(assessment)
            else { return false }
            return commitOriginalDelivery(
                FoundationNativeDownloadTransport.managedOriginal(
                    ManagedOriginalConfirmation(assessment)))
        }
    #endif
    private func admitDownloadOptions(
        for item: FoundationItem, action: OptionsRequest.Action,
        quality: FoundationDownloadQuality, systemManaged: Bool
    ) -> Bool {
        let options = FoundationDownloadOptions(quality: quality, systemManaged: systemManaged)
        guard options.isSupported(systemManagementAvailable: systemManagementAvailable) else {
            var request = OptionsRequest(
                item: item, initial: options,
                action: action,
                ownerIdentity: owners.first(where: { $0.id == ownerID(item) })?
                    .reconciliationIdentity)
            if queueOriginal(request) { return false }
            if request.canAssessSong {
                // For an ownerless song the queue only rejects unavailable
                // admission. Never attribute an unrelated session to this tap.
                if request.hasOneTimeAlternatives && request.ownerIdentity == nil {
                    #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst) && !DEBUG && !FOUNDATION_ISOLATED_TEST_HOST
                        request.issue = .originalProblem(
                            isManagedOriginalApp ? .foreground : .unavailable)
                    #else
                        request.issue = .originalProblem(.unavailable)
                    #endif
                } else if request.action == .existingOriginalAgain, canDownloadRemovedOriginal(item)
                {
                    request.issue =
                        requestedQuality() == .original && systemManagedDownloads()
                        ? .originalProblem(.receipt) : .originalProblem(.settings)
                } else {
                    request.issue = originalBlock(item)
                }
            }
            optionsRequest = request
            errorMessage = request.issue?.errorDescription ?? optionsRequiredMessage
            return false
        }
        return true
    }

    func dismissDownloadOptions(requestID: UUID) {
        guard optionsRequest?.id == requestID else { return }
        optionsRequest = nil
    }

    private func currentChoice(_ request: OptionsRequest) -> Bool {
        guard admitsAccountWork, storageUsable, !resetting, currentRequest(request.id) != nil
        else { return false }
        let item = request.item
        if item.kind == .track && !request.requiresNewRequest {
            guard !projectTracks([item], nil).isEmpty else { return false }
            if case .download = request.action, isExcluded(item.id) { return false }
        }
        let owner = owners.first { $0.id == ownerID(item) }
        switch request.action {
        case .download, .downloadAgain:
            guard request.ownerIdentity == nil, owner == nil else { return false }
        case .retryOriginal:
            guard checkingOriginalID == request.id, eligibleOriginalRetry(request) else {
                return false
            }
        case .preferencesOnly, .existingOriginalAgain:
            if checkingOriginalID == request.id, !eligibleRemovedOriginal(request) { return false }
            guard let owner, owner.reconciliationIdentity == request.ownerIdentity,
                owner.requestedQuality == request.initial.quality,
                owner.systemManaged == request.initial.systemManaged
            else { return false }
        }
        return admitsAccountWork && storageUsable && !resetting && currentRequest(request.id) != nil
    }

    /// A snapshot of a pending explicit choice, never a transfer capability.
    /// The request ID becomes the new owner's in-memory identity only at commit.
    nonisolated struct OriginalIntent: Equatable, Sendable {
        let requestID: UUID
        let ownerID: String
        let account: String
        let catalog: String
        fileprivate let downloadAgain: Bool
        fileprivate let previousIdentity: UUID?
        // Each retry has a fresh intent token but must bind to the unchanged owner.
        var isRetry: Bool { !downloadAgain && previousIdentity != nil }
        var ownerIdentity: UUID { downloadAgain ? requestID : (previousIdentity ?? requestID) }

        func matches(_ owner: FoundationDownloadOwner, library: FoundationJellyfinLibrary) -> Bool {
            owner.id == ownerID && owner.reconciliationIdentity == ownerIdentity
                && owner.item.kind.rawValue + ":" + owner.item.id == ownerID
                && owner.requestedQuality == .original && owner.systemManaged
                && account == library.catalogAccountIdentity && catalog == library.catalogScopeID
                && library.acceptsOriginalOwner(owner.item)
        }
    }

    /// No metadata access or grant issuance. A restored owner, retry or preferences-only
    /// choice cannot authorize either a new download or the removal of an exclusion.
    func pendingOriginalIntent(requestID: UUID) -> OriginalIntent? {
        guard resolvingOptionsOwner == nil, let request = currentRequest(requestID),
            request.initial == .init(quality: .original, systemManaged: true),
            request.action != .preferencesOnly, !Task.isCancelled
        else { return nil }
        let id = ownerID(request.item)
        resolvingOptionsOwner = id
        defer { resolvingOptionsOwner = nil }
        guard currentChoice(request), !isLoading, allowNativeCleanup, systemManagementAvailable,
            let library = library as? FoundationJellyfinLibrary,
            library.catalogAccountIdentity == accountScope,
            library.acceptsOriginalOwner(request.item)
        else { return nil }
        if request.action == .existingOriginalAgain {
            guard let identity = request.ownerIdentity, activeOwner != id,
                let existing = owners.first(where: { $0.id == id }),
                existing.reconciliationIdentity == identity,
                library.acceptsOriginalOwner(existing.item), ownerID(existing.item) == id
            else { return nil }
            if request.item.kind == .track {
                guard !projectTracks([request.item], nil).isEmpty,
                    !projectTracks([existing.item], nil).isEmpty
                else { return nil }
            }
            guard currentChoice(request), activeOwner != id, !Task.isCancelled else { return nil }
        }
        return OriginalIntent(
            requestID: requestID, ownerID: id, account: accountScope,
            catalog: library.catalogScopeID,
            downloadAgain: request.action == .downloadAgain
                || request.action == .existingOriginalAgain,
            previousIdentity: request.ownerIdentity)
    }

    // A successful assessment authorizes no transfer. Only the latest explicit
    // choice can be committed, and the worker must discover the same source again.
    nonisolated struct OriginalAssessment: Sendable {
        let intent: OriginalIntent
        let snapshot: FoundationJellyfinLibrary.ManagedOriginalBinding.Snapshot
        fileprivate let id: UUID
        fileprivate let epoch: UInt
        fileprivate let cellular: Bool
    }

    private var latestOriginalAssessment: UUID?

    private func canAssessOriginal(
        _ intent: OriginalIntent, id: UUID, epoch: UInt, cellular: Bool
    ) -> Bool {
        if checkingOriginalID == intent.requestID {
            guard let first = pendingOriginals.first, first.id == intent.requestID,
                automaticOriginalAvailable, optionsRequest == nil, matchesOriginalPreference(first)
            else { return false }
        }
        return latestOriginalAssessment == id && generation == epoch && allowsCellular == cellular
            && allowed && !playbackProtected && !Task.isCancelled
            && pendingOriginalIntent(requestID: intent.requestID) == intent
            && latestOriginalAssessment == id
    }

    func isCurrentOriginalAssessment(_ assessment: OriginalAssessment) -> Bool {
        canAssessOriginal(
            assessment.intent, id: assessment.id, epoch: assessment.epoch,
            cellular: assessment.cellular)
    }

    /// Explicit single-track action only. Never invoked by presentation, restore,
    /// playlist expansion or preference changes. No file, receipt or owner is created.
    func assessPendingOriginal(requestID: UUID) async throws -> OriginalAssessment {
        guard let request = currentRequest(requestID), request.canAssessSong,
            let intent = pendingOriginalIntent(requestID: requestID),
            let library = self.library as? FoundationJellyfinLibrary, allowed, !playbackProtected
        else { throw FoundationDownloadError.cancelled }
        let id = UUID()
        latestOriginalAssessment = id
        let epoch = generation
        let cellular = allowsCellular
        let admit: @MainActor @Sendable () -> Bool = { [weak self] in
            self?.canAssessOriginal(intent, id: id, epoch: epoch, cellular: cellular) == true
        }
        let snapshot: FoundationJellyfinLibrary.ManagedOriginalBinding.Snapshot
        do {
            snapshot = try await library.assessOriginalRequest(
                for: request.item, owner: intent.account, allowsCellular: cellular,
                admitMetadata: admit)
        } catch {
            guard admit() else { throw FoundationDownloadError.cancelled }
            throw error
        }
        guard admit() else { throw FoundationDownloadError.cancelled }
        return OriginalAssessment(
            intent: intent, snapshot: snapshot, id: id, epoch: epoch, cellular: cellular)
    }

    /// A retained owner needs the explicit retry action and both receipt checks.
    /// An eligibility result alone grants no transfer authority.
    func canConfirmNewOriginal(_ assessment: OriginalAssessment) -> Bool {
        guard let request = currentRequest(assessment.intent.requestID), request.canAssessSong,
            (request.hasOneTimeAlternatives && request.ownerIdentity == nil)
                || eligibleOriginalRetry(request) || eligibleRemovedOriginal(request),
            manifest.files[request.item.id] == nil,
            !quarantinedNativeTrackIDs.contains(request.item.id),
            originalDeliveries.isEmpty, isCurrentOriginalAssessment(assessment)
        else { return false }
        return true
    }

    /// Requests cancellation. A foreground transition does not prove session finality
    /// or removal. The worker must join its session and keep uncertain receipts.
    func leaveOriginalForeground(temporaryInterruption: Bool = false) {
        originalAdmissionSuspended = true
        if temporaryInterruption {
            // Only unstarted choices can survive a transient interruption.
            // Cancel any assessment in progress and every issued grant below.
            // Backgrounding always clears the entire queue.
            originalCheck?.cancel()
            if let checkingOriginalID {
                pendingOriginals.removeAll { $0.id == checkingOriginalID }
            }
        } else {
            clearOriginalChecks()
        }
        if let request = optionsRequest, request.canAssessSong && request.hasOneTimeAlternatives {
            dismissDownloadOptions(requestID: request.id)
        }
        for (id, delivery) in originalDeliveries {
            guard let owner = owners.first(where: { $0.id == id }),
                owner.reconciliationIdentity == delivery.intent.ownerIdentity,
                owner.item.kind == .track, owner.systemManaged, owner.requestedQuality == .original
            else { continue }
            interruptOriginal(ownerID: id, identity: delivery.intent.ownerIdentity)
        }
    }

    // Cancellation is one-way. Remember only which as-yet unexpanded owner
    // needs a notice. Neither this identity nor a capability survives relaunch.
    func interruptOriginal(ownerID: String, identity: UUID) {
        guard isLive, storageUsable, originalAdmissionSuspended,
            let owner = owners.first(where: { $0.id == ownerID }),
            owner.reconciliationIdentity == identity, owner.item.kind == .track,
            owner.systemManaged, owner.requestedQuality == .original
        else { return }
        if isReady(owner.item) {
            originalDeliveries[ownerID] = nil
            return
        }
        let unstarted =
            !expanded.contains(ownerID) && owner.tracks.isEmpty
            && (owner.state == .queued || owner.state == .waitingForWiFi)
        cancel(ownerID: ownerID)
        if unstarted { interruptedOriginalIdentity = identity }
    }

    var interruptedOriginalOwner: FoundationDownloadOwner? {
        guard let identity = interruptedOriginalIdentity, !originalAdmissionSuspended,
            admitsAccountWork, optionsRequest == nil, !resetting, storageUsable
        else { return nil }
        return owners.first {
            $0.reconciliationIdentity == identity && $0.state == .cancelled
                && paused.contains($0.id)
        }
    }

    func dismissOriginalInterruption(_ identity: UUID) {
        if interruptedOriginalIdentity == identity { interruptedOriginalIdentity = nil }
    }

    /// Never unpause a saved owner or reconstruct a grant. A remaining choice
    /// must still pass the account, preference, playback and metadata gates.
    func resumeOriginalAdmission() {
        guard originalAdmissionSuspended else { return }
        originalAdmissionSuspended = false
        scheduleOriginalCheck()
    }

    /// A transport issuer must supply a capability for this exact still-pending
    /// choice. Ordinary Save, stored preferences and manifests cannot invoke it.
    func commitOriginalDelivery(_ delivery: FoundationNativeDownloadTransport.OriginalDelivery)
        -> Bool
    {
        let intent = delivery.intent
        guard pendingOriginalIntent(requestID: intent.requestID) == intent,
            let request = currentRequest(intent.requestID)
        else { return false }
        if request.item.kind == .track {
            guard let assessment = delivery.assessment, assessment.intent == intent,
                isCurrentOriginalAssessment(assessment)
            else { return false }
        } else if delivery.assessment != nil {
            return false
        }
        resolvingOptionsOwner = intent.ownerID
        defer { resolvingOptionsOwner = nil }
        let accepted: Bool
        if intent.isRetry {
            accepted = resumeOriginal(request, delivery: delivery)
        } else if intent.downloadAgain {
            let existing = owners.firstIndex { $0.id == intent.ownerID }
            guard existing.map({ owners[$0].reconciliationIdentity }) == intent.previousIdentity
            else { return false }
            accepted = enqueueAgain(
                request.item, existingOwnerIndex: existing, options: request.initial,
                delivery: delivery)
        } else {
            originalDeliveries[intent.ownerID] = delivery
            accepted = enqueueNew(
                request.item, options: request.initial, identity: intent.requestID)
            if !accepted { originalDeliveries[intent.ownerID] = nil }
        }
        if optionsRequest?.id == intent.requestID {
            dismissDownloadOptions(requestID: intent.requestID)
            if errorMessage == optionsRequiredMessage { errorMessage = nil }
        }
        return accepted
    }

    /// A one-time alternative must never change defaults or replace a retained owner.
    func resolveOriginalAlternative(requestID: UUID, options: FoundationDownloadOptions) -> Bool {
        guard let request = optionsRequest, request.id == requestID,
            request.hasOneTimeAlternatives, systemManagementAvailable
        else { return false }
        return resolveDownloadOptions(requestID: requestID, options: options) { _ in true }
    }

    /// Preference publication may synchronously dismiss, replace or invalidate this request.
    /// Resume the selected pair directly. Never reinterpret it as a retry or read new defaults.
    @discardableResult
    func resolveDownloadOptions(
        requestID: UUID, options: FoundationDownloadOptions,
        apply: (FoundationDownloadOptions) -> Bool
    ) -> Bool {
        guard resolvingOptionsOwner == nil, let request = optionsRequest, request.id == requestID,
            options.isSupported(systemManagementAvailable: systemManagementAvailable)
        else { return false }
        resolvingOptionsOwner = ownerID(request.item)
        defer { resolvingOptionsOwner = nil }
        guard currentChoice(request) else {
            dismissDownloadOptions(requestID: requestID)
            return false
        }
        let written = apply(options)
        guard currentChoice(request) else {
            dismissDownloadOptions(requestID: requestID)
            return false
        }
        guard written else { return false }
        let accepted: Bool
        switch request.action {
        case .download:
            accepted = enqueueNew(request.item, options: options)
        case .downloadAgain:
            accepted = enqueueAgain(request.item, existingOwnerIndex: nil, options: options)
        case .preferencesOnly, .existingOriginalAgain:
            accepted = true
        case .retryOriginal:
            return false
        }
        if optionsRequest?.id == requestID {
            optionsRequest = nil
            if errorMessage == optionsRequiredMessage { errorMessage = nil }
        }
        return accepted
    }

    func download(_ item: FoundationItem) {
        guard resolvingOptionsOwner != ownerID(item), originalDeliveries[ownerID(item)] == nil
        else { return }
        guard admitUserMutation(), storageUsable, [.track, .album, .playlist].contains(item.kind),
            item.kind != .track || !projectTracks([item], nil).isEmpty
        else { return }
        let id = ownerID(item)
        guard !retainedOriginalBlocksNewStorage(item) else { return }
        if owners.contains(where: { $0.id == id }) {
            retry(ownerID: id, explicit: false)
            return
        }
        let quality = requestedQuality()
        let systemManaged = systemManagedDownloads()
        guard
            admitDownloadOptions(
                for: item, action: .download, quality: quality, systemManaged: systemManaged)
        else { return }
        _ = enqueueNew(item, options: .init(quality: quality, systemManaged: systemManaged))
    }

    private func enqueueNew(
        _ item: FoundationItem, options: FoundationDownloadOptions, identity: UUID = UUID()
    ) -> Bool {
        let id = ownerID(item)
        owners.append(
            FoundationDownloadOwner(
                id: id, reconciliationIdentity: identity, item: item, tracks: [], state: .queued,
                requestedQuality: options.quality, systemManaged: options.systemManaged))
        do { try save() } catch {
            owners.removeAll { $0.id == id }
            reportStorageFailure()
            return false
        }
        refreshStates()
        schedule()
        return true
    }

    func cancel(ownerID: String) {
        guard isLive, storageUsable,
            let index = owners.firstIndex(where: { $0.id == ownerID })
        else { return }
        for pending in pendingOriginals
        where pending.request.ownerIdentity == owners[index].reconciliationIdentity {
            cancelOriginalCheck(pending.id)
        }
        if let request = optionsRequest, request.action == .existingOriginalAgain,
            self.ownerID(request.item) == ownerID
        {
            dismissDownloadOptions(requestID: request.id)
        }
        originalDeliveries[ownerID] = nil
        paused.insert(ownerID)
        if activeOwner == ownerID { transferRevision &+= 1 }
        owners[index].state = .cancelled
        owners[index].activeTrackID = nil
        owners[index].activeTrackProgress = nil
        if activeOwner == ownerID { worker?.cancel() }
        do { try save() } catch { reportStorageFailure() }
    }

    func retry(ownerID: String) {
        retry(ownerID: ownerID, explicit: true)
    }

    private func retry(ownerID: String, explicit: Bool) {
        guard resolvingOptionsOwner != ownerID else { return }
        guard admitUserMutation(), storageUsable,
            let index = owners.firstIndex(where: { $0.id == ownerID })
        else { return }
        guard owners[index].item.kind != .track || !projectTracks([owners[index].item], nil).isEmpty
        else { return }
        let options = FoundationDownloadOptions(
            quality: owners[index].requestedQuality, systemManaged: owners[index].systemManaged)
        if !options.isSupported(systemManagementAvailable: systemManagementAvailable) {
            if explicit, automaticOriginalAvailable, options.requestsManagedOriginal,
                requestedQuality() == .original, systemManagedDownloads(),
                queueOriginal(
                    OptionsRequest(
                        item: owners[index].item, initial: options, action: .retryOriginal,
                        ownerIdentity: owners[index].reconciliationIdentity))
            {
                return
            }
            let item = owners[index].item
            let issue =
                options.requestsManagedOriginal && item.kind == .track
                ? originalBlock(item) : nil
            optionsRequest = OptionsRequest(
                item: item, initial: options, action: .preferencesOnly,
                ownerIdentity: owners[index].reconciliationIdentity, issue: issue,
                previousOriginalFailure: owners[index].lastOriginalFailure)
            return
        }
        paused.remove(ownerID)
        owners[index].state = .queued
        errorMessage = nil
        do { try save() } catch {
            reportStorageFailure()
            return
        }
        revalidateQuarantinedNative()
        refreshStates()
        schedule()
    }

    func remove(ownerID: String) {
        guard admitUserMutation(), storageUsable,
            let index = owners.firstIndex(where: { $0.id == ownerID })
        else { return }
        let old = owners.remove(at: index)
        let wasPaused = paused.remove(ownerID) != nil
        let wasExpanded = expanded.remove(ownerID) != nil
        let wasReacquiring = reacquiring.remove(ownerID) != nil
        do { try save() } catch {
            owners.insert(old, at: index)
            if wasPaused { paused.insert(ownerID) }
            if wasExpanded { expanded.insert(ownerID) }
            if wasReacquiring { reacquiring.insert(ownerID) }
            reportStorageFailure()
            return
        }
        for pending in pendingOriginals
        where pending.request.ownerIdentity == old.reconciliationIdentity {
            cancelOriginalCheck(pending.id)
        }
        originalDeliveries[ownerID] = nil
        if let request = optionsRequest, self.ownerID(request.item) == ownerID {
            optionsRequest = nil
        }
        if activeOwner == ownerID { worker?.cancel() }
        collectUnusedFiles()
        refreshBytes()
        if !old.tracks.isEmpty { offlineTrackCatalogRevision &+= 1 }
        schedule()
    }

    func transferOwner(for item: FoundationItem) -> FoundationDownloadOwner? {
        guard isLive, storageUsable else { return nil }
        if item.kind == .track,
            let active = owners.first(where: {
                $0.activeTrackID == item.id && $0.state == .downloading
            })
        {
            return active
        }
        if let exact = owners.first(where: { $0.id == ownerID(item) && $0.state != .ready }) {
            return exact
        }
        guard item.kind == .track, !isReady(item) else { return nil }
        let matches = owners.filter {
            $0.state != .ready && $0.tracks.contains(where: { $0.id == item.id })
        }
        return matches.first(where: { $0.activeTrackID == item.id }) ?? matches.first
    }

    private func isExcluded(_ id: String) -> Bool {
        manifest.excludedTrackIDs?.contains(id) == true
    }

    private var retainedTrackIDs: Set<String> {
        Set(owners.flatMap(\.tracks).map(\.id).filter { !isExcluded($0) })
    }

    /// Physical files are shared; the Songs projection never repeats playlist occurrences.
    var downloadedSongs: [FoundationItem] {
        // Visibility is reversible; physical manifests and retained file accounting stay raw.
        let ready = FoundationOfflineCatalogProjection.uniqueSongs(
            owners.flatMap(\.tracks).filter { isReady($0) })
        return projectTracks(ready, nil)
    }

    var downloadedPlaylists: [FoundationItem] {
        guard isLive, storageUsable else { return [] }
        // Saved snapshots remain browsable after their final local track is removed.
        let expandedItems = owners.filter {
            $0.item.kind == .playlist && expanded.contains($0.id)
        }.map(\.item)
        let remembered = (manifest.collections ?? []).filter {
            $0.item.kind == "playlist" && $0.tracks.contains(where: { isReady($0.item) })
        }.map(\.item.item)
        return FoundationOfflineCatalogProjection.containers(
            expanded: expandedItems, remembered: remembered)
    }

    var downloadedAlbums: [FoundationItem] {
        guard isLive, storageUsable else { return [] }
        return downloadedAlbums(projectedSongs: downloadedSongs)
    }

    /// Reuse this call's actual visibility projection; never retain it across calls.
    private func downloadedAlbums(projectedSongs: [FoundationItem]) -> [FoundationItem] {
        let expandedItems = owners.filter {
            $0.item.kind == .album && expanded.contains($0.id)
        }.map(\.item)
        let remembered = (manifest.collections ?? []).filter {
            $0.item.kind == "album" && $0.tracks.contains(where: { isReady($0.item) })
        }.map(\.item.item)
        let seeds = FoundationOfflineCatalogProjection.containers(
            expanded: expandedItems, remembered: remembered)
        return FoundationOfflineCatalogProjection.albums(seeds: seeds, songs: projectedSongs)
    }

    var downloadedArtists: [FoundationItem] {
        guard isLive, storageUsable else { return [] }
        let songs = downloadedSongs
        return FoundationOfflineCatalogProjection.artists(
            songs: songs, albums: downloadedAlbums(projectedSongs: songs))
    }

    func downloadedAlbums(artistID: String) -> [FoundationItem] {
        guard isLive, storageUsable else { return [] }
        let songs = downloadedSongs
        return FoundationOfflineCatalogProjection.albums(
            artistID: artistID, songs: songs, albums: downloadedAlbums(projectedSongs: songs))
    }

    /// Retain only catalog membership already fetched by a visible collection; never fetch to discover.
    /// Bounded independently of download ownership so remembered playlists cannot retain shared files.
    func rememberCollection(_ item: FoundationItem, tracks: [FoundationItem], complete: Bool) {
        guard admitsAccountWork, storageUsable, [.album, .playlist].contains(item.kind),
            tracks.count <= 10_000, tracks.allSatisfy({ $0.kind == .track })
        else { return }
        let previous = manifest.collections
        // Pagination may be interrupted; it cannot erase a prior successful full membership list.
        if !complete,
            previous?.contains(where: {
                $0.item.id == item.id && $0.item.kind == item.kind.rawValue && $0.complete
            }) == true
        {
            return
        }
        var records = (previous ?? []).filter {
            $0.item.id != item.id || $0.item.kind != item.kind.rawValue
        }
        let record = FoundationDownloadManifest.Collection(
            item: FoundationStoredDownloadItem(item),
            tracks: tracks.map(FoundationStoredDownloadItem.init),
            complete: complete)
        guard let data = try? JSONEncoder().encode(record), data.count <= 2 * 1_024 * 1_024 else {
            return
        }
        if let existing = previous?.first(where: {
            $0.item.id == item.id && $0.item.kind == item.kind.rawValue
        }),
            existing == record
        {
            return
        }
        records.append(record)
        while records.count > 128 || records.reduce(0, { $0 + $1.tracks.count }) > 10_000
            || ((try? JSONEncoder().encode(records).count) ?? Int.max) > 2 * 1_024 * 1_024
        { records.removeFirst() }
        manifest.collections = records
        do {
            try save()
            catalogRevision &+= 1
        } catch {
            manifest.collections = previous
            reportStorageFailure()
        }
    }

    func refreshPresentation() {
        guard isLive, storageUsable else { return }
        if handoffAdmission != nil {
            deferredPresentationRefresh = true
            return
        }
        reconcileSystemRemovals()
        revalidateQuarantinedNative()
        refreshStates()
        refreshBytes()
        catalogRevision &+= 1
    }

    /// One offline overview resolution. Track results still publish before any
    /// container work. A later category or prefix may reuse the same owner groups.
    @MainActor
    final class OfflineOverview {
        private struct Projection {
            let visibility: Int
            let candidates: [FoundationItem.Kind: [FoundationItem]]
            let membership: CatalogMembership
        }

        private let downloads: FoundationDownloads
        private let isCurrent: @MainActor () -> Bool
        private let visibilityRevision: @MainActor () -> Int
        private var projection: Projection?
        private var observation: AnyCancellable?

        init(
            downloads: FoundationDownloads, isCurrent: @escaping @MainActor () -> Bool,
            visibilityRevision: @escaping @MainActor () -> Int
        ) {
            self.downloads = downloads
            self.isCurrent = isCurrent
            self.visibilityRevision = visibilityRevision
            observation = downloads.objectWillChange.sink { [weak self] in
                self?.projection = nil
            }
        }

        func catalogItems(kind: FoundationItem.Kind) throws -> [FoundationItem] {
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            guard downloads.isLive, downloads.storageUsable else { return [] }
            guard kind != .track else { return downloads.localCatalogItems(kind: kind) }
            let visibility = visibilityRevision()
            if projection?.visibility != visibility {
                let containers = downloads.localContainers(
                    projectedSongs: downloads.downloadedSongs)
                projection = Projection(
                    visibility: visibility,
                    candidates: Dictionary(grouping: containers, by: \.kind),
                    membership: CatalogMembership(owners: downloads.owners))
            }
            guard let projection else { return [] }
            // A collection model can replace even a complete saved list with
            // an empty page independently of the download owner's publications.
            let current = (projection.candidates[kind] ?? []).filter {
                downloads.hasReadyProjectedTrack(for: $0, membership: projection.membership)
            }
            return FoundationOfflineCatalogProjection.catalogItems(
                songs: [], availableContainers: current, kind: kind)
        }

        func search(query: String, kind: FoundationItem.Kind, limit: Int) throws -> FoundationPage {
            try Task.checkCancellation()
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { return .init(items: [], nextStartIndex: nil) }
            let matches = FoundationOfflineCatalogProjection.searchItems(
                matching: term, in: try catalogItems(kind: kind))
            return FoundationOfflineCatalogProjection.page(of: matches, startIndex: 0, limit: limit)
        }
    }

    private func localContainers(projectedSongs songs: [FoundationItem]) -> [FoundationItem] {
        let albums = downloadedAlbums(projectedSongs: songs)
        let artists = FoundationOfflineCatalogProjection.artists(songs: songs, albums: albums)
        return albums + artists + downloadedPlaylists
    }

    /// Shared account-owned catalog projection for local browsing and search.
    func localCatalogItems(kind: FoundationItem.Kind? = nil) -> [FoundationItem] {
        guard isLive, storageUsable else { return [] }
        let songs = downloadedSongs
        // A track-only request cannot return a container. Avoid deriving and checking
        // unrelated containers before the existing kind/deduplication projection.
        if kind == .track {
            return FoundationOfflineCatalogProjection.catalogItems(
                songs: songs, availableContainers: [], kind: kind)
        }
        let containers = localContainers(projectedSongs: songs)
        let membership = CatalogMembership(owners: owners)
        return FoundationOfflineCatalogProjection.catalogItems(
            songs: songs,
            availableContainers: containers.filter {
                hasReadyProjectedTrack(for: $0, membership: membership)
            },
            kind: kind)
    }

    /// Local search uses verified playable audio and its remembered related containers only.
    func localSearchItems(query: String, kind: FoundationItem.Kind? = nil) -> [FoundationItem] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return FoundationOfflineCatalogProjection.searchItems(
            matching: query, in: localCatalogItems(kind: kind))
    }

    func localSearch(
        query: String, kind: FoundationItem.Kind? = nil, startIndex: Int = 0, limit: Int = 50
    ) -> FoundationPage {
        FoundationOfflineCatalogProjection.page(
            of: localSearchItems(query: query, kind: kind), startIndex: startIndex, limit: limit)
    }

    private func collectionKey(_ item: FoundationItem) -> String {
        FoundationStoredDownloadItem(item).kind + ":" + item.id
    }

    /// One account-owned model serves every entry point for the same collection identity.
    func collectionModel(for item: FoundationItem) -> FoundationBrowseModel {
        guard isLive else { return FoundationBrowseModel() }
        let key = collectionKey(item)
        if let model = collectionModels[key] { return model }
        let model = FoundationBrowseModel()
        model.configureCollectionOccurrences(sourceScope: accountScope, collection: item)
        collectionModels[key] = model
        let tracks = snapshotTracks(for: item)
        let hasSnapshot = hasCompleteCollectionSnapshot(for: item)
        if hasSnapshot || !tracks.isEmpty { model.installSnapshot(tracks, complete: hasSnapshot) }
        return model
    }

    /// Known membership includes excluded and unavailable occurrences, in saved/server order.
    func knownCollectionTracks(for item: FoundationItem) -> [FoundationItem] {
        knownCollectionTracks(for: item, membership: nil)
    }

    private func knownCollectionTracks(
        for item: FoundationItem, membership: CatalogMembership?
    ) -> [FoundationItem] {
        guard isLive else { return [] }
        if let model = collectionModels[collectionKey(item)], model.loaded || !model.items.isEmpty {
            return model.items
        }
        return snapshotTracks(for: item, membership: membership)
    }

    func hasCompleteCollectionSnapshot(for item: FoundationItem) -> Bool {
        guard isLive else { return false }
        if item.kind == .track { return true }
        if let model = collectionModels[collectionKey(item)], model.loaded || !model.items.isEmpty {
            // An established canonical page supersedes the older complete download snapshot.
            return model.loaded && model.nextStartIndex == nil
        }
        if let saved = rememberedCollection(item) { return saved.complete }
        return owners.contains {
            $0.item.kind == item.kind && $0.id == ownerID(item) && expanded.contains($0.id)
        }
    }

    private func rememberedCollection(_ item: FoundationItem) -> FoundationDownloadManifest
        .Collection?
    {
        manifest.collections?.first { $0.item.id == item.id && $0.item.kind == item.kind.rawValue }
    }

    private func installCollectionSnapshot(
        _ item: FoundationItem, tracks: [FoundationItem], refreshed: Bool = false
    ) {
        guard let model = collectionModels[collectionKey(item)], !model.isLoading,
            refreshed || !model.loaded || model.isRetainedSnapshot
        else { return }
        model.installSnapshot(tracks)
    }

    /// Intent remains removable when all audio is excluded or a transfer has not completed.
    func hasDownloadedData(for item: FoundationItem) -> Bool {
        guard isLive, storageUsable, [.track, .album, .playlist].contains(item.kind) else {
            return false
        }
        if owners.contains(where: { $0.id == ownerID(item) }) { return true }
        let tracks = knownCollectionTracks(for: item)
        let retained = tracks.filter { track in
            manifest.files[track.id] != nil || retainedTrackIDs.contains(track.id)
        }
        if !retained.isEmpty { return true }
        if item.kind == .album || item.kind == .playlist {
            return manifest.artwork?[artworkKey(item)] != nil
        }
        return false
    }

    func removalAffectsPlaylist(for item: FoundationItem) -> Bool {
        guard isLive else { return false }
        let ids: Set<String>
        if item.kind == .track {
            ids = [item.id]
        } else if (item.kind == .album || item.kind == .playlist)
            && !owners.contains(where: { $0.id == ownerID(item) })
        {
            ids = Set(knownCollectionTracks(for: item).map(\.id))
        } else {
            return false
        }
        return owners.contains { owner in
            owner.item.kind == .playlist && owner.tracks.contains(where: { ids.contains($0.id) })
        }
    }

    /// Explicit collection removal releases its owner; unowned groups remove their known shared songs.
    func removeDownloads(for item: FoundationItem) {
        guard admitUserMutation(), storageUsable, [.track, .album, .playlist].contains(item.kind)
        else { return }
        if item.kind == .track {
            removeTrack(item)
        } else if owners.contains(where: { $0.id == ownerID(item) }) {
            remove(ownerID: ownerID(item))
        } else if item.kind == .album || item.kind == .playlist {
            let ids = Set(knownCollectionTracks(for: item).map(\.id)).intersection(retainedTrackIDs)
            removeSelected(ownerIDs: [], trackIDs: ids)
        }
    }

    /// A single catalog invocation reuses raw-owner membership without retaining an account cache.
    /// Group before deduplicating: the same ID can carry different membership in another owner.
    private struct CatalogMembership {
        var albums: [String: [FoundationItem]] = [:]
        var artists: [String: [FoundationItem]] = [:]

        init(owners: [FoundationDownloadOwner]) {
            var albumIDs: [String: Set<String>] = [:]
            var artistIDs: [String: Set<String>] = [:]
            for owner in owners {
                for track in owner.tracks {
                    if let albumID = track.album?.id,
                        albumIDs[albumID, default: []].insert(track.id).inserted
                    {
                        albums[albumID, default: []].append(track)
                    }
                    if let artistID = track.artist?.id,
                        artistIDs[artistID, default: []].insert(track.id).inserted
                    {
                        artists[artistID, default: []].append(track)
                    }
                }
            }
        }
    }

    private struct DerivedMembershipKey: Hashable {
        let kind: FoundationItem.Kind
        let id: String
    }

    /// Bound one visible working set plus a small lookahead. Empty misses count
    /// toward the same cap; a full memo uses the correct uncached read below.
    private static let maximumDerivedMembershipMemoEntries = 32

    #if DEBUG
        var derivedMembershipMemoEntryCountForTesting: Int { derivedMembershipMemo.count }
    #endif

    /// Only derive the requested group. Do not allocate a flattened owner array
    /// or eagerly index unrelated albums/artists on a single card's first read.
    private func derivedTracks(for item: FoundationItem) -> [FoundationItem] {
        let key = DerivedMembershipKey(kind: item.kind, id: item.id)
        if let retained = derivedMembershipMemo[key] { return retained }
        let isAlbum = item.kind == .album
        var seen: Set<String> = []
        var tracks: [FoundationItem] = []
        for owner in owners {
            // The local array keeps this owner's storage stable. Project only
            // the membership field until a unique matching item is requested.
            let ownerTracks = owner.tracks
            for trackIndex in ownerTracks.indices {
                let matchesGroup =
                    isAlbum
                    ? ownerTracks[trackIndex].album?.id == item.id
                    : ownerTracks[trackIndex].artist?.id == item.id
                guard matchesGroup, seen.insert(ownerTracks[trackIndex].id).inserted else {
                    continue
                }
                tracks.append(ownerTracks[trackIndex])
            }
        }
        if derivedMembershipMemo.count < Self.maximumDerivedMembershipMemoEntries {
            derivedMembershipMemo[key] = tracks
        }
        return tracks
    }

    private func snapshotTracks(
        for item: FoundationItem, membership: CatalogMembership? = nil
    ) -> [FoundationItem] {
        if item.kind == .track { return [item] }
        if item.kind == .artist {
            if let membership { return membership.artists[item.id] ?? [] }
            return derivedTracks(for: item)
        }
        guard item.kind == .album || item.kind == .playlist else { return [] }
        if let saved = rememberedCollection(item) { return saved.tracks.map(\.item) }
        if let owner = owners.first(where: { $0.id == ownerID(item) }),
            item.kind != .album || expanded.contains(owner.id) || !owner.tracks.isEmpty
        {
            return owner.tracks
        }
        if item.kind == .album {
            if let membership { return membership.albums[item.id] ?? [] }
            return derivedTracks(for: item)
        }
        return []
    }

    func browseTracks(for item: FoundationItem) -> [FoundationItem] {
        projectTracks(
            knownCollectionTracks(for: item).filter { isReady($0) },
            item.kind == .album ? item.id : nil)
    }

    func availability(for item: FoundationItem) -> FoundationDownloadAvailability {
        availability(for: item, membership: nil)
    }

    /// Batch availability shares only this invocation's raw-owner membership.
    /// Preserve contextual visibility and every candidate occurrence in input order.
    func itemsWithDownloadedMusic(in items: [FoundationItem]) -> [FoundationItem] {
        guard isLive, storageUsable else { return [] }
        let needsMembership = items.contains { $0.kind == .album || $0.kind == .artist }
        let membership = needsMembership ? CatalogMembership(owners: owners) : nil
        return items.filter { availability(for: $0, membership: membership) != .unavailable }
    }

    /// Catalog inclusion asks only whether the exact full projection has any ready track.
    /// Keep visibility/context intact; detailed ready/total status belongs to availability.
    private func hasReadyProjectedTrack(
        for item: FoundationItem, membership: CatalogMembership
    ) -> Bool {
        projectTracks(
            knownCollectionTracks(for: item, membership: membership),
            item.kind == .album ? item.id : nil
        ).contains { isReady($0) }
    }

    private func availability(
        for item: FoundationItem, membership: CatalogMembership?
    ) -> FoundationDownloadAvailability {
        if item.kind == .track { return isReady(item) ? .ready : .unavailable }
        let tracks = projectTracks(
            knownCollectionTracks(for: item, membership: membership),
            item.kind == .album ? item.id : nil)
        let ready = tracks.filter { isReady($0) }.count
        guard ready > 0 else { return .unavailable }
        // Partial derived groups do not prove complete membership; a full server snapshot does.
        if hasCompleteCollectionSnapshot(for: item) && ready == tracks.count { return .ready }
        return .partial(ready: ready, total: tracks.count)
    }

    func itemBytes(_ item: FoundationItem) -> Int64 {
        let tracks = browseTracks(for: item)
        let ids = Set(tracks.map(\.id))
        let artworkKeys = Set(([item] + tracks).map { artworkKey($0) })
        return ids.reduce(0) { $0 + (manifest.files[$1]?.bytes ?? 0) }
            + artworkKeys.reduce(0) { $0 + (manifest.artwork?[$1]?.file.bytes ?? 0) }
    }

    /// Bytes actually deletable now, excluding shared references and active playback leases.
    func reclaimableBytes(ownerIDs: Set<String>, trackIDs: Set<String>) -> Int64 {
        let selected = Set(owners.filter { ownerIDs.contains($0.id) }.flatMap(\.tracks).map(\.id))
            .union(trackIDs)
        let remaining = Set(
            owners.filter { !ownerIDs.contains($0.id) }
                .flatMap(\.tracks).map(\.id).filter { !isExcluded($0) && !trackIDs.contains($0) })
        let selectedItems =
            owners.filter { ownerIDs.contains($0.id) }.flatMap { [$0.item] + $0.tracks }
            + owners.flatMap(\.tracks).filter { trackIDs.contains($0.id) }
        let remainingItems = owners.filter {
            !ownerIDs.contains($0.id) && !($0.item.kind == .track && trackIDs.contains($0.item.id))
        }.flatMap { owner in
            [owner.item] + owner.tracks.filter { !isExcluded($0.id) && !trackIDs.contains($0.id) }
        }
        let removedArt = Set(selectedItems.map { artworkKey($0) })
            .subtracting(Set(remainingItems.map { artworkKey($0) }))
        return selected.subtracting(remaining).reduce(0) {
            $0 + ((leases[$1] ?? 0) == 0 ? (manifest.files[$1]?.bytes ?? 0) : 0)
        } + removedArt.reduce(0) { $0 + (manifest.artwork?[$1]?.file.bytes ?? 0) }
    }

    func removeTrack(_ item: FoundationItem) {
        guard item.kind == .track, !projectTracks([item], nil).isEmpty else { return }
        removeSelected(ownerIDs: [], trackIDs: [item.id])
    }

    /// Local exclusions preserve collection snapshots/order and survive successful reconciliation.
    func removeSelected(ownerIDs: Set<String>, trackIDs: Set<String>) {
        guard admitUserMutation(), storageUsable else { return }
        for pending in pendingOriginals
        where ownerIDs.contains(ownerID(pending.request.item))
            || trackIDs.contains(pending.request.item.id)
        {
            cancelOriginalCheck(pending.id)
        }
        let previousOwners = owners
        let previousPaused = paused
        let previousExpanded = expanded
        let previousReacquiring = reacquiring
        let previousManifest = manifest
        owners.removeAll {
            ownerIDs.contains($0.id) || ($0.item.kind == .track && trackIDs.contains($0.item.id))
        }
        paused.formIntersection(Set(owners.map(\.id)))
        expanded.formIntersection(Set(owners.map(\.id)))
        reacquiring.formIntersection(Set(owners.map(\.id)))
        recordTrackRemoval(trackIDs)
        do { try save() } catch {
            owners = previousOwners
            paused = previousPaused
            expanded = previousExpanded
            reacquiring = previousReacquiring
            manifest = previousManifest
            reportStorageFailure()
            return
        }
        if !originalDeliveries.isEmpty {
            let retained = Set(owners.map(\.id))
            originalDeliveries = originalDeliveries.filter { retained.contains($0.key) }
        }
        if let request = optionsRequest, ownerIDs.contains(ownerID(request.item)) {
            optionsRequest = nil
        }
        worker?.cancel()
        collectUnusedFiles()
        refreshStates()
        if !ownerIDs.isEmpty || !trackIDs.isEmpty { offlineTrackCatalogRevision &+= 1 }
        schedule()
    }

    /// Pending expansions can discover songs absent from the saved snapshot. A newer
    /// global removal, including confirmed system deletion, supersedes their blanket
    /// permission to clear exclusions. Ordinary downloads and owner order are unchanged.
    private func recordTrackRemoval(_ trackIDs: Set<String>) {
        if !trackIDs.isEmpty {
            reacquiring = []
            // Like an expanding reacquisition, an older choice cannot undo a newer
            // removal, even if the song was already excluded when the sheet opened.
            if let request = optionsRequest {
                let superseded =
                    request.item.kind == .track
                    ? trackIDs.contains(request.item.id)
                    : request.action == .downloadAgain || request.action == .existingOriginalAgain
                if superseded { dismissDownloadOptions(requestID: request.id) }
            }
        }
        manifest.excludedTrackIDs = (manifest.excludedTrackIDs ?? []).union(trackIDs)
    }

    func downloadAgain(_ item: FoundationItem) {
        guard resolvingOptionsOwner != ownerID(item), originalDeliveries[ownerID(item)] == nil
        else { return }
        guard admitUserMutation(), storageUsable, [.track, .album, .playlist].contains(item.kind)
        else { return }
        let id = ownerID(item)
        guard !retainedOriginalBlocksNewStorage(item) else { return }
        let existingOwnerIndex = owners.firstIndex(where: { $0.id == id })
        if let index = existingOwnerIndex, item.kind == .track, automaticOriginalAvailable,
            owners[index].requestedQuality == .original, owners[index].systemManaged,
            owners[index].state == .failed || owners[index].state == .cancelled,
            !isExcluded(item.id)
        {
            // A second explicit tap on an interrupted song takes exactly the Retry
            // path, with no replacement identity and no removal of exclusions.
            retry(ownerID: id, explicit: true)
            return
        }
        let quality = existingOwnerIndex.map { owners[$0].requestedQuality } ?? requestedQuality()
        let systemManaged =
            existingOwnerIndex.map { owners[$0].systemManaged } ?? systemManagedDownloads()
        guard
            admitDownloadOptions(
                for: item,
                action: existingOwnerIndex == nil
                    ? .downloadAgain
                    : (quality == .original && systemManaged
                        ? .existingOriginalAgain : .preferencesOnly),
                quality: quality, systemManaged: systemManaged)
        else { return }
        _ = enqueueAgain(
            item, existingOwnerIndex: existingOwnerIndex,
            options: .init(quality: quality, systemManaged: systemManaged))
    }

    private func enqueueAgain(
        _ item: FoundationItem, existingOwnerIndex: Int?, options: FoundationDownloadOptions,
        delivery: FoundationNativeDownloadTransport.OriginalDelivery? = nil
    ) -> Bool {
        let identity = delivery?.intent.requestID ?? UUID()
        let id = ownerID(item)
        let previousManifest = manifest
        let previousOwners = owners
        let previousPaused = paused
        let previousExpanded = expanded
        let previousReacquiring = reacquiring
        let ids =
            item.kind == .track ? Set([item.id]) : Set(knownCollectionTracks(for: item).map(\.id))
        if item.kind == .track {
            manifest.excludedTrackIDs = (manifest.excludedTrackIDs ?? []).subtracting(ids)
        } else {
            reacquiring.insert(id)
            expanded.remove(id)
        }
        if let index = existingOwnerIndex {
            paused.remove(id)
            owners[index].state = .queued
        } else {
            owners.append(
                FoundationDownloadOwner(
                    id: id, reconciliationIdentity: identity, item: item, tracks: [],
                    state: .queued,
                    requestedQuality: options.quality, systemManaged: options.systemManaged))
        }
        do { try save() } catch {
            manifest = previousManifest
            owners = previousOwners
            paused = previousPaused
            expanded = previousExpanded
            reacquiring = previousReacquiring
            reportStorageFailure()
            return false
        }
        // A failed save leaves the previous capability and identity untouched.
        originalDeliveries[id] = delivery
        if let index = existingOwnerIndex {
            owners[index].reconciliationIdentity = identity
            owners[index].lastOriginalFailure = nil
        }
        if activeOwner == id { worker?.cancel() }
        // A leased, previously excluded file can be retained again without replacing it.
        attemptedArtwork = attemptedArtwork.filter { attempt in
            !knownCollectionTracks(for: item).contains(where: {
                attempt.hasPrefix(artworkKey($0) + ":")
            })
        }
        // Direct Download Again may unexclude a retained lease synchronously.
        // Require the same cold verification before that Original can be reused.
        for id in ids
        where !isExcluded(id) && !readyFileIDs.contains(id)
            && manifest.files[id]?.requiresOriginalCheck == true
        {
            quarantinedNativeTrackIDs.insert(id)
        }
        readyFileIDs.formUnion(
            ids.filter { id in
                // A resolvable bookmark alone does not prove offline playability.
                guard !isExcluded(id), !quarantinedNativeTrackIDs.contains(id) else { return false }
                return knownCollectionTracks(for: item).first(where: { $0.id == id }).map {
                    fileIsPresent($0)
                }
                    == true
            })
        errorMessage = nil
        if !ids.isDisjoint(with: quarantinedNativeTrackIDs) { revalidateQuarantinedNative() }
        refreshStates()
        if !ids.isEmpty { offlineTrackCatalogRevision &+= 1 }
        scheduleArtwork()
        schedule()
        return true
    }

    var hasPendingNativeCleanup: Bool {
        isLive && !(manifest.nativePendingSessions?.isEmpty ?? true)
    }

    func isReady(_ item: FoundationItem) -> Bool {
        isLive && storageUsable && !isLoading && !isExcluded(item.id)
            && readyFileIDs.contains(item.id)
    }

    /// Inventory validates hashes; playback rechecks the filesystem before granting a new lease.
    private func fileIsPresent(_ item: FoundationItem) -> Bool {
        if let native = manifest.files[item.id]?.nativePackage {
            return nativeResolution(native, directory.lastPathComponent).url != nil
        }
        guard let file = manifest.files[item.id],
            let url = FoundationDownloadStorage.fileURL(file, directory: directory),
            let values = try? url.resourceValues(forKeys: [
                .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey,
            ])
        else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
            && Int64(values.fileSize ?? -1) == file.bytes
    }

    func readyTracks(ownerID: String) -> [FoundationItem] {
        owners.first(where: { $0.id == ownerID })?.tracks.filter { isReady($0) } ?? []
    }

    private var playbackProtected = false
    // The sole worker may be cancelled while converting, before native allocation.
    private var preparingOriginalConversion: String?
    private var deferredOriginalCheck = false

    /// Synchronous with player intent. Only the release edge can admit a waiting owner.
    func setPlaybackProtected(_ protected: Bool) {
        guard isLive, playbackProtected != protected else { return }
        playbackProtected = protected
        if protected { originalCheck?.cancel() } else { scheduleOriginalCheck() }
        if protected, let activeOwner, preparingOriginalConversion == activeOwner {
            // The task's cancellation handler closes an in-flight source read, and
            // the local encoder checks cancellation between blocks. The existing
            // worker epilogue queues this owner for a fresh admission after playback.
            worker?.cancel()
        }
        latestOriginalAssessment = nil
        guard !protected else { return }
        resumeDeferredOriginalCheck()
        schedule()
        if artworkDeferredForPlayback {
            artworkDeferredForPlayback = false
            scheduleArtwork()
        }
    }

    /// Leave the saved expansion and completed tracks intact. The worker's normal
    /// epilogue rechecks readiness, and a later admission creates fresh proposals.
    private func deferTransferForPlayback(_ ownerID: String) -> Bool {
        guard playbackProtected else { return false }
        transferRevision &+= 1
        setState(ownerID, .queued)
        return true
    }

    private func schedule() {
        guard isLive, storageUsable, !isLoading, allowed, !playbackProtected, worker == nil,
            owners.contains(where: { $0.state == .queued && !paused.contains($0.id) })
        else { return }
        let readyRevision = verifiedReadyRevision
        worker = Task { [weak self] in
            guard let self else { return }
            defer { self.finishHandoffWorkIfIdle() }
            await self.run()
            self.worker = nil
            self.activeOwner = nil
            self.refreshStates()
            self.scheduleOriginalCheck()
            if self.verifiedReadyRevision != readyRevision {
                self.requestOfflinePlaylistPreparation()
            } else if self.offlinePreparationPending {
                self.startSynchronization()
            }
            if self.owners.contains(where: { $0.state == .queued }) { self.schedule() }
        }
    }

    private func run() async {
        let epoch = generation
        while isLive, epoch == generation, allowed, !playbackProtected, !Task.isCancelled,
            let owner = owners.first(where: { $0.state == .queued && !paused.contains($0.id) })
        {
            activeOwner = owner.id
            do {
                if !expanded.contains(owner.id) {
                    // A pending collection restored from disk has no live permission
                    // to fetch membership or clear the user's exclusions.
                    if owner.systemManaged && owner.requestedQuality == .original {
                        _ = try requireOriginalDelivery(owner)
                    }
                    setState(owner.id, .expanding)
                    let tracks: [FoundationItem]
                    switch owner.item.kind {
                    case .track: tracks = [owner.item]
                    case .album:
                        tracks = try await FoundationPlaylistMutation.sourceTracks(
                            owner.item, library: library)
                    case .playlist:
                        tracks = try await FoundationPlaylistSnapshot.load(
                            id: owner.item.id, library: library
                        ).map(\.item)
                    default: throw FoundationLibraryError.unavailable
                    }
                    try check(epoch: epoch, ownerID: owner.id)
                    let requested = reacquiring.contains(owner.id)
                    let leasedFiles = manifest.files.filter { id, _ in
                        requested && tracks.contains(where: { $0.id == id })
                            && (leases[id] ?? 0) > 0
                    }
                    if leasedFiles.values.contains(where: { $0.requiresOriginalCheck }),
                        deferTransferForPlayback(owner.id)
                    {
                        return
                    }
                    let verified = try await verifyReacquisitionFiles(leasedFiles, directory)
                    try check(epoch: epoch, ownerID: owner.id)
                    // Lease release may collect an excluded file while verification suspends.
                    // Only the same currently retained, present record can become ready.
                    let reusable = verified.filter { id, file in
                        guard let current = manifest.files[id],
                            current.name == file.name, current.bytes == file.bytes,
                            current.digest == file.digest,
                            acceptsVerifiedOriginal(file, for: id, snapshot: leasedFiles[id]),
                            let track = tracks.first(where: { $0.id == id })
                        else { return false }
                        return fileIsPresent(track)
                    }
                    // A failed or superseded Original check cannot carry forward
                    // readiness from another owner or an earlier leased record.
                    var lostOriginal = false
                    for (id, old) in leasedFiles
                    where reusable[id] == nil && old.requiresOriginalCheck {
                        guard let current = manifest.files[id], current.requiresOriginalCheck
                        else { continue }
                        readyFileIDs.remove(id)
                        quarantinedNativeTrackIDs.insert(id)
                        lostOriginal = true
                    }
                    if lostOriginal {
                        reconcileSystemRemovals()
                        refreshStates()
                        refreshBytes()
                    }
                    // Settings can remove a package while verification is suspended.
                    // An excluded track whose reuse was revoked stays with its existing
                    // playback lease only. Never require or publish a replacement for it.
                    let reacquires = requested && reacquiring.contains(owner.id)
                    guard
                        leasedFiles.keys.allSatisfy({
                            (!reacquires && isExcluded($0)) || (leases[$0] ?? 0) == 0
                                || reusable[$0] != nil
                        })
                    else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    guard let index = owners.firstIndex(where: { $0.id == owner.id }) else {
                        return
                    }
                    // Read the current preference after all expansion/verification awaits.
                    observeTracks(tracks, owner.item.kind == .album ? owner.item.id : nil)
                    let projectedTracks = projectTracks(
                        tracks, owner.item.kind == .album ? owner.item.id : nil)
                    let before = owners[index].tracks
                    let previousManifest = manifest
                    let previousExpanded = expanded
                    let previousReacquiring = reacquiring
                    owners[index].tracks = tracks
                    expanded.insert(owner.id)
                    if reacquires {
                        manifest.excludedTrackIDs = (manifest.excludedTrackIDs ?? []).subtracting(
                            Set(projectedTracks.map(\.id)))
                        reacquiring.remove(owner.id)
                    }
                    do { try save() } catch {
                        owners[index].tracks = before
                        manifest = previousManifest
                        expanded = previousExpanded
                        reacquiring = previousReacquiring
                        throw error
                    }
                    if before != tracks { offlineTrackCatalogRevision &+= 1 }
                    rememberCollection(owner.item, tracks: tracks, complete: true)
                    for (id, file) in reusable where file.requiresOriginalCheck && !isExcluded(id) {
                        quarantinedNativeTrackIDs.remove(id)
                    }
                    readyFileIDs.formUnion(reusable.keys.filter { !isExcluded($0) })
                    installCollectionSnapshot(owner.item, tracks: tracks)
                    scheduleArtwork()
                }
                guard let current = owners.first(where: { $0.id == owner.id }) else { continue }
                setState(owner.id, .downloading)
                var visited: Set<String> = []
                let demand = projectTracks(
                    current.tracks, current.item.kind == .album ? current.item.id : nil)
                for track in demand where visited.insert(track.id).inserted {
                    guard
                        !projectTracks([track], current.item.kind == .album ? current.item.id : nil)
                            .isEmpty
                    else { continue }
                    try check(epoch: epoch, ownerID: owner.id)
                    if isExcluded(track.id) || isReady(track)
                        || quarantinedNativeTrackIDs.contains(track.id)
                    {
                        continue
                    }
                    if deferTransferForPlayback(owner.id) { return }
                    transferRevision &+= 1
                    let revision = transferRevision
                    if let index = owners.firstIndex(where: { $0.id == owner.id }) {
                        owners[index].activeTrackID = track.id
                        owners[index].activeTrackProgress = nil
                    }
                    if current.systemManaged {
                        guard try await acquireNative(track, owner: current, epoch: epoch) else {
                            return
                        }
                        continue
                    }
                    let preparation = try await library.downloadPreparation(
                        for: track, quality: current.requestedQuality)
                    try check(epoch: epoch, ownerID: owner.id)
                    guard
                        !projectTracks([track], current.item.kind == .album ? current.item.id : nil)
                            .isEmpty
                    else { continue }
                    if deferTransferForPlayback(owner.id) { return }
                    let ext = preparation.fileExtension.lowercased()
                    guard !ext.isEmpty, ext.count <= 8,
                        ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
                    else { throw FoundationLibraryError.invalidResponse }
                    let stage = directory.appendingPathComponent(
                        "stage-" + UUID().uuidString + "." + ext)
                    do {
                        let progress: @Sendable (Int64, Int64?) -> Void = {
                            [weak self] bytes, total in
                            Task { @MainActor [weak self] in
                                #if DEBUG
                                    defer { self?.progressCallbackSettledForTesting?() }
                                #endif
                                guard let self, self.isLive, self.generation == epoch,
                                    self.transferRevision == revision, self.activeOwner == owner.id,
                                    let index = self.owners.firstIndex(where: { $0.id == owner.id })
                                else { return }
                                guard self.owners[index].activeTrackID == track.id,
                                    self.owners[index].state == .downloading
                                else { return }
                                self.owners[index].activeTrackProgress = total.flatMap {
                                    $0 > 0 ? min(1, max(0, Double(bytes) / Double($0))) : nil
                                }
                                let complete = self.readyTracks(ownerID: owner.id).count
                                let fraction =
                                    total.map { $0 > 0 ? min(1, Double(bytes) / Double($0)) : 0 }
                                    ?? 0
                                self.owners[index].progress = min(
                                    1,
                                    (Double(complete) + fraction)
                                        / Double(max(1, current.tracks.count)))
                                self.refreshBytes()
                            }
                        }
                        let file: FoundationDownloadManifest.File
                        switch preparation {
                        case .original(let source):
                            guard current.requestedQuality == .original else {
                                throw FoundationDownloadError.unsupported
                            }
                            try await transfer(source, stage, allowsCellular, progress)
                            try check(epoch: epoch, ownerID: owner.id)
                            try FoundationDownloadStorage.protect(stage)
                            let bytes = Int64(
                                try stage.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                            guard bytes > 0,
                                source.expectedBytes == nil || source.expectedBytes == bytes
                            else { throw CocoaError(.fileReadCorruptFile) }
                            let digest = try await FoundationDownloadStorage.digestOffMain(stage)
                            try check(epoch: epoch, ownerID: owner.id)
                            file = FoundationDownloadManifest.File(
                                name: UUID().uuidString + "." + ext, bytes: bytes, digest: digest)
                        case .converted(let proposal):
                            guard proposal.plan.quality == current.requestedQuality,
                                proposal.itemID == track.id
                            else { throw FoundationDownloadError.response }
                            let verified = try await convertedTransfer(
                                proposal, stage, allowsCellular, progress)
                            try check(epoch: epoch, ownerID: owner.id)
                            file = FoundationDownloadManifest.File(
                                name: UUID().uuidString + "." + ext,
                                bytes: verified.bytes, digest: verified.digest,
                                convertedRendition: verified.rendition)
                        }
                        // Projection may change while transfer/inspection/cleanup suspends.
                        // Never publish content that became hidden or excluded in that time.
                        guard !isExcluded(track.id),
                            !projectTracks(
                                [track], current.item.kind == .album ? current.item.id : nil
                            )
                            .isEmpty
                        else {
                            try FileManager.default.removeItem(at: stage)
                            continue
                        }
                        let destination = directory.appendingPathComponent(file.name)
                        try FileManager.default.moveItem(at: stage, to: destination)
                        do {
                            try FoundationDownloadStorage.protect(destination)
                            let previous = manifest.files.updateValue(file, forKey: track.id)
                            do { try save() } catch {
                                manifest.files[track.id] = previous
                                throw error
                            }
                            readyFileIDs.insert(track.id)
                            if let previous,
                                let oldURL = FoundationDownloadStorage.fileURL(
                                    previous, directory: directory)
                            {
                                try FileManager.default.removeItem(at: oldURL)
                            }
                        } catch {
                            if manifest.files[track.id]?.name != file.name {
                                try? FileManager.default.removeItem(at: destination)
                            }
                            throw error
                        }
                    } catch {
                        if FileManager.default.fileExists(atPath: stage.path) {
                            do { try FileManager.default.removeItem(at: stage) } catch {
                                errorMessage =
                                    "A partial download could not be removed. Try removing downloaded storage."
                            }
                        }
                        throw error
                    }
                    refreshBytes()
                }
                let hasUnavailable = demand.contains { !isExcluded($0.id) && !isReady($0) }
                setState(owner.id, hasUnavailable ? .failed : .ready)
                scheduleArtwork()
            } catch {
                // Failure publication belongs to this existing worker catch. Do not
                // acknowledge its native session before owner pause/error is durable.
                defer { finishSettlingNativeSessions() }
                if !isLive || generation != epoch { return }
                if Task.isCancelled || !allowed || paused.contains(owner.id) {
                    setState(owner.id, paused.contains(owner.id) ? .cancelled : .queued)
                    break
                }
                let issue =
                    originalDeliveries[owner.id]?.intent.ownerIdentity
                        == owner.reconciliationIdentity
                    ? Self.originalFailure(error) : nil
                if let issue,
                    let index = owners.firstIndex(where: {
                        $0.id == owner.id
                            && $0.reconciliationIdentity == owner.reconciliationIdentity
                    })
                {
                    owners[index].lastOriginalFailure = issue
                }
                paused.insert(owner.id)
                setState(owner.id, .failed)
                errorMessage =
                    issue?.errorDescription ?? (error as? FoundationDownloadError)?.errorDescription
                    ?? "The download could not finish. Check connectivity and available storage, then retry."
                do {
                    try save()
                    if let issue, optionsRequest == nil, admitsAccountWork, !resetting,
                        let failed = owners.first(where: { $0.id == owner.id }),
                        failed.reconciliationIdentity == owner.reconciliationIdentity,
                        failed.item.kind == .track && failed.systemManaged,
                        failed.requestedQuality == .original && failed.state == .failed
                    {
                        // Offer alternatives only after persisting the failed intent.
                        // Saving preferences cannot silently replace or retry it.
                        optionsRequest = OptionsRequest(
                            item: failed.item,
                            initial: .init(quality: .original, systemManaged: true),
                            action: .preferencesOnly, ownerIdentity: failed.reconciliationIdentity,
                            issue: issue)
                    }
                } catch { reportStorageFailure() }
            }
        }
    }

    private func check(epoch: UInt, ownerID: String) throws {
        try Task.checkCancellation()
        guard isLive, generation == epoch, allowed, !paused.contains(ownerID),
            owners.contains(where: { $0.id == ownerID })
        else { throw CancellationError() }
    }

    private func setState(_ id: String, _ state: FoundationDownloadState) {
        guard let index = owners.firstIndex(where: { $0.id == id }) else { return }
        #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst) && !DEBUG && !FOUNDATION_ISOLATED_TEST_HOST
            if state == .ready { originalDeliveries[id] = nil }
        #endif
        if state == .failed { originalDeliveries[id] = nil }
        owners[index].state = state
        if state != .downloading {
            owners[index].activeTrackID = nil
            owners[index].activeTrackProgress = nil
        }
        if state == .ready {
            owners[index].lastOriginalFailure = nil
            owners[index].progress = 1
            owners[index].availability = availability(for: owners[index].item)
        }
    }

    /// System deletion withdraws shared readiness for every owner and records deliberate
    /// absence. Missing/unproved URLs never enter the native cache or policy APIs.
    private func reconcileSystemRemovals() {
        guard !isLoading else { return }
        var missing: Set<String> = []
        var withdrewReadiness = false
        for (id, file) in manifest.files {
            guard let package = file.nativePackage else { continue }
            switch nativeResolution(package, directory.lastPathComponent) {
            case .available: break
            case .provenMissing: missing.insert(id)
            case .unverifiable:
                quarantinedNativeTrackIDs.insert(id)
                if readyFileIDs.remove(id) != nil { withdrewReadiness = true }
            }
        }
        guard !missing.isEmpty else {
            // A playlist refresh may have no server work. Publish lost availability now.
            if withdrewReadiness { refreshStates() }
            return
        }
        let before = manifest
        recordTrackRemoval(missing)
        do {
            for id in missing {
                guard let file = before.files[id] else { throw FoundationDownloadError.cleanup }
                try manifest.withdraw(id, file: file, directory: directory)
            }
            try save()
            quarantinedNativeTrackIDs.subtract(missing)
        } catch {
            manifest = before
            quarantinedNativeTrackIDs.formUnion(missing)
            reportStorageFailure()
        }
        readyFileIDs.subtract(missing)
        refreshStates()
        refreshBytes()
    }

    private func resumeDeferredOriginalCheck() {
        guard deferredOriginalCheck, !playbackProtected, inventoryTask == nil,
            isLive, storageUsable, !isLoading, !resetting
        else { return }
        deferredOriginalCheck = false
        revalidateQuarantinedNative(originalsOnly: true)
    }

    /// Foreground/explicit Retry is a single bounded verification boundary, not a
    /// polling loop. Reuse the existing verifier and task owner; never reacquire bytes.
    private func revalidateQuarantinedNative(originalsOnly: Bool = false) {
        guard isLive, storageUsable, !isLoading, !resetting, inventoryTask == nil else { return }
        let candidates = manifest.files.filter { id, file in
            guard quarantinedNativeTrackIDs.contains(id), !isExcluded(id),
                file.nativePackage != nil
            else { return false }
            if originalsOnly && !file.requiresOriginalCheck { return false }
            if playbackProtected && file.requiresOriginalCheck {
                deferredOriginalCheck = true
                return false
            }
            return true
        }
        guard !candidates.isEmpty else { return }
        let verifier = verifyInventoryFiles
        let directory = directory
        let epoch = generation
        inventoryTask = Task { [weak self] in
            defer {
                if let self, self.generation == epoch {
                    self.resumeDeferredOriginalCheck()
                }
                self?.finishHandoffWorkIfIdle()
            }
            do {
                let verified = try await verifier(candidates, directory)
                guard let self, self.isLive, self.generation == epoch, !Task.isCancelled else {
                    return
                }
                for (id, file) in verified {
                    guard let package = file.nativePackage,
                        let current = self.manifest.files[id], current.name == file.name,
                        self.acceptsVerifiedOriginal(file, for: id, snapshot: candidates[id]),
                        current.nativePackage?.bookmark == package.bookmark,
                        current.nativePackage?.sessionIdentifier == package.sessionIdentifier,
                        !self.isExcluded(id),
                        self.nativeResolution(package, directory.lastPathComponent).url != nil
                    else { continue }
                    self.quarantinedNativeTrackIDs.remove(id)
                    self.readyFileIDs.insert(id)
                }
                self.reconcileSystemRemovals()
                self.refreshStates()
                self.refreshBytes()
                let message =
                    "Some system downloads could not be verified. Other downloads remain available."
                if self.quarantinedNativeTrackIDs.isEmpty
                    && (self.manifest.nativePendingSessions?.isEmpty ?? true)
                {
                    if self.errorMessage == message { self.errorMessage = nil }
                } else {
                    self.errorMessage = message
                }
                self.inventoryTask = nil
                self.schedule()
            } catch {
                guard let self, self.isLive, self.generation == epoch else { return }
                self.inventoryTask = nil
                self.refreshStates()
                self.errorMessage =
                    "Some system downloads could not be verified. Other downloads remain available."
            }
        }
    }

    private func removeNativePackages() throws {
        var retired: Set<String> = []
        // Workers/session retirement have completed before account/bulk cleanup calls
        // this method. Consume protected receipts only after proved removal or absence.
        for session in manifest.nativePendingSessions ?? [] {
            guard allowNativeCleanup else { throw FoundationDownloadError.cleanup }
            try FoundationNativeAllocationStore(directory: directory, sessionIdentifier: session)
                .retire()
            retired.insert(session)
            manifest.nativePendingSessions?.remove(session)
            try save()
        }
        for file in manifest.files.values {
            guard let package = file.nativePackage, !retired.contains(package.sessionIdentifier)
            else { continue }
            guard allowNativeCleanup else { throw FoundationDownloadError.cleanup }
            try package.removeOwnedPackage(
                resolved: nativeResolution(package, directory.lastPathComponent))
        }
        // Any unknown receipt is authority too; do not erase it with the directory.
        for url in try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)
        where url.lastPathComponent.hasPrefix("native-receipt-") {
            guard allowNativeCleanup else { throw FoundationDownloadError.cleanup }
            try FoundationNativeAllocationStore.existingReceipt(at: url, directory: directory)
                .retire()
        }
        manifest.nativePendingSessions = nil
    }

    private func beginNativeSession(_ track: FoundationItem) throws
        -> FoundationNativeAllocationStore
    {
        // One unique transfer scope. Only opaque identifiers survive in the completed
        // record; URLs and header credentials are confined to the transient proposal.
        let session =
            "dev.novoluxor.velacanto.offline." + directory.lastPathComponent
            + "." + UUID().uuidString
        if manifest.nativePendingSessions == nil { manifest.nativePendingSessions = [] }
        manifest.nativePendingSessions?.insert(session)
        do { try save() } catch {
            manifest.nativePendingSessions?.remove(session)
            throw error
        }
        knownNativeSessions.insert(session)
        liveNativeSessions.insert(session)
        return FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: session, trackID: track.id)
    }

    @MainActor
    private final class OriginalAttempt {
        var deferred = false
        var store: FoundationNativeAllocationStore?
        var source: FoundationManagedOriginalFLAC.VerifiedResources?
        var completed: FoundationNativeDownloadTransport.OriginalCompletion?
    }

    private func requireOriginalDelivery(_ owner: FoundationDownloadOwner) throws
        -> FoundationNativeDownloadTransport.OriginalDelivery
    {
        guard let delivery = originalDeliveries[owner.id],
            let library = library as? FoundationJellyfinLibrary, allowNativeCleanup,
            delivery.intent.account == accountScope,
            !delivery.intent.isRetry || retryMediaIsClear(owner.item.id),
            delivery.intent.matches(owner, library: library)
        else { throw FoundationDownloadError.originalSystemManagementUnavailable }
        return delivery
    }

    private func acquireOriginal(
        _ track: FoundationItem, owner: FoundationDownloadOwner, epoch: UInt
    ) async throws -> Bool {
        let delivery = try requireOriginalDelivery(owner)
        guard let library = self.library as? FoundationJellyfinLibrary else {
            throw FoundationDownloadError.originalSystemManagementUnavailable
        }
        let revision = transferRevision
        let cellular = allowsCellular
        let attempt = OriginalAttempt()
        let current: @MainActor @Sendable () -> Bool = {
            #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst) && !DEBUG && !FOUNDATION_ISOLATED_TEST_HOST
                guard self.isManagedOriginalApp, UIApplication.shared.applicationState == .active
                else {
                    return false
                }
            #endif
            guard !Task.isCancelled, self.isLive, self.storageUsable, self.allowed,
                self.generation == epoch, self.transferRevision == revision,
                self.activeOwner == owner.id, !self.paused.contains(owner.id),
                self.allowsCellular == cellular, !self.isExcluded(track.id),
                self.manifest.files[track.id] == nil,
                !self.quarantinedNativeTrackIDs.contains(track.id),
                let active = self.owners.first(where: { $0.id == owner.id }),
                self.originalDeliveries[owner.id]?.intent == delivery.intent,
                active.activeTrackID == track.id, active.state == .downloading,
                active.tracks.contains(where: { $0.id == track.id }),
                let latest = self.library as? FoundationJellyfinLibrary,
                delivery.intent.matches(active, library: latest)
            else { return false }
            return !self.projectTracks([track], owner.item.kind == .album ? owner.item.id : nil)
                .isEmpty
        }
        let admit: @MainActor @Sendable () -> Bool = {
            guard current() else { return false }
            attempt.deferred = self.deferTransferForPlayback(owner.id)
            return !attempt.deferred
        }
        guard current() else { throw CancellationError() }
        var published = false
        defer {
            if let session = attempt.store?.sessionIdentifier {
                if published {
                    finishNativeSession(session)
                } else {
                    settlingNativeSessions.insert(session)
                }
            }
        }
        if let packaging = delivery.assessment?.snapshot.packaging, packaging != .directFLAC {
            preparingOriginalConversion = owner.id
        }
        defer { preparingOriginalConversion = nil }
        do {
            try await library.withManagedFLACResources(
                for: track, owner: accountScope, root: originalRoot,
                allowsCellular: cellular, packetsPerSegment: delivery.packetsPerSegment,
                assessed: delivery.assessment?.snapshot,
                admitMetadata: delivery.assessment == nil ? nil : admit,
                isCurrent: { !Task.isCancelled }, admitTransfer: admit,
                consume: { @Sendable resources in
                    try await self.allocateOriginal(
                        track, delivery: delivery, attempt: attempt,
                        resources: resources, admit: admit)
                })
            // 515 has now checked all requested ranges, revoked the resource
            // handle and closed both anonymous files. Only now may we publish.
            guard current(), let store = attempt.store, let source = attempt.source,
                let completion = attempt.completed
            else { throw CancellationError() }
            let file = try await completion.validatedFile(
                store, source: source, isCurrent: current)
            guard current() else { throw CancellationError() }
            try completion.requireOwnership(store, source: source)
            manifest.nativePendingSessions?.remove(store.sessionIdentifier)
            manifest.files[track.id] = file
            do { try save() } catch {
                manifest.files.removeValue(forKey: track.id)
                manifest.nativePendingSessions?.insert(store.sessionIdentifier)
                throw error
            }
            finalizedNativeSessions.insert(store.sessionIdentifier)
            readyFileIDs.insert(track.id)
            refreshBytes()
            published = true
            return true
        } catch {
            if let store = attempt.store {
                do {
                    if let proof = try await delivery.retire(
                        store, source: attempt.source, completion: attempt.completed)
                    {
                        retiredOriginals[store.sessionIdentifier] = proof
                        commitOriginalDrain(store.sessionIdentifier)
                    }
                    if isLive && generation == epoch {
                        manifest.nativePendingSessions?.remove(store.sessionIdentifier)
                        do { try save() } catch {
                            manifest.nativePendingSessions?.insert(store.sessionIdentifier)
                            throw error
                        }
                    }
                } catch {
                    quarantinedNativeTrackIDs.insert(track.id)
                    throw FoundationDownloadError.cleanup
                }
            }
            if attempt.deferred, (error as? FoundationDownloadError) == .cancelled { return false }
            // Preserve the failure boundary after the same mandatory retirement.
            // A rejected native task can leave a completion only for reclamation.
            if (error as? FoundationDownloadError) == .incomplete {
                if attempt.store == nil {
                    throw FoundationDownloadError.originalProblem(.stagedBytes)
                }
                throw FoundationDownloadError.originalProblem(.packageReadback)
            }
            throw error
        }
    }

    private func allocateOriginal(
        _ track: FoundationItem,
        delivery: FoundationNativeDownloadTransport.OriginalDelivery,
        attempt: OriginalAttempt, resources: FoundationManagedOriginalFLAC.VerifiedResources,
        admit: @MainActor @Sendable () -> Bool
    ) async throws {
        preparingOriginalConversion = nil
        guard attempt.store == nil else { throw FoundationDownloadError.cancelled }
        let request = try await originalStorageRequest(for: track, admit: admit)
        guard attempt.store == nil, admit() else { throw FoundationDownloadError.cancelled }
        let store = try beginNativeSession(track)
        attempt.store = store
        attempt.source = resources
        do {
            try store.reserve()
        } catch {
            // No suspension and no factory invocation since the pending save.
            // A failed fsync may have committed a receipt. Only proven absence
            // permits releasing the live claim without inspecting a receipt.
            if absentOriginalReceipt(store) {
                let session = store.sessionIdentifier
                manifest.nativePendingSessions?.remove(session)
                do { try save() } catch {
                    manifest.nativePendingSessions?.insert(session)
                    throw FoundationDownloadError.cleanup
                }
                knownNativeSessions.remove(session)
                attempt.store = nil
                finishNativeSession(session)
            }
            throw error
        }
        do {
            attempt.completed = try await delivery.acquire(
                resources, store: store, request: request)
        } catch let failure as FoundationNativeDownloadTransport.OriginalFailure {
            attempt.completed = failure.unpublished
            if failure.terminalNoAllocation && knownNativeSessions.contains(store.sessionIdentifier)
            {
                terminalNativeFinalitySessions.insert(store.sessionIdentifier)
            }
            throw failure.reason
        }
    }

    private func absentOriginalReceipt(_ store: FoundationNativeAllocationStore) -> Bool {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var entry = stat()
        return fstatat(fd, store.receiptURL.lastPathComponent, &entry, AT_SYMLINK_NOFOLLOW) != 0
            && errno == ENOENT
    }

    /// Returns false on playback deferral before transfer or allocation.
    private func acquireNative(
        _ track: FoundationItem, owner: FoundationDownloadOwner, epoch: UInt
    ) async throws -> Bool {
        if owner.requestedQuality == .original {
            return try await acquireOriginal(track, owner: owner, epoch: epoch)
        }
        let identity = owner.reconciliationIdentity
        let proposal = try await library.nativeDownloadProposal(
            for: track, quality: owner.requestedQuality, allowsCellular: allowsCellular)
        try check(epoch: epoch, ownerID: owner.id)
        guard owners.first(where: { $0.id == owner.id })?.reconciliationIdentity == identity else {
            throw CancellationError()
        }
        if deferTransferForPlayback(owner.id) { return false }
        let store = try beginNativeSession(track)
        let session = store.sessionIdentifier
        var published = false
        defer {
            if published {
                finishNativeSession(session)
            } else {
                settlingNativeSessions.insert(session)
            }
        }
        let file: FoundationDownloadManifest.File
        do {
            if let nativeTransfer {
                file = try await nativeTransfer(proposal, store, allowsCellular, { _, _ in })
            } else {
                file = try await FoundationNativeDownloadTransport.transfer(
                    proposal, store: store, allowsCellular: allowsCellular, progress: { _, _ in },
                    onTerminalNoAllocationFinality: { [weak self] identifier in
                        guard let self, self.knownNativeSessions.contains(identifier) else {
                            return
                        }
                        self.terminalNativeFinalitySessions.insert(identifier)
                    })
            }
        } catch {
            // Keep the durable receipt if cleanup was not proved; cold recovery owns it.
            if (error as? FoundationDownloadError) != .cleanup {
                manifest.nativePendingSessions?.remove(session)
                try save()
            } else {
                quarantinedNativeTrackIDs.insert(track.id)
            }
            throw error
        }
        manifest.nativePendingSessions?.remove(session)
        do {
            try check(epoch: epoch, ownerID: owner.id)
            guard owners.first(where: { $0.id == owner.id })?.reconciliationIdentity == identity,
                !isExcluded(track.id), file.nativePackage != nil,
                !projectTracks([track], owner.item.kind == .album ? owner.item.id : nil).isEmpty,
                manifest.files[track.id] == nil
            else { throw CancellationError() }
            manifest.files[track.id] = file
            do { try save() } catch {
                manifest.files.removeValue(forKey: track.id)
                throw error
            }
            if nativeTransferProvesFinality { finalizedNativeSessions.insert(session) }
            readyFileIDs.insert(track.id)
            refreshBytes()
            published = true
            return true
        } catch {
            do {
                try file.nativePackage?.removeOwnedPackage(scope: directory.lastPathComponent)
            } catch {
                throw FoundationDownloadError.cleanup
            }
            throw error
        }
    }

    private func refreshStates() {
        for index in owners.indices {
            let id = owners[index].id
            owners[index].availability = availability(for: owners[index].item)
            if paused.contains(id) { continue }
            if expanded.contains(id),
                projectTracks(
                    owners[index].tracks,
                    owners[index].item.kind == .album ? owners[index].item.id : nil
                )
                .allSatisfy({
                    isExcluded($0.id) || isReady($0)
                })
            {
                owners[index].state = .ready
                owners[index].progress = 1
            } else if owners[index].tracks.contains(where: {
                quarantinedNativeTrackIDs.contains($0.id) && !isReady($0) && !isExcluded($0.id)
            }) {
                owners[index].state = .failed
            } else if !allowed {
                owners[index].state = .waitingForWiFi
            } else if id != activeOwner || worker == nil {
                owners[index].state = .queued
            }
        }
    }

    private func save() throws {
        manifest.allowsCellular = allowsCellular
        manifest.owners = owners.map {
            .init(
                id: $0.id, item: FoundationStoredDownloadItem($0.item),
                tracks: $0.tracks.map(FoundationStoredDownloadItem.init),
                paused: paused.contains($0.id), expanded: expanded.contains($0.id),
                reacquiresExcludedTracks: reacquiring.contains($0.id) ? true : nil,
                requestedQuality: $0.requestedQuality == .original ? nil : $0.requestedQuality,
                systemManaged: $0.systemManaged ? true : nil)
        }
        try FoundationDownloadStorage.save(manifest, directory: directory)
        manifestRevision &+= 1
    }

    private func reportStorageFailure() {
        errorMessage = "Downloaded storage could not be updated. Check available space and retry."
    }

    private func refreshBytes() {
        guard
            let urls = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.fileSizeKey])
        else {
            storageBytes = 0
            return
        }
        storageBytes = manifest.files.values.filter { $0.nativePackage != nil }.reduce(0) {
            $0 + $1.bytes
        }
        storageBytes += urls.reduce(Int64(0)) { total, url in
            total + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    private func collectUnusedFiles(
        only selected: Set<String>? = nil, manifestAlreadySaved: Bool = false
    ) {
        guard !isLoading else { return }
        // Only inventory calls immediately after a successful save, without suspension.
        // This collector only removes file/artwork records; unchanged counts prove that
        // its already-published manifest still describes the same retained resources.
        let fileCount = manifest.files.count
        let artworkCount = manifest.artwork?.count ?? 0
        let referenced = retainedTrackIDs
        readyFileIDs.formIntersection(referenced)
        for id in Array(manifest.files.keys)
        where !referenced.contains(id) && (selected?.contains(id) ?? true) {
            if (leases[id] ?? 0) > 0 {
                pendingDeletion.insert(id)
                continue
            }
            if let package = manifest.files[id]?.nativePackage {
                do {
                    let resolution = nativeResolution(package, directory.lastPathComponent)
                    var updated = manifest
                    guard let file = manifest.files[id] else {
                        throw FoundationDownloadError.cleanup
                    }
                    try updated.withdraw(id, file: file, directory: directory)
                    try package.removeOwnedPackage(resolved: resolution)
                    manifest = updated
                    pendingDeletion.remove(id)
                    quarantinedNativeTrackIDs.remove(id)
                } catch {
                    errorMessage =
                        "Some downloaded files could not be removed. Retry removal or clear downloaded storage."
                }
                continue
            }
            guard let file = manifest.files[id],
                let url = FoundationDownloadStorage.fileURL(file, directory: directory)
            else { continue }
            do {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                manifest.files.removeValue(forKey: id)
                pendingDeletion.remove(id)
            } catch {
                errorMessage =
                    "Some downloaded files could not be removed. Retry removal or clear downloaded storage."
            }
        }
        if selected == nil { collectUnusedArtwork() }
        if !manifestAlreadySaved || manifest.files.count != fileCount
            || (manifest.artwork?.count ?? 0) != artworkCount
        {
            do { try save() } catch { reportStorageFailure() }
        }
        refreshBytes()
    }

    var audioBytes: Int64 { manifest.files.values.reduce(0) { $0 + $1.bytes } }
    var artworkBytes: Int64 { (manifest.artwork ?? [:]).values.reduce(0) { $0 + $1.file.bytes } }
    var otherBytes: Int64 { max(0, storageBytes - audioBytes - artworkBytes) }

    private func artworkKey(_ item: FoundationItem) -> String {
        let image = FoundationStoredDownloadItem(item.catalogArtworkItem)
        return image.kind + ":" + image.id
    }

    private var retainedArtworkItems: [FoundationItem] {
        var seen: Set<String> = []
        let items = owners.filter { expanded.contains($0.id) }.flatMap { owner in
            let collection =
                owner.item.kind == .track && isExcluded(owner.item.id) ? [] : [owner.item]
            return collection + owner.tracks.filter { !isExcluded($0.id) }
        }
        return items.map(\.catalogArtworkItem).filter {
            $0.kind != .track && seen.insert(artworkKey($0)).inserted
        }
    }

    // Positive references only. Never retain owner arrays or infer ownership from
    // the manifest alone. A shared cover needs only one currently eligible source.
    private struct ArtworkReference {
        let trackID: String?
    }

    private var artworkReferences: [String: ArtworkReference] = [:]

    #if DEBUG
        var artworkReferenceCountForTesting: Int { artworkReferences.count }

        func retainsArtworkForTesting(_ item: FoundationItem) -> Bool {
            retainsArtwork(artworkKey(item), for: item)
        }
    #endif

    private func retainsArtwork(_ key: String, for item: FoundationItem) -> Bool {
        if let reference = artworkReferences[key] {
            // Exclusions can change independently of owners during native recovery.
            // Check the live set on every hit, including after a suspended read.
            if let trackID = reference.trackID, isExcluded(trackID) {
                artworkReferences.removeValue(forKey: key)
            } else {
                return true
            }
        }

        // Match retainedArtworkItems without materializing unrelated covers.
        // A rejected reference may have another owner of the same artwork.
        func matches(_ item: FoundationItem, trackID: String?) -> Bool {
            if let trackID, isExcluded(trackID) { return false }
            let artwork = item.catalogArtworkItem
            guard artwork.kind != .track, artworkKey(artwork) == key else { return false }
            // Bound both count and text size. Oversized keys still use exact lookup.
            if key.utf8.count <= 1_024, (trackID?.utf8.count ?? 0) <= 1_024 {
                if artworkReferences.count >= 64 {
                    artworkReferences.removeAll(keepingCapacity: true)
                }
                artworkReferences[key] = ArtworkReference(trackID: trackID)
            }
            return true
        }

        // A track can supply retained artwork only through its album. Skip unrelated
        // IDs before projecting a cover. Possible matches still require the full key,
        // catalog-source compatibility and a live, non-excluded reference.
        let targetID = item.catalogArtworkItem.id
        for owner in owners where expanded.contains(owner.id) {
            let trackID = owner.item.kind == .track ? owner.item.id : nil
            if matches(owner.item, trackID: trackID) { return true }
            for track in owner.tracks {
                if track.kind == .track, track.album?.id != targetID { continue }
                if matches(track, trackID: track.id) { return true }
            }
        }
        return false
    }

    /// Scoped, opaque identity for view task keys; unrelated artwork changes do not restart reads.
    func retainedArtworkIdentity(for item: FoundationItem) -> String? {
        guard isLive, storageUsable, !isLoading else { return nil }
        let key = artworkKey(item)
        guard let record = manifest.artwork?[key], retainsArtwork(key, for: item)
        else { return nil }
        return record.file.name
    }

    /// Read the retained album cover at native task creation. The independent
    /// artwork queue can finish during ingestion and conversion. Only wait for
    /// an already scheduled cover, never start a second request or join the
    /// entire queue. Missing or unreadable art is optional.
    func originalStorageRequest(
        for track: FoundationItem, admit: @MainActor @Sendable () -> Bool
    ) async throws -> FoundationNativeDownloadTransport.OriginalRequest {
        guard admit() else { throw FoundationDownloadError.cancelled }
        let cover = track.catalogArtworkItem
        let key = artworkKey(cover)
        let attempt = key + ":" + (cover.primaryImageTag ?? "")
        if cover.kind == .album {
            for _ in 0..<12 {
                guard manifest.artwork?[key] == nil, artworkTask != nil,
                    !attemptedArtwork.contains(attempt), retainsArtwork(key, for: cover)
                else { break }
                try await Task.sleep(for: .milliseconds(50))
                guard admit() else { throw FoundationDownloadError.cancelled }
            }
        }
        var artwork: Data?
        if cover.kind == .album, let bytes = await retainedArtwork(for: cover) {
            guard admit() else { throw FoundationDownloadError.cancelled }
            let valid = await Task.detached(priority: .utility) {
                FoundationCurrentArtwork.decode(bytes) != nil
            }.value
            if valid && retainsArtwork(key, for: cover) { artwork = bytes }
        }
        guard admit() else { throw FoundationDownloadError.cancelled }
        return .init(trackID: track.id, title: track.title, artwork: artwork)
    }

    /// Local-only read. A failed tag refresh can keep the last validated rendition for this identity.
    func retainedArtwork(for item: FoundationItem) async -> Data? {
        guard admitsAccountWork, storageUsable, !isLoading else { return nil }
        let key = artworkKey(item)
        guard let record = manifest.artwork?[key], retainsArtwork(key, for: item),
            let url = FoundationDownloadStorage.fileURL(record.file, directory: directory)
        else { return nil }
        let operation = UUID()
        handoffOperations.insert(operation)
        defer { finishHandoffOperation(operation) }
        let epoch = generation
        let file = record.file
        let maximumBytes = FoundationCurrentArtwork.maximumBytes
        #if FOUNDATION_ISOLATED_TEST_HOST
            let readStarted = isolatedArtworkReadStarted
        #endif
        let task = Task.detached(priority: .utility) {
            #if FOUNDATION_ISOLATED_TEST_HOST
                await readStarted?()
            #endif
            guard file.bytes > 0, file.bytes <= Int64(maximumBytes),
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey]),
                values.isSymbolicLink != true, Int64(values.fileSize ?? -1) == file.bytes
            else { return nil as Data? }
            return try? Data(contentsOf: url)
        }
        let data = await task.value
        guard admitsAccountWork, generation == epoch, !Task.isCancelled,
            retainsArtwork(key, for: item)
        else { return nil }
        return data
    }

    private func scheduleArtwork() {
        guard isLive, storageUsable, !isLoading, allowed, artworkTask == nil else { return }
        // Coalesce requests before materializing the retained cover inventory.
        guard !playbackProtected else {
            artworkDeferredForPlayback = true
            return
        }
        #if DEBUG
            offlineArtworkScansForTesting += 1
        #endif
        let items = retainedArtworkItems.filter { item in
            let attempt = artworkKey(item) + ":" + (item.primaryImageTag ?? "")
            guard !attemptedArtwork.contains(attempt) else { return false }
            guard let existing = manifest.artwork?[artworkKey(item)] else { return true }
            return existing.item.artworkTag != item.primaryImageTag
        }
        guard !items.isEmpty else { return }
        let epoch = generation
        let cellular = allowsCellular
        artworkTask = Task { [weak self] in
            guard let self else { return }
            defer { self.finishHandoffWorkIfIdle() }
            for item in items {
                // Finish the admitted request. Between covers, let the existing task
                // epilogue recheck scheduling without marking the next item attempted.
                guard self.isLive, self.storageUsable, !self.isLoading, self.allowed,
                    self.generation == epoch, !Task.isCancelled, !self.playbackProtected
                else { break }
                let key = self.artworkKey(item)
                let attempt = key + ":" + (item.primaryImageTag ?? "")
                do {
                    let data = try await self.library.downloadArtwork(
                        for: item, size: 640, allowsCellular: cellular)
                    try Task.checkCancellation()
                    guard let data else {
                        self.attemptedArtwork.insert(attempt)
                        continue
                    }
                    let rendition = try await Self.normalizeArtwork(data)
                    try Task.checkCancellation()
                    guard let rendition else {
                        self.attemptedArtwork.insert(attempt)
                        continue
                    }
                    try Task.checkCancellation()
                    guard self.isLive, self.allowed, self.generation == epoch,
                        self.retainsArtwork(key, for: item)
                    else { continue }
                    try await self.storeArtwork(rendition, item: item, epoch: epoch)
                    self.attemptedArtwork.insert(attempt)
                } catch {
                    if Task.isCancelled || !self.isLive || self.generation != epoch { break }
                    self.attemptedArtwork.insert(attempt)
                    // Audio readiness and previous optional artwork survive failures.
                }
            }
            self.artworkTask = nil
            self.scheduleArtwork()
        }
    }

    nonisolated private static func normalizeArtwork(_ data: Data) async throws -> Data? {
        let task = Task.detached(priority: .utility) { () throws -> Data? in
            try Task.checkCancellation()
            let decoded = FoundationCurrentArtwork.decode(data)
            try Task.checkCancellation()
            guard let decoded,
                let output = CFDataCreateMutable(nil, 0),
                let encoder = CGImageDestinationCreateWithData(
                    output, "public.jpeg" as CFString, 1, nil)
            else { return nil }
            try Task.checkCancellation()
            CGImageDestinationAddImage(
                encoder, decoded.image,
                [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
            let finalized = CGImageDestinationFinalize(encoder)
            try Task.checkCancellation()
            guard finalized else { return nil }
            let rendition = output as Data
            guard rendition.count <= FoundationCurrentArtwork.maximumBytes else { return nil }
            let valid = FoundationCurrentArtwork.decode(rendition) != nil
            try Task.checkCancellation()
            return valid ? rendition : nil
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func storeArtwork(_ data: Data, item: FoundationItem, epoch: UInt) async throws {
        let key = artworkKey(item)
        let stage = directory.appendingPathComponent("stage-" + UUID().uuidString + ".jpg")
        defer {
            if FileManager.default.fileExists(atPath: stage.path) {
                do { try FileManager.default.removeItem(at: stage) } catch {
                    reportStorageFailure()
                }
            }
        }
        try data.write(to: stage, options: .atomic)
        try FoundationDownloadStorage.protect(stage)
        let digest = try await FoundationDownloadStorage.digestOffMain(stage)
        try Task.checkCancellation()
        guard isLive, allowed, generation == epoch,
            retainsArtwork(key, for: item)
        else { throw CancellationError() }
        let file = FoundationDownloadManifest.File(
            name: UUID().uuidString + ".jpg", bytes: Int64(data.count), digest: digest)
        let destination = directory.appendingPathComponent(file.name)
        try FileManager.default.moveItem(at: stage, to: destination)
        let previous = manifest.artwork?[key]
        do {
            try FoundationDownloadStorage.protect(destination)
            if manifest.artwork == nil { manifest.artwork = [:] }
            manifest.artwork?[key] = .init(item: FoundationStoredDownloadItem(item), file: file)
            do { try save() } catch {
                manifest.artwork?[key] = previous
                throw error
            }
        } catch {
            do { try FileManager.default.removeItem(at: destination) } catch {
                reportStorageFailure()
            }
            throw error
        }
        if let previous,
            let oldURL = FoundationDownloadStorage.fileURL(previous.file, directory: directory)
        {
            do { try FileManager.default.removeItem(at: oldURL) } catch { reportStorageFailure() }
        }
        artworkRevision &+= 1
        refreshBytes()
    }

    private func collectUnusedArtwork() {
        let retained = Set(retainedArtworkItems.map { artworkKey($0) })
        attemptedArtwork = attemptedArtwork.filter { attempt in
            retained.contains(where: { attempt.hasPrefix($0 + ":") })
        }
        for key in Array((manifest.artwork ?? [:]).keys) where !retained.contains(key) {
            guard let record = manifest.artwork?[key],
                let url = FoundationDownloadStorage.fileURL(record.file, directory: directory)
            else { continue }
            do {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                manifest.artwork?.removeValue(forKey: key)
                artworkRevision &+= 1
            } catch { reportStorageFailure() }
        }
    }

    func playbackResource(for item: FoundationItem, allowsRemoteFallback: Bool = true) async throws
        -> FoundationPlaybackResource
    {
        guard admitsAccountWork else { throw CancellationError() }
        if isReady(item), !fileIsPresent(item) {
            if manifest.files[item.id]?.nativePackage != nil { reconcileSystemRemovals() }
            readyFileIDs.remove(item.id)
            refreshStates()
        }
        if isReady(item), let file = manifest.files[item.id],
            let url = FoundationDownloadStorage.fileURL(file, directory: directory)
        {
            return leasedResource(url: url, trackID: item.id)
        }
        guard allowsRemoteFallback else { throw FoundationLibraryError.unavailable }
        let operation = UUID()
        handoffOperations.insert(operation)
        var transferred = false
        defer { if !transferred { finishHandoffOperation(operation) } }
        let epoch = generation
        let resource = try await library.playbackResource(for: item)
        guard admitsAccountWork, epoch == generation, !Task.isCancelled else {
            await resource.release()
            throw CancellationError()
        }
        transferred = true
        #if FOUNDATION_ISOLATED_TEST_HOST
            let joined = isolatedRemoteReleaseJoined
        #else
            let joined: (@Sendable () -> Void)? = nil
        #endif
        let release = FoundationHandoffRemoteRelease(resource: resource, joined: joined) { [self] in
            await finishHandoffOperation(operation)
        }
        return FoundationPlaybackResource(url: resource.url, source: resource.source) {
            await release.perform()
        }
    }

    private func leasedResource(url: URL, trackID: String) -> FoundationPlaybackResource {
        leases[trackID, default: 0] += 1
        return FoundationPlaybackResource(url: url) { [self] in
            await releaseLease(trackID)
        }
    }

    private func releaseLease(_ id: String) {
        leases[id] = max(0, (leases[id] ?? 0) - 1)
        if leases.values.allSatisfy({ $0 == 0 }), !leaseWaiters.isEmpty {
            let onlyHandoffWaiter = handoffLeaseWaiterID != nil && leaseWaiters.count == 1
            let waiters = leaseWaiters.values
            leaseWaiters.removeAll()
            handoffLeaseWaiterID = nil
            for waiter in waiters { waiter.resume(returning: true) }
            if !onlyHandoffWaiter { return }
        }
        if pendingClear, leases.values.allSatisfy({ $0 == 0 }) {
            do {
                try removeNativePackages()
                try FileManager.default.removeItem(at: directory)
                pendingClear = false
            } catch { errorMessage = "Downloaded account data could not be removed." }
        } else if pendingDeletion.contains(id) {
            collectUnusedFiles()
        }
    }

    func reconcilePlaylists(afterForeground: Bool = false) {
        guard isLive, storageUsable else { return }
        if handoffAdmission != nil {
            deferredReconciliation = true
            if afterForeground { deferredPresentationRefresh = true }
            return
        }
        reconcileSystemRemovals()
        // Only foreground recovery verifies quarantined bytes. Playlist edits do not retry.
        if afterForeground { revalidateQuarantinedNative() }
        syncPending = true
        offlinePreparationPending =
            offlinePreparationPending || library.supportsOfflinePlaylistPreparation
        startSynchronization()
    }

    /// A completed download requests optional availability metadata, never a second owned refresh.
    private func requestOfflinePlaylistPreparation() {
        guard isLive, storageUsable, library.supportsOfflinePlaylistPreparation else { return }
        offlinePreparationPending = true
        startSynchronization()
    }

    private func startSynchronization() {
        guard isLive, storageUsable, allowed, !isLoading, syncTask == nil,
            syncPending || offlinePreparationPending,
            syncPending || worker == nil
        else { return }
        syncTask = Task { [weak self] in
            guard let self else { return }
            defer { self.finishHandoffWorkIfIdle() }
            await self.runReconciliation()
            self.syncTask = nil
            if self.syncPending || self.offlinePreparationPending { self.startSynchronization() }
        }
    }

    #if DEBUG
        /// Snapshot of all currently owned download/reconciliation work and pending follow-up.
        var downloadWorkSettledForTesting: Bool {
            isLive && !isLoading && worker == nil && artworkTask == nil && syncTask == nil
                && inventoryTask == nil && !syncPending && !offlinePreparationPending
        }

        /// Joins only the current work for deterministic lifecycle regression fixtures.
        func waitForCurrentReconciliationForTesting() async {
            let current = syncTask
            await current?.value
        }
    #endif

    private func runReconciliation() async {
        let epoch = generation
        while syncPending || offlinePreparationPending, isLive, allowed, !Task.isCancelled {
            let reconcileOwned = syncPending
            syncPending = false
            if reconcileOwned {
                let snapshots = owners.filter {
                    $0.item.kind == .playlist && expanded.contains($0.id)
                }
                for owner in snapshots {
                    do {
                        let entries = try await FoundationPlaylistSnapshot.load(
                            id: owner.item.id, library: library)
                        let permission = try await library.playlistPermissions(id: owner.item.id)
                        try Task.checkCancellation()
                        guard isLive, epoch == generation,
                            let index = owners.firstIndex(where: { $0.id == owner.id }),
                            owners[index].reconciliationIdentity == owner.reconciliationIdentity
                        else { continue }
                        let previous = owners[index]
                        var item = owner.item
                        // FoundationItem title is immutable; retain neutral catalog metadata.
                        item = FoundationItem(
                            id: item.id, title: permission.name, subtitle: item.subtitle,
                            kind: .playlist, duration: item.duration,
                            primaryImageTag: item.primaryImageTag)
                        owners[index].item = item
                        owners[index].tracks = entries.map(\.item)
                        do { try save() } catch {
                            owners[index] = previous
                            throw error
                        }
                        if previous.tracks != owners[index].tracks {
                            offlineTrackCatalogRevision &+= 1
                        }
                        rememberCollection(item, tracks: entries.map(\.item), complete: true)
                        installCollectionSnapshot(
                            item, tracks: entries.map(\.item), refreshed: true)
                        if activeOwner == owner.id { worker?.cancel() }
                        collectUnusedFiles()
                        scheduleArtwork()
                        refreshStates()
                        schedule()
                    } catch {
                        if Task.isCancelled || !isLive || epoch != generation { return }
                        errorMessage =
                            "A downloaded playlist could not refresh. Its last saved tracks remain available."
                    }
                }
            }
            if offlinePreparationPending {
                // Download completion resumes deferred optional work; do not spin while it owns files.
                guard worker == nil else { return }
                offlinePreparationPending = false
                await prepareOfflinePlaylists(epoch: epoch)
            }
        }
    }

    /// Explicitly reported metadata preparation, sharing reconciliation's lifetime and admission.
    /// At most128 playlists,10,000 track occurrences and256 requests per online boundary.
    /// A completed download remains ready immediately; optional browsing metadata never owns files.
    private func prepareOfflinePlaylists(epoch: UInt) async {
        guard !downloadedSongs.isEmpty else {
            offlinePlaylistPreparationMessage = nil
            return
        }
        guard library.supportsOfflinePlaylistPreparation else {
            offlinePlaylistPreparationMessage =
                "This music source does not support saving playlist availability automatically."
            return
        }
        guard isLive, allowed, !Task.isCancelled, generation == epoch else { return }
        isPreparingOfflinePlaylists = true
        offlinePlaylistPreparationMessage = "Saving playlist availability for offline browsing…"
        defer { isPreparingOfflinePlaylists = false }
        var candidates = 0
        var occurrences = 0
        var requests = 0
        var cursor: Int? = 0
        var seenPlaylists: Set<String> = []
        var expectedPlaylists: Set<String> = []
        var incomplete = false
        var limitReached = false
        do {
            while let offset = cursor {
                try checkPreparation(epoch)
                guard candidates < 128, occurrences < 10_000, requests < 256 else {
                    incomplete = true
                    limitReached = true
                    break
                }
                requests += 1
                let page = try await library.playlists(startIndex: offset)
                try checkPreparation(epoch)
                guard page.items.count <= 50,
                    page.items.allSatisfy({
                        $0.kind == .playlist && !$0.id.isEmpty && $0.id.utf8.count <= 256
                    }),
                    page.nextStartIndex.map({ $0 > offset && !page.items.isEmpty }) ?? true
                else { throw FoundationLibraryError.invalidResponse }
                cursor = page.nextStartIndex
                for playlist in page.items {
                    try checkPreparation(epoch)
                    guard candidates < 128, occurrences < 10_000, requests < 256 else {
                        incomplete = true
                        limitReached = true
                        break
                    }
                    guard seenPlaylists.insert(playlist.id).inserted else {
                        throw FoundationLibraryError.invalidResponse
                    }
                    candidates += 1
                    // Owned playlists were fully reconciled immediately above using their own guard.
                    if owners.contains(where: {
                        $0.item.kind == .playlist && $0.item.id == playlist.id
                            && expanded.contains($0.id)
                    }) {
                        continue
                    }
                    let previous = rememberedCollection(playlist)
                    let key = collectionKey(playlist)
                    let model = collectionModels[key]
                    let modelItems = model?.rawItems
                    let modelLoaded = model?.loaded
                    let modelCursor = model?.nextStartIndex
                    let modelRetained = model?.isRetainedSnapshot
                    if model?.isLoading == true {
                        incomplete = true
                        continue
                    }
                    var tracks: [FoundationItem] = []
                    var trackCursor: Int? = 0
                    var complete = false
                    do {
                        while let trackOffset = trackCursor {
                            try checkPreparation(epoch)
                            guard occurrences < 10_000, requests < 256 else {
                                incomplete = true
                                limitReached = true
                                break
                            }
                            requests += 1
                            let contents = try await library.playlistTracks(
                                playlistID: playlist.id, startIndex: trackOffset)
                            try checkPreparation(epoch)
                            guard contents.items.count <= 100,
                                contents.items.allSatisfy({
                                    $0.kind == .track && !$0.id.isEmpty && $0.id.utf8.count <= 256
                                }),
                                contents.nextStartIndex.map({
                                    $0 > trackOffset && !contents.items.isEmpty
                                }) ?? true
                            else { throw FoundationLibraryError.invalidResponse }
                            let admitted = Array(contents.items.prefix(10_000 - occurrences))
                            occurrences += admitted.count
                            tracks += admitted
                            trackCursor = contents.nextStartIndex
                            guard admitted.count == contents.items.count else {
                                incomplete = true
                                limitReached = true
                                break
                            }
                            complete = trackCursor == nil
                        }
                    } catch {
                        try checkPreparation(epoch)
                        let category = FoundationLibraryError.category(error)
                        guard category == .network || category == .unavailable else {
                            throw category
                        }
                        incomplete = true
                    }
                    try checkPreparation(epoch)
                    // A page opened, replaced or independently loaded while this request waited wins.
                    let currentModel = collectionModels[key]
                    guard rememberedCollection(playlist) == previous,
                        currentModel === model, currentModel?.rawItems == modelItems,
                        currentModel?.loaded == modelLoaded,
                        currentModel?.nextStartIndex == modelCursor,
                        currentModel?.isRetainedSnapshot == modelRetained,
                        currentModel?.isLoading != true
                    else {
                        incomplete = true
                        continue
                    }
                    let hasReady = tracks.contains(where: isReady)
                    if hasReady { expectedPlaylists.insert(playlist.id) }
                    if complete, hasReady || previous != nil {
                        rememberCollection(playlist, tracks: tracks, complete: true)
                        // The unchanged older canonical page must see the fresh complete membership.
                        // Otherwise availability would still prefer its stale rows over the saved record.
                        installCollectionSnapshot(playlist, tracks: tracks, refreshed: true)
                    } else if !complete, previous == nil, hasReady {
                        rememberCollection(playlist, tracks: tracks, complete: false)
                    }
                    if !complete { incomplete = true }
                    offlinePlaylistPreparationMessage =
                        "Saving playlist availability: \(candidates) checked…"
                }
                if incomplete, candidates >= 128 || occurrences >= 10_000 || requests >= 256 {
                    break
                }
            }
            try checkPreparation(epoch)
            // Retention budgets can evict old metadata; never label that coverage complete.
            let retained = Set(downloadedPlaylists.map(\.id))
            incomplete = incomplete || !expectedPlaylists.isSubset(of: retained)
            offlinePlaylistPreparationMessage =
                limitReached
                ? "Offline preparation reached its limit. Some playlists may not appear offline."
                : incomplete
                    ? "Some playlist availability is not saved yet. Refresh online to try again."
                    : "Playlist availability saved for offline browsing."
        } catch {
            guard isLive, allowed, !Task.isCancelled, generation == epoch else { return }
            offlinePlaylistPreparationMessage =
                "Playlist availability could not finish saving. Previously saved playlists remain available."
        }
    }

    private func checkPreparation(_ epoch: UInt) throws {
        try Task.checkCancellation()
        guard isLive, storageUsable, allowed, generation == epoch else {
            throw CancellationError()
        }
    }

    func invalidate() {
        clearOriginalChecks()
        originalDeliveries.removeAll()
        optionsRequest = nil
        cancelHandoffLeaseWait()
        cancelHandoffOperationsWait()
        cancelHandoffWorkWait()
        handoffAdmission = nil
        handoffOriginalLibrary = nil
        deferredAllowsCellular = nil
        deferredReconciliation = false
        deferredPresentationRefresh = false
        for model in collectionModels.values { model.clearRetainedData() }
        collectionModels.removeAll()
        artworkDeferredForPlayback = false
        artworkTask?.cancel()
        isLive = false
        derivedMembershipMemo.removeAll()
        artworkReferences.removeAll()
        generation &+= 1
        worker?.cancel()
        syncTask?.cancel()
        inventoryTask?.cancel()
        monitor?.cancel()
        monitor = nil
    }

    /// Explicit recovery also works when an unreadable manifest cannot supply individual rows.
    func removeAll() async -> Bool {
        guard admitUserMutation(), !resetting else { return false }
        resetting = true
        clearOriginalChecks()
        originalDeliveries.removeAll()
        optionsRequest = nil
        defer { resetting = false }
        let previouslyUsable = storageUsable
        if previouslyUsable {
            // Removal intent must survive a failed/partial cleanup and cold launch.
            // A failed pause publication aborts before any destructive operation.
            paused.formUnion(owners.map(\.id))
            do { try save() } catch {
                worker?.cancel()
                refreshStates()
                reportStorageFailure()
                return false
            }
        }
        storageUsable = false
        generation &+= 1
        let removalEpoch = generation
        var nativeRetirementJoined = false
        syncPending = false
        offlinePreparationPending = false
        inventoryTask?.cancel()
        artworkTask?.cancel()
        worker?.cancel()
        syncTask?.cancel()
        await artworkTask?.value
        await originalCheck?.value
        await worker?.value
        if !retiredOriginals.isEmpty { await joinOriginalDrains() }
        await syncTask?.value
        await inventoryTask?.value
        guard isLive, generation == removalEpoch, !Task.isCancelled else { return false }
        inventoryTask = nil
        isLoading = false
        errorMessage = nil
        if leases.values.contains(where: { $0 > 0 }), previouslyUsable {
            let previousOwners = owners
            let previousPaused = paused
            let previousExpanded = expanded
            let previousReacquiring = reacquiring
            let previousManifest = manifest
            owners = []
            paused = []
            expanded = []
            reacquiring = []
            manifest.excludedTrackIDs = nil
            do { try save() } catch {
                owners = previousOwners
                paused = previousPaused
                expanded = previousExpanded
                reacquiring = previousReacquiring
                manifest = previousManifest
                storageUsable = previouslyUsable
                reportStorageFailure()
                return false
            }
            // Pending-only native authority is invisible to the file collector. It
            // cannot be reported removed merely because another file has a lease.
            if !(manifest.nativePendingSessions?.isEmpty ?? true) {
                collectUnusedFiles()  // Keeps every active lease and unproved allocation.
                await recoverFailedRemoval(previouslyUsable: previouslyUsable)
                return false
            }
            storageUsable = true
            collectUnusedFiles()
            return errorMessage == nil
        }
        do {
            let pending = manifest.nativePendingSessions ?? []
            #if DEBUG
                FoundationNativeDownloadTransport.traceRetirement(
                    "boundary=remove-all-pending count=\(pending.count)")
            #endif
            if !pending.isEmpty {
                // The startup inventory was cancelled above. Its old generation cannot
                // authorize this explicit cleanup; join a fresh scoped retirement first.
                let retired: Set<String>
                if let nativeRetirement {
                    retired = await nativeRetirement(pending, directory)
                } else {
                    retired = await FoundationNativeDownloadTransport.retireInterruptedSessions(
                        pending, directory: directory,
                        mayRetire: { [weak self] in
                            guard let self else { return false }
                            return self.isLive && self.resetting
                                && self.generation == removalEpoch && !Task.isCancelled
                        })
                }
                nativeRetirementJoined = true
                #if DEBUG
                    FoundationNativeDownloadTransport.traceRetirement(
                        "boundary=remove-all-returned count=\(retired.count)")
                #endif
                guard isLive, resetting, generation == removalEpoch, !Task.isCancelled else {
                    return false
                }
                // A returned identifier alone cannot discard an allocation. Require
                // its durable, correctly scoped retirement proof before publication.
                let proved = Set(
                    pending.filter { identifier in
                        guard retired.contains(identifier) else { return false }
                        let store = FoundationNativeAllocationStore(
                            directory: directory, sessionIdentifier: identifier)
                        return (try? store.load().hasProvenRetirement) == true
                    })
                #if DEBUG
                    FoundationNativeDownloadTransport.traceRetirement(
                        "boundary=remove-all-proved count=\(proved.count)")
                #endif
                manifest.nativePendingSessions = (manifest.nativePendingSessions ?? [])
                    .subtracting(proved)
                try save()
                inventoryRetiredNativeSessions.formUnion(proved)
                nativeInventoryRetired(proved)
                guard isLive, resetting, generation == removalEpoch, !Task.isCancelled else {
                    return false
                }
                guard manifest.nativePendingSessions?.isEmpty ?? true else {
                    throw FoundationDownloadError.cleanup
                }
            }
            try removeNativePackages()
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
            try FoundationDownloadStorage.prepare(directory)
            manifest = FoundationDownloadManifest()
            attemptedArtwork = []
            artworkDeferredForPlayback = false
            artworkRevision &+= 1
            readyFileIDs = []
            owners = []
            paused = []
            expanded = []
            reacquiring = []
            pendingDeletion = []
            try save()
            quarantinedNativeTrackIDs = []
            storageUsable = true
            refreshBytes()
            return true
        } catch {
            #if DEBUG
                FoundationNativeDownloadTransport.traceRetirement(
                    "boundary=remove-all-failed "
                        + FoundationNativeDownloadErrorFields.scalars(error))

            #endif
            guard isLive, generation == removalEpoch, !Task.isCancelled else { return false }
            await recoverFailedRemoval(
                previouslyUsable: previouslyUsable,
                nativeRetirementAlreadyJoined: nativeRetirementJoined)
            return false
        }
    }

    private func recoverFailedRemoval(
        previouslyUsable: Bool, nativeRetirementAlreadyJoined: Bool = false
    ) async {
        errorMessage = "Downloaded storage could not be removed. Retry Remove All Downloads."
        refreshBytes()
        guard previouslyUsable, isLive else { return }
        // One existing inventory owner/verification pass. Its generation/live checks
        // and protected save gate availability; unreadable prior storage stays blocked.
        beginInventory(
            recoveringRemovalFailure: true,
            nativeRetirementAlreadyJoined: nativeRetirementAlreadyJoined)
        await inventoryTask?.value
    }

    /// Joins the owner tasks present after fencing, not native callbacks or other resources.
    func waitForHandoffOwnerTasks(_ token: UUID) async -> Bool {
        guard isLive, handoffAdmission == token, handoffWorkWaiter == nil else { return false }
        guard
            originalCheck != nil || worker != nil || artworkTask != nil || syncTask != nil
                || inventoryTask != nil
        else {
            return !Task.isCancelled
        }
        let id = UUID()
        let finished = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || !isLive || handoffAdmission != token {
                    continuation.resume(returning: false)
                    return
                }
                handoffWorkWaiter = (id, continuation)
                #if FOUNDATION_ISOLATED_TEST_HOST
                    isolatedHandoffWorkWaitStarted?()
                #endif
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.handoffWorkWaiter?.0 == id else { return }
                self.cancelHandoffWorkWait()
            }
        }
        return finished && isLive && handoffAdmission == token && !Task.isCancelled
    }

    private func finishHandoffWorkIfIdle() {
        guard originalCheck == nil, worker == nil, artworkTask == nil, syncTask == nil,
            inventoryTask == nil,
            let waiter = handoffWorkWaiter
        else { return }
        handoffWorkWaiter = nil
        waiter.1.resume(returning: true)
    }

    private func cancelHandoffWorkWait() {
        guard let waiter = handoffWorkWaiter else { return }
        handoffWorkWaiter = nil
        waiter.1.resume(returning: false)
    }

    /// Account teardown has already stopped playback; wait for its asynchronous lease releases.
    /// Joins only admitted remote resources and detached artwork reads.
    func waitForHandoffOperations(_ token: UUID) async -> Bool {
        guard isLive, handoffAdmission == token, handoffOperationsWaiter == nil else {
            return false
        }
        let id = UUID()
        let finished = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || !isLive || handoffAdmission != token {
                    continuation.resume(returning: false)
                } else if handoffOperations.isEmpty {
                    continuation.resume(returning: true)
                } else {
                    handoffOperationsWaiter = (id, continuation)
                    #if FOUNDATION_ISOLATED_TEST_HOST
                        isolatedHandoffOperationsWaitStarted?()
                    #endif
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.handoffOperationsWaiter?.0 == id else { return }
                self.cancelHandoffOperationsWait()
            }
        }
        return finished && isLive && handoffAdmission == token && !Task.isCancelled
    }

    private func finishHandoffOperation(_ id: UUID) {
        guard handoffOperations.remove(id) != nil, handoffOperations.isEmpty,
            let waiter = handoffOperationsWaiter
        else { return }
        handoffOperationsWaiter = nil
        waiter.1.resume(returning: true)
    }

    private func cancelHandoffOperationsWait() {
        guard let waiter = handoffOperationsWaiter else { return }
        handoffOperationsWaiter = nil
        waiter.1.resume(returning: false)
    }

    /// This joins only playback leases; it does not establish full owner quiescence.
    func waitForHandoffPlaybackLeases(_ token: UUID) async -> Bool {
        guard isLive, handoffAdmission == token, handoffLeaseWaiterID == nil else { return false }
        let id = UUID()
        let released = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || !isLive || handoffAdmission != token {
                    continuation.resume(returning: false)
                } else if leases.values.allSatisfy({ $0 == 0 }) {
                    continuation.resume(returning: true)
                } else {
                    handoffLeaseWaiterID = id
                    leaseWaiters[id] = continuation
                    leaseWaitStarted?()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.handoffLeaseWaiterID == id else { return }
                self.cancelHandoffLeaseWait()
            }
        }
        return released && isLive && handoffAdmission == token && !Task.isCancelled
    }

    private func cancelHandoffLeaseWait() {
        guard let id = handoffLeaseWaiterID else { return }
        handoffLeaseWaiterID = nil
        leaseWaiters.removeValue(forKey: id)?.resume(returning: false)
    }

    private func waitForPlaybackLeases() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else if leases.values.allSatisfy({ $0 == 0 }) {
                    continuation.resume(returning: true)
                } else {
                    leaseWaiters[id] = continuation
                    leaseWaitStarted?()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.leaseWaiters.removeValue(forKey: id)?.resume(returning: false)
            }
        }
    }

    func clearAccount(
        waitForPlayback: Bool = false, requireOrdinaryFiles: Bool = false,
        nativeRecovery: SignOutNativeRecovery? = nil,
        mayContinue: @MainActor () -> Bool = { true }
    ) async -> Bool {
        if requireOrdinaryFiles {
            guard !accountClearInProgress else { return false }
            accountClearInProgress = true
        }
        defer { if requireOrdinaryFiles { accountClearInProgress = false } }
        invalidate()
        let retirementGeneration = generation
        await artworkTask?.value
        await originalCheck?.value
        await worker?.value
        if !retiredOriginals.isEmpty { await joinOriginalDrains() }
        await syncTask?.value
        await inventoryTask?.value
        inventoryTask = nil
        isLoading = false
        if waitForPlayback {
            pendingClear = false
            let released = await waitForPlaybackLeases()
            if !released, leases.values.contains(where: { $0 > 0 }) {
                pendingClear = !requireOrdinaryFiles
                return false
            }
        }
        guard leases.values.allSatisfy({ $0 == 0 }) else {
            pendingClear = !requireOrdinaryFiles
            return false
        }
        do {
            if requireOrdinaryFiles {
                guard !Task.isCancelled, generation == retirementGeneration,
                    !isLive, mayContinue()
                else { throw FoundationDownloadError.cleanup }
                let known = knownNativeSessions
                let required = known.subtracting(consumedNoFactorySessions)
                let revision = manifestRevision
                guard liveNativeSessions.isEmpty,
                    manifest.artwork?.values.allSatisfy({ $0.file.nativePackage == nil }) ?? true
                else { throw FoundationDownloadError.cleanup }
                if let nativeRecovery,
                    manifest.allocationEntries.contains(where: { $0.value.nativePackage != nil })
                {
                    // Recheck even when a prior attempt already consumed the exact
                    // proof. A replacement marker never inherits cached authority.
                    guard await nativeRecovery.current(), !Task.isCancelled,
                        generation == retirementGeneration, manifestRevision == revision,
                        !isLive, mayContinue()
                    else { throw FoundationDownloadError.cleanup }
                    let missing = manifest.allocationEntries.filter { track, file in
                        guard let package = file.nativePackage else { return false }
                        let liveProof =
                            finalizedNativeSessions.contains(package.sessionIdentifier)
                            && drainedNativeSessions.contains(package.sessionIdentifier)
                        let recovered = hasRecoveredSignOutFinality(
                            store: FoundationNativeAllocationStore(
                                directory: directory, sessionIdentifier: package.sessionIdentifier),
                            track: track, package: package, operation: nativeRecovery.operation)
                        return !liveProof && !recovered
                    }
                    if !missing.isEmpty {
                        guard await nativeRecovery.current(), !Task.isCancelled,
                            generation == retirementGeneration, manifestRevision == revision,
                            !isLive, mayContinue(),
                            let candidates =
                                await FoundationScopedAccountRemoval.coldAllocatedCandidates(
                                    root: directory.deletingLastPathComponent(),
                                    scope: directory.lastPathComponent,
                                    operation: nativeRecovery.operation)
                        else { throw FoundationDownloadError.cleanup }
                        for (track, file) in missing {
                            guard let package = file.nativePackage,
                                let candidate = candidates.first(where: {
                                    $0.identifier == package.sessionIdentifier
                                        && $0.trackID == track
                                        && $0.package.nativeURL == package.nativeURL
                                        && $0.package.bookmark == package.bookmark
                                        && $0.package.namespaceBookmark == package.namespaceBookmark
                                }),
                                known.contains(candidate.identifier),
                                generation == retirementGeneration, manifestRevision == revision,
                                !Task.isCancelled, !isLive, liveNativeSessions.isEmpty,
                                await nativeRecovery.current()
                            else { throw FoundationDownloadError.cleanup }
                            let store = FoundationNativeAllocationStore(
                                directory: directory, sessionIdentifier: candidate.identifier)
                            let alreadyProved = hasRecoveredSignOutFinality(
                                store: store, track: track, package: package,
                                operation: nativeRecovery.operation)
                            if !alreadyProved {
                                guard await nativeRecovery.retireAllocated(store, candidate) else {
                                    throw FoundationDownloadError.cleanup
                                }
                            }
                            guard await nativeRecovery.current(), !Task.isCancelled,
                                generation == retirementGeneration, manifestRevision == revision,
                                !isLive, liveNativeSessions.isEmpty, mayContinue(),
                                hasRecoveredSignOutFinality(
                                    store: store, track: track, package: package,
                                    operation: nativeRecovery.operation)
                            else { throw FoundationDownloadError.cleanup }
                        }
                    }
                }
                var allocated: [String: FoundationScopedAccountRemoval.AuthorizedAllocated] = [:]
                var seenAllocated: Set<String> = []
                var recoveredProofs: [String: ConsumedAllocatedSignOutProof] = [:]
                #if FOUNDATION_ISOLATED_TEST_HOST
                    var allAllocatedAlreadyRetired = true
                #endif
                for (track, file) in manifest.allocationEntries {
                    guard let package = file.nativePackage else { continue }
                    let identifier = package.sessionIdentifier
                    let store = FoundationNativeAllocationStore(
                        directory: directory, sessionIdentifier: identifier)
                    let recovered =
                        nativeRecovery.map {
                            hasRecoveredSignOutFinality(
                                store: store, track: track, package: package,
                                operation: $0.operation)
                        } ?? false
                    guard known.contains(identifier), seenAllocated.insert(identifier).inserted,
                        (finalizedNativeSessions.contains(identifier)
                            && drainedNativeSessions.contains(identifier))
                            || recovered
                    else { throw FoundationDownloadError.cleanup }
                    if consumedNoFactorySessions.contains(identifier) {
                        // Do not pass consumed allocations as authority for any
                        // newly appeared receipt. The remover must prove absence.
                        continue
                    }
                    if recovered, let nativeRecovery,
                        let receipt = try? store.load(), let proof = receipt.coldSignOutProof,
                        receipt.hasProvenRetirement,
                        (try? store.coldFinalityMatches(
                            operation: nativeRecovery.operation, expectedTrackID: track,
                            expectedPackage: package)) == true
                    {
                        recoveredProofs[identifier] = .init(finality: proof, package: package)
                    }
                    #if FOUNDATION_ISOLATED_TEST_HOST
                        allAllocatedAlreadyRetired = allAllocatedAlreadyRetired && recovered
                    #endif
                    allocated[identifier] = .init(
                        trackID: track, package: package,
                        expectedFinalityProof: recoveredProofs[identifier]?.finality)
                }
                for (identifier, proof) in retiredOriginals where required.contains(identifier) {
                    guard drainedNativeSessions.contains(identifier),
                        !seenAllocated.contains(identifier), allocated[identifier] == nil,
                        proof.package.sessionIdentifier == identifier
                    else { throw FoundationDownloadError.cleanup }
                    allocated[identifier] = .init(retiredOriginal: proof)
                }
                #if FOUNDATION_ISOLATED_TEST_HOST
                    let checkpoint = isolatedNoFactoryCheckpoint
                    guard
                        allocated.isEmpty || isolatedAllocatedRetirement != nil
                            || allAllocatedAlreadyRetired
                    else { throw FoundationDownloadError.cleanup }
                    let retireAllocated =
                        isolatedAllocatedRetirement ?? { @Sendable _ in
                            throw FoundationDownloadError.cleanup
                        }
                #else
                    let checkpoint: FoundationScopedAccountRemoval.NoFactoryCheckpoint? = nil
                    let retireAllocated:
                        @Sendable (FoundationNativeAllocationStore) throws -> Void = {
                            try $0.retire()
                        }
                #endif
                let outcome = await FoundationScopedAccountRemoval.removeNoFactoryAsync(
                    root: directory.deletingLastPathComponent(), scope: directory.lastPathComponent,
                    requiredSessions: required, checkpoint: checkpoint,
                    expectedAbsentSessions: consumedNoFactorySessions,
                    authorizedAllocatedSessions: allocated,
                    authorizedTerminalSessions: terminalNativeFinalitySessions.intersection(known),
                    retireAllocated: retireAllocated)
                // The worker reports only exact no-factory tombstones it has actually
                // unlinked. Retain that scoped proof if a later step fails or is cancelled.
                if !isLive {
                    let consumed = outcome.consumedSessions.intersection(known)
                    consumedNoFactorySessions.formUnion(consumed)
                    if let nativeRecovery {
                        for identifier in consumed {
                            removedNativeSessionOperations[identifier] = nativeRecovery.operation
                        }
                    }
                    for identifier in consumed {
                        if let proof = recoveredProofs[identifier] {
                            consumedAllocatedSignOutProofs[identifier] = proof
                        }
                    }
                    nativeInventoryRetired(consumed)
                }
                guard outcome.removed, generation == retirementGeneration, !isLive,
                    manifestRevision == revision, knownNativeSessions == known,
                    liveNativeSessions.isEmpty, !Task.isCancelled, mayContinue()
                else { throw FoundationDownloadError.cleanup }
                if let nativeRecovery {
                    for identifier in known {
                        removedNativeSessionOperations[identifier] = nativeRecovery.operation
                    }
                }
                nativeInventoryRetired(known)
                #if FOUNDATION_ISOLATED_TEST_HOST
                    await isolatedAfterAccountRemoval?()
                #endif
                knownNativeSessions.removeAll()
                retiredOriginals.removeAll()
                originalDrainWrites.removeAll()
                terminalNativeFinalitySessions.removeAll()
                consumedNoFactorySessions.removeAll()
                consumedAllocatedSignOutProofs.removeAll()
            } else {
                try removeNativePackages()
                if FileManager.default.fileExists(atPath: directory.path) {
                    try FileManager.default.removeItem(at: directory)
                }
            }
            owners = []
            reacquiring = []
            readyFileIDs = []
            manifest = FoundationDownloadManifest()
            artworkRevision &+= 1
            storageBytes = 0
            return true
        } catch {
            errorMessage = "Downloaded account data could not be removed. Retry account cleanup."
            return false
        }
    }

    private func hasRecoveredSignOutFinality(
        store: FoundationNativeAllocationStore, track: String,
        package: FoundationNativeDownloadPackage, operation: UUID
    ) -> Bool {
        if consumedNoFactorySessions.contains(package.sessionIdentifier) {
            guard let retained = consumedAllocatedSignOutProofs[package.sessionIdentifier],
                retained.finality.operation == operation, retained.finality.trackID == track,
                retained.finality.scope == directory.lastPathComponent,
                retained.finality.sessionIdentifier == package.sessionIdentifier,
                retained.finality.taskIdentifier > 0,
                retained.package.sessionIdentifier == package.sessionIdentifier,
                retained.package.nativeURL == package.nativeURL,
                retained.package.bookmark == package.bookmark,
                retained.package.namespaceBookmark == package.namespaceBookmark
            else { return false }
            // This authorizes only an absence check, never a replacement receipt.
            // removeNoFactory verifies expectedAbsentSessions in its pinned,
            // no-follow directory before any deletion or manifest mutation.
            return true
        }
        guard (try? store.load().hasProvenRetirement) == true else { return false }
        return
            (try? store.coldFinalityMatches(
                operation: operation, expectedTrackID: track, expectedPackage: package)) == true
    }

    static func clearStoredDownloads(retaining scope: String? = nil, root: URL? = nil) -> Bool {
        // A custom root does not authorize access to system-owned native packages or receipts.
        let allowNativeCleanup = root == nil
        let base = root ?? FoundationDownloadStorage.base
        guard FileManager.default.fileExists(atPath: base.path) else { return true }
        let retained = scope.map {
            FoundationDownloadStorage.directory(scope: $0, root: root).lastPathComponent
        }
        do {
            var success = true
            for url in try FileManager.default.contentsOfDirectory(
                at: base, includingPropertiesForKeys: nil)
            where url.lastPathComponent != retained {
                do {
                    let stored = try FoundationDownloadStorage.load(directory: url)
                    guard stored.nativePendingSessions?.isEmpty ?? true else {
                        throw FoundationDownloadError.cleanup
                    }
                    for file in stored.files.values {
                        if let package = file.nativePackage {
                            guard allowNativeCleanup else { throw FoundationDownloadError.cleanup }
                            try package.removeOwnedPackage(scope: url.lastPathComponent)
                        }
                    }
                    for receiptURL in try FileManager.default.contentsOfDirectory(
                        at: url, includingPropertiesForKeys: nil)
                    where receiptURL.lastPathComponent.hasPrefix("native-receipt-") {
                        guard allowNativeCleanup else { throw FoundationDownloadError.cleanup }
                        try FoundationNativeAllocationStore.existingReceipt(
                            at: receiptURL, directory: url
                        ).retire()
                    }
                    try FileManager.default.removeItem(at: url)
                } catch { success = false }
            }
            return success
        } catch { return false }
    }
}

/// All copies join the same underlying release before the owner reports it complete.
private actor FoundationHandoffRemoteRelease {
    private let resource: FoundationPlaybackResource
    private let finished: @Sendable () async -> Void
    private let joined: (@Sendable () -> Void)?
    private var task: Task<Void, Never>?

    init(
        resource: FoundationPlaybackResource, joined: (@Sendable () -> Void)?,
        finished: @escaping @Sendable () async -> Void
    ) {
        self.resource = resource
        self.joined = joined
        self.finished = finished
    }

    func perform() async {
        if let task {
            joined?()
            await task.value
            return
        }
        let resource = resource
        let finished = finished
        let task = Task {
            await resource.release()
            await finished()
        }
        self.task = task
        await task.value
    }
}

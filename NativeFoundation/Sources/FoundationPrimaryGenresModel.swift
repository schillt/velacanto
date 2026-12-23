import Combine
import Foundation

/// Shared account/library owner for automatic preparation, visible genre demand and retries.
@MainActor
final class FoundationPrimaryGenresModel: ObservableObject {
    @Published private(set) var record: FoundationPrimaryGenreRecord?
    @Published private(set) var readySongIDs: Set<String> = []
    @Published private(set) var isBuilding = false
    @Published private(set) var processedSongs = 0
    @Published private(set) var totalSongs: Int?
    @Published private(set) var errorMessage: String?
    @Published private(set) var publicationRevision = 0
    #if DEBUG
        @Published private(set) var preparationDiagnostic: FoundationPrimaryGenreContentFailure?
    #endif

    private var library: any FoundationLibrary
    private var scope: FoundationPrimaryGenreIndex.Scope?
    private var index = FoundationPrimaryGenreIndex()
    private var job: Task<Void, Never>?
    private var operationID = UUID()
    private var permit = FoundationPageWritePermit()
    private var restoreID = UUID()
    private var restored = false
    private var restoreTask: Task<Void, Never>?
    private let appVersion: String
    private var automaticNetworkAllowed = false
    private var automaticAttempt: (scope: FoundationPrimaryGenreIndex.Scope, version: String)?
    private var activeBuildIsAutomatic = false
    private var demanders: Set<UUID> = []
    private var demandOwnsJob = false
    private var demandEpoch = UUID()
    private let freshnessNow: @MainActor () -> ContinuousClock.Instant
    private var lastCheck: ContinuousClock.Instant?
    private var nextCheckOffset = 0
    private var runtimeDigests: [Int: Data]?
    private var checkFailed = false
    private weak var boundDownloads: FoundationDownloads?
    private var downloadObservation: AnyCancellable?
    private var downloadBindingID = UUID()
    #if DEBUG
        var downloadBindingForTesting: UUID { downloadBindingID }
        var genreDemandCountForTesting: Int { demanders.count }
        var staleDownloadProjectionForTesting: ((UUID) -> Void)?
    #endif

    init(
        library: any FoundationLibrary, appVersion: String? = nil,
        freshnessNow: @escaping @MainActor () -> ContinuousClock.Instant = { .now }
    ) {
        self.freshnessNow = freshnessNow
        self.library = library
        self.appVersion = appVersion ?? Self.applicationVersion
        scope = library.primaryGenreIndexScope
    }

    private static var applicationVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info["CFBundleVersion"] as? String ?? "unknown"
        return "\(version)(\(build))"
    }

    deinit {
        job?.cancel()
        restoreTask?.cancel()
        permit.revoke()
    }

    var isSupported: Bool { scope != nil }
    var buildCompletion: Task<Void, Never>? { job }

    var canRetryPreparation: Bool {
        isSupported && !isBuilding
            && (errorMessage != nil || (record == nil && automaticAttempt != nil))
    }

    func bind(_ library: any FoundationLibrary) {
        let next = library.primaryGenreIndexScope
        if next?.source != scope?.source { bindDownloads(nil) }
        if next != scope {
            cancel()
            let departing = index
            index = FoundationPrimaryGenreIndex()
            scope = next
            record = nil
            runtimeDigests = nil
            checkFailed = false
            errorMessage = nil
            restored = false
            restoreTask?.cancel()
            restoreTask = nil
            automaticAttempt = nil
            lastCheck = nil
            nextCheckOffset = 0
            restoreID = UUID()
            publicationRevision += 1
            Task { await departing.retire() }
        }
        self.library = library
    }

    func configure(_ library: any FoundationLibrary) async {
        bind(library)
        await restoreBoundCache()
    }

    func restoreBoundCache() async {
        if let restoreTask {
            await restoreTask.value
            return
        }
        guard !restored, let scope else { return }
        let library = library
        let owner = restoreID
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let saved = try await library.catalogPageCache?.readPrimaryGenres(
                    key: library.catalogCacheKey("primary-genres-v\(scope.policyVersion)"),
                    scope: scope)
                guard owner == self.restoreID, self.scope == scope, !self.isBuilding else { return }
                if let saved {
                    self.record = saved
                    self.publicationRevision += 1
                }
            } catch {
                guard owner == self.restoreID, self.scope == scope else { return }
                self.errorMessage =
                    "The saved genre index could not be read."
            }
        }
        restoreTask = task
        await task.value
        guard owner == restoreID, self.scope == scope else { return }
        restored = true
        restoreTask = nil
    }

    /// App/connectivity boundaries retain their one preparation attempt per version.
    /// A failed automatic attempt can be retried explicitly or after the next app launch.
    func prepareAutomaticallyIfNeeded(allowsNetwork: Bool) async {
        automaticNetworkAllowed = allowsNetwork
        guard let scope else { return }
        await restoreBoundCache()
        guard allowsNetwork, automaticNetworkAllowed, self.scope == scope, !Task.isCancelled,
            job == nil,
            record?.builtWithAppVersion != appVersion
                || record?.contentMetadataVersion != FoundationPrimaryGenreContentIndex.version
        else { return }
        if let automaticAttempt, automaticAttempt.scope == scope,
            automaticAttempt.version == appVersion
        {
            return
        }
        automaticAttempt = (scope, appVersion)
        start(automatic: true)
    }

    /// Offline policy pauses network work without discarding previously published genres.
    func suspendForOffline() {
        automaticNetworkAllowed = false
        if activeBuildIsAutomatic, job != nil {
            automaticAttempt = nil
            lastCheck = nil
        }
        cancel()
    }

    /// A mounted, foreground genre surface owns demand. Multiple windows share the operation.
    func checkOnDemand(
        scope requestedScope: FoundationPrimaryGenreIndex.Scope?, allowsNetwork: Bool,
        refresh: Bool = false
    ) async {
        guard let scope, requestedScope == scope, allowsNetwork, !Task.isCancelled else { return }
        let beforeRestore = demandEpoch
        await restoreBoundCache()
        guard beforeRestore == demandEpoch, self.scope == scope, !Task.isCancelled else { return }

        if job == nil {
            if !refresh, let lastCheck, lastCheck.duration(to: freshnessNow()) < .seconds(300) {
                return
            }
            let needsPreparation =
                record == nil
                || record?.contentMetadataVersion != FoundationPrimaryGenreContentIndex.version
                || (record?.builtWithAppVersion != nil && record?.builtWithAppVersion != appVersion)
                || (refresh && record?.builtWithAppVersion == nil && errorMessage != nil)
            if needsPreparation {
                // Respect cancellation/failure of the app-version census until explicit retry.
                if automaticAttempt != nil && !refresh { return }
                automaticAttempt = (scope, appVersion)
            }
            start(automatic: true, checking: needsPreparation ? nil : record, onDemand: true)
        }
        guard let job, demandOwnsJob else { return }
        let consumer = UUID()
        demanders.insert(consumer)
        await withTaskCancellationHandler {
            await job.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.releaseDemand(consumer) }
        }
        releaseDemand(consumer)
    }

    private func releaseDemand(_ consumer: UUID) {
        guard demanders.remove(consumer) != nil, demanders.isEmpty, demandOwnsJob else { return }
        lastCheck = nil
        automaticAttempt = nil
        cancel()
    }

    func start() {
        // An explicit census supersedes a one-page freshness check.
        if demandOwnsJob && !isBuilding { cancel() }
        start(automatic: false)
    }

    private func start(
        automatic: Bool, checking previous: FoundationPrimaryGenreRecord? = nil,
        onDemand: Bool = false
    ) {
        guard job == nil, let scope else { return }
        let owner = UUID()
        operationID = owner
        activeBuildIsAutomatic = automatic
        demandOwnsJob = onDemand
        restoreID = UUID()
        restoreTask?.cancel()
        restoreTask = nil
        restored = true
        permit.revoke()
        permit = FoundationPageWritePermit()
        let writePermit = permit
        let library = library
        let index = index
        if previous == nil || checkFailed { errorMessage = nil }
        checkFailed = false
        #if DEBUG
            preparationDiagnostic = nil
        #endif
        processedSongs = 0
        totalSongs = nil
        isBuilding = previous == nil
        lastCheck = freshnessNow()
        job = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.operationID == owner {
                    self.isBuilding = false
                    self.activeBuildIsAutomatic = false
                    self.demandOwnsJob = false
                    self.demanders.removeAll()
                    self.job = nil
                }
            }
            var token: FoundationPrimaryGenreIndex.Generation?
            #if DEBUG
                let diagnostic = FoundationPrimaryGenreCensusDiagnostic()
            #endif
            do {
                var firstPage: FoundationPrimaryGenreMetadataPage?
                if let previous {
                    let offset = self.nextCheckOffset
                    let page: FoundationPrimaryGenreMetadataPage
                    do {
                        let received = try await library.primaryGenreMetadataPage(
                            startIndex: offset)
                        try received.validateCursor(offset)
                        page = received
                    } catch {
                        guard offset > 0,
                            (error as? FoundationLibraryError) == .invalidResponse
                                || (error as? FoundationPrimaryGenreIndex.Failure) == .incomplete
                        else { throw error }
                        // The server may reject a cursor beyond a library that has shrunk.
                        try Task.checkCancellation()
                        guard self.operationID == owner, self.scope == scope else { return }
                        let received = try await library.primaryGenreMetadataPage(startIndex: 0)
                        try received.validateCursor(0)
                        page = received
                    }
                    let expected = (self.runtimeDigests ?? previous.membershipDigests)?[
                        page.startIndex]
                    let changed = try await Self.differs(
                        page, count: previous.snapshot.songCount, digest: expected)
                    try Task.checkCancellation()
                    guard self.operationID == owner, self.scope == scope else { return }
                    if !changed {
                        self.nextCheckOffset = page.nextStartIndex ?? 0
                        return
                    }
                    if page.startIndex == 0 { firstPage = page }
                    self.isBuilding = true
                    self.errorMessage = nil
                }
                let generation = try await index.begin(scope: scope)
                token = generation
                var descriptors: [String: FoundationItem] = [:]
                var ambiguousGenres = Set<String>()
                let content = FoundationPrimaryGenreContentWorker()
                var offset = 0
                var requestedPages = 0
                let maximumPages = FoundationPrimaryGenreIndex.Limits().pages
                while true {
                    try Task.checkCancellation()
                    guard requestedPages < maximumPages else {
                        throw FoundationPrimaryGenreIndex.Failure.resourceLimit
                    }
                    requestedPages += 1
                    let page: FoundationPrimaryGenreMetadataPage
                    if let received = firstPage {
                        page = received
                        firstPage = nil
                    } else {
                        #if DEBUG
                            page = try await FoundationPrimaryGenreCensusDiagnostic.$current
                                .withValue(diagnostic) {
                                    try await library.primaryGenreMetadataPage(startIndex: offset)
                                }
                        #else
                            page = try await library.primaryGenreMetadataPage(startIndex: offset)
                        #endif
                    }
                    try Task.checkCancellation()
                    guard self.operationID == owner, self.scope == scope else { return }
                    try page.validateCursor(offset)
                    let songs = page.songs.map {
                        FoundationPrimaryGenreIndex.Song(id: $0.id, genreIDs: $0.genres.map(\.id))
                    }
                    try await index.append(
                        .init(
                            startIndex: page.startIndex, total: page.total, songs: songs,
                            nextStartIndex: page.nextStartIndex), generation: generation)
                    try await content.appendPage(page, source: scope.source)
                    for song in page.songs {
                        for genre in song.genres {
                            // Provider references can spell one genre ID with edge whitespace.
                            // Normalize only its display label; raw tags and census IDs stay intact.
                            let title = genre.title.trimmingCharacters(in: .whitespacesAndNewlines)
                                .precomposedStringWithCanonicalMapping
                            guard !title.isEmpty else {
                                throw FoundationPrimaryGenreIndex.Failure.unknownMetadata
                            }
                            if let old = descriptors[genre.id] {
                                if old.title == title { continue }
                                // Case alone cannot change membership. Pick a stable observed
                                // spelling without folding punctuation, diacritics or width.
                                if old.title.lowercased() == title.lowercased() {
                                    descriptors[genre.id]?.title = min(old.title, title)
                                } else {
                                    ambiguousGenres.insert(genre.id)
                                }
                                continue
                            }
                            descriptors[genre.id] = FoundationItem(
                                id: genre.id, title: title, subtitle: "", kind: .genre,
                                duration: nil, catalogSource: scope.source)
                        }
                    }
                    guard self.operationID == owner, self.scope == scope else { return }
                    self.processedSongs += page.songs.count
                    self.totalSongs = page.total
                    guard let next = page.nextStartIndex else { break }
                    offset = next
                }
                let snapshot = try await index.finish(generation: generation)
                try Task.checkCancellation()
                guard self.operationID == owner, self.scope == scope else { return }
                // At most one bounded, library-scoped summary after all song IDs validate.
                if !ambiguousGenres.isEmpty {
                    let names: [FoundationItemReference]
                    do {
                        names = try await library.primaryGenreCanonicalNames(
                            ids: ambiguousGenres.sorted(), kind: .genre)
                    } catch {
                        try Task.checkCancellation()
                        throw FoundationPrimaryGenreIndex.Failure.conflictingGenreNames
                    }
                    try Task.checkCancellation()
                    guard self.operationID == owner, self.scope == scope else { return }
                    guard names.count == ambiguousGenres.count,
                        Set(names.map(\.id)) == ambiguousGenres
                    else { throw FoundationPrimaryGenreIndex.Failure.conflictingGenreNames }
                    for name in names {
                        let title = name.title.trimmingCharacters(in: .whitespacesAndNewlines)
                            .precomposedStringWithCanonicalMapping
                        guard name.catalogSource == scope.source, !title.isEmpty,
                            title.utf8.count <= 512,
                            !title.unicodeScalars.contains(
                                where: CharacterSet.controlCharacters.contains)
                        else { throw FoundationPrimaryGenreIndex.Failure.conflictingGenreNames }
                        descriptors[name.id]?.title = title
                    }
                }
                // Resolve only observed ambiguous container Names, once per unique identity.
                // <= floor(songCount/2) per kind, in batches50: <=1000 total at50k songs.
                // The separate original song-page budget remains unchanged.
                var nameBatches = 0
                let maximumNameBatches = 2 * ((snapshot.orderedSongIDs.count / 2 + 49) / 50)
                for kind in [FoundationItem.Kind.album, .artist] {
                    while true {
                        try Task.checkCancellation()
                        guard self.operationID == owner, self.scope == scope else { return }
                        let ids = try await content.conflictBatch(kind: kind)
                        try Task.checkCancellation()
                        guard self.operationID == owner, self.scope == scope else { return }
                        if ids.isEmpty { break }
                        guard nameBatches < maximumNameBatches else {
                            throw FoundationPrimaryGenreIndex.Failure.resourceLimit
                        }
                        nameBatches += 1
                        let names = try await library.primaryGenreCanonicalNames(
                            ids: ids, kind: kind)
                        try Task.checkCancellation()
                        guard self.operationID == owner, self.scope == scope else { return }
                        try await content.resolveConflicts(
                            ids: ids, kind: kind, names: names, source: scope.source)
                    }
                }
                let canonicalDescriptors = descriptors.values.map { item in
                    var canonical = item
                    canonical.primaryGenreCensusID = snapshot.censusID
                    return canonical
                }.sorted { $0.id < $1.id }
                let saved = try await content.finish(
                    snapshot: snapshot, descriptors: canonicalDescriptors,
                    builtWithAppVersion: self.appVersion)
                try Task.checkCancellation()
                guard self.operationID == owner, self.scope == scope else { return }
                // The same-generation worker validated and size-fitted the immutable saved record.
                // The runtime marker remains absent until the existing cache write succeeds.
                let digests = await content.membershipDigests
                try Task.checkCancellation()
                guard self.operationID == owner, self.scope == scope else { return }
                self.runtimeDigests = digests
                let result = saved.replacingBuiltWithAppVersion(nil)
                self.nextCheckOffset = 0
                self.lastCheck = self.freshnessNow()
                self.record = result
                self.publicationRevision += 1
                if let cache = library.catalogPageCache {
                    do {
                        try await cache.writePrimaryGenres(
                            saved,
                            key: library.catalogCacheKey("primary-genres-v\(scope.policyVersion)"),
                            permit: writePermit)
                        guard self.operationID == owner, self.scope == scope else { return }
                        self.record = saved
                    } catch {
                        guard self.operationID == owner, self.scope == scope else { return }
                        self.errorMessage =
                            "Primary genres are ready, but this index could not be saved."
                    }
                }
            } catch {
                if let token { await index.cancel(generation: token) }
                guard self.operationID == owner, self.scope == scope else { return }
                if !Task.isCancelled {
                    #if DEBUG
                        self.preparationDiagnostic =
                            (error as? FoundationPrimaryGenreContentFailure) ?? diagnostic.report()
                    #endif
                    self.checkFailed = previous != nil
                    self.errorMessage = Self.message(for: error, hasPrevious: self.record != nil)
                }
            }
        }
    }

    /// An unchanged sample is evidence only for that page. Future demands advance through
    /// the server's pages; all pages report the scoped total. No time-based census or polling.
    @concurrent nonisolated private static func differs(
        _ page: FoundationPrimaryGenreMetadataPage, count: Int, digest: Data?
    ) async throws -> Bool {
        guard page.total == count, let digest else { return true }
        return try FoundationPrimaryGenreMetadataPage.membershipDigest(page.songs) != digest
    }

    func cancel() {
        #if DEBUG
            preparationDiagnostic = nil
        #endif
        operationID = UUID()
        demandEpoch = UUID()
        permit.revoke()
        job?.cancel()
        job = nil
        isBuilding = false
        activeBuildIsAutomatic = false
        demandOwnsJob = false
        demanders.removeAll()
    }

    @discardableResult
    func retire() -> Task<Void, Never> {
        bindDownloads(nil)
        cancel()
        record = nil
        runtimeDigests = nil
        readySongIDs = []
        scope = nil
        restoreID = UUID()
        restoreTask?.cancel()
        restoreTask = nil
        restored = false
        automaticNetworkAllowed = false
        automaticAttempt = nil
        let departing = index
        return Task { await departing.retire() }
    }

    /// Retire synchronously and expose the already-cancelled operations for isolated teardown.
    func retireAndDrain() -> Task<Void, Never> {
        let pendingJob = job
        let pendingRestore = restoreTask
        let retirement = retire()
        return Task {
            await pendingJob?.value
            await pendingRestore?.value
            await retirement.value
        }
    }

    func page(query: String = "", startIndex: Int = 0, limit: Int = 50, localOnly: Bool)
        -> FoundationPage
    {
        guard let record else { return .init(items: [], nextStartIndex: nil) }
        let eligible: Set<String>? =
            localOnly
            ? Set(readySongIDs.flatMap { record.snapshot.primaryBySongID[$0] ?? [] }) : nil
        return record.page(
            query: query, startIndex: startIndex, limit: limit, eligibleIDs: eligible)
    }

    /// Library and Search grow a single prefix beyond the 200-item request limit.
    /// Derive the rows, empty state and footer from one filtered, sorted result.
    func visiblePrefix(query: String, count: Int, localOnly: Bool) -> FoundationPage {
        let matches = items(query: query, localOnly: localOnly)
        let end = min(matches.count, max(0, count))
        return .init(
            items: Array(matches.prefix(end)), nextStartIndex: end < matches.count ? end : nil)
    }

    func items(query: String = "", localOnly: Bool) -> [FoundationItem] {
        guard let record else { return [] }
        let eligible: Set<String>? =
            localOnly
            ? Set(readySongIDs.flatMap { record.snapshot.primaryBySongID[$0] ?? [] }) : nil
        return record.matchingItems(query: query, eligibleIDs: eligible)
    }

    /// Observe only catalog metadata and verified ready membership, never transfer progress.
    func bindDownloads(_ downloads: FoundationDownloads?) {
        if let downloads, boundDownloads === downloads { return }
        downloadObservation = nil
        downloadBindingID = UUID()
        boundDownloads = downloads
        guard let downloads else {
            if !readySongIDs.isEmpty { readySongIDs = [] }
            return
        }
        let binding = downloadBindingID
        downloadObservation = Publishers.Merge(
            downloads.$catalogRevision, downloads.$verifiedReadyRevision
        ).sink { [weak self, weak downloads] _ in
            // Published revisions emit before their synchronous readiness transaction finishes.
            Task { @MainActor [weak self, weak downloads] in
                guard let self else { return }
                guard let downloads, self.downloadBindingID == binding,
                    self.boundDownloads === downloads
                else {
                    #if DEBUG
                        self.staleDownloadProjectionForTesting?(binding)
                    #endif
                    return
                }
                self.updateDownloads(downloads.downloadedSongs)
            }
        }
    }

    func updateDownloads(_ songs: [FoundationItem]) {
        let valid = songs.filter { $0.catalogSource == nil || $0.catalogSource == scope?.source }
        let next = Set(valid.map(\.id))
        if next != readySongIDs { readySongIDs = next }
    }

    var offlineErrorMessage: String? {
        let unresolved = readySongIDs.contains { record?.snapshot.primaryBySongID[$0] == nil }
        return unresolved
            ? "Some downloaded songs are missing from Genres. Open Genres when you’re online."
            : nil
    }

    /// Only this account and selected library can project the completed census.
    func completedRecord(libraryScope: FoundationPrimaryGenreIndex.Scope?)
        -> FoundationPrimaryGenreRecord?
    {
        guard let scope, libraryScope == scope, let record, record.snapshot.scope == scope else {
            return nil
        }
        return record
    }

    /// A saved pin stores history, not census authority. Resolve its native ID afresh on every open.
    func resolvePinnedGenre(
        _ saved: FoundationItem, libraryScope: FoundationPrimaryGenreIndex.Scope?
    ) -> FoundationItem? {
        guard saved.kind == .genre, let record = completedRecord(libraryScope: libraryScope),
            saved.catalogSource == nil || saved.catalogSource == record.snapshot.scope.source,
            record.snapshot.eligibleGenreIDs.contains(saved.id)
        else { return nil }
        return record.descriptors.first { $0.id == saved.id }
    }

    func canonicalRecord(
        for genre: FoundationItem, libraryScope: FoundationPrimaryGenreIndex.Scope?
    ) -> FoundationPrimaryGenreRecord? {
        guard genre.kind == .genre, let record = completedRecord(libraryScope: libraryScope),
            genre.catalogSource == record.snapshot.scope.source,
            genre.primaryGenreCensusID == record.snapshot.censusID,
            record.snapshot.eligibleGenreIDs.contains(genre.id),
            record.descriptors.contains(genre)
        else { return nil }
        return record
    }

    /// Genre content observes the primary owner rather than subscribing to transfer progress.
    func readySongs(
        for genre: FoundationItem, libraryScope: FoundationPrimaryGenreIndex.Scope?
    ) -> [FoundationItem] {
        guard let record = canonicalRecord(for: genre, libraryScope: libraryScope),
            let downloads = boundDownloads
        else { return [] }
        return record.readySongs(
            membershipIDs: record.songIDs(for: genre.id), from: downloads.downloadedSongs)
    }

    func primaryGenreTitles(for item: FoundationItem) -> [String]? {
        guard item.catalogSource == nil || item.catalogSource == scope?.source,
            let record, let ids = record.snapshot.primaryBySongID[item.id]
        else { return nil }
        let titles = Dictionary(uniqueKeysWithValues: record.descriptors.map { ($0.id, $0.title) })
        return ids.compactMap { titles[$0] }
    }

    private static func message(for error: Error, hasPrevious: Bool) -> String {
        let retained =
            hasPrevious
            ? " The previous complete index is still in use." : " No partial index was saved."
        #if DEBUG
            if error is FoundationPrimaryGenreContentFailure {
                return "Some song tags were unavailable." + retained
            }
        #endif
        switch error as? FoundationPrimaryGenreIndex.Failure {
        case .resourceLimit:
            return "This library exceeds the primary genre indexing limits." + retained
        case .unknownMetadata:
            return "Some song tags were unavailable." + retained
        case .conflictingGenreNames:
            return "The library returned conflicting names for the same genre." + retained
        case .duplicateSong:
            return "The library returned the same song more than once." + retained
        case .songCountChanged:
            return "The song count changed while genres were being prepared." + retained
        case .invalidPage, .incomplete:
            return "The library returned an incomplete page of songs." + retained
        default:
            return "Primary genres could not be updated." + retained
        }
    }
}

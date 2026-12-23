import Combine
import SwiftUI

/// Only Songs/See All Songs adopt this owner. Native Jellyfin indexes stay mounted
/// with their query/alphabet state, but their loader is inactive behind All/Local.
struct FoundationComposedSongsView<NativeIndex: View>: View {
    @Environment(\.foundationLocalLibrary) private var localLibrary
    @EnvironmentObject private var actions: FoundationLibraryActions
    @EnvironmentObject private var downloads: FoundationDownloads
    @EnvironmentObject private var connectivity: FoundationConnectivity
    let query: FoundationCatalogQuery
    let nativeSongs: FoundationBrowseModel?
    let library: any FoundationLibrary
    let player: FoundationPlayer
    let isActive: Bool
    let openLocalLibrary: () -> Void
    let isCurrent: @MainActor (FoundationComposedCatalogModel.Context) -> Bool
    let searchCoverageMessage: String?
    let returnToSearch: (() -> Void)?
    @ViewBuilder let nativeIndex: (Bool, Bool) -> NativeIndex
    @State private var model: FoundationComposedCatalogModel?
    @State private var ownerID = UUID()
    @State private var failed = false
    @State private var pendingSearchSeed: FoundationCatalogSearchSeed?
    // User choice belongs to this mounted query owner; folder/route updates do not reseed it.
    @State private var sourceFilter: FoundationComposedCatalogModel.Filter

    init(
        query: FoundationCatalogQuery, library: any FoundationLibrary, player: FoundationPlayer,
        isActive: Bool, initialFilter: FoundationComposedCatalogModel.Filter,
        nativeSongs: FoundationBrowseModel? = nil,
        openLocalLibrary: @escaping () -> Void,
        isCurrent: @escaping @MainActor (FoundationComposedCatalogModel.Context) -> Bool,
        initialSearchSeed: FoundationCatalogSearchSeed? = nil,
        searchCoverageMessage: String? = nil, returnToSearch: (() -> Void)? = nil,
        @ViewBuilder nativeIndex: @escaping (Bool, Bool) -> NativeIndex
    ) {
        self.query = query
        self.nativeSongs = nativeSongs
        self.library = library
        self.player = player
        self.isActive = isActive
        self.openLocalLibrary = openLocalLibrary
        self.isCurrent = isCurrent
        self.searchCoverageMessage = searchCoverageMessage
        self.returnToSearch = returnToSearch
        _pendingSearchSeed = State(initialValue: initialSearchSeed)
        self.nativeIndex = nativeIndex
        _sourceFilter = State(initialValue: initialFilter)
    }

    private struct Activation: Equatable {
        let query: FoundationCatalogQuery
        let account: String?
        let scope: String
        let localOnly: Bool
        let localOwner: ObjectIdentifier?
    }

    var body: some View {
        let key = Activation(
            query: query, account: (library as? FoundationJellyfinLibrary)?.catalogAccountIdentity,
            scope: library.catalogScopeID, localOnly: connectivity.localOnly,
            localOwner: localLibrary.map(ObjectIdentifier.init))
        Group {
            if let model {
                FoundationComposedCatalogView(
                    model: model, library: library, player: player, isActive: isActive,
                    openLocalLibrary: openLocalLibrary, selectionChanged: { sourceFilter = $0 },
                    searchCoverageMessage: searchCoverageMessage, returnToSearch: returnToSearch,
                    nativeIndex: nativeIndex)
            } else if localLibrary == nil || !(library is FoundationJellyfinLibrary) {
                // Unsupported adapter/fixture environments retain their functioning index.
                nativeIndex(isActive, true)
            } else if failed {
                ContentUnavailableView("Songs Unavailable", systemImage: "music.note")
            } else {
                ProgressView("Opening songs…")
            }
        }
        .task(id: key) {
            guard !Task.isCancelled else { return }
            model?.invalidate()
            model = nil
            failed = false
            guard let localLibrary, let jellyfin = library as? FoundationJellyfinLibrary else {
                return
            }
            let capturedLocalOnly = key.localOnly
            let actions = actions
            let connectivity = connectivity
            let downloads = downloads
            let currentQuery = query
            let seed = pendingSearchSeed
            pendingSearchSeed = nil
            do {
                let next = try FoundationComposedCatalogModel(
                    ownerID: ownerID, query: query,
                    jellyfin: jellyfin, localLibrary: localLibrary,
                    actions: actions, initialSearchSeed: seed, nativeSongs: nativeSongs,
                    allowsNetwork: { !connectivity.localOnly },
                    offlineJellyfinItems: {
                        switch currentQuery {
                        case .songs: downloads.downloadedSongs
                        case .search(let text, let kind):
                            downloads.localSearchItems(query: text, kind: kind)
                        }
                    },
                    offlineReadyTracks: { downloads.downloadedSongs },
                    offlineSearch: { text, kind, limit in
                        await MainActor.run {
                            downloads.localSearch(
                                query: text, kind: kind, startIndex: 0, limit: limit)
                        }
                    },
                    isCurrent: { context in
                        guard let account = context.account, actions.acceptsCatalogAccount(account)
                        else { return false }
                        return connectivity.localOnly == capturedLocalOnly && isCurrent(context)
                    })
                // A choice is seeded once per query/account owner, never by folder refresh.
                next.setFilter(sourceFilter, activate: false)
                guard !Task.isCancelled else {
                    next.invalidate()
                    return
                }
                model = next
            } catch {
                failed = true
            }
        }
        .onDisappear { model?.invalidate() }
    }
}

/// One source picker and one visible scroll surface. Jellyfin-only delegates the
/// complete native index; All/Local use bounded source sections and native rows.
struct FoundationComposedCatalogView<NativeIndex: View>: View {
    let model: FoundationComposedCatalogModel
    let library: any FoundationLibrary
    let player: FoundationPlayer
    let isActive: Bool
    let openLocalLibrary: () -> Void
    let selectionChanged: (FoundationComposedCatalogModel.Filter) -> Void
    var searchCoverageMessage: String? = nil
    var returnToSearch: (() -> Void)? = nil
    @ViewBuilder let nativeIndex: (Bool, Bool) -> NativeIndex
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var actions: FoundationLibraryActions
    @EnvironmentObject private var downloads: FoundationDownloads
    @EnvironmentObject private var connectivity: FoundationConnectivity
    @State private var lifetime = FoundationComposedCatalogLifetime()
    @State private var openedItem: FoundationItem?
    @State private var collectionOwner = UUID()
    @State private var jellyfinPageDemand = FoundationCatalogPageDemand()
    @State private var localPageDemand = FoundationCatalogPageDemand()
    @State private var processedDownloadRevision: DownloadRevision?

    private struct Activation: Equatable {
        let owner: ObjectIdentifier
        let context: FoundationComposedCatalogModel.Context
        let isActive: Bool
    }

    private struct DownloadRevision: Equatable {
        let model: ObjectIdentifier
        let downloads: ObjectIdentifier
        let actions: ObjectIdentifier
        let ready: UInt
        let catalog: UInt
        let trackVisibility: Int
    }

    private var composedIsActive: Bool { isActive && model.filter != .jellyfin }

    private var sourcePicker: some View {
        Picker(
            "Sources",
            selection: Binding(
                get: { model.filter },
                set: {
                    model.setFilter($0, activate: isActive && $0 != .jellyfin)
                    selectionChanged($0)
                })
        ) {
            ForEach(FoundationComposedCatalogModel.Filter.allCases, id: \.self) { filter in
                Text(filter.rawValue).tag(filter)
            }
        }
        .accessibilityLabel("Catalog sources")
    }

    @ViewBuilder private var sourceControl: some View {
        #if os(macOS)
            // The pushed Mac search destination can reenter segmented control
            // measurement during layout. Keep the same selection binding and tags.
            if case .search = model.context.query {
                sourcePicker.pickerStyle(.radioGroup).horizontalRadioGroupLayout()
            } else {
                sourcePicker.pickerStyle(.segmented)
            }
        #else
            sourcePicker.pickerStyle(.segmented)
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            sourceControl.padding(.horizontal).padding(.vertical, 8)
            ZStack {
                nativeIndex(isActive && model.filter == .jellyfin, model.filter == .jellyfin)
                if model.filter != .jellyfin { composedList }
            }
        }
        .task(
            id: Activation(
                owner: ObjectIdentifier(model), context: model.context,
                isActive: composedIsActive)
        ) {
            guard !Task.isCancelled else { return }
            lifetime.update(model, isActive: composedIsActive)
        }
        .onChange(of: model.localPresentationRevision, initial: true) { _, _ in
            model.synchronizeLocalRevision()
        }
        .onReceive(
            Publishers.Merge3(
                downloads.$verifiedReadyRevision.map { _ in () },
                downloads.$offlineTrackCatalogRevision.map { _ in () },
                actions.$trackVisibilityRevision.map { _ in () }
            )
        ) { _ in
            // @Published emits before its transaction finishes. Coalesce same-turn
            // readiness/owner changes and read only the current scoped owners.
            Task { @MainActor in
                let revision = DownloadRevision(
                    model: ObjectIdentifier(model), downloads: ObjectIdentifier(downloads),
                    actions: ObjectIdentifier(actions),
                    ready: downloads.verifiedReadyRevision,
                    catalog: downloads.offlineTrackCatalogRevision,
                    trackVisibility: actions.trackVisibilityRevision)
                guard processedDownloadRevision != revision else { return }
                processedDownloadRevision = revision
                model.refreshOfflineJellyfin()
            }
        }
        .onDisappear {
            lifetime.end()
            actions.cancelQueueAdditionOwned(by: collectionOwner)
        }
        .onChange(of: model.filter) { _, _ in
            openedItem = nil
            actions.cancelQueueAdditionOwned(by: collectionOwner)
        }
        .foundationCollectionDestination(
            item: $openedItem, library: library, player: player,
            isActive: composedIsActive
        )
        .environment(\.foundationCollectionOperationOwner, collectionOwner)
        .foundationCollectionOutcomePresentation(owner: collectionOwner)
        .alert(
            "Details Unavailable",
            isPresented: Binding(
                get: { model.detailUnavailable },
                set: { if !$0 { model.dismissDetailFailure() } })
        ) {
            Button("OK") { model.dismissDetailFailure() }
        } message: {
            Text("Couldn’t open these details. You can still browse other results.")
        }
        .sheet(item: Binding(get: { model.detail }, set: { if $0 == nil { model.closeDetail() } }))
        {
            FoundationComposedCatalogDetail(detail: $0, close: model.closeDetail)
        }
    }

    private var composedList: some View {
        List {
            if model.filter != .local,
                let searchCoverageMessage = FoundationSearchResolver.continuationCoverageMessage(
                    searchCoverageMessage, hasFallback: model.hasSearchFallback)
            {
                Section {
                    Text(searchCoverageMessage).font(.caption).foregroundStyle(.secondary)
                    if let returnToSearch { Button("Return to Search", action: returnToSearch) }
                }
            } else if model.filter != .local, model.searchRelatedCoverageIncomplete {
                Section {
                    Text(
                        "Some close or related matches may be missing. Return to Search and narrow or adjust the query to reload them."
                    ).font(.caption).foregroundStyle(.secondary)
                    if let returnToSearch { Button("Return to Search", action: returnToSearch) }
                }
            }
            if model.filter != .jellyfin {
                Section("Local Files") {
                    if model.localIsUpdating { ProgressView("Updating local library…") }
                    if model.localNeedsRecovery {
                        Text("Saved folder access is unavailable.").foregroundStyle(.secondary)
                    } else if !model.hasSelectedLocalFolder {
                        Text("No folder selected.").foregroundStyle(.secondary)
                    }
                    Button(
                        model.hasSelectedLocalFolder ? "Manage Local Library" : "Choose Folder",
                        systemImage: "folder"
                    ) {
                        model.closeDetail()
                        model.dismissDetailFailure()
                        openLocalLibrary()
                    }
                    .accessibilityIdentifier("composed-manage-local-library")
                }
            }
            if model.filter != .local, !model.hasJellyfinSource {
                Section("Jellyfin") {
                    Text("Sign in to browse Jellyfin music.").foregroundStyle(.secondary)
                }
            }
            ForEach(model.sections) { section in
                Section(section.title) {
                    if section.id.kind == .jellyfin {
                        ForEach(visibleJellyfinItems, id: \.id) { item in
                            if let key = try? item.catalogKey(),
                                let intent = model.jellyfinIntent(for: key)
                            {
                                remoteRow(item, intent: intent)
                            }
                        }
                    } else {
                        ForEach(section.rows) { row in localRow(row) }
                    }
                    sourceStatus(section)
                    if section.failed {
                        Button("Retry \(section.title)") { model.retry(section.id.kind) }
                    } else if section.hasMore {
                        FoundationPaginationFooter(
                            demand: pageDemand(for: section.id.kind),
                            isLoading: section.state == .loading,
                            isEnabled: composedIsActive && scenePhase == .active
                                && (section.id.kind == .local || !connectivity.localOnly),
                            hasError: section.failed, showsScrollHint: section.rows.isEmpty
                        ) {
                            guard
                                let current = model.sections.first(where: { $0.id == section.id }),
                                current.hasMore, !current.failed, current.state != .loading
                            else { return }
                            await model.loadNext(section.id.kind)?.value
                        }
                        .id(section.id)
                        .id(model.context.ownerID)
                    }
                }
            }
        }
        .onScrollPhaseChange { _, phase in
            guard phase == .interacting else { return }
            for section in model.sections where section.hasMore {
                pageDemand(for: section.id.kind).requestPageOnScroll(
                    to: phase,
                    active: composedIsActive && scenePhase == .active,
                    allowsNetwork: section.id.kind == .local || !connectivity.localOnly,
                    isLoading: section.state == .loading, hasError: section.failed)
            }
        }
        .foundationBottomChromeListClearance()
        .accessibilityIdentifier("composed-catalog-list")
        .foundationCatalogHeader(title)
        .refreshable { await model.refresh() }
    }

    private func pageDemand(for kind: FoundationCatalogSource.Kind)
        -> Binding<FoundationCatalogPageDemand>
    {
        kind == .local ? $localPageDemand : $jellyfinPageDemand
    }

    private var visibleJellyfinItems: [FoundationItem] {
        actions.visibleTracks(
            model.jellyfinItems,
            isAvailable: {
                !connectivity.localOnly || downloads.isReady($0)
            })
    }

    private func remoteRow(
        _ item: FoundationItem, intent: FoundationComposedCatalogModel.JellyfinIntent
    ) -> some View {
        let model = model
        let actions = actions
        let canPerform: @MainActor @Sendable (FoundationCatalogCapabilities) -> Bool = {
            capability in
            model.canPerform(intent, requiring: capability)
                && actions.acceptsCatalogAccount(intent.key.source.identity)
        }
        return FoundationLibraryItemRow(
            item: item, library: library, isActive: isActive,
            open: { if canPerform(.catalogPresence) { openedItem = item } },
            play: {
                model.withCurrentJellyfinItem(intent, requiring: .playback) { selected in
                    guard canPerform(.playback) else { return }
                    let items = visibleJellyfinItems
                    guard let index = items.firstIndex(where: { $0.id == selected.id }),
                        let selection = FoundationTrackQueueSelection(
                            in: items, selecting: index,
                            isAvailable: { !connectivity.localOnly || downloads.isReady($0) })
                    else { return }
                    player.setQueue(selection.items, selectedIndex: selection.index)
                }
            }, player: player, showsTrackArtwork: true,
            navigate: { if canPerform(.catalogPresence) { openedItem = $0 } },
            subtitleOverride: {
                guard case .search(let text, _) = model.context.query else { return nil }
                return FoundationSearchResolver.explainedSubtitle(nil, item: item, query: text)
            }(),
            canPerform: canPerform
        )
        .foundationLibraryListRow()
    }

    private func localRow(_ row: FoundationComposedCatalogModel.Row) -> some View {
        Button {
            model.open(row.id)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "music.note").accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.title).foregroundStyle(.primary).lineLimit(2)
                    if !row.subtitle.isEmpty {
                        Text(row.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Text("Read-only local file").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption).accessibilityHidden(true)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityElement(children: .combine)
        .foundationLibraryListRow()
    }

    private var title: String {
        switch model.context.query {
        case .songs, .search(_, .track): "Songs"
        case .search: "Search Results"
        }
    }

    @ViewBuilder private func sourceStatus(_ section: FoundationComposedCatalogModel.SourceSection)
        -> some View
    {
        if section.limitReached {
            Text(
                "Showing the first \(FoundationCatalogComposition.itemLimit) items from this source. Narrow your search to find more."
            )
            .font(.caption).foregroundStyle(.secondary)
        }
        switch section.state {
        case .loading: ProgressView("Loading \(section.title)…")
        case .empty:
            Text(
                section.hasMore
                    ? "No matches in the items checked. Scroll to continue browsing."
                    : "No matching items."
            )
            .foregroundStyle(.secondary)
        case .partial:
            Text("Some results may be missing or out of date.").foregroundStyle(.secondary)
        case .unavailable:
            Text("Source unavailable. Saved metadata may be out of date.").foregroundStyle(
                .secondary)
        case .failed:
            Text("This source could not be loaded. Other results remain available.")
                .foregroundStyle(.secondary)
        case .idle, .ready: EmptyView()
        }
    }
}

private struct FoundationComposedCatalogDetail: View {
    let detail: FoundationComposedCatalogModel.Detail
    let close: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(detail.title).font(.headline)
                    if !detail.subtitle.isEmpty {
                        Text(detail.subtitle).foregroundStyle(.secondary)
                    }
                }
                Section("Source") {
                    Text(detail.source)
                    Text(detail.availability).foregroundStyle(.secondary)
                }
                if let bytes = detail.byteCount {
                    Section("At Last Index Refresh") {
                        LabeledContent("File Size") {
                            Text(bytes, format: .byteCount(style: .file))
                        }
                        if let modified = detail.modified {
                            LabeledContent("File Modified") {
                                Text(
                                    modified, format: .dateTime.year().month().day().hour().minute()
                                )
                            }
                        }
                    }
                }
            }
            .navigationTitle("Details")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) }
            }
        }
        #if os(macOS)
            .frame(minWidth: 400, idealWidth: 480, minHeight: 320)
        #endif
    }
}

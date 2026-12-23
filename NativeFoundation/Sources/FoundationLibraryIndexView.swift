import Combine
import SwiftUI

#if os(macOS)
    import AppKit
#endif

/// Library indexes share native rows; collection details keep their own canonical presentation.
struct FoundationLibraryIndexView: View {
    let kind: FoundationItem.Kind
    @ObservedObject var model: FoundationBrowseModel
    let library: any FoundationLibrary
    let player: FoundationPlayer
    let isActive: Bool
    var refreshToken = 0
    var showsContent = true
    /// Downloads uses the same presentation with a strictly local data source, even online.
    var downloadedOnly = false
    @EnvironmentObject private var primaryGenres: FoundationPrimaryGenresModel
    @EnvironmentObject private var downloads: FoundationDownloads
    @EnvironmentObject private var connectivity: FoundationConnectivity
    @EnvironmentObject private var actions: FoundationLibraryActions
    @Environment(\.foundationAddToPlaylist) private var addToPlaylist
    @Environment(\.foundationManagePlaylist) private var managePlaylist
    @Environment(\.foundationRequestDownloadRemoval) private var requestRemoval
    @Environment(\.foundationReduceMotion) private var reduceMotion
    @Environment(\.foundationReduceTransparency) private var reduceTransparency
    @Environment(\.foundationShowsDownloadBadges) private var showsBadges
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(macOS)
        @Environment(\.layoutDirection) private var layoutDirection
    #endif
    #if DEBUG
        @Environment(\.foundationTraceOrigin) private var traceOrigin
    #endif
    @State private var selectedLetter: String?
    @State private var anchorRowID: String?
    @State private var anchorRevision = 0
    @State private var awaitingLetterAnchor = false
    @State private var demandRevision = 0
    @State private var consumedDemandRevision = 0
    @State private var usesNativeAlphabet = false
    @StateObject private var searchModel = FoundationBrowseModel()
    @StateObject private var letterModel = FoundationBrowseModel()
    @State private var query = ""
    @State private var isVisible = false
    @State private var collectionOperationOwner = UUID()
    @State private var revision = 0
    @State private var openedItem: FoundationItem?
    #if os(iOS)
        @State private var alphabetPosition = FoundationAlphabetScrollPosition()
    #elseif os(macOS)
        @State private var macPosition = FoundationMacIndexScrollPosition()
        @State private var browsingDemand = FoundationCatalogPageDemand()
    #endif
    @ScaledMetric(relativeTo: .body) private var rowHeight = 72.0

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var displayed: FoundationBrowseModel {
        if !term.isEmpty { return searchModel }
        return selectedLetter == nil ? model : letterModel
    }
    private var indexActionContext: FoundationLibraryIndexSelection.Context? {
        FoundationLibraryIndexSelection.context(
            model: displayed, actions: actions, catalogScope: library.metadataScopeID,
            query: term, letter: selectedLetter)
    }
    private var alphabetAvailable: Bool { kind == .track && term.isEmpty }
    private var wantsNativeAlphabet: Bool { alphabetAvailable }
    private var alphabetTitles: [String] {
        FoundationAlphabetAnchors.titles
    }
    private var isCoverGrid: Bool { kind == .album || kind == .playlist }

    private var title: String {
        switch kind {
        case .album: "Albums"
        case .artist: "Artists"
        case .track: "Songs"
        case .playlist: "Playlists"
        case .genre: "Genres"
        }
    }

    private var usesLocalCatalog: Bool { downloadedOnly || connectivity.localOnly }

    private var localItems: [FoundationItem] {
        let candidates: [FoundationItem]
        switch kind {
        case .album: candidates = downloads.downloadedAlbums
        case .artist: candidates = downloads.downloadedArtists
        case .track: candidates = downloads.downloadedSongs
        case .playlist: candidates = downloads.downloadedPlaylists
        case .genre:
            return primaryGenres.items(localOnly: true)
        }
        return downloads.itemsWithDownloadedMusic(in: candidates)
    }

    @ViewBuilder var body: some View {
        if showsContent {
            #if os(macOS)
                if kind == .playlist {
                    // Keep the toolbar search owner outside viewport-driven grid layout.
                    indexBody.searchable(
                        text: $query, placement: .toolbar, prompt: "Search playlists")
                } else {
                    indexBody
                }
            #else
                indexBody
            #endif
        }
    }

    private var indexBody: some View {
        // The task key and its closure must describe the same rendered activation.
        // Reading live @State after onAppear could start work under a superseded key.
        let active = isActive && isVisible
        let allowsNetwork = !usesLocalCatalog
        let requestRevision = revision
        return GeometryReader { geometry in
            FoundationCollectionTransitionReader { transition in
                #if os(iOS)
                    if usesNativeAlphabet {
                        alphabetList(
                            transition: transition, viewport: geometry.size,
                            placeholderRows: min(
                                30, max(1, Int(ceil(geometry.size.height / rowHeight)))))
                    } else if isCoverGrid {
                        collectionGrid(viewport: geometry.size)
                    } else {
                        indexList(
                            placeholderRows: min(
                                30, max(1, Int(ceil(geometry.size.height / rowHeight)))))
                    }
                #else
                    if isCoverGrid {
                        collectionGrid(viewport: geometry.size)
                    } else {
                        indexList(
                            placeholderRows: min(
                                30, max(1, Int(ceil(geometry.size.height / rowHeight)))))
                    }
                #endif
            }
        }
        .foundationCatalogHeader(title)
        #if os(iOS)
            .searchable(
                text: $query, placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "Search " + title.lowercased())
        #endif
        .foundationCollectionDestination(
            item: $openedItem, library: library, player: player, isActive: isActive
        )
        .onAppear {
            model.configureCatalogPagination()
            letterModel.configureCatalogPagination()
            searchModel.configureCatalogPagination()
            isVisible = true
            if openedItem == nil { usesNativeAlphabet = wantsNativeAlphabet }
        }
        .onChange(of: wantsNativeAlphabet) { _, desired in
            // Keep the actual matched source hierarchy in place until navigation returns.
            guard openedItem == nil else { return }
            usesNativeAlphabet = desired
        }
        .onChange(of: openedItem) { _, item in
            if item == nil { usesNativeAlphabet = wantsNativeAlphabet }
        }
        .environment(\.foundationCollectionOperationOwner, collectionOperationOwner)
        .foundationCollectionOutcomePresentation(owner: collectionOperationOwner)
        .onDisappear {
            actions.cancelQueueAdditionOwned(by: collectionOperationOwner)
            isVisible = false
        }
        .onChange(of: query) { old, new in
            guard
                old.trimmingCharacters(in: .whitespacesAndNewlines)
                    != new.trimmingCharacters(in: .whitespacesAndNewlines)
            else { return }
            clearNativeScrollPosition()
            searchModel.clearRetainedData()
            selectedLetter = nil
            awaitingLetterAnchor = false
        }
        .onChange(of: refreshToken) { _, _ in
            clearNativeScrollPosition()
            selectedLetter = nil
            awaitingLetterAnchor = false
            model.request(.refresh)
            if !term.isEmpty { searchModel.request(.refresh) }
            revision += 1
        }
        .onChange(of: connectivity.successfulRetryRevision) { _, _ in
            guard isActive, isVisible, !usesLocalCatalog else { return }
            clearNativeScrollPosition()
            selectedLetter = nil
            awaitingLetterAnchor = false
            displayed.request(.refresh)
            revision += 1
        }
        .onChange(of: connectivity.localOnly) { _, _ in
            clearNativeScrollPosition()
            letterModel.clearRetainedData()
            selectedLetter = nil
            awaitingLetterAnchor = false
            anchorRowID = nil
            revision += 1
        }
        .onReceive(letterModel.$items) { items in
            guard awaitingLetterAnchor, selectedLetter != nil, let first = items.first else {
                return
            }
            awaitingLetterAnchor = false
            anchorRowID = "\(kind):\(first.id)"
            anchorRevision += 1
        }
        .onReceive(downloads.objectWillChange) {
            if usesLocalCatalog { revision += 1 }
        }
        .onChange(of: library.catalogScopeID) { _, _ in
            clearNativeScrollPosition()
            letterModel.clearRetainedData()
            demandRevision = 0
            consumedDemandRevision = 0
            selectedLetter = nil
            awaitingLetterAnchor = false
            searchModel.clearRetainedData()
            revision += 1
        }
        .task(
            id: "\(active)-\(!allowsNetwork)-\(library.catalogScopeID)-\(term)-\(requestRevision)"
        ) {
            guard active, !Task.isCancelled else { return }
            model.configureFavoriteObservations(actions)
            displayed.configureFavoriteObservations(actions)
            if !allowsNetwork {
                let items =
                    term.isEmpty
                    ? localItems
                    : localItems.filter {
                        [$0.title, $0.subtitle, $0.album?.title ?? "", $0.artist?.title ?? ""]
                            .contains { $0.localizedStandardContains(term) }
                    }
                displayed.installSnapshot(
                    items.sorted { offlineSortKey($0) < offlineSortKey($1) })
            } else if alphabetAvailable {
                await displayed.loadCatalogPage(
                    songsScope: selectedLetter == nil ? library.metadataScopeID : nil,
                    using: loadPage)
            } else {
                if !term.isEmpty {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                }
                if displayed.isRetainedSnapshot { displayed.request(.refresh) }
                await displayed.loadPending(
                    ifActive: active, allowsNetwork: allowsNetwork, using: loadPage)
            }

        }
    }

    private func legacyListFooter(
        _ pageModel: FoundationBrowseModel, active: Bool, allowsNetwork: Bool
    ) -> some View {
        VStack(spacing: 0) {
            if displayed.isLoading {
                ProgressView("Loading more…")
            } else {
                Color.clear.frame(height: 1).accessibilityHidden(true)
            }
        }
        .listRowSeparator(.hidden)
        .task(
            id:
                "\(active)-\(allowsNetwork)-\(term)-\(displayed.nextStartIndex ?? -1)-\(revision)"
        ) {
            await loadDemandedPage(
                pageModel, active: active, allowsNetwork: allowsNetwork)
        }
    }

    private func indexList(placeholderRows: Int) -> some View {
        let active = isActive && isVisible
        let allowsNetwork = !usesLocalCatalog
        let pageModel = displayed
        let rows =
            indexActionContext.map {
                FoundationLibraryIndexSelection.rows(in: pageModel, context: $0)
            } ?? []
        return ScrollViewReader { proxy in
            List {
                if !usesLocalCatalog,
                    connectivity.hasConnectionIssue || displayed.hasConnectionIssue
                {
                    FoundationOfflineNotice()
                }
                if displayed.items.isEmpty, !displayed.loaded, displayed.errorMessage == nil,
                    !usesLocalCatalog
                {
                    FoundationLoadingPlaceholder(rowCount: placeholderRows, rowSpacing: 24)
                        .listRowSeparator(.hidden)
                } else {
                    if kind == .genre {
                        ForEach(displayed.items, id: \.genreIdentity) { genre in
                            FoundationGenrePresentation(
                                genre: genre, library: library, player: player,
                                isActive: isActive && isVisible, context: .libraryRow,
                                open: { openedItem = genre }, navigate: { openedItem = $0 }
                            )
                            .foundationLibraryListRow()
                            .id(genre.genreIdentity)
                        }
                    } else {
                        ForEach(rows) { row in
                            let item = row.item
                            FoundationLibraryItemRow(
                                item: item, library: library, isActive: isActive && isVisible,
                                open: { openIndexItem(row.intent) },
                                play: kind == .track ? { play(row.intent) } : nil,
                                player: player, showsTrackArtwork: true,
                                navigate: { navigate($0, from: row.intent) },
                                canPerform: { _ in canPerformIndexAction(row.intent) }
                            )
                            .foundationLibraryListRow()
                            #if os(macOS)
                                .background { macIndexRowAnchor(row, active: active) }
                            #endif
                            .id("\(kind):\(item.id)")
                        }
                    }
                }
                if displayed.loaded, displayed.items.isEmpty {
                    Text(term.isEmpty ? "No \(title.lowercased()) found." : "No results found.")
                        .foregroundStyle(.secondary)
                }
                if let error = displayed.errorMessage, !displayed.hasConnectionIssue,
                    !usesLocalCatalog
                {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(error).foregroundStyle(.red)
                        Button("Retry") {
                            awaitingLetterAnchor = selectedLetter != nil
                            displayed.request(displayed.retryRequest)
                            revision += 1
                        }.disabled(usesLocalCatalog)
                    }
                }
                if displayed.nextStartIndex != nil, !usesLocalCatalog {
                    #if os(macOS)
                        if kind == .artist {
                            browsingFooter(pageModel, active: active)
                        } else {
                            legacyListFooter(
                                pageModel, active: active, allowsNetwork: allowsNetwork)
                        }
                    #else
                        legacyListFooter(pageModel, active: active, allowsNetwork: allowsNetwork)
                    #endif
                }
            }
            .foundationBottomChromeListClearance()
            #if DEBUG && os(iOS) && targetEnvironment(simulator)
                .environment(\.foundationChromeUIContext, "index-\(kind)")
                .environment(\.foundationChromeUIItemCount, displayed.items.count)
                .environment(\.foundationChromeUIHasMore, displayed.nextStartIndex != nil)
            #endif
            .listStyle(.plain)
            #if os(macOS)
                .background {
                    macIndexScrollRetention(proxy: proxy, model: pageModel, active: active)
                }
                .padding(.horizontal, FoundationMacLayout.catalogHorizontalInset)
                .onScrollPhaseChange { (previous: ScrollPhase, phase: ScrollPhase) in
                    macIndexScrollPhaseChanged(previous, phase)
                    if kind == .artist { requestBrowsingPage(phase) }
                }
            #endif
            .accessibilityIdentifier("library-index-\(kind)")
            .refreshable {
                requestVisibleRefresh()
            }
            .onChange(of: anchorRevision) { _, _ in
                if let anchorRowID { proxy.scrollTo(anchorRowID, anchor: .top) }
            }
        }
    }

    #if os(macOS)
        private func macIndexRowAnchor(
            _ row: FoundationLibraryIndexSelection.Row, active: Bool
        ) -> some View {
            FoundationMacIndexRowAnchor(
                position: macPosition, identity: row.id, catalog: row.intent.context,
                scrollID: "\(kind):\(row.item.id)", active: active && showsContent
            )
            .allowsHitTesting(false).accessibilityHidden(true)
        }

        private func macIndexRowRealizer(_ proxy: ScrollViewProxy)
            -> (@MainActor (String) -> Void)?
        {
            guard kind != .genre else { return nil }
            return { (id: String) in proxy.scrollTo(id, anchor: .top) }
        }

        @ViewBuilder private func macIndexScrollRetention(
            proxy: ScrollViewProxy, model: FoundationBrowseModel, active: Bool
        ) -> some View {
            if let catalog = indexActionContext {
                let scope = FoundationMacIndexScrollPosition.Context(
                    catalog: catalog, kind: kind, anchorRevision: anchorRevision,
                    rowHeight: rowHeight, dynamicTypeSize: dynamicTypeSize,
                    layoutDirection: layoutDirection, downloadedOnly: downloadedOnly,
                    offline: connectivity.localOnly)
                FoundationMacIndexScrollRetention(
                    position: macPosition, model: model, context: scope,
                    active: active && showsContent, realize: macIndexRowRealizer(proxy)
                )
                .allowsHitTesting(false).accessibilityHidden(true)
            }
        }

        private func macIndexScrollPhaseChanged(_ previous: ScrollPhase, _ phase: ScrollPhase) {
            if (phase == .tracking || phase == .interacting)
                && previous != .tracking && previous != .interacting
            {
                macPosition.userBeganScrolling()
            }
            if phase == .interacting { macPosition.captureUserScrollGeometry() }
        }
    #endif

    private func gridColumnCount(width: CGFloat, nativeIndex: Bool = false) -> Int {
        FoundationLibraryGridLayout.columnCount(
            width: width, accessibility: dynamicTypeSize.isAccessibilitySize,
            nativeIndex: nativeIndex)
    }

    private func gridPlaceholderCount(viewport: CGSize, nativeIndex: Bool = false) -> Int {
        FoundationLibraryGridLayout.placeholderCount(
            width: viewport.width - 2 * (catalogHorizontalInset - 16), height: viewport.height,
            accessibility: dynamicTypeSize.isAccessibilitySize,
            textHeight: rowHeight, nativeIndex: nativeIndex)
    }

    private func collectionTile(_ item: FoundationItem) -> some View {
        FoundationCollectionCard(
            item: item, library: library, player: player,
            isActive: isActive && isVisible, open: { openedItem = item },
            navigate: { openedItem = $0 }
        )
        .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? 320 : 240, alignment: .topLeading)
        .environment(
            \.foundationCollectionOccurrence,
            library.catalogScopeID + ":" + (selectedLetter ?? "All") + ":" + term + ":"
                + kind.rawValue + ":" + item.id)
    }

    private var catalogHorizontalInset: CGFloat {
        #if os(macOS)
            FoundationMacLayout.catalogHorizontalInset
        #else
            16
        #endif
    }

    private func legacyGridFooter(
        _ pageModel: FoundationBrowseModel, active: Bool, allowsNetwork: Bool
    ) -> some View {
        VStack(spacing: 0) {
            if displayed.isLoading {
                ProgressView("Loading more…")
            } else {
                Color.clear.frame(height: 1).accessibilityHidden(true)
            }
        }
        .task(
            id:
                "\(active)-\(allowsNetwork)-\(term)-\(selectedLetter ?? "All")-\(displayed.nextStartIndex ?? -1)-\(revision)"
        ) {
            await loadDemandedPage(
                pageModel, active: active, allowsNetwork: allowsNetwork)
        }
    }

    private func collectionGrid(viewport: CGSize) -> some View {
        let active = isActive && isVisible
        let allowsNetwork = !usesLocalCatalog
        let pageModel = displayed
        #if os(macOS)
            let gridWidth = FoundationLibraryGridLayout.macGridWidth(
                kind: kind, viewport: viewport, inset: catalogHorizontalInset,
                style: NSScroller.preferredScrollerStyle)
            let placeholderViewport = CGSize(
                width: gridWidth.map { $0 + 2 * catalogHorizontalInset } ?? viewport.width,
                height: viewport.height)
        #else
            let placeholderViewport = viewport
        #endif
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                if !usesLocalCatalog,
                    connectivity.hasConnectionIssue || displayed.hasConnectionIssue
                {
                    FoundationOfflineNotice()
                }
                if displayed.items.isEmpty, !displayed.loaded, displayed.errorMessage == nil,
                    !usesLocalCatalog
                {
                    FoundationLoadingPlaceholder(
                        layout: .albumGrid,
                        rowCount: gridPlaceholderCount(viewport: placeholderViewport))
                } else {
                    LazyVGrid(
                        columns: foundationCollectionColumns(for: dynamicTypeSize),
                        alignment: .leading, spacing: 22
                    ) {
                        ForEach(displayed.items) { item in collectionTile(item) }
                    }
                    .accessibilityIdentifier("library-cover-grid-\(kind)")
                }
                if displayed.loaded, displayed.items.isEmpty {
                    Text(term.isEmpty ? "No \(title.lowercased()) found." : "No results found.")
                        .foregroundStyle(.secondary)
                }
                if let error = displayed.errorMessage, !displayed.hasConnectionIssue,
                    !usesLocalCatalog
                {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(error).foregroundStyle(.red)
                        Button("Retry") {
                            displayed.request(displayed.retryRequest)
                            revision += 1
                        }.disabled(usesLocalCatalog)
                    }
                }
                if displayed.nextStartIndex != nil, !usesLocalCatalog {
                    #if os(macOS)
                        if kind == .album {
                            browsingFooter(pageModel, active: active)
                        } else {
                            legacyGridFooter(
                                pageModel, active: active, allowsNetwork: allowsNetwork)
                        }
                    #else
                        legacyGridFooter(pageModel, active: active, allowsNetwork: allowsNetwork)
                    #endif
                }
            }
            #if os(macOS)
                // Search mounts a second square grid while waiting for results.
                // Keep the entire scroll content on the same width proposal
                // through loading, results, empty, error and pagination states.
                .frame(width: gridWidth, alignment: .leading)
                .frame(maxWidth: gridWidth == nil ? nil : .infinity, alignment: .leading)
            #endif
            .padding(.horizontal, catalogHorizontalInset).padding(.vertical, 12)
            .foundationBottomChromeEndPadding()
        }
        .foundationBottomChromeScrollClearance()
        #if DEBUG && os(iOS) && targetEnvironment(simulator)
            .environment(\.foundationChromeUIContext, "index-\(kind)")
            .environment(\.foundationChromeUIItemCount, displayed.items.count)
            .environment(\.foundationChromeUIHasMore, displayed.nextStartIndex != nil)
        #endif
        #if os(macOS)
            .onScrollPhaseChange { _, phase in
                if kind == .album { requestBrowsingPage(phase) }
            }
        #endif
        .accessibilityIdentifier("library-index-\(kind)")
        .refreshable {
            requestVisibleRefresh()
        }
    }

    #if os(macOS)
        private func requestBrowsingPage(_ phase: ScrollPhase) {
            guard displayed.hasMorePages else { return }
            $browsingDemand.requestPageOnScroll(
                to: phase, active: isActive && isVisible, allowsNetwork: !usesLocalCatalog,
                isLoading: displayed.isLoading, hasError: displayed.errorMessage != nil)
        }

        /// Changing just the provider cursor must not rearm an already mounted
        /// footer. A new catalog, refresh, visible entry or user scroll may do so.
        private func browsingFooter(
            _ pageModel: FoundationBrowseModel, active: Bool
        ) -> some View {
            FoundationPaginationFooter(
                demand: $browsingDemand, isLoading: pageModel.isLoading,
                isEnabled: active && !usesLocalCatalog, hasError: pageModel.errorMessage != nil
            ) {
                await pageModel.loadNextVisiblePage(
                    ifActive: { isActive && isVisible && displayed === pageModel },
                    allowsNetwork: { !usesLocalCatalog }, using: loadPage)
            }
            .id("\(library.catalogScopeID)-\(kind)-\(term)-\(revision)")
            .frame(minHeight: 24)
            .listRowSeparator(.hidden)
        }
    #endif

    /// A visible footer retains one demand through initial publication/cache completion.
    /// The stable task host owns the subscription and cancels it when the footer leaves.
    private func loadDemandedPage(
        _ pageModel: FoundationBrowseModel, active: Bool, allowsNetwork: Bool
    ) async {
        guard active, allowsNetwork, !Task.isCancelled else { return }
        // Filter before the async bridge so a busy value cannot consume its demand.
        for await _ in pageModel.$isLoading.filter({ !$0 }).values {
            guard !Task.isCancelled else { return }
            await pageModel.loadNextPage(
                ifActive: active, allowsNetwork: allowsNetwork, using: loadPage)
            return
        }
    }

    private func loadPage(_ offset: Int) async throws -> FoundationPage {
        // A policy change can arrive after an earlier task captured online demand.
        guard !usesLocalCatalog else { throw CancellationError() }
        if kind == .genre {
            return primaryGenres.page(
                query: term, startIndex: offset, localOnly: usesLocalCatalog)
        }
        if !term.isEmpty {
            return try await library.search(query: term, kind: kind, startIndex: offset, limit: 50)
        }
        switch kind {
        case .album: return try await library.albums(startIndex: offset)
        case .artist: return try await library.artists(startIndex: offset)
        case .track:
            if let selectedLetter {
                return try await library.alphabetPage(
                    kind: .track, letter: selectedLetter, startIndex: offset)
            }
            return try await library.songs(startIndex: offset)
        case .playlist: return try await library.playlists(startIndex: offset)
        case .genre:
            return primaryGenres.page(startIndex: offset, localOnly: usesLocalCatalog)
        }
    }

    private func requestVisibleRefresh() {
        guard isActive, isVisible else { return }
        clearNativeScrollPosition()
        selectedLetter = nil
        awaitingLetterAnchor = false
        if !usesLocalCatalog { displayed.request(.refresh) }
        // Local indexes reinstall only their downloaded snapshot through the existing task.
        revision += 1
    }

    private func offlineSortKey(_ item: FoundationItem) -> String {
        kind == .track
            ? FoundationSongAlphabetSeek.key(item) : FoundationAlphabetAnchors.key(for: item)
    }

    private func chooseLetter(_ letter: String) {
        guard FoundationAlphabetAnchors.titles.contains(letter) else { return }
        clearNativeScrollPosition()
        if usesLocalCatalog {
            let items = displayed.items
            guard
                let index = items.firstIndex(where: {
                    FoundationSongAlphabetSeek.letter($0) == letter
                })
                    ?? items.firstIndex(where: { FoundationSongAlphabetSeek.letter($0) > letter })
                    ?? items.indices.last
            else { return }
            anchorRowID = "\(kind):\(items[index].id)"
            anchorRevision += 1
            return
        }
        // A rail selection owns one bounded server range, independent of the loaded All prefix.
        letterModel.clearRetainedData()
        selectedLetter = letter
        awaitingLetterAnchor = true
        anchorRowID = nil
        revision += 1
    }

    #if os(iOS)
        private func clearNativeScrollPosition() { alphabetPosition.clear() }

        private func alphabetList(
            transition: FoundationCollectionTransitionContext?, viewport: CGSize,
            placeholderRows: Int
        ) -> some View {
            let actionContext = indexActionContext
            let rows = displayed.items.map { item in
                FoundationAlphabetRow(id: "\(kind):\(item.id)", item: item)
            }
            var sections: [FoundationAlphabetSection] = []
            for row in rows {
                let letter = FoundationSongAlphabetSeek.letter(row.item)
                if let last = sections.indices.last, sections[last].title == letter {
                    sections[last].rows.append(row)
                } else {
                    sections.append(
                        .init(
                            id: letter + ":" + row.id, title: letter,
                            availability: .loaded, rows: [row]))
                }
            }
            if sections.isEmpty {
                sections = [.init(id: "All", title: title, availability: .loaded, rows: [])]
            }
            return VStack(spacing: 0) {
                FoundationLibraryAlphabetIndex(
                    contextID: library.catalogScopeID + (downloadedOnly ? ":downloads" : ""),
                    sections: sections,
                    columnCount: isCoverGrid
                        ? gridColumnCount(width: viewport.width, nativeIndex: true) : 1,
                    isCoverGrid: isCoverGrid,
                    rowHeight: rowHeight,
                    allowsDemand: isActive && isVisible && !usesLocalCatalog
                        && displayed.errorMessage == nil,
                    isRefreshing: displayed.isLoading,
                    nextPageIdentity: displayed.nextStartIndex.map { "\($0):\(revision)" },
                    anchorRowID: anchorRowID,
                    anchorRevision: anchorRevision,
                    retainedPosition: alphabetPosition,
                    positionContext: .init(
                        metadataScope: library.metadataScopeID, kind: kind, query: term,
                        letter: selectedLetter, downloadedOnly: downloadedOnly,
                        offline: connectivity.localOnly),
                    onDemandNextPage: { demandRevision += 1 },
                    onRefresh: {
                        requestVisibleRefresh()
                    }
                ) { entry in
                    let intent = actionContext.map {
                        FoundationLibraryIndexSelection.intent(for: entry.item, context: $0)
                    }
                    Group {
                        if isCoverGrid {
                            collectionTile(entry.item)
                        } else {
                            FoundationLibraryItemRow(
                                item: entry.item, library: library, isActive: isActive && isVisible,
                                open: { if let intent { openIndexItem(intent) } },
                                play: kind == .track
                                    ? { if let intent { play(intent) } } : nil,
                                player: player, showsTrackArtwork: true,
                                navigate: { if let intent { navigate($0, from: intent) } },
                                canPerform: { _ in
                                    guard let intent else { return false }
                                    return canPerformIndexAction(intent)
                                }
                            )
                            .lineLimit(1)
                        }
                    }
                    .environmentObject(downloads)
                    .environmentObject(connectivity)
                    .environmentObject(actions)
                    .environment(\.foundationCollectionOperationOwner, collectionOperationOwner)
                    .environment(\.foundationCollectionTransition, transition)
                    .environment(
                        \.foundationCollectionOccurrence,
                        library.catalogScopeID + ":" + entry.id
                    )
                    .environment(\.foundationAddToPlaylist, addToPlaylist)
                    .environment(\.foundationManagePlaylist, managePlaylist)
                    .environment(\.foundationRequestDownloadRemoval, requestRemoval)
                    .environment(\.foundationShowsDownloadBadges, showsBadges)
                    .environment(\.foundationReduceMotion, reduceMotion)
                    .environment(\.foundationReduceTransparency, reduceTransparency)
                    .environment(\.colorScheme, colorScheme)
                    .environment(\.dynamicTypeSize, dynamicTypeSize)
                    #if DEBUG
                        .environment(\.foundationTraceOrigin, traceOrigin)
                    #endif
                }
                .overlay(alignment: .topLeading) {
                    if displayed.items.isEmpty, !displayed.loaded, displayed.errorMessage == nil,
                        !usesLocalCatalog
                    {
                        FoundationLoadingPlaceholder(
                            layout: isCoverGrid ? .albumGrid : .rows,
                            rowCount: isCoverGrid
                                ? gridPlaceholderCount(viewport: viewport, nativeIndex: true)
                                : placeholderRows,
                            rowSpacing: 24
                        )
                        .padding(.horizontal, 16).padding(.trailing, 24)
                        .allowsHitTesting(false)
                    }
                }
                .task(
                    id:
                        "\(demandRevision)-\(isActive)-\(isVisible)-\(usesLocalCatalog)-\(library.catalogScopeID)"
                ) {
                    let demand = demandRevision
                    guard demand > consumedDemandRevision else { return }
                    await loadDemandedPage(
                        displayed, active: isActive && isVisible,
                        allowsNetwork: !usesLocalCatalog)
                    if !Task.isCancelled, isActive, isVisible, !usesLocalCatalog {
                        consumedDemandRevision = max(consumedDemandRevision, demand)
                    }
                }
                .accessibilityIdentifier("library-index-\(kind)")
                .padding(.trailing, 36)
                .overlay(alignment: .trailing) {
                    FoundationAlphabetRail(onChooseLetter: chooseLetter)
                        .frame(width: 36)
                }
                if !usesLocalCatalog,
                    connectivity.hasConnectionIssue || displayed.hasConnectionIssue
                {
                    FoundationOfflineNotice()
                }
                if displayed.loaded, displayed.items.isEmpty {
                    Text("No \(title.lowercased()) found.").foregroundStyle(
                        .secondary)
                }
                if let error = displayed.errorMessage, !displayed.hasConnectionIssue,
                    !usesLocalCatalog
                {
                    Text(error).foregroundStyle(.red)
                    Button("Retry") {
                        awaitingLetterAnchor = selectedLetter != nil
                        displayed.request(displayed.retryRequest)
                        revision += 1
                    }.disabled(usesLocalCatalog)
                }
            }
        }
    #elseif os(macOS)
        private func clearNativeScrollPosition() { macPosition.clear() }
    #else
        private func clearNativeScrollPosition() {}
    #endif

    private func currentIndexItem(_ intent: FoundationLibraryIndexSelection.Intent)
        -> FoundationLibraryIndexSelection.Match?
    {
        guard isActive, isVisible else { return nil }
        return FoundationLibraryIndexSelection.resolve(
            intent, current: indexActionContext, model: displayed, actions: actions)
    }

    private func openIndexItem(_ intent: FoundationLibraryIndexSelection.Intent) {
        guard let match = currentIndexItem(intent) else { return }
        openedItem = match.item
    }

    private func navigate(
        _ item: FoundationItem, from intent: FoundationLibraryIndexSelection.Intent
    ) {
        guard isActive, isVisible,
            let destination = FoundationLibraryIndexSelection.relatedDestination(
                item, from: intent, current: indexActionContext, model: displayed, actions: actions)
        else { return }
        openedItem = destination
    }

    private func canPerformIndexAction(_ intent: FoundationLibraryIndexSelection.Intent) -> Bool {
        FoundationLibraryIndexSelection.admits(
            intent, current: indexActionContext, model: displayed, actions: actions,
            isActive: isActive && isVisible)
    }

    private func play(_ intent: FoundationLibraryIndexSelection.Intent) {
        guard isActive, isVisible,
            let selection = FoundationLibraryIndexSelection.trackQueue(
                intent, current: indexActionContext, model: displayed, actions: actions,
                isAvailable: { !connectivity.localOnly || downloads.isReady($0) })
        else { return }
        player.setQueue(selection.items, selectedIndex: selection.index)
    }
}

/// Only LibraryIndex's configured unique catalogs may resolve a held item action.
/// Collection/playlist occurrences keep their separate source-position policy.
#if os(macOS)
    /// One index owns its semantic anchor and a bounded weak set of realized rows.
    /// None of this state publishes layout or player updates back into SwiftUI.
    @MainActor
    final class FoundationMacIndexScrollPosition {
        struct Context: Equatable {
            let catalog: FoundationLibraryIndexSelection.Context
            let kind: FoundationItem.Kind
            let anchorRevision: Int
            let rowHeight: CGFloat
            let dynamicTypeSize: DynamicTypeSize
            let layoutDirection: LayoutDirection
            let downloadedOnly: Bool
            let offline: Bool
        }
        struct Anchor {
            let identity: FoundationLibraryIndexSelection.Identity
            let scrollID: String
            let offset: CGFloat
        }
        struct Snapshot {
            let context: Context
            let generation: UInt
            let origin: CGPoint
            let viewport: CGSize
            let document: CGSize
            let flipped: Bool
            let anchor: Anchor?
        }
        private struct Row {
            weak var view: FoundationMacIndexRowProbe?
        }
        private var membership: [FoundationItem] = []
        private var memberIDs: Set<String> = []
        private var model: ObjectIdentifier?
        private var rows: [ObjectIdentifier: Row] = [:]
        private weak var viewport: FoundationMacIndexScrollProbe?
        private weak var capturedRow: FoundationMacIndexRowProbe?
        private(set) var generation: UInt = 0
        private(set) var snapshot: Snapshot?
        var registeredRowCount: Int { rows.count }

        func observeMembership(_ items: [FoundationItem], owner: ObjectIdentifier) {
            guard model != owner || items != membership else { return }
            clear()
            model = owner
            membership = items
            memberIDs = Set(items.map(\.id))
            rows = rows.filter { _, row in
                guard let view = row.view, let identity = view.identity else { return false }
                let keep = memberIDs.contains(identity.itemID) && view.catalog?.model == owner
                if !keep { view.registrationWasRemoved(by: self) }
                return keep
            }
        }

        func clear() {
            generation &+= 1
            snapshot = nil
            capturedRow = nil
            viewport?.positionWasCleared()
        }

        func userBeganScrolling() { viewport?.userBeganScrolling() }
        func captureUserScrollGeometry() { viewport?.captureUserScrollGeometry() }

        fileprivate func bind(_ viewport: FoundationMacIndexScrollProbe) {
            if let previous = self.viewport, previous !== viewport {
                previous.relinquishForReplacement()
            }
            self.viewport = viewport
            // Rows may register before the enclosing native scroll view attaches.
            // Measuring the retained weak registrations here needs no incidental redraw.
            viewport.rowsChanged()
        }

        fileprivate func unbind(_ viewport: FoundationMacIndexScrollProbe) {
            if self.viewport === viewport { self.viewport = nil }
        }

        fileprivate func register(_ view: FoundationMacIndexRowProbe) -> Bool {
            guard let identity = view.identity, let catalog = view.catalog else { return false }
            if let viewport, viewport.currentCatalog == catalog, model == catalog.model,
                !memberIDs.contains(identity.itemID)
            {
                return false
            }
            let key = ObjectIdentifier(view)
            if rows[key]?.view === view { return true }
            if rows.count >= 512 {
                rows = rows.filter { _, row in
                    guard let view = row.view else { return false }
                    let keep = viewport?.retainsForRegistry(view) ?? true
                    if !keep { view.registrationWasRemoved(by: self) }
                    return keep
                }
            }
            guard rows.count < 512 else { return false }
            // Distinct native views can briefly carry the same semantic ID during
            // viewport replacement. Keep both weakly; measurement proves ownership.
            rows[key] = Row(view: view)
            viewport?.rowsChanged()
            return true
        }

        fileprivate func rowGeometryChanged() { viewport?.rowsChanged() }

        fileprivate func unregister(_ view: FoundationMacIndexRowProbe) {
            view.registrationWasRemoved(by: self)
            if capturedRow === view { capturedRow = nil }
            let key = ObjectIdentifier(view)
            guard rows[key]?.view === view else { return }
            rows.removeValue(forKey: key)
        }

        fileprivate func measuredRow(
            identity: FoundationLibraryIndexSelection.Identity,
            in viewport: FoundationMacIndexScrollProbe
        ) -> (FoundationMacIndexRowProbe, CGRect)? {
            guard memberIDs.contains(identity.itemID) else { return nil }
            for entry in rows.values {
                guard let row = entry.view, row.identity == identity,
                    let frame = viewport.measure(row)
                else { continue }
                return (row, frame)
            }
            return nil
        }

        fileprivate func capture(
            _ scroll: NSScrollView, context: Context, viewport: FoundationMacIndexScrollProbe,
            requiresAnchor: Bool
        ) {
            guard model == context.catalog.model, !membership.isEmpty,
                let document = scroll.documentView, viewport.bounds.width > 0,
                viewport.bounds.height > 0, document.bounds.width > 0, document.bounds.height > 0,
                scroll.contentView.bounds.origin.x.isFinite,
                scroll.contentView.bounds.origin.y.isFinite
            else { return }
            let visible = viewport.convert(viewport.bounds, to: nil)
            var selected: (FoundationMacIndexRowProbe, CGRect)?
            if requiresAnchor {
                // Songs realize at .top. Keep a full leading track for short
                // corrections, without changing other indexes' first-hit policy.
                func qualifies(_ frame: CGRect) -> Bool {
                    context.kind != .track
                        || (frame.minY >= visible.minY && frame.maxY <= visible.maxY
                            && visible.maxY - frame.maxY < frame.height)
                }
                if let row = capturedRow, let identity = row.identity,
                    memberIDs.contains(identity.itemID), let frame = viewport.measure(row),
                    frame.intersects(visible), qualifies(frame)
                {
                    selected = (row, frame)
                } else {
                    var bestCoverage: CGFloat = 0
                    for entry in rows.values {
                        guard let row = entry.view, let identity = row.identity,
                            memberIDs.contains(identity.itemID), let frame = viewport.measure(row),
                            frame.intersects(visible)
                        else { continue }
                        if qualifies(frame) {
                            selected = (row, frame)
                            break
                        }
                        // A partial row or a gap above the first full row can
                        // leave no leading match. Prefer coverage, then height.
                        let coverage = frame.intersection(visible).height / frame.height
                        if let (_, prior) = selected,
                            coverage < bestCoverage
                                || (coverage == bestCoverage && frame.maxY <= prior.maxY)
                        {
                            continue
                        }
                        selected = (row, frame)
                        bestCoverage = coverage
                    }
                    capturedRow = selected?.0
                }
            }
            let anchor = selected.flatMap { row, frame -> Anchor? in
                guard let identity = row.identity, let scrollID = row.scrollID else { return nil }
                return Anchor(
                    identity: identity, scrollID: scrollID, offset: visible.maxY - frame.maxY)
            }
            guard !requiresAnchor || anchor != nil else { return }
            snapshot = .init(
                context: context, generation: generation,
                origin: scroll.contentView.bounds.origin, viewport: viewport.bounds.size,
                document: document.bounds.size, flipped: document.isFlipped, anchor: anchor)
        }

        fileprivate func validSnapshot(
            _ scroll: NSScrollView, context: Context, viewport: FoundationMacIndexScrollProbe
        ) -> Snapshot? {
            guard let saved = snapshot else { return nil }
            guard saved.context == context, saved.generation == generation,
                model == context.catalog.model, let document = scroll.documentView,
                saved.viewport == viewport.bounds.size, saved.flipped == document.isFlipped
            else {
                clear()
                return nil
            }
            return saved
        }

        fileprivate func restoreRaw(_ scroll: NSScrollView, saved: Snapshot) {
            // Only surfaces without semantic row realization use the old geometry contract.
            guard saved.document == scroll.documentView?.bounds.size else {
                clear()
                return
            }
            var bounds = scroll.contentView.bounds
            bounds.origin = saved.origin
            let constrained = scroll.contentView.constrainBoundsRect(bounds)
            scroll.contentView.scroll(to: constrained.origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    struct FoundationMacIndexRowAnchor: NSViewRepresentable {
        let position: FoundationMacIndexScrollPosition
        let identity: FoundationLibraryIndexSelection.Identity
        let catalog: FoundationLibraryIndexSelection.Context
        let scrollID: String
        let active: Bool

        func makeNSView(context: Context) -> FoundationMacIndexRowProbe {
            FoundationMacIndexRowProbe()
        }

        func updateNSView(_ view: FoundationMacIndexRowProbe, context: Context) {
            view.configure(
                position: position, identity: identity, catalog: catalog,
                scrollID: scrollID, active: active)
        }

        static func dismantleNSView(_ view: FoundationMacIndexRowProbe, coordinator: ()) {
            view.retire()
        }
    }

    @MainActor
    final class FoundationMacIndexRowProbe: NSView {
        private weak var position: FoundationMacIndexScrollPosition?
        private(set) var identity: FoundationLibraryIndexSelection.Identity?
        private(set) var catalog: FoundationLibraryIndexSelection.Context?
        private(set) var scrollID: String?
        private var active = false
        private weak var registeredPosition: FoundationMacIndexScrollPosition?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func configure(
            position: FoundationMacIndexScrollPosition,
            identity: FoundationLibraryIndexSelection.Identity,
            catalog: FoundationLibraryIndexSelection.Context, scrollID: String, active: Bool
        ) {
            if self.position !== position || self.identity != identity || self.catalog != catalog {
                self.position?.unregister(self)
                self.position = position
                self.identity = identity
                self.catalog = catalog
            }
            self.scrollID = scrollID
            self.active = active
            if active { report() } else { self.position?.unregister(self) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            report()
        }

        override func layout() {
            super.layout()
            report()
        }

        override func viewWillDraw() {
            super.viewWillDraw()
            // The ordinary draw path does no geometry conversion, registry scan
            // or dispatch. Only an evicted/rebound live row must register again.
            if registeredPosition !== position { report() }
        }

        private func report() {
            guard active, let position else { return }
            if registeredPosition === position {
                position.rowGeometryChanged()
            } else if position.register(self) {
                registeredPosition = position
            }
        }

        fileprivate func registrationWasRemoved(by position: FoundationMacIndexScrollPosition) {
            if registeredPosition === position { registeredPosition = nil }
        }

        func retire() {
            active = false
            position?.unregister(self)
            position = nil
            identity = nil
            catalog = nil
            scrollID = nil
            registeredPosition = nil
        }
    }

    struct FoundationMacIndexScrollRetention: NSViewRepresentable {
        let position: FoundationMacIndexScrollPosition
        let model: FoundationBrowseModel
        let context: FoundationMacIndexScrollPosition.Context
        let active: Bool
        var realize: (@MainActor (String) -> Void)? = nil

        func makeNSView(context: Context) -> FoundationMacIndexScrollProbe {
            FoundationMacIndexScrollProbe()
        }

        func updateNSView(_ view: FoundationMacIndexScrollProbe, context: Context) {
            view.configure(
                position: position, model: model, scope: self.context, active: active,
                realize: realize)
        }

        static func dismantleNSView(_ view: FoundationMacIndexScrollProbe, coordinator: ()) {
            view.retire()
        }
    }

    /// Passive, owner-scoped native edge for one realization and bounded geometry correction.
    @MainActor
    final class FoundationMacIndexScrollProbe: NSView {
        private struct Pending {
            let snapshot: FoundationMacIndexScrollPosition.Snapshot
            let lifecycle: UInt
            let captureRevision: UInt
            let requiresMovement: Bool
            var sawMovement = false
            var remainingReflows = 2
            weak var document: NSView?
        }
        private weak var position: FoundationMacIndexScrollPosition?
        private weak var model: FoundationBrowseModel?
        private weak var scroll: NSScrollView?
        private weak var clip: NSClipView?
        private var scope: FoundationMacIndexScrollPosition.Context?
        private var realize: (@MainActor (String) -> Void)?
        private var membershipObservation: AnyCancellable?
        private var boundsObservation: NSObjectProtocol?
        private var documentObservation: NSObjectProtocol?
        private weak var observedDocument: NSView?
        private var priorBoundsNotifications = false
        private var priorDocumentNotifications = false
        private var active = false
        private var lifecycle: UInt = 0
        private var captureRevision: UInt = 0
        private var lastOrigin = CGPoint.zero
        private var restorationQueued = false
        private var restorationAttempted = false
        private var captureQueued = false
        private var captureTicket: UInt = 0
        private var correctionQueued = false
        private var wantsCapture = false
        private var applyingCorrection = false
        private var pending: Pending?

        var isObserving: Bool {
            boundsObservation != nil || membershipObservation != nil || documentObservation != nil
        }
        var isRestoring: Bool { pending != nil || restorationQueued }
        fileprivate var currentCatalog: FoundationLibraryIndexSelection.Context? { scope?.catalog }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func configure(
            position: FoundationMacIndexScrollPosition, model: FoundationBrowseModel,
            scope: FoundationMacIndexScrollPosition.Context, active: Bool,
            realize: (@MainActor (String) -> Void)? = nil
        ) {
            if self.position !== position || self.model !== model || self.scope != scope {
                stopObserving()
                self.position = position
                self.model = model
                self.scope = scope
                restorationAttempted = false
                if let saved = position.snapshot, saved.context != scope { position.clear() }
            }
            if self.active != active {
                stopObserving()
                restorationAttempted = false
            }
            self.realize = realize
            self.active = active
            activateIfReady()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopObserving()
            restorationAttempted = false
            activateIfReady()
        }

        override func layout() {
            super.layout()
            activateIfReady()
            attemptCorrection()
        }

        private func matches(_ first: CGRect, _ second: CGRect) -> Bool {
            first.width > 0 && first.height > 0 && second.width > 0 && second.height > 0
                && [
                    first.minX, first.minY, first.width, first.height,
                    second.minX, second.minY, second.width, second.height,
                ].allSatisfy(\.isFinite)
                && abs(first.minX - second.minX) <= 2 && abs(first.minY - second.minY) <= 2
                && abs(first.width - second.width) <= 2 && abs(first.height - second.height) <= 2
        }

        /// Match the full viewport or its public content-inset-adjusted logical area.
        /// Hit testing still proves the actual owned scroll view in this window.
        func ownedScroll(at point: CGPoint) -> NSScrollView? {
            guard let window, let content = window.contentView,
                bounds.contains(convert(point, from: nil)),
                let hit = content.hitTest(content.convert(point, from: nil)),
                let candidate = (hit as? NSScrollView) ?? hit.enclosingScrollView,
                candidate.window === window
            else { return nil }
            let frame = candidate.convert(candidate.bounds, to: nil)
            let expected = convert(bounds, to: nil)
            if matches(frame, expected) { return candidate }
            let inset = candidate.contentInsets
            guard
                [inset.top, inset.left, inset.bottom, inset.right].allSatisfy({
                    $0.isFinite && $0 >= 0
                })
            else { return nil }
            let logical = CGRect(
                x: frame.minX + inset.left, y: frame.minY + inset.bottom,
                width: frame.width - inset.left - inset.right,
                height: frame.height - inset.top - inset.bottom)
            return matches(logical, expected) ? candidate : nil
        }

        fileprivate func measure(_ row: FoundationMacIndexRowProbe) -> CGRect? {
            guard let scope, let scroll, let identity = row.identity,
                row.catalog == scope.catalog,
                identity.sourceScopeKey == scope.catalog.sourceScopeKey,
                identity.kind == scope.kind, row.window === window,
                row.enclosingScrollView === scroll, row.bounds.width > 0, row.bounds.height > 0
            else { return nil }
            let frame = row.convert(row.bounds, to: nil)
            guard [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite) else {
                return nil
            }
            return frame
        }

        fileprivate func retainsForRegistry(_ row: FoundationMacIndexRowProbe) -> Bool {
            guard let frame = measure(row) else { return false }
            return frame.intersects(convert(bounds, to: nil))
        }

        fileprivate func rowsChanged() {
            if pending != nil { attemptCorrection() }
            if wantsCapture { queueCapture() }
        }

        fileprivate func positionWasCleared() {
            captureTicket &+= 1
            captureQueued = false
            restorationQueued = false
            restorationAttempted = true
            pending = nil
            wantsCapture = false
            stopDocumentObservation()
        }

        func captureUserScrollGeometry() {
            guard active, pending == nil else { return }
            wantsCapture = true
            queueCapture()
        }

        func userBeganScrolling() {
            guard active else { return }
            captureRevision &+= 1
            restorationAttempted = true
            pending = nil
            stopDocumentObservation()
            position?.clear()
            wantsCapture = false
        }

        private func activateIfReady() {
            guard active, window != nil, let model, let position, let scope,
                scope.catalog.model == ObjectIdentifier(model)
            else { return }
            if let scroll, scroll.contentView !== clip {
                stopObserving()
                restorationAttempted = false
            }
            if membershipObservation == nil {
                let owner = ObjectIdentifier(model)
                membershipObservation = model.$items.sink { [weak self] items in
                    MainActor.assumeIsolated {
                        guard let self, self.active, self.window != nil,
                            self.scope?.catalog.model == owner
                        else { return }
                        self.position?.observeMembership(items, owner: owner)
                        if self.pending?.snapshot.generation != self.position?.generation {
                            self.pending = nil
                            self.stopDocumentObservation()
                        }
                    }
                }
            }
            guard bounds.width > 0, bounds.height > 0 else { return }
            if scroll == nil {
                let center = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: nil)
                guard let candidate = ownedScroll(at: center) else { return }
                scroll = candidate
                clip = candidate.contentView
                lastOrigin = candidate.contentView.bounds.origin
                // Retire a predecessor before taking the notification flag lease.
                position.bind(self)
                priorBoundsNotifications = candidate.contentView.postsBoundsChangedNotifications
                candidate.contentView.postsBoundsChangedNotifications = true
                boundsObservation = NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification, object: candidate.contentView,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.boundsChanged() }
                }
            }
            guard !restorationAttempted, !restorationQueued, let scroll else { return }
            restorationQueued = true
            let ticket = lifecycle
            let originRevision = captureRevision
            let ownerGeneration = position.generation
            DispatchQueue.main.async { [weak self, weak scroll] in
                guard let self, self.lifecycle == ticket else { return }
                self.restorationQueued = false
                guard self.active, self.window != nil, let scroll,
                    self.scroll === scroll, self.scope == scope,
                    self.clip === scroll.contentView,
                    self.captureRevision == originRevision, position.generation == ownerGeneration,
                    self.isOwned(scroll)
                else { return }
                guard position.snapshot != nil else {
                    self.restorationAttempted = true
                    return
                }
                guard let document = scroll.documentView,
                    document.bounds.width > 0, document.bounds.height > 0
                else { return }
                self.restorationAttempted = true
                guard let saved = position.validSnapshot(scroll, context: scope, viewport: self)
                else { return }
                if let anchor = saved.anchor, let realize = self.realize {
                    let viewport = self.convert(self.bounds, to: nil)
                    let measured = position.measuredRow(identity: anchor.identity, in: self)
                    let visible = measured.map { $0.1.intersects(viewport) } ?? false
                    let canCorrectVisible =
                        measured.map {
                            visible
                                && self.correctionBounds(saved: saved, frame: $0.1, scroll: scroll)
                                    != nil
                        } ?? false
                    self.pending = Pending(
                        snapshot: saved, lifecycle: ticket, captureRevision: originRevision,
                        requiresMovement: !visible, document: scroll.documentView)
                    self.observeDocument(scroll.documentView)
                    // An already-visible semantic row needs no realization command.
                    // Otherwise wait for the one request's actual native movement,
                    // not merely for an early row registration from its layout pass.
                    if !canCorrectVisible { realize(anchor.scrollID) }
                    self.attemptCorrection()
                } else if self.realize == nil {
                    self.applyingCorrection = true
                    position.restoreRaw(scroll, saved: saved)
                    self.lastOrigin = scroll.contentView.bounds.origin
                    self.applyingCorrection = false
                } else {
                    // A semantic surface never substitutes a guessed native origin.
                    position.clear()
                }
            }
        }

        private func isOwned(_ scroll: NSScrollView) -> Bool {
            let center = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: nil)
            return ownedScroll(at: center) === scroll
        }

        private func correctionBounds(
            saved: FoundationMacIndexScrollPosition.Snapshot, frame: CGRect, scroll: NSScrollView
        ) -> CGRect? {
            guard let anchor = saved.anchor, let document = scroll.documentView else { return nil }
            let viewport = convert(bounds, to: nil)
            let currentOffset = viewport.maxY - frame.maxY
            var desired = scroll.contentView.bounds
            desired.origin.x = saved.origin.x
            let delta = currentOffset - anchor.offset
            desired.origin.y += document.isFlipped ? delta : -delta
            let constrained = scroll.contentView.constrainBoundsRect(desired)
            guard abs(constrained.origin.x - desired.origin.x) <= 0.5,
                abs(constrained.origin.y - desired.origin.y) <= 0.5
            else { return nil }
            return constrained
        }

        private func attemptCorrection() {
            guard pending != nil, !correctionQueued, !applyingCorrection else { return }
            correctionQueued = true
            let ticket = lifecycle
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lifecycle == ticket else { return }
                self.correctionQueued = false
                guard let pending = self.pending, let position = self.position,
                    let scope = self.scope, let scroll = self.scroll,
                    let document = scroll.documentView,
                    self.active, self.window != nil, self.clip === scroll.contentView,
                    pending.lifecycle == self.lifecycle,
                    pending.captureRevision == self.captureRevision,
                    pending.snapshot.generation == position.generation,
                    pending.snapshot.context == scope, pending.document === document,
                    !pending.requiresMovement || pending.sawMovement,
                    position.validSnapshot(scroll, context: scope, viewport: self) != nil,
                    self.isOwned(scroll), let anchor = pending.snapshot.anchor,
                    let (_, frame) = position.measuredRow(identity: anchor.identity, in: self)
                else { return }
                let viewport = self.convert(self.bounds, to: nil)
                if !frame.intersects(viewport) {
                    // A lazy realization may stop just short of the requested row.
                    // Admit only its measured, owned geometry after native movement
                    // and within one viewport of the saved offset.
                    guard pending.requiresMovement, pending.sawMovement,
                        frame.maxX > viewport.minX, frame.minX < viewport.maxX,
                        abs(viewport.maxY - frame.maxY - anchor.offset) <= viewport.height,
                        document.bounds.contains(document.convert(frame, from: nil))
                    else { return }
                }
                guard
                    let constrained = self.correctionBounds(
                        saved: pending.snapshot, frame: frame, scroll: scroll)
                else { return }  // Wait for the owned document/row's next geometry event.
                let origin = scroll.contentView.bounds.origin
                if abs(constrained.origin.y - origin.y) > 0.5
                    || abs(constrained.origin.x - origin.x) > 0.5
                {
                    let height = document.bounds.height
                    self.applyingCorrection = true
                    scroll.contentView.scroll(to: constrained.origin)
                    scroll.reflectScrolledClipView(scroll.contentView)
                    self.applyingCorrection = false
                    guard self.lifecycle == ticket, self.pending != nil,
                        self.captureRevision == pending.captureRevision
                    else { return }
                    self.lastOrigin = scroll.contentView.bounds.origin
                    // Scrolling a lazy List can synchronously resize the document
                    // and displace the target. Recompute from the same measured
                    // row after layout, never replay the old clip origin.
                    if pending.remainingReflows > 0, scroll.documentView === document,
                        abs(document.bounds.height - height) > 0.5,
                        let (_, moved) = position.measuredRow(identity: anchor.identity, in: self),
                        abs(self.convert(self.bounds, to: nil).maxY - moved.maxY - anchor.offset)
                            > 0.5
                    {
                        self.pending?.remainingReflows -= 1
                        self.attemptCorrection()
                        return
                    }
                }
                self.pending = nil
                self.stopDocumentObservation()
                self.wantsCapture = false
            }
        }

        private func observeDocument(_ document: NSView?) {
            stopDocumentObservation()
            guard let document else { return }
            observedDocument = document
            priorDocumentNotifications = document.postsFrameChangedNotifications
            document.postsFrameChangedNotifications = true
            documentObservation = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: document, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.attemptCorrection() }
            }
        }

        private func stopDocumentObservation() {
            if let documentObservation {
                NotificationCenter.default.removeObserver(documentObservation)
            }
            documentObservation = nil
            if let observedDocument {
                observedDocument.postsFrameChangedNotifications = priorDocumentNotifications
            }
            observedDocument = nil
        }

        private func boundsChanged() {
            guard active, let scroll, self.clip === scroll.contentView, scroll.window === window,
                scroll.contentView.bounds.origin != lastOrigin
            else { return }
            lastOrigin = scroll.contentView.bounds.origin
            guard !applyingCorrection else { return }
            if pending != nil
                || (restorationQueued && realize != nil && position?.snapshot?.anchor != nil)
            {
                // Native layout and our single realization are not user gestures.
                pending?.sawMovement = true
                attemptCorrection()
                return
            }
            captureRevision &+= 1
            restorationAttempted = true
            wantsCapture = true
            queueCapture()
        }

        private func queueCapture() {
            guard !captureQueued, pending == nil else { return }
            captureQueued = true
            let ticket = lifecycle
            captureTicket &+= 1
            let request = captureTicket
            let generation = position?.generation
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lifecycle == ticket, self.captureTicket == request else {
                    return
                }
                self.captureQueued = false
                // Coalesce a burst into its latest native geometry, rather than
                // discarding the last event because an earlier callback was queued.
                guard self.active, self.window != nil, self.pending == nil,
                    let scroll = self.scroll,
                    self.clip === scroll.contentView, let position = self.position,
                    position.generation == generation, let scope = self.scope, self.isOwned(scroll)
                else { return }
                position.capture(
                    scroll, context: scope, viewport: self, requiresAnchor: self.realize != nil)
                if position.snapshot?.origin == scroll.contentView.bounds.origin {
                    self.wantsCapture = false
                }
            }
        }

        fileprivate func relinquishForReplacement() {
            active = false
            stopObserving()
        }

        func retire() {
            active = false
            stopObserving()
            model = nil
            position = nil
            scope = nil
            realize = nil
        }

        private func stopObserving() {
            lifecycle &+= 1
            restorationQueued = false
            correctionQueued = false
            captureQueued = false
            captureTicket &+= 1
            pending = nil
            wantsCapture = false
            stopDocumentObservation()
            if let boundsObservation {
                NotificationCenter.default.removeObserver(boundsObservation)
            }
            boundsObservation = nil
            if let clip { clip.postsBoundsChangedNotifications = priorBoundsNotifications }
            position?.unbind(self)
            scroll = nil
            clip = nil
            membershipObservation?.cancel()
            membershipObservation = nil
        }

        isolated deinit { stopObserving() }
    }
#endif

@MainActor
enum FoundationLibraryIndexSelection {
    struct Identity: Hashable {
        let sourceScopeKey: String
        let kind: FoundationItem.Kind
        let itemID: String
    }
    struct Context: Equatable {
        let sourceScopeKey: String
        let owner: ObjectIdentifier
        let model: ObjectIdentifier
        let clearLifetime: UUID
        let catalogScope: String
        let query: String
        let letter: String?
    }
    struct Intent {
        let identity: Identity
        let context: Context
        let snapshot: FoundationItem
    }
    struct Row: Identifiable {
        let id: Identity
        let item: FoundationItem
        let intent: Intent
    }
    struct Match {
        let item: FoundationItem
        let sourceIndex: Int
    }

    /// Only catalog-entity producers use this projection; collection occurrences
    /// retain their separate owner. Positions remain selection data, never IDs.
    struct PositionedItem: Identifiable {
        let id: Identity
        let item: FoundationItem
        let sourceIndex: Int
    }

    static func positionedItems(
        _ items: [FoundationItem], actions: FoundationLibraryActions
    ) -> [PositionedItem] {
        guard let scope = actions.catalogIdentityScope else { return [] }
        return items.enumerated().map { index, item in
            PositionedItem(
                id: Identity(sourceScopeKey: scope, kind: item.kind, itemID: item.id),
                item: item, sourceIndex: index)
        }
    }

    static func resolve(
        _ identity: Identity, in items: [FoundationItem], actions: FoundationLibraryActions
    ) -> Match? {
        guard actions.catalogIdentityScope == identity.sourceScopeKey else { return nil }
        var match: Match?
        for (index, item) in items.enumerated()
        where item.kind == identity.kind && item.id == identity.itemID {
            // A catalog callback never guesses between ambiguous occurrences.
            guard match == nil else { return nil }
            match = Match(item: item, sourceIndex: index)
        }
        return match
    }

    static func relatedDestination(
        _ target: FoundationItem, from identity: Identity, in items: [FoundationItem],
        actions: FoundationLibraryActions
    ) -> FoundationItem? {
        guard let match = resolve(identity, in: items, actions: actions) else { return nil }
        return relatedDestination(target, from: match.item)
    }

    static func context(
        model: FoundationBrowseModel, actions: FoundationLibraryActions,
        catalogScope: String, query: String, letter: String?
    ) -> Context? {
        guard let scope = actions.catalogIdentityScope else { return nil }
        return Context(
            sourceScopeKey: scope, owner: ObjectIdentifier(actions), model: ObjectIdentifier(model),
            clearLifetime: model.catalogIdentityContext, catalogScope: catalogScope,
            query: query, letter: letter)
    }

    static func intent(for item: FoundationItem, context: Context) -> Intent {
        Intent(
            identity: Identity(
                sourceScopeKey: context.sourceScopeKey, kind: item.kind, itemID: item.id),
            context: context, snapshot: item)
    }

    static func rows(in model: FoundationBrowseModel, context: Context) -> [Row] {
        model.items.map { item in
            let intent = intent(for: item, context: context)
            return Row(id: intent.identity, item: item, intent: intent)
        }
    }

    static func resolve(
        _ intent: Intent, current: Context?, model: FoundationBrowseModel,
        actions: FoundationLibraryActions
    ) -> Match? {
        guard let current, current == intent.context,
            current.owner == ObjectIdentifier(actions), current.model == ObjectIdentifier(model),
            current.clearLifetime == model.catalogIdentityContext,
            actions.catalogIdentityScope == current.sourceScopeKey,
            intent.identity.sourceScopeKey == current.sourceScopeKey,
            model.hasUniqueCatalogIdentity
        else { return nil }
        return resolve(intent.identity, in: model.items, actions: actions)
    }

    /// The existing row/menu capability seam must use the same current row fence.
    static func admits(
        _ intent: Intent, current: Context?, model: FoundationBrowseModel,
        actions: FoundationLibraryActions, isActive: Bool
    ) -> Bool {
        guard isActive else { return false }
        return admits(
            intent.snapshot,
            current: resolve(intent, current: current, model: model, actions: actions)?.item)
    }

    /// Identity may survive a metadata refresh, but an old menu must not write
    /// its captured metadata back into pins, downloads or queued item snapshots.
    static func admits(_ snapshot: FoundationItem, current: FoundationItem?) -> Bool {
        guard let current else { return false }
        return current == snapshot
    }

    /// A held related-route action may use refreshed metadata for the same target,
    /// but must not silently follow an old association after the source row changes.
    static func relatedDestination(
        _ target: FoundationItem, from intent: Intent, current: Context?,
        model: FoundationBrowseModel, actions: FoundationLibraryActions
    ) -> FoundationItem? {
        guard let match = resolve(intent, current: current, model: model, actions: actions) else {
            return nil
        }
        return relatedDestination(target, from: match.item)
    }

    static func relatedDestination(
        _ target: FoundationItem, from item: FoundationItem
    ) -> FoundationItem? {
        let related: FoundationItem?
        switch target.kind {
        case .album: related = item.relatedAlbum
        case .artist: related = item.relatedArtist
        default: related = nil
        }
        guard let related, related.kind == target.kind, related.id == target.id else { return nil }
        return related
    }

    static func trackQueue(
        _ intent: Intent, current: Context?, model: FoundationBrowseModel,
        actions: FoundationLibraryActions,
        isAvailable: (FoundationItem) -> Bool = { _ in true }
    ) -> FoundationTrackQueueSelection? {
        guard intent.identity.kind == .track,
            let match = resolve(intent, current: current, model: model, actions: actions)
        else { return nil }
        return model.trackQueue(selecting: match.sourceIndex, isAvailable: isAvailable)
    }
}

/// Geometry policy shared by native hosted rows and viewport-sized cover placeholders.
enum FoundationLibraryGridLayout {
    #if os(macOS)
        @MainActor
        static func macGridWidth(
            kind: FoundationItem.Kind, viewport: CGSize, inset: CGFloat, style: NSScroller.Style
        ) -> CGFloat? {
            guard kind == .playlist, style == .legacy else { return nil }
            // A legacy scrollbar narrows the grid and shrinks square covers. Reserve
            // its space even when those smaller rows would just fit without scrolling.
            let gutter = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
            return max(0, viewport.width - 2 * inset - gutter)
        }
    #endif

    static func rowCount(itemCount: Int, columns: Int) -> Int {
        guard itemCount > 0 else { return 0 }
        let count = max(1, columns)
        return itemCount / count + (itemCount % count == 0 ? 0 : 1)
    }

    static func itemRange(row: Int, itemCount: Int, columns: Int) -> Range<Int> {
        guard row >= 0, row < rowCount(itemCount: itemCount, columns: columns) else {
            return 0..<0
        }
        let count = max(1, columns)
        let start = row * count
        return start..<(start + min(count, itemCount - start))
    }

    static func columnCount(width: Double, accessibility: Bool, nativeIndex: Bool = false) -> Int {
        guard width.isFinite, width > 0 else { return 1 }
        let usable = max(1, width - 32 - (nativeIndex ? 22 : 0))
        let minimum = accessibility ? 240.0 : 140.0
        return max(1, Int(min(100, (usable + 18) / (minimum + 18))))
    }

    static func placeholderCount(
        width: Double, height: Double, accessibility: Bool,
        textHeight: Double, nativeIndex: Bool = false
    ) -> Int {
        guard width.isFinite, width > 0, height.isFinite, height > 0, textHeight.isFinite else {
            return columnCount(width: width, accessibility: accessibility, nativeIndex: nativeIndex)
        }
        let columns = columnCount(
            width: width, accessibility: accessibility, nativeIndex: nativeIndex)
        let usable = max(1, width - 32 - (nativeIndex ? 22 : 0))
        let cover = min(
            accessibility ? 320 : 240, max(1, (usable - Double(columns - 1) * 18) / Double(columns))
        )
        let rowHeight = cover + max(1, textHeight) + 22
        let rows = max(1, Int(min(100, ceil(height / rowHeight))))
        return min(200, columns * rows)
    }
}

/// Songs use actual display titles for both ordering and section anchors, independent of server order.
enum FoundationAlphabetAnchors {
    static func key(for item: FoundationItem) -> String {
        item.title.trimmingCharacters(in: .whitespacesAndNewlines).folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        ).lowercased()
    }

    static func sorted(_ items: [FoundationItem]) -> [FoundationItem] {
        items.sorted { lhs, rhs in
            let leftOther = letter(for: lhs) == "#"
            let rightOther = letter(for: rhs) == "#"
            if leftOther != rightOther { return leftOther }
            let order = key(for: lhs).compare(
                key(for: rhs), options: .numeric, locale: Locale(identifier: "en_US_POSIX"))
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.id == rhs.id ? lhs.kind.rawValue < rhs.kind.rawValue : lhs.id < rhs.id
        }
    }

    static func letter(for item: FoundationItem) -> String {
        guard let scalar = key(for: item).unicodeScalars.first,
            (97...122).contains(scalar.value)
        else { return "#" }
        return String(scalar).uppercased()
    }

    static let titles = ["#"] + (65...90).compactMap { UnicodeScalar($0).map { String($0) } }

    static func index(for letter: String, in items: [FoundationItem]) -> Int? {
        guard titles.contains(letter) else { return nil }
        return items.firstIndex(where: { self.letter(for: $0) == letter })
            ?? followingIndex(for: letter, in: items)
            ?? items.indices.last
    }

    static func followingIndex(for letter: String, in items: [FoundationItem]) -> Int? {
        items.firstIndex {
            let group = self.letter(for: $0)
            return group != "#" && group >= letter
        }
    }
}

/// Rail geometry is independent of table scrolling and uses one equal hit region per letter.
enum FoundationAlphabetRailGeometry {
    static func bubbleTop(index: Int, height: Double, count: Int) -> Double {
        guard count > 0, height.isFinite, height > 0 else { return 0 }
        let center = (Double(max(0, min(count - 1, index))) + 0.5) * height / Double(count)
        return min(max(0, height - 54), max(0, center - 27))
    }

    static func index(y: Double, height: Double, count: Int) -> Int? {
        guard count > 0, height.isFinite, height > 0, y.isFinite else { return nil }
        let fraction = min(1, max(0, y / height))
        return min(count - 1, Int(fraction * Double(count)))
    }
}

#if os(iOS)
    private struct FoundationAlphabetRail: View {
        let onChooseLetter: (String) -> Void
        @State private var scrubbedLetter: String?
        @GestureState private var isScrubbing = false

        var body: some View {
            GeometryReader { geometry in
                let height = min(594, max(1, geometry.size.height - 16))
                let titles = FoundationAlphabetAnchors.titles
                VStack(spacing: 0) {
                    ForEach(titles, id: \.self) { letter in
                        Text(letter)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tint)
                            .frame(maxWidth: .infinity)
                            .frame(height: height / Double(titles.count))
                            .accessibilityLabel(letter == "#" ? "Numbers and symbols" : letter)
                            .accessibilityAddTraits(.isButton)
                            .accessibilityIdentifier("library-alphabet-letter-" + letter)
                            .accessibilityAction { onChooseLetter(letter) }
                    }
                }
                .frame(width: geometry.size.width, height: height)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($isScrubbing) { _, active, _ in active = true }
                        .onChanged { value in
                            guard
                                let index = FoundationAlphabetRailGeometry.index(
                                    y: value.location.y, height: height, count: titles.count)
                            else { return }
                            let letter = titles[index]
                            guard scrubbedLetter != letter else { return }
                            scrubbedLetter = letter
                            onChooseLetter(letter)
                        }
                        .onEnded { _ in scrubbedLetter = nil }
                )
                .sensoryFeedback(.selection, trigger: scrubbedLetter) { old, new in
                    new != nil && old != new
                }
                .overlay(alignment: .topLeading) {
                    if isScrubbing, let scrubbedLetter,
                        let index = titles.firstIndex(of: scrubbedLetter)
                    {
                        Text(scrubbedLetter)
                            .font(.system(size: 28, weight: .semibold, design: .rounded))
                            .frame(width: 54, height: 54)
                            .glassEffect(.regular, in: Circle())
                            .offset(
                                x: -64,
                                y: FoundationAlphabetRailGeometry.bubbleTop(
                                    index: index, height: height, count: titles.count)
                            )
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .onChange(of: isScrubbing) { _, active in
                    if !active { scrubbedLetter = nil }
                }
                .onDisappear { scrubbedLetter = nil }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Section index")
                .accessibilityIdentifier("library-alphabet-rail")
                .frame(maxHeight: .infinity)
            }
        }
    }
#endif

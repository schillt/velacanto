import SwiftUI

/// Search and Library render one completed genre snapshot with context-specific native layout.
struct FoundationPrimaryGenresView: View {
    enum Context: Equatable { case cards, libraryRows }
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .headline) private var minimumCardWidth: CGFloat = 160
    @ScaledMetric(relativeTo: .headline) private var maximumCardWidth: CGFloat = 240
    @EnvironmentObject private var genres: FoundationPrimaryGenresModel
    @EnvironmentObject private var connectivity: FoundationConnectivity
    @EnvironmentObject private var actions: FoundationLibraryActions
    let library: any FoundationLibrary
    let player: FoundationPlayer
    let isActive: Bool
    let context: Context
    var openItem: ((FoundationItem) -> Void)? = nil
    @State private var query: String
    @State private var visibleCount = 50
    @State private var openedGenre: FoundationItem?
    @State private var visible = false
    @State private var requestedRetry: FoundationPrimaryGenreIndex.Scope?
    @State private var pageDemand = FoundationCatalogPageDemand()

    init(
        library: any FoundationLibrary, player: FoundationPlayer, isActive: Bool,
        context: Context, initialQuery: String = "", openItem: ((FoundationItem) -> Void)? = nil
    ) {
        self.library = library
        self.player = player
        self.isActive = isActive
        self.context = context
        self.openItem = openItem
        _query = State(initialValue: initialQuery)
    }

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: minimumCardWidth, maximum: maximumCardWidth), spacing: 12)]
    }

    var body: some View {
        let page = genres.visiblePrefix(
            query: query, count: visibleCount, localOnly: connectivity.localOnly)
        let retry =
            isActive && visible && scenePhase == .active && connectivity.isConnected
                && requestedRetry == library.primaryGenreIndexScope ? requestedRetry : nil
        Group {
            if context == .libraryRows {
                List {
                    status(isEmpty: page.items.isEmpty)
                    ForEach(page.items, id: \.genreIdentity) { item in
                        FoundationGenrePresentation(
                            genre: item, library: library, player: player,
                            isActive: isActive && visible, context: .libraryRow,
                            open: { open(item) }, navigate: { open($0) }
                        )
                        .foundationLibraryListRow()
                    }
                    more(hasMore: page.nextStartIndex != nil)
                }
                .foundationBottomChromeListClearance()
                .listStyle(.plain)
                .accessibilityIdentifier("library-index-genre")
                #if os(iOS)
                    .searchable(
                        text: $query, placement: .navigationBarDrawer(displayMode: .automatic),
                        prompt: "Search genres")
                #endif
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        status(isEmpty: page.items.isEmpty)
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(page.items, id: \.genreIdentity) { item in
                                FoundationGenrePresentation(
                                    genre: item, library: library, player: player,
                                    isActive: isActive && visible, context: .card,
                                    open: { open(item) }
                                )
                                .contextMenu {
                                    FoundationItemMenu(
                                        item: item, actions: actions, initialFavorite: nil,
                                        open: { open(item) })
                                }
                            }
                        }
                        more(hasMore: page.nextStartIndex != nil)
                    }.padding(.horizontal).padding(.bottom)
                        .foundationBottomChromeEndPadding()
                }
                .foundationBottomChromeScrollClearance()
            }
        }
        .onScrollPhaseChange { _, phase in
            $pageDemand.requestPageOnScroll(
                to: phase,
                active: isActive && visible && scenePhase == .active, allowsNetwork: true,
                isLoading: false, hasError: false)
        }
        #if os(iOS)
            .refreshable { await refreshSavedGenres() }
        #endif
        .foundationGenreDemand(scope: library.primaryGenreIndexScope, active: isActive && visible)
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .task(id: retry) {
            if let retry {
                await genres.checkOnDemand(scope: retry, allowsNetwork: true, refresh: true)
            }
            if !Task.isCancelled { requestedRetry = nil }
        }
        .onChange(of: query) { _, _ in visibleCount = 50 }
        .onChange(of: genres.publicationRevision) { _, _ in visibleCount = 50 }
        .foundationCollectionDestination(
            item: $openedGenre, library: library, player: player, isActive: isActive)
    }

    private func refreshSavedGenres() async {
        guard isActive, visible else { return }
        visibleCount = 50
        guard scenePhase == .active else { return }
        await genres.checkOnDemand(
            scope: library.primaryGenreIndexScope, allowsNetwork: connectivity.isConnected,
            refresh: true)
    }

    @ViewBuilder private func status(isEmpty: Bool) -> some View {
        if genres.record != nil, genres.isBuilding {
            ProgressView("Updating genres…")
        } else if genres.record != nil, let error = genres.errorMessage {
            Text(error).foregroundStyle(.secondary)
        }
        if genres.record == nil {
            if connectivity.localOnly {
                Text("Connect to load genres.").foregroundStyle(.secondary)
            } else if let error = genres.errorMessage {
                Text(error).foregroundStyle(.secondary)
            } else if !genres.isSupported {
                Text("Genres aren’t available for this library.").foregroundStyle(.secondary)
            } else if genres.isBuilding {
                if let total = genres.totalSongs {
                    ProgressView(
                        "Preparing genres…", value: Double(genres.processedSongs),
                        total: Double(max(1, total)))
                    Text("\(genres.processedSongs) of \(total) songs checked")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ProgressView("Preparing genres…")
                }
            } else if genres.canRetryPreparation {
                Text("Genre preparation was interrupted.").foregroundStyle(.secondary)
            } else {
                Text("Waiting to prepare genres.")
                    .foregroundStyle(.secondary)
            }
        } else if isEmpty {
            Text(
                !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "No genres match your search."
                    : (connectivity.localOnly
                        ? "No downloaded music in these genres." : "No genres found.")
            )
            .foregroundStyle(.secondary)
        }
        if connectivity.isConnected, genres.canRetryPreparation {
            Button("Try Again") { requestedRetry = library.primaryGenreIndexScope }
                .disabled(requestedRetry != nil)
                .accessibilityIdentifier("primary-genres-retry")
        }
    }

    @ViewBuilder private func more(hasMore: Bool) -> some View {
        if hasMore {
            FoundationPaginationFooter(
                demand: $pageDemand, isLoading: false,
                isEnabled: isActive && visible && scenePhase == .active,
                hasError: false
            ) {
                guard !Task.isCancelled else { return }
                visibleCount += 50
            }
            .id("\(query)-\(genres.publicationRevision)")
        }
    }

    private func open(_ item: FoundationItem) {
        if let openItem { openItem(item) } else { openedGenre = item }
    }
}

private struct FoundationGenreDemand: ViewModifier {
    @EnvironmentObject private var genres: FoundationPrimaryGenresModel
    @EnvironmentObject private var connectivity: FoundationConnectivity
    @Environment(\.scenePhase) private var scenePhase
    let scope: FoundationPrimaryGenreIndex.Scope?
    let active: Bool

    func body(content: Content) -> some View {
        let demand = active && scenePhase == .active && connectivity.isConnected ? scope : nil
        content.task(id: demand) {
            guard let demand else { return }
            await genres.checkOnDemand(scope: demand, allowsNetwork: true)
        }
    }
}

extension View {
    func foundationGenreDemand(scope: FoundationPrimaryGenreIndex.Scope?, active: Bool) -> some View
    {
        modifier(FoundationGenreDemand(scope: scope, active: active))
    }
}

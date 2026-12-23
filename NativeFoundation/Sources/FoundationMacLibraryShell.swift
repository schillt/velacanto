import SwiftUI

#if os(macOS)
    import Combine

    struct FoundationMacScrolledHeaderPreference: PreferenceKey {
        static let defaultValue: [String: Bool] = [:]
        static func reduce(value: inout [String: Bool], nextValue: () -> [String: Bool]) {
            value.merge(nextValue(), uniquingKeysWith: { _, newest in newest })
        }
    }

    enum FoundationMacLayout {
        static let sidebarRowHeight: CGFloat = 36
        static let transportContentHeight: CGFloat = 48
        static let catalogHorizontalInset: CGFloat = 24
        static let minimumSidebarWidth: CGFloat = 170
        static let defaultSidebarWidth: CGFloat = 254
        static let defaultInspectorWidth: CGFloat = 316
        // Includes the fixed transport groups, shell margins and a usable artwork/title area.
        static let minimumDetailWidth: CGFloat = 480
        static let minimumInspectorWidth: CGFloat = 280
        static let maximumInspectorWidth: CGFloat = 460
        static let minimumWindowWidth: CGFloat = 760
        static var minimumSplitWidth: CGFloat { minimumSidebarWidth + minimumDetailWidth }
        static var minimumInspectingWindowWidth: CGFloat {
            minimumSplitWidth + minimumInspectorWidth
        }
    }

    /// Fixed icon geometry keeps bitmap and symbol destinations aligned in compact native rows.
    struct FoundationMacSidebarLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 10) {
                configuration.icon.frame(width: 20, height: 20)
                configuration.title
            }
        }
    }

    /// Keep the native playlist glyph until the shared artwork loader supplies an image.
    struct FoundationMacSidebarPlaylistArtwork: View {
        let item: FoundationItem
        let library: any FoundationLibrary
        let isActive: Bool
        @State private var loadedImage: Image?

        var body: some View {
            ZStack {
                FoundationCatalogArtwork(
                    item: item, library: library, isActive: isActive, size: 20,
                    cornerRadius: 4, loadedImage: $loadedImage
                )
                .opacity(loadedImage == nil ? 0 : 1)
                if loadedImage == nil {
                    Image(systemName: "music.note.list").font(.system(size: 18))
                }
            }
            .frame(width: 20, height: 20)
            .accessibilityHidden(true)
        }
    }

    struct FoundationMacNavigationItem: Hashable {
        var item: FoundationItem
        let headerOwnerID = UUID().uuidString

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.headerOwnerID == rhs.headerOwnerID }
        func hash(into hasher: inout Hasher) {
            hasher.combine(headerOwnerID)
        }
    }

    @MainActor
    final class FoundationMacNavigation: ObservableObject {
        @Published var path: [FoundationMacNavigationItem] = []

        func open(_ item: FoundationItem) { path.append(.init(item: item)) }
        func returnToRoot() { path.removeAll() }

        /// Incoming Handoff is a destination, not a local collection-binding change.
        /// Replace the live stack directly even when its root has no such binding.
        func continueBrowsing(_ item: FoundationItem) { path = [.init(item: item)] }

        func updatePlaylistTitle(id: String, name: String) {
            for index in path.indices
            where path[index].item.kind == .playlist && path[index].item.id == id {
                path[index].item.title = name
            }
        }
    }

    private struct FoundationMacNavigationKey: EnvironmentKey {
        static let defaultValue: FoundationMacNavigation? = nil
    }

    private struct FoundationMacHeaderOwnerKey: EnvironmentKey {
        static let defaultValue = ""
    }

    extension EnvironmentValues {
        var foundationMacHeaderOwnerID: String {
            get { self[FoundationMacHeaderOwnerKey.self] }
            set { self[FoundationMacHeaderOwnerKey.self] = newValue }
        }
        var foundationMacNavigation: FoundationMacNavigation? {
            get { self[FoundationMacNavigationKey.self] }
            set { self[FoundationMacNavigationKey.self] = newValue }
        }
    }
    import AppKit
#endif

#if os(macOS)

    /// Each visible detail route owns its vertical scroll chrome, independent of content type.
    private struct FoundationMacScrollChrome: ViewModifier {
        @Environment(\.foundationMacHeaderOwnerID) private var ownerID
        @State private var scrolled = false
        @State private var visible = false

        func body(content: Content) -> some View {
            content
                .scrollEdgeEffectHidden(true, for: .top)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top > 1
                } action: { _, value in
                    scrolled = value
                }
                .preference(
                    key: FoundationMacScrolledHeaderPreference.self,
                    value: [ownerID: visible && scrolled]
                )
                .onChange(of: ownerID) { _, _ in scrolled = false }
                .onAppear { visible = true }
                .onDisappear { visible = false }
        }
    }

    /// Native presentation only. The caller owns loading, playback and destination content.
    struct FoundationMacLibraryShell<
        Content: View, MiniPlayer: View, LibrarySidebar: View, Profile: View, Destination: View
    >: View {
        @Environment(\.foundationReduceTransparency) private var reduceTransparency
        @Environment(\.foundationReduceMotion) private var reduceMotion
        @Binding var selection: FoundationDestination
        @Binding var searchQuery: String
        let searchActivation: Int
        let libraryNavigationID: String
        let navigationRevision: Int
        @ObservedObject var navigation: FoundationMacNavigation
        @FocusState private var searchFocused: Bool
        @State private var columnVisibility = NavigationSplitViewVisibility.all
        @State private var sidebarWidth = FoundationMacLayout.defaultSidebarWidth
        private var rootHeaderOwnerID: String {
            "root-\(selection.rawValue)-\(libraryNavigationID)-\(navigationRevision)"
        }
        @Environment(\.foundationHandoff) private var handoff
        @Binding var playbackInset: CGFloat
        let showsMiniPlayer: Bool
        private let homeIconSize: CGFloat = 18
        private let content: (FoundationDestination) -> Content
        private let miniPlayer: () -> MiniPlayer
        private let librarySidebar: () -> LibrarySidebar
        private let profile: () -> Profile
        private let activateSearch: () -> Void
        private let submitSearch: () -> Void
        private let catalogPageCache: FoundationCatalogPageCache?
        @EnvironmentObject private var connectivity: FoundationConnectivity
        private let destination: (FoundationItem) -> Destination

        init(
            selection: Binding<FoundationDestination>,
            searchQuery: Binding<String>, searchActivation: Int, libraryNavigationID: String,
            navigationRevision: Int, navigation: FoundationMacNavigation,
            playbackInset: Binding<CGFloat>,
            showsMiniPlayer: Bool, catalogPageCache: FoundationCatalogPageCache? = nil,
            @ViewBuilder content: @escaping (FoundationDestination) -> Content,
            @ViewBuilder miniPlayer: @escaping () -> MiniPlayer,
            @ViewBuilder librarySidebar: @escaping () -> LibrarySidebar,
            @ViewBuilder profile: @escaping () -> Profile,
            @ViewBuilder destination: @escaping (FoundationItem) -> Destination,
            activateSearch: @escaping () -> Void,
            submitSearch: @escaping () -> Void = {}
        ) {
            _selection = selection
            _searchQuery = searchQuery
            self.searchActivation = searchActivation
            self.libraryNavigationID = libraryNavigationID
            self.navigationRevision = navigationRevision
            self.navigation = navigation
            _playbackInset = playbackInset
            self.showsMiniPlayer = showsMiniPlayer
            self.catalogPageCache = catalogPageCache
            self.content = content
            self.miniPlayer = miniPlayer
            self.librarySidebar = librarySidebar
            self.profile = profile
            self.activateSearch = activateSearch
            self.submitSearch = submitSearch
            self.destination = destination
        }

        var body: some View {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                List {
                    Section("Browse") {
                        ForEach(
                            FoundationDestination.allCases.filter {
                                $0 != .search && $0 != .library
                            }, id: \.self
                        ) { destination in
                            Button {
                                selection = destination
                            } label: {
                                Label {
                                    Text(destination.title).font(.system(size: 14)).lineLimit(1)
                                } icon: {
                                    if destination == .home {
                                        destination.icon.resizable().scaledToFit()
                                            .frame(width: homeIconSize, height: homeIconSize)
                                    } else {
                                        destination.icon.symbolVariant(
                                            selection == destination ? .fill : .none
                                        )
                                        .font(.system(size: 18))
                                    }
                                }
                                .labelStyle(FoundationMacSidebarLabelStyle())
                                .frame(
                                    maxWidth: .infinity,
                                    minHeight: FoundationMacLayout.sidebarRowHeight,
                                    alignment: .leading
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                            .foregroundStyle(
                                selection == destination ? Color.accentColor : Color.primary
                            )
                            .accessibilityValue(selection == destination ? "Selected" : "")
                            .accessibilityIdentifier("mac-sidebar-" + String(destination.rawValue))
                        }
                    }
                    librarySidebar()
                }
                .listStyle(.sidebar)
                .toolbar(removing: .sidebarToggle)
                .environment(\.defaultMinListRowHeight, FoundationMacLayout.sidebarRowHeight)
                .labelStyle(.titleAndIcon)
                .accessibilityLabel("Main navigation")
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    profile()
                        .frame(maxWidth: .infinity)
                        .padding(10)
                        // A pane samples the scrolling rows behind it without adding
                        // the floating control's rounded refraction/highlight border.
                        .background {
                            if reduceTransparency {
                                Rectangle().fill(.background)
                            } else {
                                Rectangle().fill(.regularMaterial)
                            }
                        }
                        .overlay(alignment: .top) {
                            Divider().allowsHitTesting(false)
                        }
                }
                .navigationTitle("VelaCanto")
                .navigationSplitViewColumnWidth(
                    min: FoundationMacLayout.minimumSidebarWidth,
                    ideal: FoundationMacLayout.defaultSidebarWidth, max: 280
                )
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.width
                } action: {
                    sidebarWidth = $0
                }
            } detail: {
                NavigationStack(
                    path: Binding(
                        get: { navigation.path },
                        set: { path in
                            if path != navigation.path {
                                handoff?.navigationChangedByUser()
                                navigation.path = path
                            }
                        })
                ) {
                    content(selection)
                        .modifier(FoundationMacScrollChrome())
                        .environment(\.foundationMacHeaderOwnerID, rootHeaderOwnerID)
                        .navigationDestination(for: FoundationMacNavigationItem.self) { route in
                            destination(route.item)
                                .modifier(FoundationMacScrollChrome())
                                .environment(\.foundationMacHeaderOwnerID, route.headerOwnerID)
                        }
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    if connectivity.localOnly { FoundationOfflineStatus(cache: catalogPageCache) }
                }
                .scrollClipDisabled()
                .scrollEdgeEffectStyle(.soft, for: .top)
                .id("\(selection.rawValue)-\(libraryNavigationID)-\(navigationRevision)")
                .frame(minWidth: FoundationMacLayout.minimumDetailWidth)
            }
            // Native split navigation can retain promoted detail destinations across a
            // detail-stack identity change. Recreate that navigation owner on activation.
            .id(navigationRevision)
            .searchable(text: $searchQuery, placement: .sidebar, prompt: "Search music")
            .onSubmit(of: .search) {
                // Detail search fields keep their own submit actions and cannot flush this query.
                if searchFocused, selection == .search { submitSearch() }
            }
            .searchFocused($searchFocused)
            .onChange(of: searchActivation, initial: true) { _, activation in
                if selection == .search, activation > 0 { searchFocused = true }
            }
            .onChange(of: searchQuery) { _, _ in
                activateSearch()
            }
            .animation(
                reduceMotion ? nil : .spring(response: 0.46, dampingFraction: 0.9),
                value: columnVisibility
            )
            .frame(minWidth: FoundationMacLayout.minimumSplitWidth, minHeight: 480)
            // Album/artist routes already keep their revealed native title item mounted.
            // Other routes need a real location item, including roots without any actions.
            .toolbar {
                if navigation.path.last?.item.kind != .album,
                    navigation.path.last?.item.kind != .artist
                {
                    ToolbarItem(placement: .navigation) {
                        Text(navigation.path.last?.item.title ?? selection.title)
                            .font(.headline)
                            .lineLimit(1)
                            .accessibilityIdentifier("mac-window-location-title")
                    }.sharedBackgroundVisibility(.hidden)
                }
            }
            .toolbar(removing: .title)
            .toolbarVisibility(.visible, for: .windowToolbar)
            .toolbarBackground(.ultraThinMaterial, for: .windowToolbar)
            // The noninteractive overlay reveals frost on scroll without toggling the toolbar.
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            // Only the frost overlay depends on the active route's scroll state.
            // Crossing the top edge must not rebuild the split view and its content.
            .overlayPreferenceValue(FoundationMacScrolledHeaderPreference.self) { states in
                let owner = navigation.path.last?.headerOwnerID ?? rootHeaderOwnerID
                let headerScrolled = states[owner] ?? false
                GeometryReader { geometry in
                    Rectangle().fill(.ultraThinMaterial)
                        .frame(height: geometry.safeAreaInsets.top + 32)
                        .mask {
                            LinearGradient(
                                stops: (0...32).map { step in
                                    let progress = Double(step) / 32
                                    let eased = progress * progress * (3 - 2 * progress)
                                    return .init(
                                        color: .black.opacity(1 - eased), location: progress)
                                }, startPoint: .top, endPoint: .bottom)
                        }
                        .offset(y: -geometry.safeAreaInsets.top)
                }
                .padding(.leading, columnVisibility == .detailOnly ? 0 : sidebarWidth)
                .opacity(headerScrolled ? 1 : 0)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: headerScrolled)
                .allowsHitTesting(false)
            }
            // Anchor to the split shell, outside destinations promoted by native navigation.
            // The inspector is a sibling of this shell, so it stays outside these bounds.
            .overlay(alignment: .bottom) {
                if showsMiniPlayer {
                    miniPlayer()
                        .padding(4)
                        .background {
                            if reduceTransparency {
                                Capsule().fill(.background)
                            }
                        }
                        .glassEffect(
                            reduceTransparency ? .identity : .regular,
                            in: .capsule
                        )
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .padding(.leading, columnVisibility == .detailOnly ? 0 : sidebarWidth)
                        .onGeometryChange(for: CGFloat.self) {
                            $0.size.height
                        } action: {
                            playbackInset = $0 + 12
                        }
                }
            }
        }
    }
#endif

#if os(macOS)
    private struct FoundationMacTransportBottomInsetKey: EnvironmentKey {
        static let defaultValue = CGFloat.zero
    }

    private struct FoundationMacUsesShellToolbarKey: EnvironmentKey {
        static let defaultValue = false
    }

    extension EnvironmentValues {
        var foundationMacUsesShellToolbar: Bool {
            get { self[FoundationMacUsesShellToolbarKey.self] }
            set { self[FoundationMacUsesShellToolbarKey.self] = newValue }
        }
        var foundationMacTransportBottomInset: CGFloat {
            get { self[FoundationMacTransportBottomInsetKey.self] }
            set { self[FoundationMacTransportBottomInsetKey.self] = newValue }
        }
    }

    private struct FoundationMacTransportClearance: ViewModifier {
        @Environment(\.foundationMacTransportBottomInset) private var inset
        func body(content: Content) -> some View {
            content
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    Color.clear.frame(height: inset)
                }
                .scrollClipDisabled()
        }
    }

    enum FoundationMacLibraryRoute: Equatable {
        case overview, pinned, favorites, albums, artists, songs, genres, playlists, downloads
        case playlist(FoundationItem)
        case item(FoundationItem)

        var identity: String {
            switch self {
            case .overview: "overview"
            case .pinned: "pinned"
            case .favorites: "favorites"
            case .albums: "albums"
            case .artists: "artists"
            case .songs: "songs"
            case .genres: "genres"
            case .playlists: "playlists"
            case .downloads: "downloads"
            case .playlist(let item): "playlist-" + item.id
            case .item(let item): item.kind.rawValue + "-" + item.id
            }
        }
    }

    struct FoundationMacActions {
        let navigate: (FoundationDestination) -> Void
        let togglePlayback: () -> Void
        let previous: () -> Void
        let next: () -> Void
        let queue: () -> Void
        let lyrics: () -> Void
        let hasSelection: Bool
        let canAdvance: Bool
        let canShowLyrics: Bool
    }

    private struct FoundationMacActionsKey: FocusedValueKey {
        typealias Value = FoundationMacActions
    }

    extension FocusedValues {
        var foundationMacActions: FoundationMacActions? {
            get { self[FoundationMacActionsKey.self] }
            set { self[FoundationMacActionsKey.self] = newValue }
        }
    }

    struct FoundationMacCommands: Commands {
        @FocusedValue(\.foundationMacActions) private var actions

        var body: some Commands {
            SidebarCommands()
            CommandMenu("Navigate") {
                ForEach(FoundationDestination.allCases, id: \.self) { destination in
                    Button(destination.title) { actions?.navigate(destination) }
                        .keyboardShortcut(
                            KeyEquivalent(Character(String(destination.rawValue + 1)))
                        )
                        .disabled(actions == nil)
                }
                Divider()
                Button("Search") { actions?.navigate(.search) }.keyboardShortcut("f")
                    .disabled(actions == nil)
            }
            CommandMenu("Playback") {
                Button("Play / Pause") { actions?.togglePlayback() }
                    .keyboardShortcut("p", modifiers: [.command, .option])
                    .disabled(actions?.hasSelection != true)
                Button("Previous Track") { actions?.previous() }.keyboardShortcut(.leftArrow)
                    .disabled(actions?.hasSelection != true)
                Button("Next Track") { actions?.next() }.keyboardShortcut(.rightArrow)
                    .disabled(actions?.canAdvance != true)
                Divider()
                Button("Show / Hide Queue") { actions?.queue() }
                    .keyboardShortcut("u", modifiers: [.command, .option])
                    .disabled(actions == nil)
                Button("Show / Hide Lyrics") { actions?.lyrics() }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                    .disabled(actions?.canShowLyrics != true)
            }
        }
    }
#endif

#if os(macOS)
    struct FoundationMacTransport<Artwork: View>: View {
        @ObservedObject var player: FoundationPlayer
        let item: FoundationItem?
        let state: FoundationPlayer.State
        let lyricsEnabled: Bool
        let lyricsUnavailable: Bool
        let lyricsSelected: Bool
        let queueSelected: Bool
        let toggleLyrics: () -> Void
        let toggleQueue: () -> Void
        let navigate: (FoundationItem) -> Void
        let showCredits: (FoundationItem) -> Void
        @ViewBuilder let artwork: () -> Artwork

        var body: some View {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Button {
                        player.previous()
                    } label: {
                        FoundationMacPlaybackGlyph(kind: .previous).frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(item == nil).help("Previous track (⌘←)")
                    .accessibilityLabel("Previous")
                    Button {
                        player.togglePlayback()
                    } label: {
                        FoundationMacPlaybackGlyph(kind: player.wantsPlayback ? .pause : .play)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(item == nil)
                    .accessibilityLabel(player.wantsPlayback ? "Pause" : "Play")
                    .accessibilityIdentifier("foundation-mini-playback-toggle")
                    Button {
                        player.next()
                    } label: {
                        FoundationMacPlaybackGlyph(kind: .next).frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(item == nil || !player.canAdvance)
                    .help("Next track (⌘→)").accessibilityLabel("Next")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .frame(width: 156, alignment: .leading)
                Group {
                    if let item {
                        FoundationMacPlaybackTimeline(
                            player: player, item: item, state: state, navigate: navigate,
                            showCredits: showCredits, artwork: artwork
                        )
                    } else {
                        Image(nsImage: NSApplication.shared.applicationIconImage)
                            .resizable().scaledToFit().frame(width: 44, height: 44)
                            .accessibilityLabel("VelaCanto — Nothing playing")
                    }
                }
                .frame(maxWidth: .infinity, minHeight: FoundationMacLayout.transportContentHeight)
                FoundationMacTransportTools(
                    player: player, lyricsEnabled: lyricsEnabled,
                    lyricsUnavailable: lyricsUnavailable,
                    lyricsSelected: lyricsSelected, queueSelected: queueSelected,
                    toggleLyrics: toggleLyrics, toggleQueue: toggleQueue
                ).frame(width: 184)
            }
            .padding(.horizontal, 10).padding(.vertical, 2)
        }
    }

    /// A native menu keeps the artwork label in the SwiftUI layout and routes choices
    /// straight into the main content canvas, including from an existing detail page.
    @MainActor private final class FoundationMacTrackMenu: NSObject {
        let item: FoundationItem
        let navigate: (FoundationItem) -> Void
        let showCredits: (FoundationItem) -> Void

        init(
            item: FoundationItem, navigate: @escaping (FoundationItem) -> Void,
            showCredits: @escaping (FoundationItem) -> Void
        ) {
            self.item = item
            self.navigate = navigate
            self.showCredits = showCredits
        }

        func show() {
            guard let window = NSApp.currentEvent?.window ?? NSApp.mainWindow ?? NSApp.keyWindow,
                let view = window.contentView
            else { return }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            let menu = NSMenu()
            if item.relatedAlbum != nil {
                let entry = NSMenuItem(
                    title: "View Album", action: #selector(openAlbum), keyEquivalent: "")
                entry.target = self
                entry.image = NSImage(
                    systemSymbolName: "square.stack", accessibilityDescription: nil)
                menu.addItem(entry)
            }
            if item.relatedArtist != nil {
                let entry = NSMenuItem(
                    title: "View Artist", action: #selector(openArtist), keyEquivalent: "")
                entry.target = self
                entry.image = NSImage(systemSymbolName: "music.mic", accessibilityDescription: nil)
                menu.addItem(entry)
            }
            if item.kind == .track {
                if !menu.items.isEmpty { menu.addItem(.separator()) }
                let credits = NSMenuItem(
                    title: "Song Credits", action: #selector(openCredits), keyEquivalent: "")
                credits.target = self
                credits.image = NSImage(
                    systemSymbolName: "person.text.rectangle", accessibilityDescription: nil)
                menu.addItem(credits)
            }
            menu.popUp(
                positioning: nil,
                at: view.convert(window.mouseLocationOutsideOfEventStream, from: nil), in: view)
        }

        @objc private func openCredits() { showCredits(item) }

        @objc private func openAlbum() {
            if let album = item.relatedAlbum { navigate(album) }
        }

        @objc private func openArtist() {
            if let artist = item.relatedArtist { navigate(artist) }
        }
    }

    private struct FoundationMacTransportTools: View {
        @ObservedObject var player: FoundationPlayer
        let lyricsEnabled: Bool
        let lyricsUnavailable: Bool
        let lyricsSelected: Bool
        let queueSelected: Bool
        let toggleLyrics: () -> Void
        let toggleQueue: () -> Void
        @Environment(\.foundationReduceTransparency) private var reduceTransparency
        @Environment(\.foundationReduceMotion) private var reduceMotion
        @State private var volumeExpanded = false

        var body: some View {
            HStack(spacing: 8) {
                Button(action: toggleLyrics) {
                    FoundationLyricsIcon(unavailable: lyricsUnavailable).frame(
                        width: 40, height: 44
                    )
                    .contentShape(Rectangle())
                }
                .disabled(!lyricsEnabled)
                .foregroundStyle(lyricsSelected ? Color.accentColor : Color.primary)
                .help("Lyrics (⇧⌘L)")
                .accessibilityLabel(lyricsUnavailable ? "Lyrics unavailable" : "Show lyrics")
                .accessibilityAddTraits(lyricsSelected ? .isSelected : [])
                Button(action: toggleQueue) {
                    Image(systemName: "list.bullet").frame(width: 40, height: 44)
                        .contentShape(Rectangle())
                }
                .disabled(player.queue.isEmpty)
                .foregroundStyle(queueSelected ? Color.accentColor : Color.primary)
                .help("Queue (⌥⌘U)").accessibilityLabel("Show queue")
                .accessibilityAddTraits(queueSelected ? .isSelected : [])
                FoundationAirPlayPicker(player: player).frame(width: 40, height: 44)
                volumeButton
            }
            .buttonStyle(.plain)
            .opacity(volumeExpanded ? 0 : 1)
            .allowsHitTesting(!volumeExpanded)
            .accessibilityHidden(volumeExpanded)
            .overlay(alignment: .trailing) {
                if volumeExpanded {
                    HStack(spacing: 10) {
                        Slider(
                            value: Binding(
                                get: { player.playerVolume }, set: { player.playerVolume = $0 }),
                            in: 0...1
                        )
                        .frame(width: 112).accessibilityLabel("Player volume")
                        volumeButton.keyboardShortcut(.cancelAction)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background {
                        if reduceTransparency { Capsule().fill(.background) }
                    }
                    .glassEffect(reduceTransparency ? .identity : .regular, in: .capsule)
                    .fixedSize()
                    .transition(.scale(scale: 0.85, anchor: .trailing).combined(with: .opacity))
                }
            }
            .animation(
                reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.86),
                value: volumeExpanded
            )
            .onExitCommand { volumeExpanded = false }
        }

        private var volumeButton: some View {
            Button {
                volumeExpanded.toggle()
            } label: {
                Image(systemName: player.playerVolume == 0 ? "speaker.slash" : "speaker.wave.2")
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
            }
            .help(volumeExpanded ? "Hide volume" : "Show volume")
            .accessibilityLabel(volumeExpanded ? "Hide volume" : "Show volume")
            .accessibilityAddTraits(volumeExpanded ? .isSelected : [])
        }
    }

    /// Match the native symbol foreground treatment used by the surrounding glass controls.
    /// Let Button render disabled states instead of dimming the glyph a second time.
    private struct FoundationMacPlaybackGlyph: View {
        enum Kind { case previous, play, pause, next }
        let kind: Kind

        private var symbol: String {
            switch kind {
            case .previous: "backward.fill"
            case .play: "play.fill"
            case .pause: "pause.fill"
            case .next: "forward.fill"
            }
        }

        var body: some View {
            Image(systemName: symbol)
                .symbolRenderingMode(.monochrome)
                .font(.system(size: 17, weight: .semibold))
                .accessibilityHidden(true)
        }
    }

    /// The two native wait states share one deadline for each uninterrupted play request.
    struct FoundationMacPlaybackCue: Equatable {
        struct Window: Equatable {
            let entry: UUID
            let generation: UInt64
            let deadline: ContinuousClock.Instant
        }

        private(set) var window: Window?
        private var revealed = false

        mutating func observe(
            _ state: FoundationPlayer.State, wantsPlayback: Bool, entry: UUID?,
            generation: UInt64, now: ContinuousClock.Instant
        ) {
            guard wantsPlayback, let entry, state == .loading || state == .waiting else {
                window = nil
                revealed = false
                return
            }
            guard window?.entry != entry || window?.generation != generation else { return }
            window = Window(
                entry: entry, generation: generation, deadline: now.advanced(by: .seconds(3)))
            revealed = false
        }

        mutating func reveal(_ expected: Window, now: ContinuousClock.Instant) {
            guard window == expected, now >= expected.deadline else { return }
            revealed = true
        }

        func text(
            _ state: FoundationPlayer.State, subtitle: String, wantsPlayback: Bool,
            entry: UUID?, generation: UInt64
        ) -> String {
            switch state {
            case .playing: return subtitle
            case .loading, .waiting:
                guard wantsPlayback, revealed, let window, window.entry == entry,
                    window.generation == generation
                else { return subtitle }
                return state.label
            default: return state.label
            }
        }
    }

    private struct FoundationMacTrackSubtitle: View {
        let player: FoundationPlayer
        let subtitle: String
        let state: FoundationPlayer.State
        @State private var cue = FoundationMacPlaybackCue()

        var body: some View {
            let window = cue.window
            Text(
                cue.text(
                    state, subtitle: subtitle, wantsPlayback: player.wantsPlayback,
                    entry: player.selectedEntryID, generation: player.continuationGeneration)
            )
            // Observe discrete transitions, including pause/resume within one render pass.
            .onReceive(player.$state.combineLatest(player.$wantsPlayback, player.$selectedEntryID))
            {
                state, wantsPlayback, entry in
                var next = cue
                next.observe(
                    state, wantsPlayback: wantsPlayback, entry: entry,
                    generation: player.continuationGeneration, now: .now)
                if next != cue { cue = next }
            }
            .task(id: window) {
                guard let window else { return }
                do { try await Task.sleep(until: window.deadline, clock: .continuous) } catch {
                    return
                }
                guard !Task.isCancelled, cue.window == window else { return }
                cue.reveal(window, now: .now)
            }
        }
    }

    struct FoundationMacPlaybackTimeline<Artwork: View>: View {
        @ObservedObject var player: FoundationPlayer
        let item: FoundationItem
        let state: FoundationPlayer.State
        let navigate: (FoundationItem) -> Void
        let showCredits: (FoundationItem) -> Void
        @ViewBuilder let artwork: () -> Artwork
        @Environment(\.foundationReduceMotion) private var reduceMotion
        @State private var scrubbing = false
        @State private var hovering = false
        @FocusState private var focused: Bool
        @State private var keyboardFocused = false
        @State private var position = 0.0
        @State private var entryID: UUID?

        private var showsDetails: Bool { hovering || scrubbing || keyboardFocused }
        private var currentPosition: Double { scrubbing ? position : player.presentationElapsed }

        var body: some View {
            HStack(spacing: 10) {
                ZStack(alignment: .bottom) {
                    Button(action: showTrackMenu) {
                        artwork().frame(
                            width: FoundationMacLayout.transportContentHeight,
                            height: FoundationMacLayout.transportContentHeight
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .scaleEffect(showsDetails ? 0.75 : 1, anchor: .top)
                    }
                    .buttonStyle(.plain)
                    .frame(
                        width: FoundationMacLayout.transportContentHeight,
                        height: FoundationMacLayout.transportContentHeight, alignment: .top
                    )
                    .contentShape(Rectangle())
                    .disabled(!canShowTrackMenu)
                    .accessibilityLabel("Track options")
                    .help("View album, artist or song credits")
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showsDetails)
                    Text(time(currentPosition))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .opacity(showsDetails ? 1 : 0).accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Button(action: showTrackMenu) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.callout.weight(.medium)).lineLimit(1)
                            FoundationMacTrackSubtitle(
                                player: player, subtitle: item.subtitle, state: state
                            )
                            .id(ObjectIdentifier(player))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(!canShowTrackMenu)
                    .accessibilityLabel("Track options")
                    .help("View album, artist or song credits")
                    timeline
                }
            }
            .frame(height: FoundationMacLayout.transportContentHeight)
            .onChange(of: player.selectedEntryID) { _, _ in
                scrubbing = false
                entryID = nil
            }
        }

        private var timeline: some View {
            HStack(spacing: 8) {
                // The native slider and its reserved duration space never change geometry
                // on hover. Only the artwork presentation reveals the elapsed time.
                Slider(
                    value: Binding(
                        get: { min(currentPosition, max(0, player.duration)) },
                        set: { position = $0 }),
                    in: 0...max(1, player.duration),
                    onEditingChanged: { editing in
                        if editing {
                            position = player.presentationElapsed
                            entryID = player.selectedEntryID
                            scrubbing = true
                        } else {
                            if scrubbing, let entryID {
                                player.seek(to: position, entryID: entryID)
                            }
                            scrubbing = false
                            entryID = nil
                        }
                    }
                )
                .disabled(player.selectedEntryID == nil || player.duration <= 0)
                .tint(.primary)
                .sliderThumbVisibility(showsDetails ? .visible : .hidden)
                .focused($focused)
                .accessibilityLabel("Playback position")
                .accessibilityValue(
                    "\(time(player.presentationElapsed)) of \(time(player.duration))")
                Text(time(player.duration)).frame(width: 44, alignment: .trailing)
                    .opacity(showsDetails ? 1 : 0).accessibilityHidden(true)
            }
            .frame(height: 14)
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            .onHover {
                hovering = $0
                if $0 { keyboardFocused = false }
            }
            .onChange(of: focused) { _, focused in keyboardFocused = focused && !hovering }
        }

        private var canShowTrackMenu: Bool {
            item.kind == .track || item.relatedAlbum != nil || item.relatedArtist != nil
        }

        private func showTrackMenu() {
            let menu = FoundationMacTrackMenu(
                item: item, navigate: navigate, showCredits: showCredits)
            withExtendedLifetime(menu) { menu.show() }
        }

        private func time(_ value: Double) -> String {
            guard value.isFinite, value >= 0 else { return "—" }
            return "\(Int(value) / 60):\(String(format: "%02d", Int(value) % 60))"
        }
    }
#endif

#if os(macOS)
    /// Let a vertical wheel gesture over a shelf reach its enclosing page.
    private struct FoundationMacCarouselWheelRouting: NSViewRepresentable {
        func makeNSView(context: Context) -> FoundationMacCarouselWheelView {
            FoundationMacCarouselWheelView()
        }
        func updateNSView(_ view: FoundationMacCarouselWheelView, context: Context) {}
        static func dismantleNSView(_ view: FoundationMacCarouselWheelView, coordinator: ()) {
            view.stopMonitoring()
        }
    }

    private final class FoundationMacCarouselWheelView: NSView {
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) {
                [weak self] event in
                let handled = MainActor.assumeIsolated {
                    guard let self, event.window === self.window,
                        !event.modifierFlags.contains(.shift),
                        abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX),
                        self.bounds.contains(self.convert(event.locationInWindow, from: nil))
                    else { return false }
                    var ancestor = self.superview
                    while let view = ancestor {
                        if let scroll = view as? NSScrollView,
                            let document = scroll.documentView,
                            document.bounds.height > scroll.contentView.bounds.height + 1
                        {
                            scroll.scrollWheel(with: event)
                            return true
                        }
                        ancestor = view.superview
                    }
                    return false
                }
                return handled ? nil : event
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
#endif

private struct FoundationMacShelfUnderlap: ViewModifier {
    let horizontalInset: CGFloat
    let contentInset: CGFloat
    @ViewBuilder func body(content: Content) -> some View {
        #if os(macOS)
            content
                .background(FoundationMacCarouselWheelRouting())
                .contentMargins(.horizontal, contentInset, for: .scrollContent)
                .padding(.horizontal, -horizontalInset)
                .scrollClipDisabled()
                .clipShape(FoundationHorizontalShelfClip())
        #else
            content
                // Move the viewport to the page edge without moving its first item.
                // Zero-inset callers already own their content padding.
                .contentMargins(.horizontal, horizontalInset, for: .scrollContent)
                .padding(.horizontal, -horizontalInset)
                .scrollClipDisabled()
                .clipShape(FoundationHorizontalShelfClip())
        #endif
    }
}

/// Permit lateral artwork underlap without painting into adjacent vertical shelves.
/// The extra viewport on each side covers page padding and native side controls;
/// it changes drawing only, leaving scroll gestures and control hit regions intact.
private struct FoundationHorizontalShelfClip: Shape {
    func path(in rect: CGRect) -> Path {
        Path(rect.insetBy(dx: -rect.width, dy: 0))
    }
}

extension View {
    /// Keep Favorites aligned with its detail column while forwarding vertical wheel input.
    @ViewBuilder func foundationMacContainedShelf() -> some View {
        #if os(macOS)
            self.background(FoundationMacCarouselWheelRouting())
                .scrollClipDisabled(false)
        #else
            self
        #endif
    }

    func foundationMacShelfUnderlap(horizontalInset: CGFloat = 16, contentInset: CGFloat = 16)
        -> some View
    {
        modifier(
            FoundationMacShelfUnderlap(horizontalInset: horizontalInset, contentInset: contentInset)
        )
    }
}

#if os(macOS)
    private struct FoundationMacHorizontalShelfGeometry: Equatable {
        let offset: CGFloat
        let minimum: CGFloat
        let maximum: CGFloat
        let viewport: CGFloat

        init(_ geometry: ScrollGeometry, layoutDirection: LayoutDirection) {
            let left =
                layoutDirection == .leftToRight
                ? geometry.contentInsets.leading : geometry.contentInsets.trailing
            let right =
                layoutDirection == .leftToRight
                ? geometry.contentInsets.trailing : geometry.contentInsets.leading
            offset = geometry.contentOffset.x
            minimum = -left
            maximum = max(
                minimum, geometry.contentSize.width + right - geometry.containerSize.width)
            viewport = geometry.containerSize.width
        }

        var canScroll: Bool {
            offset.isFinite && minimum.isFinite && maximum.isFinite && viewport.isFinite
                && viewport > 0 && maximum - minimum > 1
        }
    }

    /// Each shelf owns its geometry without publishing every wheel/trackpad update.
    @MainActor
    private final class FoundationMacHorizontalShelfGeometryCache {
        var current: FoundationMacHorizontalShelfGeometry?
    }

    private struct FoundationMacHorizontalShelfInput: ViewModifier {
        private enum Focus: Hashable {
            case shelf
        }

        @Environment(\.layoutDirection) private var layoutDirection
        @State private var position = ScrollPosition(idType: Never.self)
        @State private var geometryCache = FoundationMacHorizontalShelfGeometryCache()
        @State private var canScroll = false
        @FocusState private var focus: Focus?

        func body(content: Content) -> some View {
            content
                .scrollPosition($position)
                .onScrollGeometryChange(for: FoundationMacHorizontalShelfGeometry.self) {
                    geometry in
                    FoundationMacHorizontalShelfGeometry(geometry, layoutDirection: layoutDirection)
                } action: { _, geometry in
                    geometryCache.current = geometry
                    if canScroll != geometry.canScroll {
                        canScroll = geometry.canScroll
                    }
                }
                .focusable(canScroll, interactions: .activate)
                .focused($focus, equals: .shelf)
                .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
                    scroll(for: press)
                }
        }

        private func scroll(for press: KeyPress) -> KeyPress.Result {
            // Descendant controls and modified shortcuts keep their native dispatch.
            guard focus == .shelf,
                press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty,
                let geometry = geometryCache.current, geometry.canScroll
            else { return .ignored }

            let requested = position.isPositionedByUser ? nil : position.x
            let current = min(max(requested ?? geometry.offset, geometry.minimum), geometry.maximum)
            let direction: CGFloat = press.key == .rightArrow ? 1 : -1
            // Keep part of the previous viewport visible and clamp both end positions.
            let target = min(
                max(current + direction * geometry.viewport * 0.8, geometry.minimum),
                geometry.maximum)
            guard target.isFinite, abs(target - current) > 0.5 else { return .ignored }
            position.scrollTo(x: target)
            return .handled
        }
    }
#endif

extension View {
    /// Hide horizontal overflow indicators even when macOS detects a mouse.
    @ViewBuilder func foundationHorizontalScrollIndicators() -> some View {
        #if os(macOS)
            self.scrollIndicators(.never, axes: .horizontal)
                .modifier(FoundationMacHorizontalShelfInput())
        #else
            self.scrollIndicators(.hidden)
        #endif
    }
}

extension View {
    @ViewBuilder func foundationMacTransportClearance() -> some View {
        #if os(macOS)
            self.modifier(FoundationMacTransportClearance())
        #else
            self
        #endif
    }
}

// Mac ellipsis buttons communicate their menu without an extra disclosure arrow.
extension View {
    @ViewBuilder func foundationEllipsisMenuIndicator() -> some View {
        #if os(macOS)
            self.menuIndicator(.hidden)
        #else
            self
        #endif
    }
}

// Carousel items reach the Mac content edges; mobile keeps its existing inset.
extension View {
    @ViewBuilder func foundationCarouselContentPadding() -> some View {
        #if os(macOS)
            self
        #else
            self.padding(.horizontal, 16)
        #endif
    }
}

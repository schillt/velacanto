import Observation
import SwiftUI

/// A replaced natural layout retires its old target; chrome padding is not part
/// of this identity, so a resize can preserve the same already-visible footer.
struct FoundationHomeNaturalExtent: Hashable {
    let widthPixels: Int
    let heightPixels: Int

    init?(size: CGSize, displayScale: CGFloat) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
            displayScale.isFinite, displayScale > 0
        else { return nil }
        let scale = max(1, displayScale)
        let width = (size.width * scale).rounded()
        let height = (size.height * scale).rounded()
        guard width.isFinite, height.isFinite, width > 0, height > 0,
            width < CGFloat(Int.max), height < CGFloat(Int.max)
        else { return nil }
        widthPixels = Int(width)
        heightPixels = Int(height)
    }
}

/// Only independent natural extent changes advance this invalidation revision.
struct FoundationHomeNaturalLayout {
    private(set) var extent: FoundationHomeNaturalExtent?
    private(set) var revision: UInt64 = 0

    mutating func update(_ next: FoundationHomeNaturalExtent?) {
        guard extent != next else { return }
        extent = next
        revision &+= 1
    }
}

/// Home composes independently owned, visible catalog sections around the existing player.
struct FoundationHomeView<Profile: View>: View {
    @EnvironmentObject private var connectivity: FoundationConnectivity
    @EnvironmentObject private var primaryGenres: FoundationPrimaryGenresModel
    let profile: Profile
    let library: any FoundationLibrary
    let player: FoundationPlayer
    @ObservedObject var recentTracks: FoundationBrowseModel
    @ObservedObject var favorites: FoundationBrowseModel
    @ObservedObject var recentAlbums: FoundationBrowseModel
    @ObservedObject var genreFeeds: FoundationHomeGenreFeeds
    let isActive: Bool
    var hasQueue = false
    var accountLibrary: (any FoundationLibrary)? = nil
    @State private var isVisible = false
    @State private var collectionOperationOwner = UUID()
    @State private var refreshRevision = 0
    #if os(macOS)
        @State private var motion = FoundationHomeMotion()
    #endif
    @State private var showingPlayer = false
    @State private var openedItem: FoundationItem?
    @State private var showingGenreIndex = false
    @EnvironmentObject private var actions: FoundationLibraryActions
    #if os(iOS)
        @Environment(\.foundationBottomChromeGeometry) private var bottomChrome
        @Environment(\.displayScale) private var displayScale
        @State private var nativeBottomInset: CGFloat?
        #if DEBUG
            @State private var nativeAtEnd = false
            @State private var nativeCorrectionCount = 0
        #endif
        @State private var naturalLayout = FoundationHomeNaturalLayout()
        @State private var idleEndPreserver = FoundationHomeIdleEndPreserver()
        @State private var offeredViewport: CGRect?
    #endif

    var body: some View {
        homeScrollViewport
            .environment(\.foundationCollectionOperationOwner, collectionOperationOwner)
            .foundationCollectionOutcomePresentation(owner: collectionOperationOwner)
            .onAppear {
                isVisible = true
                #if DEBUG
                    FoundationTrace.event("ui origin=home appeared")
                #endif
            }
            .onDisappear {
                actions.cancelQueueAdditionOwned(by: collectionOperationOwner)
                isVisible = false
                #if os(iOS)
                    idleEndPreserver.attach(nil)
                #endif
                #if DEBUG
                    FoundationTrace.event("ui origin=home disappeared")
                #endif
            }
            .onChange(of: connectivity.successfulRetryRevision) { _, _ in
                guard isActive else { return }
                recentTracks.request(.refresh)
                favorites.request(.refresh)
                recentAlbums.request(.refresh)
                refreshRevision += 1
                genreFeeds.requestRefresh()
            }
            .onChange(of: library.primaryGenreIndexScope, initial: true) { _, scope in
                genreFeeds.bind(scope)
            }
            .foundationHeader("Home", profile: profile)
            .navigationDestination(isPresented: $showingGenreIndex) {
                FoundationPrimaryGenresView(
                    library: library, player: player, isActive: isActive, context: .libraryRows
                ).foundationCatalogHeader("Genres")
            }
            #if DEBUG
                .onChange(of: showingPlayer) { _, presented in
                    FoundationTrace.event(
                        presented
                            ? "ui origin=home player=presented" : "ui origin=home player=dismissed")
                }
            #endif
            .foundationPlayerCover(isPresented: $showingPlayer, player: player) {
                FoundationPlayerView(player: player, library: accountLibrary ?? library)
            }
            .foundationCollectionDestination(
                item: $openedItem, library: library, player: player, isActive: isActive)
    }

    private var homeScrollViewport: some View {
        homeScrollView
            #if os(iOS)
                .onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .global)
                } action: {
                    offeredViewport = $0
                }
            #endif
    }

    private var homeScrollView: some View {
        ScrollView {
            #if os(iOS)
                naturalContent
                    .onGeometryChange(for: FoundationHomeNaturalExtent?.self) {
                        [scale = displayScale] proxy in
                        FoundationHomeNaturalExtent(size: proxy.size, displayScale: scale)
                    } action: {
                        naturalLayout.update($0)
                    }
                    .background {
                        FoundationHomeIdleEndBridge(
                            owner: idleEndPreserver, chrome: bottomChrome?.accessory,
                            revision: naturalLayout.revision, displayScale: displayScale,
                            enabled: isActive && isVisible && hasQueue
                                && naturalLayout.extent != nil
                        )
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                    .foundationBottomChromeEndPadding()
                    #if DEBUG
                        .modifier(FoundationHomeReboundContentProbe())
                    #endif
            #else
                naturalContent
            #endif
        }
        .refreshable {
            guard isActive, !connectivity.localOnly else { return }
            recentTracks.request(.refresh)
            favorites.request(.refresh)
            recentAlbums.request(.refresh)
            refreshRevision += 1
            genreFeeds.requestRefresh()
        }
        .swipeActionsContainer()
        .accessibilityIdentifier("foundation-home-scroll")
        .foundationBottomChromeScrollClearance()
        #if os(macOS)
            .environment(\.foundationHomeMotion, motion)
            .onScrollPhaseChange { _, phase in motion.setMoving(phase != .idle) }
            .onDisappear { motion.setMoving(false) }
        #endif
        #if DEBUG && os(iOS) && targetEnvironment(simulator)
            .environment(\.foundationChromeUIContext, "home")
        #endif
        #if os(iOS)
            .onScrollGeometryChange(for: FoundationHomeGeometryEvent.self) {
                FoundationHomeGeometryEvent($0)
            } action: { _, value in
                if nativeBottomInset != value.bottom { nativeBottomInset = value.bottom }
                idleEndPreserver.observe()
                #if DEBUG
                    updateIdleEndDiagnostic()
                #endif
            }
            .onScrollPhaseChange { previous, current, context in
                #if DEBUG
                    FoundationHomeReboundDiagnostic.shared?.phase(
                        from: previous, to: current, geometry: context.geometry)
                #endif
                idleEndPreserver.phaseChanged(current)
                #if DEBUG
                    updateIdleEndDiagnostic()
                    FoundationHomeReboundDiagnostic.shared?.phaseFinished(current)
                #endif
            }
            #if DEBUG
                .onChange(of: clearanceDiagnostic, initial: true) { _, value in
                    FoundationHomeReboundDiagnostic.shared?.clearance(value)
                }
            #endif
        #endif
        #if DEBUG && os(iOS)
            .modifier(FoundationHomeReboundViewportProbe(isActive: isActive))
        #endif
        #if DEBUG && os(iOS) && targetEnvironment(simulator)
            .modifier(FoundationHomeScrollBoundaryProbe(clearance: clearanceDiagnostic))
        #endif
    }

    #if DEBUG && os(iOS)
        private func updateIdleEndDiagnostic() {
            let atEnd = idleEndPreserver.isAtEnd
            if nativeAtEnd != atEnd { nativeAtEnd = atEnd }
            let count = idleEndPreserver.correctionCount
            if nativeCorrectionCount != count { nativeCorrectionCount = count }
        }

        private var clearanceDiagnostic: FoundationHomeClearanceDiagnostic {
            .init(
                host: bottomChrome?.host, accessory: bottomChrome?.accessory,
                nativeBottomInset: nativeBottomInset,
                reserve: bottomChrome?.clearance(
                    nativeBottomInset: nativeBottomInset, displayScale: displayScale) ?? 0,
                hasQueue: hasQueue,
                nativeAtEnd: nativeAtEnd, correctionCount: nativeCorrectionCount,
                naturalHeight: naturalLayout.extent.map {
                    CGFloat($0.heightPixels) / max(1, displayScale)
                }, offeredViewport: offeredViewport, boundedHeight: nil)
        }
    #endif

    private var naturalContent: some View {
        LazyVStack(alignment: .leading, spacing: 28) {
            FoundationFeatureIntroductionOffer(
                sync: actions.pinSync,
                isActive: isActive && isVisible && !connectivity.localOnly)
            if connectivity.hasConnectionIssue
                || [recentTracks, favorites, recentAlbums].contains(
                    where: \.hasConnectionIssue)
            {
                FoundationOfflineNotice()
            }
            #if os(macOS)
                // Keep the bounded previews mounted together. The combined history
                // block stays measurable even when there is no continuation card.
                VStack(alignment: .leading, spacing: 28) {
                    listeningHistory.modifier(FoundationHomeAlbumVisibility())
                    favoriteCollections.modifier(FoundationHomeAlbumVisibility())
                    recentAlbumShelf.modifier(FoundationHomeAlbumVisibility())
                    genreShelves
                }
            #else
                listeningHistory.fixedSize(horizontal: false, vertical: true)
                favoriteCollections
                recentAlbumShelf
                genreShelves
            #endif
            if let error = actions.pinErrorMessage, !connectivity.localOnly {
                Text(error).foregroundStyle(.red)
            }
        }.padding()
    }

    private var listeningHistory: some View {
        // One existing media-card surface; local playback stays in Now Playing.
        VStack(alignment: .leading, spacing: 0) {
            FoundationContinueListening(
                library: library, isActive: isActive && isVisible,
                refreshRevision: refreshRevision
            )
            .id(library.listeningActivityScope)
            FoundationHomeShelf(
                title: "Recently Played", model: recentTracks, library: library, player: player,
                isActive: isActive, refreshRevision: refreshRevision, showsTracks: true,
                refreshPolicy: .history,
                openedItem: $openedItem
            ) { try await library.recentlyPlayed(startIndex: $0) }
        }
    }

    private var favoriteCollections: some View {
        // A bounded mixed collection preview; the heading opens complete Favorites.
        FoundationHomeShelf(
            title: "Favorites", model: favorites, library: library, player: player,
            isActive: isActive, refreshRevision: refreshRevision, isFavorites: true,
            openedItem: $openedItem
        ) { _ in try await library.favoriteCollectionsPreview() }
    }

    private var recentAlbumShelf: some View {
        FoundationHomeShelf(
            title: "Recently Added", model: recentAlbums, library: library, player: player,
            isActive: isActive, refreshRevision: refreshRevision,
            openedItem: $openedItem
        ) { try await library.recentAlbums(startIndex: $0) }
    }

    @ViewBuilder private var genreShelves: some View {
        if let record = primaryGenres.completedRecord(libraryScope: library.primaryGenreIndexScope)
        {
            let eligible =
                connectivity.localOnly
                ? Set(primaryGenres.items(localOnly: true).map(\.id)) : nil
            let genres = record.prominentGenres(eligibleIDs: eligible)
            let selection = FoundationHomeGenreFeeds.Selection(
                scope: record.snapshot.scope, censusID: record.snapshot.censusID,
                genreIDs: genres.map(\.id))
            let rows = ForEach(genres, id: \.genreIdentity) { genre in
                let albums = Group {
                    if let feed = genreFeeds.feed(for: genre.id, selection: selection) {
                        FoundationHomeGenreShelf(
                            genre: genre, record: record, library: library, player: player,
                            isActive: isActive, refreshRevision: genreFeeds.refreshRevision,
                            openedItem: $openedItem, feed: feed, songs: feed.model)
                    } else {
                        FoundationLoadingPlaceholder.homeGenreShelf
                    }
                }
                Group {
                    #if os(macOS)
                        // Keep the heading and its feed in the same visibility region.
                        VStack(alignment: .leading, spacing: 12) {
                            FoundationHomeGenreHeading(genre: genre, openedItem: $openedItem)
                            albums
                        }
                        .modifier(FoundationHomeAlbumVisibility())
                    #else
                        albums
                    #endif
                }
                .task(id: selection) {
                    guard !Task.isCancelled,
                        let current = primaryGenres.completedRecord(
                            libraryScope: library.primaryGenreIndexScope),
                        current.snapshot.scope == selection.scope,
                        current.snapshot.censusID == selection.censusID
                    else { return }
                    // Metadata-only and idempotent. Actual provider demand still belongs to
                    // each visible shelf; flattening must not eagerly load all five feeds.
                    genreFeeds.reconcile(selection)
                }
            }
            #if os(macOS)
                // At most five rows. Keep mounted cards through adjacent vertical crossings.
                // Only a row entering the viewport can start feed or artwork demand.
                VStack(alignment: .leading, spacing: 28) {
                    rows
                }
            #else
                rows
            #endif
            if connectivity.localOnly, let error = primaryGenres.offlineErrorMessage {
                Text(error).foregroundStyle(.secondary)
            }
        } else if !connectivity.localOnly {
            VStack(alignment: .leading, spacing: 12) {
                Text("Primary Genres").font(.title2.bold())
                if primaryGenres.isBuilding {
                    ProgressView("Preparing genres…")
                } else if let error = primaryGenres.errorMessage {
                    Text(error).foregroundStyle(.secondary)
                } else if primaryGenres.canRetryPreparation {
                    Text("Genre preparation was interrupted.").foregroundStyle(.secondary)
                } else {
                    Text("Genres are prepared automatically for your library.")
                        .foregroundStyle(.secondary)
                }
                Button {
                    showingGenreIndex = true
                } label: {
                    Label("Open Genres", systemImage: "guitars")
                }
                .accessibilityIdentifier("home-build-primary-genres")
            }
        }
    }

}

#if DEBUG && os(iOS) && targetEnvironment(simulator)
    /// Synthetic, explicitly enabled observations; this overlay reserves no content space.
    private struct FoundationHomeScrollBoundaryProbe: ViewModifier {
        let clearance: FoundationHomeClearanceDiagnostic
        @Environment(\.displayScale) private var displayScale
        @State private var snapshot: FoundationHomeScrollBoundarySnapshot?
        @State private var phases: [String] = []
        @State private var gesture = 0
        @State private var phase = ScrollPhase.idle
        @State private var beyondEnd = false

        @ViewBuilder func body(content: Content) -> some View {
            if ProcessInfo.processInfo.arguments.contains("-fixtureHomeScrollBoundary") {
                content
                    .onScrollGeometryChange(for: FoundationHomeScrollBoundarySnapshot.self) {
                        FoundationHomeScrollBoundarySnapshot($0)
                    } action: { _, current in
                        snapshot = current
                        let beyond =
                            CGFloat(current.contentRemainder) / 10 < -1 / max(1, displayScale)
                        if beyond != beyondEnd {
                            beyondEnd = beyond
                            append("phase=\(phase) beyondEnd=\(beyond)")
                        }
                    }
                    .onScrollPhaseChange { previous, current, context in
                        phase = current
                        if current == .tracking
                            || (current == .interacting && previous != .tracking)
                        {
                            gesture += 1
                            beyondEnd = false
                        }
                        let geometry = FoundationScrollEndGeometry(context.geometry)
                        let beyond =
                            geometry.unobscuredBottom - geometry.contentSize.height
                            > 1 / max(1, displayScale)
                        append("phaseChange=\(previous)->\(current) beyondEnd=\(beyond)")
                    }
                    .overlay(alignment: .topLeading) {
                        Text("Home scroll geometry")
                            .font(.system(size: 1))
                            .foregroundStyle(.clear)
                            .frame(width: 1, height: 1)
                            .accessibilityIdentifier("foundation-home-scroll-boundary")
                            .accessibilityValue(snapshot?.description ?? "Awaiting geometry")
                            .allowsHitTesting(false)
                        Text("Home native scroll phases")
                            .font(.system(size: 1)).foregroundStyle(.clear)
                            .frame(width: 1, height: 1)
                            .accessibilityIdentifier("foundation-home-scroll-phases")
                            .accessibilityValue(phases.joined(separator: "\n"))
                            .allowsHitTesting(false)
                        Text("Home measured bottom clearance")
                            .font(.system(size: 1)).foregroundStyle(.clear)
                            .frame(width: 1, height: 1)
                            .accessibilityIdentifier("foundation-home-chrome-clearance")
                            .accessibilityValue(clearance.evidenceDescription)
                            .allowsHitTesting(false)
                    }
            } else {
                content
            }
        }

        private func append(_ value: String) {
            phases = Array((phases + ["gesture=\(gesture) " + value]).suffix(12))
        }
    }

    private struct FoundationHomeScrollBoundarySnapshot: Equatable {
        let offsetY: Int
        let contentHeight: Int
        let containerHeight: Int
        let insetTop: Int
        let insetBottom: Int
        let boundsMinY: Int
        let boundsHeight: Int
        let visibleMinY: Int
        let visibleHeight: Int
        let visibleMaxY: Int
        let contentRemainder: Int

        init(_ geometry: ScrollGeometry) {
            func quantize(_ value: CGFloat) -> Int { Int((value * 10).rounded()) }
            offsetY = quantize(geometry.contentOffset.y)
            contentHeight = quantize(geometry.contentSize.height)
            containerHeight = quantize(geometry.containerSize.height)
            insetTop = quantize(geometry.contentInsets.top)
            insetBottom = quantize(geometry.contentInsets.bottom)
            boundsMinY = quantize(geometry.bounds.minY)
            boundsHeight = quantize(geometry.bounds.height)
            visibleMinY = quantize(geometry.visibleRect.minY)
            visibleHeight = quantize(geometry.visibleRect.height)
            visibleMaxY = quantize(geometry.visibleRect.maxY)
            contentRemainder = quantize(geometry.contentSize.height - geometry.visibleRect.maxY)
        }

        var description: String {
            "offsetY=\(Double(offsetY) / 10) contentHeight=\(Double(contentHeight) / 10)"
                + " containerHeight=\(Double(containerHeight) / 10)"
                + " insetTop=\(Double(insetTop) / 10) insetBottom=\(Double(insetBottom) / 10)"
                + " boundsMinY=\(Double(boundsMinY) / 10)"
                + " boundsHeight=\(Double(boundsHeight) / 10)"
                + " visibleMinY=\(Double(visibleMinY) / 10)"
                + " visibleHeight=\(Double(visibleHeight) / 10)"
                + " visibleMaxY=\(Double(visibleMaxY) / 10)"
                + " contentRemainder=\(Double(contentRemainder) / 10)"
        }
    }
#endif

private struct FoundationContinueListening: View {
    @EnvironmentObject private var connectivity: FoundationConnectivity
    @EnvironmentObject private var dismissals: FoundationContinueListeningDismissals
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
        @Environment(\.controlActiveState) private var controlActiveState
        @Environment(\.foundationHomeViewport) private var viewport
        @Environment(\.foundationHomeMotion) private var motion
        private var inViewport: Bool { viewport?.visible ?? true }
    #endif
    @Environment(\.foundationHandoff) private var handoff
    let library: any FoundationLibrary
    let isActive: Bool
    let refreshRevision: Int
    @StateObject private var model = FoundationRemoteListeningModel()
    @State private var showingGuide = false
    @State private var preparingRemoteID: String?
    @State private var inlineInstructionsForID: String?
    @AppStorage(FoundationHandoffGuidePreference.key) private var guideSuppressed = false

    private var active: Bool {
        #if os(macOS)
            guard inViewport else { return false }
        #endif
        return isActive && scenePhase == .active && !connectivity.localOnly
            && !library.listeningActivityScope.isEmpty
    }

    private var discoveryActive: Bool {
        #if os(macOS)
            active && controlActiveState == .key
        #else
            active
        #endif
    }

    private var selected: FoundationRemoteListeningActivity? {
        guard !connectivity.localOnly, !library.listeningActivityScope.isEmpty else { return nil }
        let now = Date()
        return FoundationContinueListeningSelection.select(
            model.activities.filter { $0.checkedInAt.addingTimeInterval(90) > now },
            dismissed: dismissals.keys)
    }

    private var instruction: String {
        #if os(macOS)
            "Choose VelaCanto’s Handoff icon in the Dock to continue here."
        #else
            "Open App Switcher and tap VelaCanto’s Handoff banner to continue here."
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let activity = selected {
                continueListening(activity)
            }
        }
        .padding(.bottom, selected == nil ? 0 : 28)
        .task(id: taskIdentity) {
            guard !Task.isCancelled else { return }
            model.suspend()
            guard discoveryActive, !Task.isCancelled else { return }
            model.removeExpiredActivities()
            #if os(macOS)
                // Reconcile any sessions missed while the subscription was suspended.
                await motion?.waitForIdle()
                guard discoveryActive, !Task.isCancelled else { return }
            #endif
            await model.refresh { try await library.remoteListeningActivity() }
            guard discoveryActive, !Task.isCancelled else { return }
            await model.observe(reconcile: { try await library.remoteListeningActivity() }) {
                receive in
                try await library.observeRemoteListeningActivity(receive: receive)
            }
        }
        .task(id: expiryIdentity) {
            guard active, !Task.isCancelled else { return }
            await model.expireVisibleActivity()
        }
        .onDisappear {
            cancelUnconfirmedRemote()
            model.suspend()
            showingGuide = false
            inlineInstructionsForID = nil
        }
        .onChange(of: active) { _, value in
            if !value {
                cancelUnconfirmedRemote()
                model.suspend()
                showingGuide = false
                inlineInstructionsForID = nil
            }
        }
        .onChange(of: selected?.id) { old, _ in
            if let old { handoff?.cancelRemotePreparation(activityID: old) }
            if let preparingRemoteID {
                handoff?.cancelRemotePreparation(activityID: preparingRemoteID)
            }
            preparingRemoteID = nil
            showingGuide = false
            inlineInstructionsForID = nil
        }
        .preference(key: FoundationIntroductionBlockerPreferenceKey.self, value: showingGuide)
        .sheet(isPresented: $showingGuide) {
            FoundationHandoffListeningGuide(
                instruction: instruction, suppressed: $guideSuppressed,
                done: { showingGuide = false })
        }
    }

    private var expiryIdentity: String {
        // A finite expiry belongs to the accepted snapshot, independent of an in-flight refresh.
        "\(library.listeningActivityScope):\(active):\(model.snapshotRevision)"
    }

    private var taskIdentity: String {
        "\(library.listeningActivityScope):\(discoveryActive):\(refreshRevision):\(connectivity.successfulRetryRevision)"
    }

    private func openInstructions(
        for activity: FoundationRemoteListeningActivity,
        selection: FoundationRemoteContinuationSelection = .automatic
    ) {
        guard selected?.id == activity.id else { return }
        guard activity.usesNativeHandoff else {
            guard activity.receiverScope == library.listeningActivityScope,
                let handoff, preparingRemoteID == nil
            else { return }
            preparingRemoteID = activity.id
            let offeredScope = library.listeningActivityScope
            handoff.prepareRemoteContinuation(
                activity, library: library, selection: selection,
                allowsNetworking: { !connectivity.localOnly },
                onStarted: {
                    // Retire only this known source card after actual receiving playback.
                    // An unrelated native Handoff source is never inferred or suppressed.
                    dismissals.dismiss(activity.id, scope: offeredScope)
                },
                completion: {
                    if preparingRemoteID == activity.id { preparingRemoteID = nil }
                })
            return
        }
        switch FoundationContinueListeningInstructionAction.onTap(guideSuppressed: guideSuppressed)
        {
        case .fullGuide: showingGuide = true
        case .inlineInstructions: inlineInstructionsForID = activity.id
        }
    }

    private func cancelUnconfirmedRemote() {
        if let preparingRemoteID {
            handoff?.cancelRemotePreparation(activityID: preparingRemoteID)
        }
        // Preparation completion clears the spinner before the user confirms.
        // Leaving this card must also retire that already-prepared confirmation.
        if let selected { handoff?.cancelRemotePreparation(activityID: selected.id) }
        preparingRemoteID = nil
    }

    private func dismiss(_ activity: FoundationRemoteListeningActivity) {
        guard selected?.id == activity.id else { return }
        handoff?.cancelRemotePreparation(activityID: activity.id)
        preparingRemoteID = nil
        dismissals.dismiss(activity.id, scope: library.listeningActivityScope)
        showingGuide = false
        inlineInstructionsForID = nil
    }

    /// The heading stays outside the native swipe surface. Dismissal is presentation-only.
    /// Reuses the existing artwork/title/details/progress-circle media-card layout.
    /// Native sources show Handoff help; other clients explicitly prepare a confirmed queue transfer.
    private func continueListening(_ activity: FoundationRemoteListeningActivity) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Continue listening from \(activity.deviceLabel)")
                .font(.subheadline.weight(.semibold))
                .textCase(.uppercase).tracking(1)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("continue-listening-heading")
            VStack(alignment: .leading, spacing: 12) {
                mediaButton(activity)
                    .accessibilityAction(named: "Dismiss") { dismiss(activity) }
                if inlineInstructionsForID == activity.id {
                    Text(instruction).font(.subheadline).foregroundStyle(.secondary)
                    Button("Handoff Help") { showingGuide = true }
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16))
            .accessibilityIdentifier("continue-listening-remote-card")
            .contextMenu {
                Button("Dismiss", systemImage: "xmark", role: .destructive) { dismiss(activity) }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button(role: .destructive) {
                    dismiss(activity)
                } label: {
                    Label("Dismiss", systemImage: "xmark")
                }
            }
            .id(activity.id)
        }
    }

    private func mediaButton(_ activity: FoundationRemoteListeningActivity) -> some View {
        let item = activity.item
        let artwork = item.catalogArtworkItem
        let artworkIdentity: String = artwork.id + (artwork.primaryImageTag ?? "")
        let accessibilityValue: String = [
            item.title, item.subtitle, activity.albumTitle,
            "Reported " + activity.progress.accessibilityValue,
        ].joined(separator: ", ")
        return Button {
            openInstructions(for: activity)
        } label: {
            HStack(spacing: 12) {
                FoundationCatalogArtwork(
                    source: .catalog, item: artwork, library: library, isActive: active, size: 64
                ).id(artworkIdentity)
                mediaDetails(activity)
                progressIndicator(activity)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(preparingRemoteID != nil || (!activity.usesNativeHandoff && handoff == nil))
        .accessibilityLabel(
            activity.usesNativeHandoff
                ? "Continue listening instructions" : "Continue listening here"
        )
        .accessibilityValue(accessibilityValue)
        .accessibilityHint(
            activity.usesNativeHandoff
                ? "Shows Handoff instructions. Does not start playback."
                : "Prepares this song and any usable reported queue for confirmation before starting here."
        )
    }

    private func mediaDetails(_ activity: FoundationRemoteListeningActivity) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(activity.item.title).font(.headline).lineLimit(2)
            Text(activity.item.subtitle).font(.subheadline)
                .foregroundStyle(.secondary).lineLimit(1)
            Text(activity.albumTitle).font(.caption)
                .foregroundStyle(.secondary).lineLimit(1)
            FoundationRemoteListeningProgressView(activity: activity, isActive: active) {
                progress in
                Text(progress.label).font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .accessibilityHidden(true)  // Button exposes reported time without tick announcements.
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func progressIndicator(_ activity: FoundationRemoteListeningActivity) -> some View {
        Image(systemName: "play.fill")
            .font(.title3.weight(.semibold)).foregroundStyle(.primary)
            .opacity(preparingRemoteID == activity.id ? 0 : 1)
            .frame(width: 44, height: 44)
            .background(.quaternary, in: Circle())
            .overlay {
                if preparingRemoteID == activity.id {
                    ProgressView().accessibilityLabel("Preparing playback")
                }
            }
            .overlay {
                FoundationRemoteListeningProgressView(activity: activity, isActive: active) {
                    progress in
                    Circle().trim(from: 0, to: progress.fraction)
                        .stroke(
                            .primary.opacity(0.75),
                            style: StrokeStyle(lineWidth: 2, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90)).padding(2)
                }
                .allowsHitTesting(false)
            }
            .accessibilityHidden(true)
    }

}

private struct FoundationHomeGenreHeading: View {
    let genre: FoundationItem
    @Binding var openedItem: FoundationItem?

    var body: some View {
        Button {
            openedItem = genre
        } label: {
            HStack(spacing: 6) {
                Text(genre.title).font(.title2.bold())
                Image(systemName: "chevron.right").font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }.frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("See all " + genre.title.lowercased())
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("home-shelf-" + genre.title)
    }
}

#if os(macOS)
    /// Sleep only the visible tasks that need to start a refresh. An already
    /// active subscription is not interrupted just because a gesture begins.
    @MainActor
    final class FoundationHomeMotion {
        private var moving = false
        private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

        func setMoving(_ value: Bool) {
            moving = value
            guard !value else { return }
            let waiting = waiters.values
            waiters.removeAll()
            for waiter in waiting { waiter.resume() }
        }

        func waitForIdle() async {
            while moving, !Task.isCancelled {
                let id = UUID()
                await withTaskCancellationHandler {
                    await withCheckedContinuation { waiters[id] = $0 }
                } onCancel: {
                    Task { @MainActor [weak self] in
                        self?.waiters.removeValue(forKey: id)?.resume()
                    }
                }
            }
        }
    }

    /// Keep one visibility value per shelf. Only the views reading the
    /// value at render time need to update when a shelf crosses the viewport.
    @MainActor @Observable
    final class FoundationHomeViewport {
        var visible = false
    }

    extension EnvironmentValues {
        @Entry var foundationHomeMotion: FoundationHomeMotion? = nil
        @Entry var foundationHomeViewport: FoundationHomeViewport? = nil
    }

    private struct FoundationHomeAlbumVisibility: ViewModifier {
        @State private var viewport = FoundationHomeViewport()

        func body(content: Content) -> some View {
            content
                .environment(\.foundationHomeViewport, viewport)
                .onScrollVisibilityChange(threshold: 0.001) { viewport.visible = $0 }
                .onDisappear { viewport.visible = false }
        }
    }
#endif

#if os(macOS)
    /// The visibility boundary owns the request lifetime. Scrolling past a loaded row
    /// need not repeat the album projection or reconstruct its menu and title views.
    private struct FoundationHomeShelfDemand: ViewModifier {
        let active: Bool
        let revision: String
        let loaded: Bool
        let load: @MainActor (UUID) async -> Void
        @State private var visit = UUID()
        @Environment(\.foundationHomeMotion) private var motion
        @Environment(\.foundationHomeViewport) private var viewport
        private var visible: Bool { viewport?.visible ?? true }

        func body(content: Content) -> some View {
            let enabled = active && visible
            content
                .onChange(of: active) { _, active in
                    if !active { visit = UUID() }
                }
                .onDisappear { visit = UUID() }
                .task(id: enabled ? revision : nil) {
                    guard enabled, visible, !Task.isCancelled else { return }
                    if loaded { await motion?.waitForIdle() }
                    guard visible, !Task.isCancelled else { return }
                    await load(visit)
                }
        }
    }
#endif

private struct FoundationHomeGenreShelf: View {
    @EnvironmentObject private var connectivity: FoundationConnectivity
    @EnvironmentObject private var primaryGenres: FoundationPrimaryGenresModel
    let genre: FoundationItem
    let record: FoundationPrimaryGenreRecord
    let library: any FoundationLibrary
    let player: FoundationPlayer
    let isActive: Bool
    let refreshRevision: UInt64
    @Binding var openedItem: FoundationItem?
    let feed: FoundationHomeGenreFeeds.Feed
    @ObservedObject var songs: FoundationBrowseModel
    #if os(iOS)
        @State private var isVisible = false
    #endif
    @State private var retryRevision = 0

    private var previewLimit: Int {
        #if os(macOS)
            12
        #else
            5
        #endif
    }

    private var artworkActive: Bool {
        #if os(macOS)
            isActive
        #else
            isActive && isVisible
        #endif
    }

    private var readySongs: [FoundationItem] {
        primaryGenres.readySongs(for: genre, libraryScope: library.primaryGenreIndexScope)
    }

    private var showsOfflineNotice: Bool {
        #if os(macOS)
            if connectivity.localOnly { return false }
        #endif
        return songs.hasConnectionIssue && !connectivity.hasConnectionIssue
    }

    private var showsEmptyMessage: Bool {
        #if os(macOS)
            connectivity.localOnly || (songs.loaded && !songs.hasConnectionIssue)
        #else
            songs.loaded || connectivity.localOnly
        #endif
    }

    private var displayedAlbums: [FoundationItem] {
        FoundationPrimaryGenreContent.albums.items(
            in: connectivity.localOnly ? readySongs : songs.items,
            source: record.snapshot.scope.source)
    }

    var body: some View {
        let albums = displayedAlbums
        VStack(alignment: .leading, spacing: 12) {
            #if os(iOS)
                FoundationHomeGenreHeading(genre: genre, openedItem: $openedItem)
            #endif
            if !albums.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 16) {
                        ForEach(Array(albums.prefix(previewLimit)), id: \.id) { album in
                            FoundationAlbumShelfCard(
                                item: album, library: library, player: player,
                                isActive: artworkActive,
                                open: { openedItem = album }, navigate: { openedItem = $0 },
                                artworkItem: album
                            )
                            .accessibilityIdentifier(
                                "home-genre-album-\(genre.id)-\(album.id)")
                        }
                    }.scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
                .foundationHorizontalScrollIndicators()
                .foundationMacShelfUnderlap()
            } else if isActive, !connectivity.localOnly, !songs.hasConnectionIssue,
                songs.errorMessage == nil,
                songs.needsContentPlaceholder(reservingInitialSpace: true)
            {
                FoundationLoadingPlaceholder.homeGenreShelf
            }
            if showsOfflineNotice {
                FoundationOfflineNotice()
            }
            if let error = songs.errorMessage, !songs.hasConnectionIssue, !connectivity.localOnly {
                Text(error).foregroundStyle(.red)
                Button("Retry") {
                    songs.request(songs.retryRequest)
                    retryRevision += 1
                }
            } else if albums.isEmpty, showsEmptyMessage {
                Text("No album information is available for these tracks.").foregroundStyle(
                    .secondary)
            }
        }
        #if os(iOS)
            .onAppear { isVisible = true }
            .onDisappear { isVisible = false }
            .task(
                id: isActive && isVisible
                    ? "\(refreshRevision):\(retryRevision):\(connectivity.localOnly)" : nil
            ) {
                guard isVisible else { return }
                await refreshSongs()
            }
        #else
            .modifier(
                FoundationHomeShelfDemand(
                    active: artworkActive,
                    revision: "\(refreshRevision):\(retryRevision):\(connectivity.localOnly)",
                    loaded: songs.loaded, load: { await refreshSongs(visit: $0) }))
        #endif
    }

    private func refreshSongs(visit: UUID? = nil) async {
        guard isActive, !Task.isCancelled, !connectivity.localOnly else { return }
        feed.consumeRefresh(refreshRevision)
        #if os(macOS)
            if let visit {
                await songs.loadHomePage(visit: visit, allowsNetwork: true, using: loadSongs)
                return
            }
        #endif
        #if DEBUG
            await FoundationTrace.withPage(origin: .home, page: .shelf) {
                await songs.refreshVisible(allowsNetwork: true, using: loadSongs)
            }
        #else
            await songs.refreshVisible(allowsNetwork: true, using: loadSongs)
        #endif
    }

    private func loadSongs(_ offset: Int) async throws -> FoundationPage {
        let page = try await record.songPage(
            genreID: genre.id, startIndex: offset, library: library)
        guard
            primaryGenres.canonicalRecord(for: genre, libraryScope: library.primaryGenreIndexScope)
                != nil
        else { throw FoundationLibraryError.unavailable }
        return page
    }
}

/// The history shelf runs only for existing lifecycle/user demand, never a visible timer.
/// Mac Home validates cached shelves once per visit. iOS retains its visible refresh loop.
enum FoundationHomeShelfRefresh {
    case history, catalog

    @MainActor
    func load(
        model: FoundationBrowseModel, allowsNetwork: Bool, visit: UUID? = nil,
        using loader: (Int) async throws -> FoundationPage
    ) async {
        #if os(macOS)
            if let visit {
                await model.loadHomePage(visit: visit, allowsNetwork: allowsNetwork, using: loader)
                return
            }
        #endif
        switch self {
        case .history:
            await model.loadPending(
                allowsNetwork: allowsNetwork, waitForInitialLoad: true, using: loader)
        case .catalog:
            await model.refreshVisible(allowsNetwork: allowsNetwork, using: loader)
        }
    }
}

private struct FoundationHomeShelf: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var refreshOnActivation = true
    @EnvironmentObject private var downloads: FoundationDownloads
    @EnvironmentObject private var connectivity: FoundationConnectivity
    let title: String
    @ObservedObject var model: FoundationBrowseModel
    let library: any FoundationLibrary
    let player: FoundationPlayer
    let isActive: Bool
    var refreshRevision = 0
    var showsTracks = false
    var refreshPolicy: FoundationHomeShelfRefresh = .catalog
    var isFavorites = false
    @Binding var openedItem: FoundationItem?
    let loader: (Int) async throws -> FoundationPage
    @EnvironmentObject private var actions: FoundationLibraryActions
    @State private var mounted = false
    #if os(macOS)
        @Environment(\.foundationHomeViewport) private var viewport
        private var inViewport: Bool { viewport?.visible ?? true }
        private var isVisible: Bool { mounted && inViewport }
        private var albumArtworkActive: Bool { isActive }
    #else
        private var isVisible: Bool { mounted }
        private var albumArtworkActive: Bool { isActive && isVisible }
    #endif
    @State private var retryRevision = 0
    @State private var consumedRefreshRevision = 0
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Wider Mac shelves use more of the retained page; full-list navigation owns pagination.
    private var previewLimit: Int {
        #if os(macOS)
            12
        #else
            showsTracks ? 6 : 5
        #endif
    }

    private var displayedItems: [FoundationItem] {
        let items = isFavorites ? actions.favoriteItems(in: model.items) : model.items
        return connectivity.localOnly ? downloads.itemsWithDownloadedMusic(in: items) : items
    }

    private var favoritesActivation: Bool {
        #if os(macOS)
            isActive && mounted && scenePhase == .active && !connectivity.localOnly
        #else
            isActive && isVisible && scenePhase == .active && !connectivity.localOnly
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !connectivity.localOnly || !displayedItems.isEmpty {
                let showPlaceholder =
                    isActive && displayedItems.isEmpty && !connectivity.localOnly
                    && !model.hasConnectionIssue && model.errorMessage == nil
                    && model.needsContentPlaceholder(reservingInitialSpace: true)
                let reserveCarousel = showPlaceholder && usesCarouselPlaceholder
                HStack(spacing: 6) {
                    if !connectivity.localOnly,
                        isFavorites || !displayedItems.isEmpty || model.nextStartIndex != nil
                    {
                        NavigationLink {
                            if isFavorites {
                                FoundationFavoritesView(
                                    library: library, player: player, isActive: isActive)
                            } else {
                                FoundationCatalogView(
                                    title: title, model: model, library: library, player: player,
                                    isActive: isActive, showsTrackArtwork: showsTracks,
                                    loader: loader)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(title).font(.title2.bold())
                                Image(systemName: "chevron.right")
                                    .font(.subheadline.weight(.semibold)).foregroundStyle(
                                        .secondary)
                            }.frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("See all " + title.lowercased())
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier(
                            isFavorites ? "home-favorites" : "home-shelf-" + title)
                    } else {
                        Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: reserveCarousel ? 44 : nil)
                if reserveCarousel {
                    FoundationLoadingPlaceholder(
                        layout: .rows, rowCount: 2, rowSpacing: 8, rowArtworkSize: 64)
                } else if showsRecentContent {
                    if usesVerticalRecentRows {
                        VStack(spacing: 12) {
                            recentRows
                        }
                    } else {
                        ScrollView(.horizontal) {
                            LazyHGrid(
                                rows: [GridItem(.fixed(64)), GridItem(.fixed(64))], spacing: 16
                            ) {
                                recentRows
                            }
                            .frame(height: 136)
                            .scrollTargetLayout()
                        }
                        .scrollTargetBehavior(.viewAligned)
                        .foundationHorizontalScrollIndicators()
                        .foundationMacShelfUnderlap()
                        .accessibilityLabel("Recently Played carousel")
                    }
                } else if !displayedItems.isEmpty {
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 16) {
                            ForEach(catalogRows.prefix(previewLimit)) { row in
                                let item = row.item
                                if isFavorites {
                                    FoundationCollectionCard(
                                        item: item, library: library, player: player,
                                        isActive: isActive && isVisible,
                                        open: { openCatalogItem(row.id) },
                                        navigate: { navigateCatalogItem($0, from: row.id) },
                                        canPerform: { _ in
                                            FoundationLibraryIndexSelection.admits(
                                                row.item, current: currentCatalogItem(row.id)?.item)
                                        }
                                    )
                                    .frame(width: dynamicTypeSize.isAccessibilitySize ? 240 : 160)
                                } else {
                                    FoundationAlbumShelfCard(
                                        item: item, library: library, player: player,
                                        isActive: albumArtworkActive,
                                        open: { openCatalogItem(row.id) },
                                        navigate: { navigateCatalogItem($0, from: row.id) },
                                        canPerform: { _ in
                                            FoundationLibraryIndexSelection.admits(
                                                row.item, current: currentCatalogItem(row.id)?.item)
                                        })
                                }
                            }
                        }.scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.viewAligned)
                    .foundationHorizontalScrollIndicators()
                    .foundationMacShelfUnderlap()
                    #if DEBUG && os(iOS) && targetEnvironment(simulator)
                        .modifier(FoundationRemoteListeningShelfUIProbe(isFavorites: isFavorites))
                    #endif
                }
                if model.hasConnectionIssue, !connectivity.hasConnectionIssue {
                    FoundationOfflineNotice()
                }
                if showPlaceholder, !reserveCarousel {
                    FoundationLoadingPlaceholder(layout: showsTracks ? .rows : .albumShelf)
                }
                if let error = model.errorMessage, !model.hasConnectionIssue,
                    !connectivity.localOnly
                {
                    Text(error).foregroundStyle(.red)
                    Button("Retry") {
                        guard !connectivity.localOnly else { return }
                        model.request(model.retryRequest)
                        retryRevision += 1
                    }.disabled(connectivity.localOnly)
                } else if !connectivity.localOnly, !model.hasConnectionIssue, model.loaded,
                    displayedItems.isEmpty
                {
                    Text(
                        model.nextStartIndex == nil
                            ? "No items yet."
                            : "No matches in the items checked. Open the full list to continue browsing."
                    ).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear {
            // History and collection shelves list entities, never listening events or memberships.
            model.configureCatalogPagination()
            mounted = true
            #if DEBUG
                FoundationTrace.event("ui origin=home appeared")
            #endif
        }
        .onDisappear {
            mounted = false
            refreshOnActivation = true
            #if DEBUG
                FoundationTrace.event("ui origin=home disappeared")
            #endif
        }
        .onChange(of: isFavorites && favoritesActivation) { _, active in
            if !active { refreshOnActivation = true }
        }
        .onChange(of: actions.favoriteRevision) { _, _ in
            #if os(macOS)
                if isFavorites, !isVisible {
                    refreshOnActivation = true
                    return
                }
            #endif
            if isFavorites, isActive, isVisible, !connectivity.localOnly {
                model.request(.refresh)
                retryRevision += 1
            }
        }
        #if os(macOS)
            .modifier(
                FoundationHomeShelfDemand(
                    active: isActive && mounted && scenePhase == .active,
                    revision: "\(refreshRevision):\(retryRevision):\(connectivity.localOnly)",
                    loaded: model.loaded, load: { await loadShelf(visit: $0) }))
        #else
            .task(
                id: isActive && isVisible && scenePhase == .active
                    ? "\(refreshRevision):\(retryRevision):\(connectivity.localOnly)" : nil
            ) {
                await loadShelf()
            }
        #endif
    }

    private func loadShelf(visit: UUID? = nil) async {
        guard isActive, isVisible, scenePhase == .active, !Task.isCancelled else { return }
        if isFavorites, favoritesActivation, refreshOnActivation {
            refreshOnActivation = false
            if model.loaded { model.request(.refresh) }
        }
        // This capped preview cannot establish nonmembership from absent rows.
        model.configureFavoriteObservations(actions)
        if refreshRevision != consumedRefreshRevision {
            model.request(.refresh)
            consumedRefreshRevision = refreshRevision
        }
        #if DEBUG
            await FoundationTrace.withPage(origin: .home, page: .shelf) {
                guard isActive, isVisible, !Task.isCancelled else {
                    return
                }
                await refreshPolicy.load(
                    model: model, allowsNetwork: !connectivity.localOnly, visit: visit,
                    using: loader)
            }
        #else
            guard isActive, isVisible, !Task.isCancelled else {
                return
            }
            await refreshPolicy.load(
                model: model, allowsNetwork: !connectivity.localOnly, visit: visit, using: loader)
        #endif
    }

    private var showsRecentContent: Bool {
        #if os(macOS)
            // An empty two-row grid would reserve 136 pt beside a status message.
            showsTracks && !displayedItems.isEmpty
        #else
            showsTracks
        #endif
    }

    private var usesCarouselPlaceholder: Bool {
        #if os(macOS)
            // The two-row carousel already occupies 136 pt. Place the skeleton
            // in that slot during initial loading to avoid adding a second strip.
            showsTracks && !usesVerticalRecentRows
        #else
            false
        #endif
    }

    private var usesVerticalRecentRows: Bool {
        dynamicTypeSize.isAccessibilitySize
            || displayedItems.prefix(previewLimit).contains { actions.errorMessage(for: $0) != nil }
    }

    private var recentRows: some View {
        ForEach(
            catalogRows.prefix(previewLimit).filter {
                !connectivity.localOnly || downloads.isReady($0.item)
            }
        ) { row in
            let item = row.item
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Button {
                        playRecent(row.id)
                    } label: {
                        HStack(spacing: 10) {
                            #if os(macOS)
                                FoundationHomeHistoryArtwork(
                                    item: item, library: library, isActive: isActive)
                            #else
                                homeArtwork(
                                    item, library: library, isActive: isActive && isVisible,
                                    size: 52)
                            #endif
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title).font(.body.weight(.medium))
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                                Text(item.subtitle).font(.subheadline).foregroundStyle(.secondary)
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    FoundationDownloadBadge(item: item)
                    Menu {
                        recentMenu(row)
                    } label: {
                        Image(systemName: "ellipsis").foregroundStyle(.primary)
                            .frame(width: 44, height: 44)
                    }
                    .menuStyle(.borderlessButton)
                    .foundationEllipsisMenuIndicator()
                    .accessibilityLabel("Actions for " + item.title)
                }
                if let error = actions.errorMessage(for: item), !connectivity.localOnly {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
            .frame(width: usesVerticalRecentRows ? nil : 276)
            .contextMenu { recentMenu(row) }
        }
    }

    private var catalogRows: [FoundationLibraryIndexSelection.PositionedItem] {
        guard model.hasUniqueCatalogIdentity else { return [] }
        return FoundationLibraryIndexSelection.positionedItems(displayedItems, actions: actions)
    }

    private func currentCatalogItem(_ id: FoundationLibraryIndexSelection.Identity)
        -> FoundationLibraryIndexSelection.Match?
    {
        guard isActive, isVisible else { return nil }
        return FoundationLibraryIndexSelection.resolve(id, in: displayedItems, actions: actions)
    }

    private func openCatalogItem(_ id: FoundationLibraryIndexSelection.Identity) {
        guard let match = currentCatalogItem(id) else { return }
        openedItem = match.item
    }

    private func navigateCatalogItem(
        _ target: FoundationItem, from id: FoundationLibraryIndexSelection.Identity
    ) {
        guard isActive, isVisible,
            let item = FoundationLibraryIndexSelection.relatedDestination(
                target, from: id, in: displayedItems, actions: actions)
        else { return }
        openedItem = item
    }

    private func playRecent(_ id: FoundationLibraryIndexSelection.Identity) {
        let items = displayedItems
        guard isActive, isVisible,
            let match = FoundationLibraryIndexSelection.resolve(id, in: items, actions: actions),
            let selection = FoundationTrackQueueSelection(
                in: items, selecting: match.sourceIndex,
                isAvailable: { !connectivity.localOnly || downloads.isReady($0) })
        else { return }
        player.setQueue(selection.items, selectedIndex: selection.index)
    }

    private func recentMenu(_ row: FoundationLibraryIndexSelection.PositionedItem) -> some View {
        FoundationItemMenu(
            item: row.item, actions: actions, initialFavorite: row.item.isFavorite,
            play: { playRecent(row.id) }, player: player,
            navigate: { navigateCatalogItem($0, from: row.id) },
            canPerform: { _ in
                FoundationLibraryIndexSelection.admits(
                    row.item, current: currentCatalogItem(row.id)?.item)
            })
    }

}

#if os(macOS)
    private struct FoundationHomeHistoryArtwork: View {
        let item: FoundationItem
        let library: any FoundationLibrary
        let isActive: Bool
        @Environment(\.foundationHomeViewport) private var viewport
        private var visible: Bool { viewport?.visible ?? true }

        var body: some View {
            homeArtwork(item, library: library, isActive: isActive && visible, size: 52)
        }
    }
#endif

/// Display supplied album artwork without resolving metadata or changing the source item.
@MainActor private func homeArtwork(
    _ item: FoundationItem, library: any FoundationLibrary, isActive: Bool, size: CGFloat
) -> some View {
    let artworkItem = item.catalogArtworkItem
    return FoundationCatalogArtwork(
        item: artworkItem, library: library, isActive: isActive, size: size
    ).id(artworkItem.id + (artworkItem.primaryImageTag ?? ""))
}

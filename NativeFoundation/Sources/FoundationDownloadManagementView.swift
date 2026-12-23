import SwiftUI

/// Storage actions change account-local retention, never the server library.
struct FoundationDownloadManagementView: View {
    @EnvironmentObject private var downloads: FoundationDownloads
    @EnvironmentObject private var preferences: FoundationPlaybackPreferences
    @State private var editing = false
    @State private var selectedOwners: Set<String> = []
    @State private var selectedTracks: Set<String> = []
    @State private var confirmingSelected = false
    @State private var confirmingAll = false
    @State private var removingAll = false
    @State private var downloadOptions: FoundationDownloadOptionsPresentation?

    private var hasSelection: Bool { !selectedOwners.isEmpty || !selectedTracks.isEmpty }
    private var affectsPlaylist: Bool {
        downloads.owners.contains { owner in
            owner.item.kind == .playlist && owner.tracks.contains { selectedTracks.contains($0.id) }
        }
    }

    var body: some View {
        Group {
            #if os(macOS)
                Form { managementSections }
                    .formStyle(.grouped)
            #else
                List { managementSections }
            #endif
        }
        .navigationTitle("Downloaded Music")
        .foundationOfflineBrowsingBanner()
        #if os(macOS)
            .toolbarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if os(macOS)
                ToolbarItem(placement: .confirmationAction) { editButton }
            #else
                editButton
            #endif
        }
        .alert("Remove selected downloads?", isPresented: $confirmingSelected) {
            Button("Remove", role: .destructive) {
                downloads.removeSelected(ownerIDs: selectedOwners, trackIDs: selectedTracks)
                clearSelection()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                affectsPlaylist
                    ? "These songs won’t play offline until downloaded again. Downloaded playlists may be incomplete. Your server playlists stay unchanged."
                    : "Selected songs are removed from all local collections. Removing a collection keeps files used elsewhere. Your server library stays unchanged."
            )
        }
        .alert("Remove all downloads?", isPresented: $confirmingAll) {
            Button("Remove All Downloads", role: .destructive) {
                removingAll = true
                Task {
                    let removed = await downloads.removeAll()
                    removingAll = false
                    if removed { clearSelection() }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Removes this account’s downloads from this device. Server music, playlists and favorites stay unchanged. Playing songs are removed when no longer in use."
            )
        }
        .sheet(item: $downloadOptions) { presentation in
            FoundationNewDownloadOptionsView(initial: presentation.initial)
        }
        .onChange(of: downloads.owners.map(\.id)) { _, ids in
            selectedOwners.formIntersection(Set(ids))
        }
        .onChange(of: downloads.downloadedSongs.map(\.id)) { _, ids in
            selectedTracks.formIntersection(Set(ids))
        }
    }

    @ViewBuilder private var managementSections: some View {
        storageSection
        if !downloads.pendingOriginals.isEmpty {
            Section("Preparing Downloads") {
                ForEach(downloads.pendingOriginals) { pending in
                    HStack {
                        Text(pending.request.item.title)
                        Spacer()
                        Button("Cancel") { downloads.cancelOriginalCheck(pending.id) }
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
        songsSection
        collectionsSection
        settingsSection
        actionsSection
    }

    private var editButton: some View {
        Button(editing ? "Done" : "Edit") {
            editing.toggle()
            if !editing { clearSelection() }
        }.disabled(removingAll)
    }

    private var storageSection: some View {
        Section("On This Device") {
            LabeledContent("Downloaded music", value: bytes(downloads.storageBytes))
            LabeledContent("Audio", value: bytes(downloads.audioBytes))
            LabeledContent("Artwork", value: bytes(downloads.artworkBytes))
            LabeledContent("Other files", value: bytes(downloads.otherBytes))
            LabeledContent("Unique songs", value: "\(downloads.downloadedSongs.count)")
            Text(
                "Storage is for this account on this device. Download-owned artwork stays with downloaded music. Songs shared by several albums or playlists count once in the total. Collection sizes show their downloaded files and may overlap."
            )
            .font(.caption).foregroundStyle(.secondary)
            if downloads.isLoading { ProgressView("Verifying downloaded files…") }
            if let error = downloads.errorMessage { Text(error).foregroundStyle(.red) }
            if removingAll { ProgressView("Removing downloads…") }
        }
    }

    private var songsSection: some View {
        Section("Songs") {
            ForEach(downloads.downloadedSongs, id: \.id) { item in
                selectionRow(
                    item: item, title: item.title, footprint: downloads.itemBytes(item),
                    selected: selectedTracks.contains(item.id)
                ) {
                    toggle(item.id, in: &selectedTracks)
                }
            }
            if downloads.downloadedSongs.isEmpty {
                Text("No downloaded songs.").foregroundStyle(.secondary)
            }
        }
    }

    private var collectionsSection: some View {
        Section("Albums & Playlists") {
            ForEach(downloads.owners.filter { $0.item.kind != .track }) { owner in
                selectionRow(
                    item: owner.item, title: owner.item.title,
                    footprint: downloads.itemBytes(owner.item),
                    selected: selectedOwners.contains(owner.id)
                ) {
                    toggle(owner.id, in: &selectedOwners)
                }
            }
        }
    }

    private var actionsSection: some View {
        Section {
            if editing {
                LabeledContent(
                    "Reclaimable now",
                    value: bytes(
                        downloads.reclaimableBytes(
                            ownerIDs: selectedOwners, trackIDs: selectedTracks)))
                Button("Remove Selected", role: .destructive) { confirmingSelected = true }
                    .disabled(!hasSelection || removingAll)
            }
            Button("Remove All Downloads", role: .destructive) { confirmingAll = true }
                .disabled(
                    removingAll
                        || (downloads.owners.isEmpty && downloads.storageBytes == 0
                            && !downloads.hasPendingNativeCleanup)
                )
        } footer: {
            Text(
                "Removal affects only this device. Your server library, playlists and favorites stay unchanged. Files in use are deleted after playback releases them."
            )
        }
    }

    private var settingsSection: some View {
        Section {
            Button("New Download Options", systemImage: "slider.horizontal.3") {
                downloadOptions = FoundationDownloadOptionsPresentation(
                    initial: FoundationDownloadOptions(
                        quality: preferences.downloadQuality,
                        systemManaged: preferences.systemManagedDownloads))
            }
            .accessibilityIdentifier("downloads-new-options")
            #if os(iOS)
                Button("Cellular Download Settings", systemImage: "gearshape") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            #endif
        } header: {
            Text("New Downloads")
        } footer: {
            Text(
                "Choose quality and storage before downloading. Existing downloads and retries keep their original choices."
            )
        }
    }

    private func selectionRow(
        item: FoundationItem, title: String, footprint: Int64, selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if editing {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3).accessibilityHidden(true)
                }
                Text(title).foregroundStyle(.primary)
                Spacer(minLength: 8)
                FoundationDownloadIndicator(item: item)
                Text(bytes(footprint)).foregroundStyle(.secondary)
            }.padding(.vertical, 4).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!editing || removingAll)
        .accessibilityLabel(title + ", " + bytes(footprint))
        .accessibilityValue(
            editing
                ? (selected ? "Selected" : "Not selected")
                : statusDescription(item)
        )
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(
            editing ? "Toggle selection for removal" : "Choose Edit to select downloads")
    }

    private func statusDescription(_ item: FoundationItem) -> String {
        if let owner = downloads.transferOwner(for: item) { return owner.status }
        switch downloads.availability(for: item) {
        case .ready: return "Available offline"
        case .partial(let ready, let total):
            return "Partially available offline, \(ready) of \(total) known track occurrences"
        case .unavailable: return "Not available offline"
        }
    }

    private func toggle(_ id: String, in selection: inout Set<String>) {
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
    }

    private func clearSelection() {
        selectedOwners.removeAll()
        selectedTracks.removeAll()
    }

    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}

private struct FoundationDownloadOptionsPresentation: Identifiable {
    let id = UUID()
    let initial: FoundationDownloadOptions
}

/// Local draft only: Cancel never changes preferences or any download owner.
/// Saving a preference never authorizes a managed Original transfer.
struct FoundationNewDownloadOptionsView: View {
    @EnvironmentObject private var preferences: FoundationPlaybackPreferences
    @Environment(\.dismiss) private var dismiss
    @State private var draft: FoundationDownloadOptions
    private let request: FoundationDownloads.OptionsRequest?
    private let requiresNewRequest: Bool
    private let commit: ((FoundationDownloadOptions) -> Bool)?

    init(
        initial: FoundationDownloadOptions, requiresNewRequest: Bool = false,
        request: FoundationDownloads.OptionsRequest? = nil,
        commit: ((FoundationDownloadOptions) -> Bool)? = nil
    ) {
        _draft = State(initialValue: initial)
        self.requiresNewRequest = requiresNewRequest
        self.commit = commit
        self.request = request
    }

    private var systemManagementAvailable: Bool {
        #if os(iOS)
            true
        #else
            false
        #endif
    }

    private var storageName: String {
        #if os(iOS)
            UIDevice.current.userInterfaceIdiom == .pad ? "iPad Storage" : "iPhone Storage"
        #else
            "System Storage"
        #endif
    }

    private var allowsManagedOriginalPreference: Bool {
        commit == nil && FoundationDownloadOptions.supportsManagedOriginal
    }

    private var oneTime: Bool {
        FoundationDownloadOptions.supportsManagedOriginal && request?.hasOneTimeAlternatives == true
    }

    private var supported: Bool {
        draft.canSavePreference(
            systemManagementAvailable: systemManagementAvailable,
            allowManagedOriginal: allowsManagedOriginalPreference
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                if FoundationDownloadOptions.supportsManagedOriginal, let request,
                    request.item.kind == .track, request.initial.requestsManagedOriginal
                {
                    Section {
                        Text(verbatim: request.item.title)
                            .font(.headline)
                            .accessibilityIdentifier("downloads-original-song")
                        if !request.item.subtitle.isEmpty {
                            Text(verbatim: request.item.subtitle)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if FoundationDownloadOptions.supportsManagedOriginal, let issue = request?.issue {
                    Section {
                        Text(issue.errorDescription ?? "This song couldn’t be saved.")
                            .accessibilityIdentifier("downloads-original-reason")
                        if let prior = request?.previousOriginalFailure, prior != issue,
                            let message = prior.errorDescription
                        {
                            Text("Previous attempt")
                                .font(.headline)
                            Text(message)
                                .accessibilityIdentifier("downloads-original-previous-reason")
                        }
                        if requiresNewRequest {
                            Text(
                                "Saving changes future downloads only. To change this song’s storage, remove its download from the song menu, then download it again."
                            )
                        }
                    }
                } else if requiresNewRequest {
                    Section {
                        Text(
                            "Existing downloads keep their quality and storage. To change storage, remove the request and download it again."
                        )
                    }
                }
                Section {
                    Picker("Quality", selection: $draft.quality) {
                        ForEach(FoundationDownloadQuality.allCases, id: \.self) { quality in
                            Text(quality == .original ? "Original" : "AAC · " + quality.title)
                                .tag(quality)
                        }
                    }
                    .accessibilityIdentifier("downloads-options-quality")
                    #if os(iOS)
                        Picker("Storage", selection: $draft.systemManaged) {
                            Text("In VelaCanto").tag(false)
                            Text(storageName).tag(true)
                        }
                        .accessibilityIdentifier("downloads-options-storage")
                    #endif
                } header: {
                    Text(oneTime ? "This Download" : "Future Downloads")
                } footer: {
                    Text(
                        FoundationDownloadOptions.supportsManagedOriginal
                            && draft.requestsManagedOriginal
                            ? "In VelaCanto, Original keeps the server file unchanged. System Storage needs a separate package. AAC converts the audio."
                            : "Original keeps the source file unchanged. AAC downloads a converted copy at up to the selected bitrate."
                    )
                }
                if allowsManagedOriginalPreference && draft.requestsManagedOriginal {
                    Section {
                        Text(
                            "Original downloads start automatically for compatible songs. MP3 and AAC decode to 16-bit stereo with peaks limited to full scale, then save losslessly as FLAC. This cannot restore quality lost during compression. Supported lossless songs keep their samples. Choose In VelaCanto for the unchanged server file."
                        )
                    }
                }
                if allowsManagedOriginalPreference && draft.requestsManagedOriginal {
                    Text(
                        "Keep VelaCanto open. Packaging needs extra temporary space and a connection within this device. Leaving requests cancellation. iOS may remove packages. Albums, playlists and unsupported songs require a separate choice."
                    )
                }
                if !supported {
                    Section {
                        if FoundationDownloadOptions.supportsManagedOriginal, let request {
                            if request.issue == nil {
                                Text(
                                    request.item.kind == .track
                                        ? "Choose an alternative or cancel and try again."
                                        : "Automatic packaging is available for individual songs. Choose how to save this collection."
                                )
                            }
                        } else {
                            Text(
                                systemManagementAvailable
                                    ? "Original-quality downloads are not supported in system Storage. Keep Original files in VelaCanto, or choose AAC for system-managed downloads."
                                    : "System-managed downloads are not available on Mac. Keep Original files in VelaCanto, or choose an AAC quality and save files in VelaCanto."
                            )
                            .accessibilityIdentifier("downloads-options-unsupported")
                        }
                        Button("Keep Original Files in VelaCanto") {
                            draft = FoundationDownloadOptions(
                                quality: .original, systemManaged: false)
                        }
                        .accessibilityIdentifier("downloads-options-original-files")
                        #if os(macOS)
                            Button("Save Files in VelaCanto") { draft.systemManaged = false }
                                .accessibilityIdentifier("downloads-options-app-files")
                        #endif
                        #if os(iOS)
                            ForEach(
                                FoundationDownloadQuality.allCases.filter { $0.aacBitrate != nil },
                                id: \.self
                            ) { quality in
                                Button("Use AAC · \(quality.title) in \(storageName)") {
                                    draft = FoundationDownloadOptions(
                                        quality: quality, systemManaged: true)
                                }
                                .accessibilityIdentifier(
                                    "downloads-options-native-" + quality.rawValue)
                            }
                        #endif
                    } header: {
                        Text("Choose an Available Alternative")
                    }
                }
                Section {
                    #if os(iOS)
                        Text(
                            "Check Settings → General → \(storageName) → VelaCanto for system-managed downloads."
                                + " iOS may list saved songs under “Downloaded Videos”."
                                + " You can also remove downloads from the item’s menu in VelaCanto."
                        )
                    #else
                        Text(
                            "Downloads on Mac stay in VelaCanto. System-managed downloads are available on iPhone and iPad."
                        )
                    #endif
                    Text(
                        "Existing files, active downloads and retries keep their quality and storage choice."
                    )
                    Text(
                        oneTime
                            ? "Choose an alternative for this download only. Your settings won’t change."
                            : (commit != nil && !requiresNewRequest
                                ? "Save your choice to continue the download you requested."
                                : "Saving does not start a download."))
                }
            }
            .formStyle(.grouped)
            #if os(iOS)
                .navigationTitle(Text("New Downloads").accessibilityLabel("New Download Options"))
                .navigationBarTitleDisplayMode(.inline)
            #else
                .navigationTitle("New Download Options")
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("downloads-options-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(oneTime ? "Download" : "Save") {
                        guard supported else { return }
                        let saved =
                            commit?(draft)
                            ?? preferences.applyDownloadOptions(
                                draft, systemManagementAvailable: systemManagementAvailable,
                                allowManagedOriginal: allowsManagedOriginalPreference)
                        if saved { dismiss() }
                    }
                    .disabled(!supported)
                    .accessibilityIdentifier("downloads-options-save")
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 520, idealWidth: 560, minHeight: 480, idealHeight: 600)
        #endif
    }
}

/// Bound to the visible account's existing download owner, never to a global request.
struct FoundationDownloadOptionsResolution: ViewModifier {
    @ObservedObject var downloads: FoundationDownloads
    @ObservedObject var preferences: FoundationPlaybackPreferences

    func body(content: Content) -> some View {
        let presentedID = downloads.optionsRequest?.id
        let interrupted = downloads.interruptedOriginalOwner
        content
            .alert(
                "Download Paused",
                isPresented: Binding(
                    get: { interrupted != nil },
                    set: { showing in
                        if !showing, let interrupted {
                            downloads.dismissOriginalInterruption(
                                interrupted.reconciliationIdentity)
                        }
                    }), presenting: interrupted
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { owner in
                Text(
                    "VelaCanto became inactive before “\(owner.item.title)” started. Keep the app open and choose Retry Download from the song’s menu."
                )
            }
            .sheet(
                item: Binding(
                    get: { downloads.optionsRequest },
                    set: { value in
                        if value == nil, let presentedID {
                            downloads.dismissDownloadOptions(requestID: presentedID)
                        }
                    })
            ) { request in
                FoundationNewDownloadOptionsView(
                    initial: request.initial, requiresNewRequest: request.requiresNewRequest,
                    request: request
                ) { options in
                    if FoundationDownloadOptions.supportsManagedOriginal
                        && request.hasOneTimeAlternatives
                    {
                        return downloads.resolveOriginalAlternative(
                            requestID: request.id, options: options)
                    }
                    return downloads.resolveDownloadOptions(requestID: request.id, options: options)
                    {
                        #if os(iOS)
                            preferences.applyDownloadOptions($0, systemManagementAvailable: true)
                        #else
                            preferences.applyDownloadOptions($0, systemManagementAvailable: false)
                        #endif
                    }
                }
                .environmentObject(preferences)
            }
            .preference(
                key: FoundationIntroductionBlockerPreferenceKey.self,
                value: downloads.optionsRequest != nil)
    }
}

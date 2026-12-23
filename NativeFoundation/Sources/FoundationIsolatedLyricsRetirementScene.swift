#if FOUNDATION_ISOLATED_TEST_HOST && os(macOS)
    import Foundation
    import Security
    import SwiftUI

    /// A real app Scene for the external Mac UI test, never part of the normal app target.
    struct FoundationIsolatedLyricsRetirementScene: View {
        @StateObject private var owner = FoundationIsolatedLyricsRetirementOwner()

        var body: some View {
            #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-foundationRootSessionRecovery") {
                    if let context = FoundationRootSessionRecoveryContext.admitted {
                        FoundationRootSessionRecoveryScene(context: context)
                    } else {
                        Text("Synthetic recovery fixture admission rejected")
                    }
                } else {
                    retirementBody
                }
            #else
                retirementBody
            #endif
        }

        private var retirementBody: some View {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(owner.phase).accessibilityIdentifier("root-retirement-phase")
                    Text(owner.facts).accessibilityIdentifier("root-retirement-facts")
                    HStack {
                        Button("Sign out fixture") { owner.signOut() }
                            .accessibilityIdentifier("root-retirement-signout")
                        Button("Release held reply") { owner.releaseReply() }
                            .accessibilityIdentifier("root-retirement-release")
                        Button("Inspect retirement") { owner.inspectRetirement() }
                            .accessibilityIdentifier("root-retirement-inspect")
                        Button("Clean fixture") { owner.clean() }
                            .accessibilityIdentifier("root-retirement-clean")
                        Button("Abort fixture") { owner.abort() }
                            .accessibilityIdentifier("root-retirement-abort")
                    }
                }
                .font(.caption).padding(8)
                Divider()
                if let model = owner.model {
                    FoundationRootView(model: model)
                        .onChange(of: model.library == nil && model.player == nil) { _, _ in
                            owner.observeRoot()
                        }
                } else {
                    ProgressView("Preparing isolated root")
                }
            }
            .frame(minWidth: 1200, minHeight: 860)
            .task { await owner.start() }
        }
    }

    private actor FoundationIsolatedLyricsReply {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false

        func hold() async {
            guard !released else { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    @MainActor
    private final class FoundationIsolatedLyricsRetirementOwner: ObservableObject {
        @Published private(set) var model: FoundationAppModel?
        @Published private(set) var phase = "preparing"
        @Published private(set) var facts = "not-ready"
        private let reply = FoundationIsolatedLyricsReply()
        private let revocation = FoundationIsolatedLyricsReply()
        private var root: URL?
        private var suite = ""
        private var defaults: UserDefaults?
        private var tasks: [Task<Void, Never>] = []
        private var revocations: [Task<Bool, Never>] = []
        private var retiredLibrary: FoundationJellyfinLibrary?
        private var retiredPlayer: FoundationPlayer?
        private var occurrenceID: UUID?
        private var sentinels: [URL] = []
        private var pinKey = ""
        private let bytes = Data("unrelated account must survive root retirement".utf8)
        private var entered = 0
        private var signoutInvoked = false
        private var cancelled = false
        private var returned = false
        private var held = false
        private var started = false
        private var inspection: Task<Void, Never>?

        func start() async {
            guard !started else { return }
            started = true
            do {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                    "VelaCanto-RootLyrics-" + UUID().uuidString, isDirectory: true)
                self.root = root
                suite = "VelaCanto.Isolation.RootLyrics." + UUID().uuidString
                guard let defaults = UserDefaults(suiteName: suite) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                self.defaults = defaults
                let storage = FoundationScopedAccountStorage(root: root, defaults: defaults)
                defaults.set(
                    "data-protection-ready", forKey: FoundationAppModel.credentialBackendKey)
                let gate = reply
                let revocation = revocation
                let credentials = FoundationCredentials.Operations(
                    update: { _, _ in errSecSuccess }, add: { _ in errSecSuccess },
                    copy: { _ in (errSecItemNotFound, nil) }, delete: { _ in errSecSuccess })
                let isolation = FoundationAppRuntimeIsolation(
                    storage: storage, credentials: credentials,
                    load: { [weak self] request in
                        guard request.url?.path.hasSuffix("/Lyrics") == true else {
                            throw URLError(.notConnectedToInternet)
                        }
                        await self?.providerEntered()
                        await withTaskCancellationHandler {
                            // The provider deliberately ignores cancellation until released.
                            await gate.hold()
                        } onCancel: {
                            Task { @MainActor [weak self] in self?.providerCancelled() }
                        }
                        await self?.providerReturned()
                        return (
                            Data(
                                "{\"Lyrics\":[{\"Text\":\"Retired account lyrics must never appear\"}]}"
                                    .utf8),
                            HTTPURLResponse(
                                url: request.url!, statusCode: 200, httpVersion: nil,
                                headerFields: nil)!
                        )
                    },
                    revoke: { _ in
                        Task {
                            await revocation.hold()
                            return false
                        }
                    },
                    diagnostic: { _ in },
                    taskStarted: { [weak self] in self?.tasks.append($0) },
                    revocationStarted: { [weak self] in self?.revocations.append($0) })
                let model = FoundationAppModel(
                    restoreAccount: { $0.restoreCredentials() }, isolation: isolation)
                _ = await model.ensureReady()
                let accept = try await model.prepareSignIn {
                    FoundationSession(
                        serverURL: URL(string: "https://synthetic.invalid")!,
                        accessToken: "synthetic",
                        userID: "00000000000000000000000000000001",
                        deviceID: "00000000-0000-0000-0000-000000000002")
                }
                try await accept()
                for task in tasks {
                    guard await join(task) else {
                        phase = "startup-timeout"
                        return
                    }
                }
                guard let library = model.library, let player = model.player else {
                    throw CocoaError(.coderInvalidValue)
                }
                retiredLibrary = library
                retiredPlayer = player
                let track = FoundationItem(
                    id: "00000000000000000000000000000003", title: "Synthetic lyrics track",
                    subtitle: "", kind: .track, duration: nil)
                let occurrence = FoundationQueueEntry(item: track)
                occurrenceID = occurrence.id
                player.restoreSession(
                    .init(
                        entries: [occurrence], selectedEntryID: occurrence.id,
                        shuffleEnabled: false, repeatMode: .off))
                let otherScope = FoundationMusicLibraryStore.digest(
                    "jellyfin\0https://synthetic.invalid\0" + "00000000000000000000000000000002")
                let cacheScope = FoundationArtworkCache.digest(otherScope)
                pinKey = FoundationPinStorage.key(for: otherScope)
                defaults.set(bytes, forKey: pinKey)
                sentinels = [
                    storage.playback.appendingPathComponent(otherScope),
                    storage.selections.appendingPathComponent(otherScope),
                    FoundationDownloadStorage.directory(scope: otherScope, root: storage.downloads),
                    storage.artwork.appendingPathComponent(cacheScope),
                    storage.pages.appendingPathComponent(cacheScope),
                ].map { $0.appendingPathComponent("sentinel") }
                for sentinel in sentinels {
                    try FileManager.default.createDirectory(
                        at: sentinel.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try bytes.write(to: sentinel)
                }
                self.model = model
                phase = "ready"
                publishFacts()
            } catch {
                phase = "setup-failed"
                facts = String(describing: error)
            }
        }

        private func providerEntered() {
            entered += 1
            held = true
            phase = "provider-entered"
            publishFacts()
        }

        private func providerCancelled() {
            cancelled = true
            phase = "provider-cancelled"
            publishFacts()
        }

        private func providerReturned() {
            returned = true
            held = false
            phase = "provider-returned"
            publishFacts()
        }

        private func publishFacts(permits: Int? = nil) {
            let unchanged = occurrenceID != nil && retiredPlayer?.selectedEntryID == occurrenceID
            let intact =
                !sentinels.isEmpty
                && sentinels.allSatisfy {
                    (try? Data(contentsOf: $0)) == bytes
                } && defaults?.data(forKey: pinKey) == bytes
            let rootGone = model?.library == nil && model?.player == nil
            facts = [
                "requests=\(entered)", "held=\(held)", "cancelled=\(cancelled)",
                "signout-invoked=\(signoutInvoked)",
                "returned=\(returned)", "selection=\(unchanged)", "unrelated=\(intact)",
                "root-gone=\(rootGone)", "permits=\(permits.map(String.init) ?? "unknown")",
                "cleanup-error=\(model?.signOutCleanupError != nil)",
                "cleaning=\(model?.isCleaningDownloads ?? false)",
            ].joined(separator: ";")
        }

        func observeRoot() { publishFacts() }

        func signOut() {
            guard entered == 1, held, !cancelled else { return }
            signoutInvoked = true
            model?.signOut()
            if let task = retiredPlayer?.sessionTask { tasks.append(task) }
            publishFacts()
        }

        func releaseReply() {
            Task { await reply.release() }
        }

        func inspectRetirement() {
            guard inspection == nil else { return }
            inspection = Task {
                defer { inspection = nil }
                let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                var permits = await retiredLibrary?.networkAdmission.activeCount ?? -1
                while permits != 0, ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(20))
                    permits = await retiredLibrary?.networkAdmission.activeCount ?? -1
                }
                await revocation.release()
                for task in tasks {
                    guard await join(task) else {
                        phase = "teardown-timeout"
                        return
                    }
                }
                for task in revocations {
                    let completion = Task { _ = await task.value }
                    guard await join(completion) else {
                        phase = "revocation-timeout"
                        return
                    }
                }
                publishFacts(permits: permits)
                phase = "inspected"
            }
        }

        /// Failure teardown releases both noncooperative gates before any attempted join.
        /// It deliberately retains this fixture's UUID root for private diagnosis.
        func abort() {
            guard phase != "cleaned" else { return }
            Task {
                await reply.release()
                await revocation.release()
            }
            if model?.library != nil { model?.signOut() }
        }

        private func join(_ task: Task<Void, Never>) async -> Bool {
            var completed = false
            let waiter = Task {
                await task.value
                completed = true
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !completed, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            // Cancelling this observer does not terminate an uncooperative underlying task.
            // A timeout fails the fixture and retains its data; the external runner ends it.
            if !completed { waiter.cancel() }
            return completed
        }

        func clean() {
            guard phase == "inspected", model?.library == nil, model?.player == nil,
                model?.signOutCleanupError == nil, model?.isCleaningDownloads == false,
                returned, cancelled, entered == 1, !held, let root
            else { return }
            Task {
                guard await retiredLibrary?.networkAdmission.activeCount == 0 else { return }
                do {
                    try FileManager.default.removeItem(at: root)
                    defaults?.removePersistentDomain(forName: suite)
                    phase = "cleaned"
                } catch {
                    phase = "cleanup-failed"
                }
            }
        }
    }
    #if DEBUG
        /// Disposable Mac actual-Root coverage. Never a normal app or device entry point.
        private struct FoundationRootSessionRecoveryContext {
            let id: UUID
            let failure: FoundationLibraryError
            static var admitted: Self? {
                let process = ProcessInfo.processInfo
                guard
                    Bundle.main.bundleIdentifier
                        == "com.chameleonenterprise.velacanto.isolationtesting",
                    process.arguments.contains("-foundationTesting"),
                    process.arguments.contains("-foundationRootLyricsRetirement"),
                    process.arguments.contains("-foundationRootSessionRecovery"),
                    let raw = process.environment["FOUNDATION_ROOT_RECOVERY_NAMESPACE"],
                    let id = UUID(uuidString: raw), id.uuidString == raw,
                    let category = process.environment["FOUNDATION_ROOT_RECOVERY_CATEGORY"],
                    [
                        "authentication", "secureConnection", "credentials", "invalidServer",
                        "invalidResponse", "unavailable",
                    ].contains(category),
                    let failure = FoundationLibraryError(rawValue: category)
                else { return nil }
                return Self(id: id, failure: failure)
            }
        }

        private actor FoundationRootSessionRecoveryTransport {
            private var failure: FoundationLibraryError? = .unavailable
            private var requests = 0
            func setFailure(_ failure: FoundationLibraryError?) { self.failure = failure }
            func load(_ request: URLRequest) throws -> (Data, URLResponse) {
                guard requests < 256, request.httpMethod == nil || request.httpMethod == "GET",
                    let url = request.url, url.scheme == "https", url.host == "synthetic.invalid",
                    url.user == nil, url.password == nil, url.absoluteString.utf8.count <= 8192,
                    url.path.utf8.count <= 256
                else { throw FoundationLibraryError.invalidResponse }
                requests += 1
                // This scenario rejects catalog access, not the signed-in profile token.
                // A rejected profile intentionally opens real reauthentication and stops
                // selection; do not accidentally invoke that different production path.
                if url.path == "/Users/Me" {
                    return (
                        Data(
                            "{\"Id\":\"00000000000000000000000000000001\",\"Name\":\"Synthetic account\"}"
                                .utf8),
                        HTTPURLResponse(
                            url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    )
                }
                if let failure { throw failure }
                // Exact current Root/Home paths: catalog/retry, library choice, genre census,
                // and foreground listening discovery. Unknown routes never reach URLSession.
                let data: Data
                switch url.path {
                case "/Items", "/UserViews", "/MusicGenres":
                    data = Data("{\"Items\":[],\"TotalRecordCount\":0,\"StartIndex\":0}".utf8)
                case "/Sessions":
                    data = Data("[]".utf8)
                default:
                    throw FoundationLibraryError.unavailable
                }
                return (
                    data,
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
        }

        private struct FoundationRootSessionRecoveryScene: View {
            let context: FoundationRootSessionRecoveryContext
            @StateObject private var owner = FoundationRootSessionRecoveryOwner()
            var body: some View {
                VStack(spacing: 0) {
                    VStack(alignment: .leading) {
                        Text(owner.phase).accessibilityIdentifier("root-recovery-phase")
                        Text(owner.facts).accessibilityIdentifier("root-recovery-facts")
                        HStack {
                            Button("Make synthetic server available") { owner.allowSuccess() }
                                .accessibilityIdentifier("root-recovery-allow")
                            Button("Inspect recovery") { owner.inspect() }
                                .accessibilityIdentifier("root-recovery-inspect")
                            Button("Sign out with cleanup blocker") { owner.signOutBlocked() }
                                .accessibilityIdentifier("root-recovery-signout")
                            Button("Clean fixture") { owner.clean() }
                                .accessibilityIdentifier("root-recovery-clean")
                            Button("Abort fixture") { owner.abort() }
                                .accessibilityIdentifier("root-recovery-abort")
                        }
                    }.font(.caption).padding(8)
                    Divider()
                    if let model = owner.model { FoundationRootView(model: model) }
                }
                .frame(minWidth: 1200, minHeight: 860)
                .task { await owner.start(context) }
            }
        }

        @MainActor
        private final class FoundationRootSessionRecoveryOwner: ObservableObject {
            @Published private(set) var model: FoundationAppModel?
            @Published private(set) var phase = "preparing"
            @Published private(set) var facts = "not-ready"
            private let transport = FoundationRootSessionRecoveryTransport()
            private var root: URL?
            private var defaults: UserDefaults?
            private var suite = ""
            private var tasks: [Task<Void, Never>] = []
            private var revocations: [Task<Bool, Never>] = []
            private var operation: Task<Void, Never>?
            private var player: FoundationPlayer?
            private var library: FoundationJellyfinLibrary?
            private var occurrence: UUID?
            private var directory: URL?
            private var receipt: URL?
            private var started = false
            private let track = FoundationItem(
                id: "00000000000000000000000000000003", title: "Retained synthetic track",
                subtitle: "", kind: .track, duration: nil)
            private let pin = FoundationItem(
                id: "00000000000000000000000000000004", title: "Retained synthetic album",
                subtitle: "", kind: .album, duration: nil)
            private let session = FoundationSession(
                serverURL: URL(string: "https://synthetic.invalid")!, accessToken: "synthetic",
                userID: "00000000000000000000000000000001",
                deviceID: "00000000-0000-0000-0000-000000000002")

            func start(_ context: FoundationRootSessionRecoveryContext) async {
                guard !started else { return }
                started = true
                do {
                    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                        "VelaCanto-RootRecovery-" + context.id.uuidString, isDirectory: true)
                    guard !FileManager.default.fileExists(atPath: root.path) else {
                        throw CocoaError(.fileWriteFileExists)
                    }
                    self.root = root
                    suite = "VelaCanto.Isolation.RootRecovery." + context.id.uuidString
                    guard let defaults = UserDefaults(suiteName: suite),
                        defaults.persistentDomain(forName: suite) == nil
                    else { throw CocoaError(.fileWriteFileExists) }
                    self.defaults = defaults
                    let storage = FoundationScopedAccountStorage(root: root, defaults: defaults)
                    defaults.set(
                        "data-protection-ready", forKey: FoundationAppModel.credentialBackendKey)
                    let transport = transport
                    let credentials = FoundationCredentials.Operations(
                        update: { _, _ in errSecSuccess }, add: { _ in errSecSuccess },
                        copy: { _ in (errSecItemNotFound, nil) }, delete: { _ in errSecSuccess })
                    let isolation = FoundationAppRuntimeIsolation(
                        storage: storage, credentials: credentials,
                        load: { try await transport.load($0) }, revoke: { _ in Task { false } },
                        diagnostic: { _ in },
                        taskStarted: { [weak self] in self?.tasks.append($0) },
                        revocationStarted: { [weak self] in self?.revocations.append($0) },
                        verifyInventoryFiles: { files, directory in
                            guard files.count <= 1,
                                files.allSatisfy({ id, file in
                                    id == "00000000000000000000000000000003"
                                        && file.name == "synthetic.catalog" && file.bytes > 0
                                        && file.bytes <= 64 && file.nativePackage == nil
                                })
                            else { throw FoundationLibraryError.unavailable }
                            return try await FoundationDownloadStorage.verifiedFiles(
                                files, directory: directory)
                        })
                    let model = FoundationAppModel(
                        restoreAccount: { $0.restoreCredentials() }, isolation: isolation)
                    _ = await model.ensureReady()
                    let acceptance = try await model.prepareSignIn { self.session }
                    let scope = FoundationMusicLibraryStore.digest(
                        "jellyfin\0" + session.serverURL.absoluteString + "\0" + session.userID)
                    let directory = FoundationDownloadStorage.directory(
                        scope: scope, root: storage.downloads)
                    self.directory = directory
                    try FoundationDownloadStorage.prepare(directory)
                    let file = directory.appendingPathComponent("synthetic.catalog")
                    let bytes = Data("owned non-audio catalog fixture".utf8)
                    try bytes.write(to: file)
                    try FoundationDownloadStorage.protect(file)
                    let stored = FoundationStoredDownloadItem(track)
                    var manifest = FoundationDownloadManifest()
                    manifest.owners = [
                        .init(
                            id: "track:" + track.id, item: stored,
                            tracks: [stored], paused: true, expanded: true)
                    ]
                    manifest.files[track.id] = .init(
                        name: file.lastPathComponent,
                        bytes: Int64(bytes.count),
                        digest: try FoundationDownloadStorage.digest(file))
                    try FoundationDownloadStorage.save(manifest, directory: directory)
                    try await acceptance()
                    if let inventory = model.downloads?.inventoryTaskForTesting {
                        tasks.append(inventory)
                    }
                    guard await joinOwnedTasks(), let player = model.player,
                        let library = model.library, let connectivity = model.connectivity,
                        let downloads = model.downloads, downloads.isReady(track)
                    else { throw CocoaError(.coderInvalidValue) }
                    self.player = player
                    self.library = library
                    let entry = FoundationQueueEntry(item: track)
                    occurrence = entry.id
                    player.restoreSession(
                        .init(
                            entries: [entry], selectedEntryID: entry.id,
                            shuffleEnabled: false, repeatMode: .off))
                    model.actions?.togglePin(pin)
                    connectivity.update(status: .available, wifiOrWired: true, cellular: false)
                    await transport.setFailure(context.failure)
                    await connectivity.retryOnline()
                    guard connectivity.retryFailure == context.failure else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    self.model = model
                    phase = "failed"
                    inspect()
                } catch {
                    phase = "setup-failed"
                    facts = "synthetic-setup-failed"
                }
            }

            func allowSuccess() {
                guard operation == nil, phase == "failed" else { return }
                operation = Task {
                    await transport.setFailure(nil)
                    // Does not call Retry or alter Connectivity. Only the actual Root button does.
                    phase = "server-available"
                    operation = nil
                }
            }

            func inspect() {
                guard let model else { return }
                // Mirror only the actual Root signed-in branch's readiness inputs.
                // Diagnostic facts neither create missing owners nor change authentication.
                let rootReady =
                    !model.requiresSignIn && model.library != nil && model.player != nil
                    && model.actions != nil && model.primaryGenres != nil
                    && model.currentArtwork != nil && model.downloads != nil
                    && model.connectivity != nil
                let retained =
                    model.library != nil && library != nil
                    && model.library?.networkAdmission === library?.networkAdmission
                    && model.library?.catalogAccountIdentity == library?.catalogAccountIdentity
                    && model.player === player
                    && player?.selectedEntryID == occurrence && player?.state == .paused
                    && player?.queue.count == 1 && model.actions?.isPinned(pin) == true
                    && model.downloads?.isReady(track) == true
                facts =
                    "retained=\(retained);revision=\(model.connectivity?.successfulRetryRevision ?? -1);"
                    + "failure=\(model.connectivity?.retryFailure?.rawValue ?? "none");"
                    + "root-gone=\(model.library == nil && model.player == nil);"
                    + "cleaning=\(model.isCleaningDownloads);"
                    + "requires-signin=\(model.requiresSignIn);"
                    + "primary-genres=\(model.primaryGenres != nil);"
                    + "current-artwork=\(model.currentArtwork != nil);root-ready=\(rootReady)"
            }

            func signOutBlocked() {
                guard operation == nil, let model, model.library != nil, let directory else {
                    return
                }
                do {
                    let receipt = directory.appendingPathComponent("native-receipt-synthetic")
                    try Data("owned synthetic cleanup blocker".utf8).write(to: receipt)
                    try FoundationDownloadStorage.protect(receipt)
                    self.receipt = receipt
                    model.signOut()
                    phase = "signing-out"
                    operation = Task {
                        guard await joinOwnedTasks() else {
                            phase = "teardown-timeout"
                            operation = nil
                            return
                        }
                        inspect()
                        phase = "signed-out"
                        operation = nil
                    }
                } catch { phase = "blocker-failed" }
            }

            func clean() {
                guard operation == nil, phase != "cleaned", let model else { return }
                operation = Task {
                    do {
                        if let receipt, FileManager.default.fileExists(atPath: receipt.path) {
                            try FileManager.default.removeItem(at: receipt)
                        }
                        if model.library != nil { model.signOut() }
                        guard await joinOwnedTasks() else { throw CocoaError(.fileReadUnknown) }
                        // The real pre-sign-in cleanup retry is the existing owner of failed removal.
                        if model.signOutCleanupError != nil {
                            _ = try await model.prepareSignIn { self.session }
                            guard await joinOwnedTasks() else { throw CocoaError(.fileReadUnknown) }
                        }
                        guard !model.isCleaningDownloads, model.signOutCleanupError == nil,
                            model.library == nil, model.player == nil,
                            await library?.networkAdmission.activeCount == 0, let root
                        else { throw CocoaError(.fileReadUnknown) }
                        try FileManager.default.removeItem(at: root)
                        defaults?.removePersistentDomain(forName: suite)
                        phase = "cleaned"
                    } catch { phase = "cleanup-failed" }
                    operation = nil
                }
            }

            func abort() {
                // Retain owned data on failure. Close admission via actual sign-out, never retry forever.
                operation?.cancel()
                if model?.library != nil { model?.signOut() }
            }

            private func joinOwnedTasks() async -> Bool {
                guard tasks.count <= 32, revocations.count <= 4 else { return false }
                var completed = false
                let waiter = Task {
                    var taskIndex = 0
                    var revocationIndex = 0
                    while taskIndex < tasks.count || revocationIndex < revocations.count {
                        guard tasks.count <= 32, revocations.count <= 4 else { return }
                        if taskIndex < tasks.count {
                            let task = tasks[taskIndex]
                            taskIndex += 1
                            await task.value
                        } else {
                            let task = revocations[revocationIndex]
                            revocationIndex += 1
                            _ = await task.value
                        }
                    }
                    completed = true
                }
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                while !completed, ContinuousClock.now < deadline, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                if !completed { waiter.cancel() }
                return completed && !Task.isCancelled
            }
        }
    #endif

#endif

#if DEBUG && FOUNDATION_ISOLATED_TEST_HOST && os(macOS)
    import AppKit
    import Darwin
    import Foundation
    import Observation
    import SwiftUI

    /// An operator-owned native folder proof, separate from all normal app storage.
    struct FoundationLocalCatalogProofContext: Sendable {
        static let argument = "-foundationLocalCatalogProof"
        static let folderEnvironment = "FOUNDATION_LOCAL_CATALOG_FOLDER"
        static let markerName = ".velacanto-local-catalog-owner"
        let runID: UUID
        let root: URL
        let expectedFolder: URL

        static func admitted(
            arguments: [String], environment: [String: String], bundle: String?,
            support: URL = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask)[0]
        ) -> Self? {
            guard bundle == "com.chameleonenterprise.velacanto.isolationtesting",
                arguments.contains("-foundationTesting"), arguments.contains(argument),
                let value = environment["FOUNDATION_UI_RUN_ID"], let id = UUID(uuidString: value),
                let path = environment[folderEnvironment], path.hasPrefix("/"),
                !path.contains("\0"), path.utf8.count <= 4096, support.isFileURL
            else { return nil }
            let folder = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            guard folder.path == path,
                folder.lastPathComponent == "VelaCanto-LocalCatalog-" + id.uuidString
            else { return nil }
            let root = support.appendingPathComponent(
                "VelaCantoLocalCatalogProof", isDirectory: true
            )
            .appendingPathComponent(id.uuidString, isDirectory: true)
            guard !root.pathComponents.starts(with: folder.pathComponents) else { return nil }
            return .init(runID: id, root: root, expectedFolder: folder)
        }

        var sourceStorage: URL { root.appendingPathComponent("source", isDirectory: true) }
        private var closed: URL {
            root.deletingLastPathComponent().appendingPathComponent(runID.uuidString + ".closed")
        }

        /// Reuse is deliberate: the same immutable app/run must restore after relaunch.
        func prepare() throws {
            if try entryExists(closed) {
                try verifyToken(
                    in: closed.deletingLastPathComponent(), leaf: closed.lastPathComponent)
                throw Failure.completedRun
            }
            if try entryExists(root) {
                try verifyMarker(in: root)
                return
            }
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try Data(runID.uuidString.utf8).write(
                to: root.appendingPathComponent(Self.markerName),
                options: [.atomic, .completeFileProtection])
        }

        /// Called under the real native picker/decoded bookmark access scope only.
        func verifySelectedFolder(_ selected: URL) throws {
            guard selected.isFileURL,
                selected.standardizedFileURL.path == expectedFolder.path
            else { throw Failure.unexpectedFolder }
            try verifyMarker(in: selected)
        }

        func verifyMarker(in directory: URL) throws {
            try verifyToken(in: directory, leaf: Self.markerName)
        }

        private func verifyToken(in directory: URL, leaf: String) throws {
            let descriptor = open(
                directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            defer { close(descriptor) }
            let file = openat(
                descriptor, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            defer { try? handle.close() }
            var values = stat()
            let expected = Data(runID.uuidString.utf8)
            guard fstat(file, &values) == 0,
                values.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                values.st_size == Int64(expected.count),
                try handle.read(upToCount: expected.count + 1) == expected
            else { throw Failure.invalidMarker }
        }

        /// No music is touched. A small completion marker prevents late/relaunched reuse.
        func removeOwnedData() throws {
            try verifyMarker(in: root)
            guard
                let entries = FileManager.default.enumerator(
                    at: root, includingPropertiesForKeys: [.isSymbolicLinkKey])
            else { throw Failure.invalidMarker }
            var count = 0
            for case let entry as URL in entries {
                count += 1
                guard count <= 64,
                    try entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
                else { throw Failure.invalidMarker }
            }
            if try entryExists(closed) {
                try verifyToken(
                    in: closed.deletingLastPathComponent(), leaf: closed.lastPathComponent)
            } else {
                try Data(runID.uuidString.utf8).write(
                    to: closed, options: [.atomic, .completeFileProtection])
            }
            try FileManager.default.removeItem(at: root)
        }

        private func entryExists(_ url: URL) throws -> Bool {
            var value = stat()
            if lstat(url.path, &value) == 0 { return true }
            guard errno == ENOENT else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            return false
        }

        enum Failure: Error { case invalidMarker, unexpectedFolder, completedRun, workUnavailable }

        /// Codes/categories only: never stringify an error containing a URL/bookmark.
        static func failureCategory(_ error: Error) -> String {
            if let failure = error as? Failure {
                switch failure {
                case .invalidMarker: return "invalid-owner-marker"
                case .unexpectedFolder: return "unexpected-folder"
                case .completedRun: return "completed-run"
                case .workUnavailable: return "native-work-not-admitted"
                }
            }
            if error is CancellationError { return "cancelled" }
            if error is FoundationLocalFolderAccess.AccessFailure {
                return "native-access-unavailable"
            }
            let value = error as NSError
            guard value.domain == NSCocoaErrorDomain || value.domain == NSPOSIXErrorDomain else {
                return "other-error"
            }
            let underlying = value.userInfo[NSUnderlyingErrorKey] as? NSError
            let posix = underlying?.domain == NSPOSIXErrorDomain ? underlying?.code : nil
            return "\(value.domain):\(value.code);posix=\(posix.map(String.init) ?? "none")"
        }
    }

    /// Counts the actual native bookmark/scan scope, not merely model.activity.
    final class FoundationLocalCatalogProofEvents: @unchecked Sendable {
        enum Kind { case bookmark, refresh }
        struct Snapshot: Sendable {
            let bookmarks: Int
            let refreshes: Int
            let grants: Int
            let active: Bool
            let retired: Bool
            let failure: String
        }
        private let lock = NSLock()
        private var active: UUID?
        private var retired = false
        private var admissions = 0
        private var bookmarks = 0
        private var refreshes = 0
        private var grants = 0
        private var failure = "none"

        func begin(_ kind: Kind) throws -> UUID {
            lock.lock()
            defer { lock.unlock() }
            guard !retired, active == nil, admissions < 32 else {
                throw FoundationLocalCatalogProofContext.Failure.workUnavailable
            }
            let token = UUID()
            active = token
            admissions += 1
            switch kind {
            case .bookmark: bookmarks += 1
            case .refresh: refreshes += 1
            }
            return token
        }

        func grant(_ token: UUID) {
            lock.lock()
            defer { lock.unlock() }
            if active == token { grants += 1 }
        }

        func failed(_ error: Error, token: UUID) {
            let category = FoundationLocalCatalogProofContext.failureCategory(error)
            lock.lock()
            defer { lock.unlock() }
            if active == token { failure = category }
        }

        func finish(_ token: UUID) {
            lock.lock()
            defer { lock.unlock() }
            if active == token { active = nil }
        }

        func retireIfIdle() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard active == nil else { return false }
            retired = true
            return true
        }

        func snapshot() -> Snapshot {
            lock.lock()
            defer { lock.unlock() }
            return .init(
                bookmarks: bookmarks, refreshes: refreshes, grants: grants,
                active: active != nil, retired: retired, failure: failure)
        }
    }

    struct FoundationIsolatedLocalCatalogScene: View {
        // Context is an immutable per-run seed, not a changing parent selection.
        @State private var owner: FoundationLocalCatalogProofOwner
        @State private var showingLibrary = false

        init(context: FoundationLocalCatalogProofContext) {
            _owner = State(initialValue: FoundationLocalCatalogProofOwner(context: context))
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                Text("Synthetic local-catalog native proof").font(.title2)
                Text("No account, player or network. Choose only the prepared synthetic folder.")
                Text(owner.phase).accessibilityIdentifier("local-proof-phase")
                Text(owner.facts).font(.caption).textSelection(.enabled)
                    .accessibilityIdentifier("local-proof-facts")
                HStack {
                    Button("Open Local Library") { showingLibrary = true }
                        .disabled(!owner.ready)
                    Button("Inspect proof") { owner.inspect() }.disabled(!owner.ready)
                    Button("Clean proof storage") {
                        showingLibrary = false
                        owner.clean()
                    }
                    .disabled(!owner.canClean)
                }
                Text(
                    "Quit and relaunch with the same run context to test bookmark restoration. Clean retains a completion marker and blocks reuse."
                )
                .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(20)
            .frame(minWidth: 640, minHeight: 440)
            .sheet(isPresented: $showingLibrary) {
                FoundationLocalLibraryView(model: owner.model)
            }
            .task { await owner.prepare() }
        }
    }

    @MainActor
    @Observable
    private final class FoundationLocalCatalogProofOwner {
        let model: FoundationLocalLibraryModel
        private(set) var ready = false
        private(set) var phase = "not-started"
        private(set) var facts = "No native folder access has been requested."
        @ObservationIgnored private let context: FoundationLocalCatalogProofContext
        @ObservationIgnored private let source: FoundationLocalSource
        @ObservationIgnored private let events: FoundationLocalCatalogProofEvents
        @ObservationIgnored private var started = false
        @ObservationIgnored private var inspection: Task<Void, Never>?
        @ObservationIgnored private var cleaning = false

        var canClean: Bool {
            ready && !cleaning && model.activity == nil && !events.snapshot().active
        }

        init(context: FoundationLocalCatalogProofContext) {
            self.context = context
            let events = FoundationLocalCatalogProofEvents()
            self.events = events
            let source = FoundationLocalSource(
                storage: context.sourceStorage,
                makeBookmark: { selected in
                    let token = try events.begin(.bookmark)
                    defer { events.finish(token) }
                    do {
                        try context.verifySelectedFolder(selected)
                        return try FoundationLocalFolderAccess.bookmark(for: selected)
                    } catch {
                        events.failed(error, token: token)
                        throw error
                    }
                },
                scan: { bookmark, sourceID, index in
                    try Task.checkCancellation()
                    let token = try events.begin(.refresh)
                    defer { events.finish(token) }
                    do {
                        return try await FoundationLocalFolderAccess.withAccess(to: bookmark) {
                            root in
                            try context.verifySelectedFolder(root)
                            try Task.checkCancellation()
                            events.grant(token)
                            return try await index.refresh(sourceID: sourceID, authorizedRoot: root)
                        }
                    } catch {
                        events.failed(error, token: token)
                        throw error
                    }
                })
            self.source = source
            model = FoundationLocalLibraryModel(source: source)
        }

        func prepare() async {
            guard !started else { return }
            started = true
            do {
                try context.prepare()
                await model.restore().value
                ready = true
                phase = "ready-for-native-review"
                inspect()
            } catch {
                phase = "preparation-failed"
                facts = FoundationLocalCatalogProofContext.failureCategory(error)
            }
        }

        func inspect() {
            guard ready, !cleaning, inspection == nil, model.activity == nil else { return }
            let revision = model.presentationRevision
            inspection = Task { [weak self] in
                guard let self else { return }
                defer { inspection = nil }
                do {
                    let selected = try await source.selection()
                    let cached = try await source.cachedCatalog()
                    try Task.checkCancellation()
                    guard !cleaning, revision == model.presentationRevision else { return }
                    let values = events.snapshot()
                    let selectionProtection = protection(
                        context.sourceStorage.appendingPathComponent("selection.json"))
                    let indexProtection =
                        selected.map {
                            self.protection(
                                self.context.sourceStorage.appendingPathComponent("catalogs")
                                    .appendingPathComponent($0.sourceID.uuidString + ".json"))
                        } ?? "absent"
                    facts =
                        "selectionStored=\(selected != nil);sourceMatches=\(selected?.sourceID == cached?.sourceID);state=\(cached?.state.rawValue ?? "none");records=\(cached?.records.count ?? 0);missing=\(cached?.records.filter(\.missing).count ?? 0);bookmarkAttempts=\(values.bookmarks);refreshAttempts=\(values.refreshes);nativeGrants=\(values.grants);activeNativeWork=\(values.active);retired=\(values.retired);lastNativeFailure=\(values.failure);modelError=\(model.errorMessage != nil);selectionProtection=\(selectionProtection);indexProtection=\(indexProtection)"
                } catch {
                    facts = FoundationLocalCatalogProofContext.failureCategory(error)
                }
            }
        }

        private func protection(_ file: URL) -> String {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                attributes[.type] as? FileAttributeType == .typeRegular
            else { return "absent-or-unavailable" }
            let raw =
                (attributes[.protectionKey] as? FileProtectionType)?.rawValue
                ?? attributes[.protectionKey] as? String
            switch raw {
            case FileProtectionType.complete.rawValue: return "complete"
            case FileProtectionType.completeUnlessOpen.rawValue: return "complete-unless-open"
            case FileProtectionType.completeUntilFirstUserAuthentication.rawValue:
                return "complete-until-first-authentication"
            case FileProtectionType.none.rawValue: return "none"
            default: return "unreported"
            }
        }

        func clean() {
            guard ready, !cleaning, model.activity == nil, events.retireIfIdle() else { return }
            cleaning = true
            ready = false
            let inspection = inspection
            inspection?.cancel()
            self.inspection = nil
            Task { [weak self] in
                guard let self else { return }
                await inspection?.value
                do {
                    try await source.removeSelection()
                    try context.removeOwnedData()
                    phase = "cleaned-and-closed"
                    facts =
                        "Owned proof authorization/index removed. Synthetic music was not changed."
                } catch {
                    phase = "cleanup-incomplete-storage-retained"
                    facts = FoundationLocalCatalogProofContext.failureCategory(error)
                }
            }
        }
    }
#endif

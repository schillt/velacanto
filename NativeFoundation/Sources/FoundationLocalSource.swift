import Darwin
import Foundation

/// Owns one explicitly selected folder independently of any Jellyfin account.
/// Bookmark bytes are private authorization data, never catalog identifiers.
actor FoundationLocalSource {
    struct Selection: Codable, Equatable, Sendable {
        let version: Int
        let sourceID: UUID
        let bookmark: Data
    }

    enum Failure: Error { case corruptSelection, invalidStorage, superseded }
    static let selectionByteLimit = 1024 * 1024
    private let storage: URL
    private let index: FoundationLocalCatalogIndex
    private let makeBookmark: @Sendable (URL) throws -> Data
    private let scan:
        @Sendable (Data, UUID, FoundationLocalCatalogIndex) async throws
            -> FoundationLocalCatalog
    private var revision: UInt = 0
    private var refreshTask: Task<FoundationLocalCatalog, Error>?

    init(
        storage: URL,
        makeBookmark: @escaping @Sendable (URL) throws -> Data = {
            try FoundationLocalFolderAccess.bookmark(for: $0)
        },
        scan:
            @escaping @Sendable (Data, UUID, FoundationLocalCatalogIndex) async throws
            -> FoundationLocalCatalog = { @Sendable bookmark, sourceID, index in
                try await FoundationLocalSource.scanSelectedFolder(
                    bookmark: bookmark, sourceID: sourceID, index: index)
            }
    ) {
        self.storage = storage
        index = FoundationLocalCatalogIndex(storage: storage.appendingPathComponent("catalogs"))
        self.makeBookmark = makeBookmark
        self.scan = scan
    }

    /// Keep default-argument closure isolation inference out of the native scan.
    /// The index actor still owns filesystem work; access stays open until it returns.
    private nonisolated static func scanSelectedFolder(
        bookmark: Data, sourceID: UUID, index: FoundationLocalCatalogIndex
    ) async throws -> FoundationLocalCatalog {
        try await FoundationLocalFolderAccess.withAccess(to: bookmark) { root in
            try await index.refresh(sourceID: sourceID, authorizedRoot: root)
        }
    }

    /// Restore authorization identity without accessing music or exposing a path.
    func selection() throws -> Selection? {
        guard let directory = try openStorage() else { return nil }
        defer { close(directory) }
        guard let entry = try selectionEntry(in: directory) else { return nil }
        // The name can change after inspection. Never follow a replacement link
        // or wait for a pipe writer, and read only the inspected regular file.
        let descriptor = openat(
            directory, Self.selectionName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.corruptSelection }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0,
            opened.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
            opened.st_dev == entry.st_dev, opened.st_ino == entry.st_ino,
            opened.st_size >= 0, opened.st_size <= Self.selectionByteLimit
        else { throw Failure.corruptSelection }
        let data = try handle.read(upToCount: Self.selectionByteLimit + 1) ?? Data()
        guard data.count == opened.st_size,
            let current = try selectionEntry(in: directory),
            current.st_dev == opened.st_dev, current.st_ino == opened.st_ino,
            let selected = try? JSONDecoder().decode(Selection.self, from: data),
            selected.version == 1, !selected.bookmark.isEmpty
        else { throw Failure.corruptSelection }
        return selected
    }

    /// Called only with a native picker result. Reselection creates a new source:
    /// a different folder must never inherit an old folder's opaque identities.
    @discardableResult
    func select(_ folder: URL) throws -> UUID {
        guard folder.isFileURL, storage.isFileURL else { throw Failure.invalidStorage }
        guard FoundationLocalCatalogIndex.storageIsOutsideRoot(storage, root: folder) else {
            throw Failure.invalidStorage
        }
        let bookmark = try makeBookmark(folder)
        guard !bookmark.isEmpty, bookmark.count <= Self.selectionByteLimit / 2 else {
            throw Failure.corruptSelection
        }
        try validateStorage()
        let source = UUID()
        let data = try JSONEncoder().encode(
            Selection(version: 1, sourceID: source, bookmark: bookmark))
        guard data.count <= Self.selectionByteLimit else { throw Failure.corruptSelection }
        guard FoundationLocalCatalogIndex.storageIsOutsideRoot(storage, root: folder) else {
            throw Failure.invalidStorage
        }
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        guard FoundationLocalCatalogIndex.storageIsOutsideRoot(storage, root: folder) else {
            throw Failure.invalidStorage
        }
        try data.write(to: selectionURL, options: [.atomic, .completeFileProtection])
        retireRefresh()
        return source
    }

    /// Cached browsing needs no access grant and never gates server publication.
    func cachedCatalog() async throws -> FoundationLocalCatalog? {
        guard let selected = try selection() else { return nil }
        let token = revision
        let result = await index.restore(sourceID: selected.sourceID)
        guard token == revision else { throw Failure.superseded }
        return result
    }

    /// Explicit refresh only. Denied/stale bookmarks retain cached records and
    /// report unavailable; there is no raw-path fallback or automatic retry.
    func refresh() async throws -> FoundationLocalCatalog? {
        guard let selected = try selection() else { return nil }
        retireRefresh()
        let token = revision
        let index = index
        let scan = scan
        let task = Task {
            try await scan(selected.bookmark, selected.sourceID, index)
        }
        refreshTask = task
        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
            guard token == revision else { throw Failure.superseded }
            refreshTask = nil
            guard result.sourceID == selected.sourceID, result.isValid else {
                throw Failure.corruptSelection
            }
            return result
        } catch {
            guard token == revision else { throw Failure.superseded }
            refreshTask = nil
            if error is CancellationError { throw error }
            let cached = await index.restore(sourceID: selected.sourceID)
            guard token == revision else { throw Failure.superseded }
            return .init(sourceID: selected.sourceID, state: .unavailable, records: cached.records)
        }
    }

    /// Removing authorization does not delete any music. Retired cached records
    /// are not returned or associated with a subsequent selection.
    func removeSelection() throws {
        if let directory = try openStorage() {
            defer { close(directory) }
            // Explicit Forget also revokes corrupt regular files. Never recurse,
            // even if a directory replaces the entry after inspection.
            if try selectionEntry(in: directory) != nil,
                unlinkat(directory, Self.selectionName, 0) != 0, errno != ENOENT
            {
                throw Failure.invalidStorage
            }
        }
        retireRefresh()
    }

    private func retireRefresh() {
        revision &+= 1
        refreshTask?.cancel()
        refreshTask = nil
    }

    private static let selectionName = "selection.json"
    private var selectionURL: URL { storage.appendingPathComponent(Self.selectionName) }

    private func openStorage() throws -> Int32? {
        guard storage.isFileURL else { throw Failure.invalidStorage }
        let directory = open(storage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.invalidStorage
        }
        return directory
    }

    private func selectionEntry(in directory: Int32) throws -> stat? {
        var entry = stat()
        guard fstatat(directory, Self.selectionName, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw Failure.invalidStorage
        }
        guard entry.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw Failure.corruptSelection
        }
        return entry
    }

    private func validateStorage() throws {
        guard storage.isFileURL else { throw Failure.invalidStorage }
        do {
            // URL resource values can retain an earlier directory result after
            // the store is replaced. Inspect the current filesystem entry.
            let attributes = try FileManager.default.attributesOfItem(atPath: storage.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw Failure.invalidStorage
            }
        } catch CocoaError.fileReadNoSuchFile {
            // A new store is allowed; permission and traversal errors are not.
        }
    }
}

#if DEBUG
    import Foundation
    import SwiftUI

    /// Internal diagnostics. Callers supply categories and ephemeral IDs only.
    final class FoundationJournal: @unchecked Sendable {
        #if FOUNDATION_ISOLATED_TEST_HOST
            static let shared = FoundationJournal(permanentlyDisabled: true)
        #else
            static let shared = FoundationJournal()
        #endif
        private let lock = NSLock()
        private let permanentlyDisabled: Bool
        private let maximumBytes = 1_048_576
        private let file: URL
        private var enabled = true

        init(file: URL? = nil, permanentlyDisabled: Bool = false) {
            self.permanentlyDisabled = permanentlyDisabled
            if permanentlyDisabled {
                self.file = FileManager.default.temporaryDirectory
                self.enabled = false
                return
            }
            let directory =
                FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                .first ?? FileManager.default.temporaryDirectory
            self.file = file ?? directory.appendingPathComponent("foundation-journal.log")
            try? FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
        }

        var isEnabled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return enabled
        }

        func setEnabled(_ enabled: Bool) {
            lock.lock()
            defer { lock.unlock() }
            self.enabled = enabled && !permanentlyDisabled
        }

        func record(_ event: String) {
            lock.lock()
            defer { lock.unlock() }
            guard enabled, !permanentlyDisabled else { return }
            let line =
                "time=\(Date().timeIntervalSince1970) \(event.replacingOccurrences(of: "\n", with: " "))\n"
            guard let data = line.data(using: .utf8), data.count < maximumBytes else { return }
            if !FileManager.default.fileExists(atPath: file.path) {
                _ = FileManager.default.createFile(atPath: file.path, contents: nil)
            }
            do {
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                let size = try handle.seekToEnd()
                if size + UInt64(data.count) > UInt64(maximumBytes) {
                    var retained = ((try? Data(contentsOf: file)) ?? Data()).suffix(
                        maximumBytes / 2)
                    if let newline = retained.firstIndex(of: 10) {
                        retained = retained.suffix(from: retained.index(after: newline))
                    }
                    try handle.truncate(atOffset: 0)
                    try handle.seek(toOffset: 0)
                    try handle.write(contentsOf: retained)
                }
                try handle.write(contentsOf: data)
            } catch {
                // Logging errors do not change playback or request outcomes.
            }

        }

        func snapshot() -> String {
            lock.lock()
            defer { lock.unlock() }
            guard !permanentlyDisabled else { return "" }
            return (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        }

        func clear() {
            lock.lock()
            defer { lock.unlock() }
            guard !permanentlyDisabled else { return }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Debug-only monotonic milestones. No URLs, catalog identities or content enter these events.
    struct FoundationLoadTiming: Sendable {
        @TaskLocal static var current: FoundationLoadTiming?
        enum Category: String { case artwork, catalog, snapshot }
        // Diagnostic categories only; never caller-provided text or request values.
        enum Purpose: String, Sendable, CaseIterable {
            case artwork, lyrics, artists, genres, playlistTracks, recentMusicSuggestions
            case other, search, artistAlbums, genreAlbums, homeHistory, homeFavorites
            case recentAlbums, albums, albumTracks, recentTracks, songs
            case primaryGenreCensus, primaryGenreSongs, primaryGenreCollections
        }
        @TaskLocal static var requestPurpose: Purpose? = nil
        enum Stage: String {
            case cacheReadStarted, cacheReadFinished, requestStarted, responseReceived
            case decodeStarted, decodeFinished, published, persistStarted, persistFinished
        }
        private let category: Category
        private let operation = UUID().uuidString
        private let started = ContinuousClock.now
        private let context: String
        private let journal: FoundationJournal

        init(_ category: Category, journal: FoundationJournal = .shared) {
            self.category = category
            self.journal = journal
            context = FoundationTrace.fields
        }

        func record(_ stage: Stage, purpose: Purpose? = nil) {
            let elapsed = started.duration(to: .now).components
            let milliseconds = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
            journal.record(
                "timing category=\(category.rawValue) operation=\(operation) stage=\(stage.rawValue) elapsedMs=\(milliseconds) \(context)"
                    + (purpose.map { " purpose=\($0.rawValue)" } ?? "")
            )
        }
    }

    enum FoundationTraceOrigin: String, Sendable { case library, home, new, search, nowPlaying }
    enum FoundationTracePage: String, Sendable {
        case catalog, tracks, shelf, genreIndex, artwork, nowPlayingArtwork
    }

    enum FoundationTrace {
        struct Context: Sendable {
            let origin: FoundationTraceOrigin
            let page: FoundationTracePage
            let owner = UUID().uuidString
            var fields: String { "origin=\(origin.rawValue) page=\(page.rawValue) owner=\(owner)" }
        }
        @TaskLocal static var context: Context?
        static var fields: String { context?.fields ?? "origin=unscoped page=unscoped owner=none" }
        static func event(_ message: String) { FoundationJournal.shared.record(message) }

        @MainActor
        static func withPage(
            origin: FoundationTraceOrigin, page: FoundationTracePage,
            operation: () async -> Void
        ) async {
            let context = Context(origin: origin, page: page)
            await $context.withValue(context) {
                event("page event=taskStarted " + context.fields)
                await withTaskCancellationHandler {
                    await operation()
                    event(
                        "page event=taskReturned cancelled=\(Task.isCancelled ? 1 : 0) "
                            + context.fields)
                } onCancel: {
                    event("page event=cancellationRequested " + context.fields)
                }
            }
        }
    }

    private struct FoundationTraceOriginKey: EnvironmentKey {
        static let defaultValue = FoundationTraceOrigin.library
    }
    extension EnvironmentValues {
        var foundationTraceOrigin: FoundationTraceOrigin {
            get { self[FoundationTraceOriginKey.self] }
            set { self[FoundationTraceOriginKey.self] = newValue }
        }
    }
#endif

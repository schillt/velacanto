#if DEBUG && FOUNDATION_ISOLATED_TEST_HOST && os(macOS)
    import AppKit
    import CoreGraphics
    import Darwin
    import Foundation
    import ImageIO
    import Security
    import SwiftUI
    import UniformTypeIdentifiers

    /// Admission is intentionally independent of the normal runtime's testing flag.
    struct FoundationHomePerformanceContext: Sendable {
        static let argument = "-foundationHomePerformance"
        static let compositionArgument = "-foundationHomeComposition"
        let runID: UUID
        let root: URL
        let composition: Bool
        var suite: String { "VelaCanto.Isolation.HomePerformance." + runID.uuidString }

        init(runID: UUID, root: URL, composition: Bool = false) {
            self.runID = runID
            self.root = root
            self.composition = composition
        }

        static func admitted(
            arguments: [String], environment: [String: String], bundle: String?,
            base: URL = FileManager.default.temporaryDirectory
        ) -> Self? {
            guard bundle == "com.chameleonenterprise.velacanto.isolationtesting",
                arguments.contains("-foundationTesting"), arguments.contains(argument),
                let value = environment["FOUNDATION_UI_RUN_ID"], let id = UUID(uuidString: value)
            else { return nil }
            return Self(
                runID: id,
                root: base.appendingPathComponent(
                    "VelaCanto-HomePerformance-" + id.uuidString, isDirectory: true),
                composition: arguments.contains(compositionArgument))
        }

        func prepare() throws {
            // Reusing a UUID cannot replace a previous failed run's evidence.
            guard !FileManager.default.fileExists(atPath: root.path) else {
                throw CocoaError(.fileWriteFileExists)
            }
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            try FoundationDownloadStorage.protect(root)
            try Data(runID.uuidString.utf8).write(to: marker, options: .atomic)
            try FoundationDownloadStorage.protect(marker)
        }

        private var marker: URL { root.appendingPathComponent("fixture-owner") }

        func removeOwnedData(defaults: UserDefaults) throws {
            let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard root.lastPathComponent == "VelaCanto-HomePerformance-" + runID.uuidString,
                values.isDirectory == true, values.isSymbolicLink != true
            else { throw CocoaError(.fileWriteNoPermission) }
            let descriptor = open(marker.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var metadata = stat()
            let expected = Data(runID.uuidString.utf8)
            guard fstat(descriptor, &metadata) == 0,
                (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                metadata.st_size == Int64(expected.count),
                try handle.read(upToCount: 37) == expected
            else { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    /// Fixed metadata only. There is no URLSession, native-load fallback or server operation.
    actor FoundationHomePerformanceCatalog {
        static let trackCount = 160
        static let albumCount = 40
        static let seconds = 120
        static func identity(_ value: Int) -> String { String(format: "%032x", value) }
        static let userID = identity(1)
        static let musicID = identity(2)
        static var firstTrack: FoundationItem { track(0) }
        static func track(_ index: Int) -> FoundationItem {
            .init(
                id: identity(1_000 + index),
                title: String(format: "Synthetic Song %03d", index + 1),
                subtitle: "Synthetic Artist", kind: .track, duration: Double(seconds),
                primaryImageTag: "fixed",
                album: .init(
                    id: identity(100 + index / 4),
                    title: String(format: "Synthetic Album %02d", index / 4 + 1),
                    primaryImageTag: "fixed"))
        }
        private let images: [String: [Int: Data]]
        private(set) var requests = 0
        private var imagesRead = 0
        private var itemsRead = 0
        var requestBreakdown: String {
            "requests=\(requests);itemsRead=\(itemsRead);imagesRead=\(imagesRead)"
        }
        private(set) var rejected = 0
        private(set) var lastResponseShape = "no request"
        private(set) var lastJSONResponse: Data?

        init() throws {
            var output: [String: [Int: Data]] = [:]
            for index in 0..<Self.albumCount {
                var variants: [Int: Data] = [:]
                for side in [160, 640] { variants[side] = try Self.image(side: side, index: index) }
                output[Self.identity(100 + index)] = variants
            }
            guard
                output.values.flatMap({ $0.values }).reduce(0, { $0 + $1.count }) <= 8 * 1_024
                    * 1_024
            else { throw CocoaError(.fileReadTooLarge) }
            images = output
        }

        func load(_ request: URLRequest) throws -> (Data, URLResponse) {
            requests += 1
            lastResponseShape = "no JSON response; request=\(requests)"
            lastJSONResponse = nil
            guard requests <= 2_000, let url = request.url, url.host == "synthetic.invalid",
                url.scheme == "https", url.user == nil, url.password == nil,
                url.absoluteString.utf8.count <= 8_192
            else {
                rejected += 1
                throw FoundationLibraryError.unavailable
            }
            let path = url.path
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            var query: [String: String] = [:]
            for item in components?.queryItems ?? [] { query[item.name.lowercased()] = item.value }
            let method = request.httpMethod ?? "GET"
            if method == "POST",
                ["/Sessions/Playing", "/Sessions/Playing/Progress", "/Sessions/Playing/Stopped"]
                    .contains(path)
            {
                return response(Data(), url: url)
            }
            guard method == "GET" else {
                rejected += 1
                throw FoundationLibraryError.unavailable
            }
            if path.contains("/Images/") {
                imagesRead += 1
                let parts = path.split(separator: "/").map(String.init)
                let id = parts.count > 1 ? parts[1] : ""
                let albumID: String
                if let value = Int(id, radix: 16), (1_000..<1_000 + Self.trackCount).contains(value)
                {
                    albumID = Self.identity(100 + (value - 1_000) / 4)
                } else if let value = Int(id, radix: 16), (700..<705).contains(value) {
                    albumID = Self.identity(100 + value - 700)
                } else if path == "/Users/" + Self.userID + "/Images/Primary" {
                    albumID = Self.identity(100)
                } else {
                    albumID = id
                }
                guard let variants = images[albumID] else {
                    rejected += 1
                    throw FoundationLibraryError.unavailable
                }
                let pixels = Int(query["maxwidth"] ?? query["width"] ?? "640") ?? 640
                return response(variants[pixels <= 160 ? 160 : 640]!, url: url, type: "image/png")
            }
            let value: Any
            if path == "/Sessions" {
                value = [] as [String]
            } else if path == "/Users/Me" || path == "/Users/" + Self.userID {
                value = ["Id": Self.userID, "Name": "Synthetic Account"]
            } else if path == "/Users/" + Self.userID + "/Views" {
                value = page(
                    [
                        [
                            "Id": Self.musicID, "Name": "Synthetic Music",
                            "Type": "CollectionFolder", "CollectionType": "music",
                        ]
                    ], start: 0)
            } else if path.hasPrefix("/Playlists/"), path.hasSuffix("/Items") {
                let parts = path.split(separator: "/")
                guard parts.count == 3, let playlist = Int(parts[1], radix: 16),
                    (700..<705).contains(playlist), String(parts[1]) == Self.identity(playlist),
                    query["userid"] == Self.userID,
                    let start = Int(query["startindex"] ?? "0"), (0...8).contains(start),
                    let limit = Int(query["limit"] ?? "100"), (1...100).contains(limit)
                else {
                    rejected += 1
                    throw FoundationLibraryError.invalidResponse
                }
                let tracks = catalog("Audio")
                let entries = (0..<8).map { ordinal in
                    var item = tracks[(playlist - 700) * 8 + (ordinal == 2 ? 0 : ordinal)]
                    item["PlaylistItemId"] = "synthetic-\(playlist)-occurrence-\(ordinal)"
                    return item
                }
                value = [
                    "Items": Array(entries.dropFirst(start).prefix(limit)),
                    "TotalRecordCount": entries.count, "StartIndex": start,
                ]
            } else if path == "/Items" || path == "/Users/" + Self.userID + "/Items" {
                itemsRead += 1
                var items = catalog(query["includeitemtypes"] ?? "Audio")
                if let term = query["searchterm"], !term.isEmpty {
                    items = items.filter {
                        ($0["Name"] as? String)?.localizedStandardContains(term) == true
                    }
                }
                let idParameters = (components?.queryItems ?? []).filter {
                    $0.name.lowercased() == "ids"
                }
                if !idParameters.isEmpty {
                    // The SDK explodes its IDs array into repeated query items.
                    let ids = idParameters.compactMap(\.value)
                    let selected = Set(ids)
                    let known = Set(
                        (catalog("Audio") + catalog("MusicAlbum") + catalog("Playlist"))
                            .compactMap { $0["Id"] as? String })
                    guard ids.count == idParameters.count, (1...50).contains(ids.count),
                        selected.count == ids.count, selected.isSubset(of: known)
                    else {
                        rejected += 1
                        throw FoundationLibraryError.invalidResponse
                    }
                    items = items.filter { ($0["Id"] as? String).map(selected.contains) == true }
                }
                if let parent = query["parentid"], let album = Int(parent, radix: 16),
                    (100..<140).contains(album)
                {
                    items = items.filter { $0["AlbumId"] as? String == parent }
                }
                if let ids = query["genreids"] {
                    let selected = Set(ids.split(separator: ",").map(String.init))
                    items = items.filter { entry in
                        (entry["GenreItems"] as? [[String: String]] ?? []).contains {
                            selected.contains($0["Id"] ?? "")
                        }
                    }
                }
                guard let start = Int(query["startindex"] ?? "0"), (0...500).contains(start),
                    let limit = Int(query["limit"] ?? "200"), (1...200).contains(limit)
                else {
                    rejected += 1
                    throw FoundationLibraryError.invalidResponse
                }
                let total = items.count
                value = [
                    "Items": Array(items.dropFirst(start).prefix(limit)), "TotalRecordCount": total,
                    "StartIndex": start,
                ]
            } else if path.hasPrefix("/Users/" + Self.userID + "/Items/")
                || path.hasPrefix("/Items/")
            {
                let id = url.lastPathComponent
                guard
                    let item = (catalog("Audio") + catalog("MusicAlbum") + catalog("Playlist"))
                        .first(where: { $0["Id"] as? String == id })
                else {
                    rejected += 1
                    throw FoundationLibraryError.unavailable
                }
                // Deliberately no MediaSources: if a local file is absent, the
                // existing resource resolver fails before publishing any remote URL.
                value = item
            } else if path == "/Genres" || path == "/MusicGenres" {
                value = page(
                    (0..<5).map {
                        [
                            "Id": Self.identity(500 + $0), "Name": "Synthetic Genre \($0 + 1)",
                            "Type": "MusicGenre",
                        ]
                    }, start: 0)
            } else if path == "/Artists" || path == "/Artists/AlbumArtists" {
                value = page([], start: 0)
            } else {
                rejected += 1
                throw FoundationLibraryError.unavailable
            }
            let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            if let envelope = value as? [String: Any],
                let rows = envelope["Items"] as? [[String: Any]]
            {
                let audio = rows.filter { $0["Type"] as? String == "Audio" }.count
                let albums = rows.filter { $0["Type"] as? String == "MusicAlbum" }.count
                let ids = rows.filter { ($0["Id"] as? String)?.utf8.count == 32 }.count
                let genres = rows.filter {
                    $0["Genres"] is [String] && $0["GenreItems"] is [[String: String]]
                }.count
                lastResponseShape =
                    "items=\(rows.count);audio=\(audio);albums=\(albums);ids32=\(ids);genres=\(genres);start=\(envelope["StartIndex"] as? Int ?? -1);total=\(envelope["TotalRecordCount"] as? Int ?? -1);bytes=\(data.count)"
            } else {
                lastResponseShape = "non-page JSON;bytes=\(data.count)"
            }
            guard data.count <= 1_024 * 1_024 else { throw FoundationLibraryError.invalidResponse }
            lastJSONResponse = data
            return response(data, url: url)
        }

        private func page(_ items: [[String: Any]], start: Int) -> [String: Any] {
            ["Items": items, "TotalRecordCount": items.count, "StartIndex": start]
        }

        private func catalog(_ types: String) -> [[String: Any]] {
            if types.contains("Audio") {
                return (0..<Self.trackCount).map { index in
                    let album = index / 4
                    var item = base(
                        id: Self.identity(1_000 + index),
                        title: String(format: "Synthetic Song %03d", index + 1), type: "Audio",
                        genre: album % 5)
                    item["AlbumId"] = Self.identity(100 + album)
                    item["Album"] = String(format: "Synthetic Album %02d", album + 1)
                    item["AlbumPrimaryImageTag"] = "fixed"
                    item["RunTimeTicks"] = Self.seconds * 10_000_000
                    return item
                }
            }
            let count = types.contains("Playlist") ? 5 : Self.albumCount
            return (0..<count).map { index in
                base(
                    id: Self.identity((types.contains("Playlist") ? 700 : 100) + index),
                    title: String(
                        format: types.contains("Playlist")
                            ? "Synthetic Playlist %02d" : "Synthetic Album %02d", index + 1),
                    type: types.contains("Playlist") ? "Playlist" : "MusicAlbum", genre: index % 5)
            }
        }

        private func base(id: String, title: String, type: String, genre: Int) -> [String: Any] {
            [
                "Id": id, "Name": title, "SortName": title, "Type": type,
                "ImageTags": ["Primary": "fixed"], "DateCreated": "2026-01-01T00:00:00Z",
                "ProductionYear": 2026, "Genres": ["Synthetic Genre \(genre + 1)"],
                "GenreItems": [
                    ["Id": Self.identity(500 + genre), "Name": "Synthetic Genre \(genre + 1)"]
                ],
                "UserData": ["Key": id, "IsFavorite": true, "PlayCount": 1, "Played": true],
            ]
        }

        private func response(_ data: Data, url: URL, type: String = "application/json") -> (
            Data, URLResponse
        ) {
            (
                data,
                HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": type])!
            )
        }

        private static func image(side: Int, index: Int) throws -> Data {
            guard
                let context = CGContext(
                    data: nil, width: side, height: side, bitsPerComponent: 8,
                    bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw CocoaError(.fileReadUnknown) }
            context.setFillColor(
                CGColor(red: CGFloat(index % 5 + 1) / 6, green: 0.3, blue: 0.6, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: CGFloat(side), height: CGFloat(side)))
            context.setFillColor(CGColor(gray: 0.85, alpha: 1))
            context.fill(
                CGRect(
                    x: CGFloat(side) / 4, y: CGFloat(side) / 4, width: CGFloat(side) / 2,
                    height: CGFloat(side) / 2))
            guard let image = context.makeImage() else { throw CocoaError(.fileReadUnknown) }
            let data = NSMutableData()
            guard
                let destination = CGImageDestinationCreateWithData(
                    data, UTType.png.identifier as CFString, 1, nil)
            else { throw CocoaError(.fileReadUnknown) }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination), data.length <= 256 * 1_024 else {
                throw CocoaError(.fileReadTooLarge)
            }
            return data as Data
        }

        static func silentWAV() -> Data {
            let byteCount = seconds * 8_000 * 2
            var data = Data("RIFF".utf8)
            func append<T: FixedWidthInteger>(_ value: T) {
                var little = value.littleEndian
                withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
            }
            append(UInt32(36 + byteCount))
            data.append(Data("WAVEfmt ".utf8))
            append(UInt32(16))
            append(UInt16(1))
            append(UInt16(1))
            append(UInt32(8_000))
            append(UInt32(16_000))
            append(UInt16(2))
            append(UInt16(16))
            data.append(Data("data".utf8))
            append(UInt32(byteCount))
            data.append(Data(repeating: 0, count: byteCount))
            return data
        }
    }

    /// Synthetic cached local presence only; the separate signed native picker
    /// proof owns folder-grant acceptance. Never accepts another selected folder.
    @MainActor
    final class FoundationHomeCompositionFixture {
        let model: FoundationLocalLibraryModel
        private let source: FoundationLocalSource
        private let folder: URL
        private let events: FoundationLocalCatalogProofEvents
        private var started = false
        private var preparing = false
        private(set) var closing = false

        init(context: FoundationHomePerformanceContext) throws {
            guard context.composition else { throw FoundationLibraryError.unavailable }
            let root = context.root.appendingPathComponent("composition", isDirectory: true)
            let folder = root.appendingPathComponent("synthetic-files", isDirectory: true)
            self.folder = folder
            let events = FoundationLocalCatalogProofEvents()
            self.events = events
            let token = Data(context.runID.uuidString.utf8)
            let source = FoundationLocalSource(
                storage: root.appendingPathComponent("private-index", isDirectory: true),
                makeBookmark: { selected in
                    let work = try events.begin(.bookmark)
                    defer { events.finish(work) }
                    guard selected.standardizedFileURL == folder.standardizedFileURL else {
                        throw FoundationLibraryError.unavailable
                    }
                    return token
                },
                scan: { bookmark, id, index in
                    let work = try events.begin(.refresh)
                    defer { events.finish(work) }
                    try Task.checkCancellation()
                    guard bookmark == token else { throw FoundationLibraryError.unavailable }
                    return try await index.refresh(sourceID: id, authorizedRoot: folder)
                })
            self.source = source
            model = FoundationLocalLibraryModel(source: source)
        }

        func prepare() async throws {
            guard !started, !closing else { throw FoundationLibraryError.unavailable }
            started = true
            preparing = true
            defer { preparing = false }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let bytes = FoundationHomePerformanceCatalog.silentWAV()
            for number in 1...2 {
                try bytes.write(
                    to: folder.appendingPathComponent("Synthetic local metadata \(number).wav"),
                    options: [.atomic, .completeFileProtection])
            }
            _ = try await source.select(folder)
            _ = try await source.refresh()
            await model.restore().value
            guard model.catalog?.state == .ready, model.catalog?.records.count == 2 else {
                throw FoundationLibraryError.unavailable
            }
        }

        var workIsActive: Bool { preparing || events.snapshot().active }

        /// This proof cleans only while idle. Model cancellation is not a join.
        func beginClosing() -> Bool {
            guard !closing, !preparing, model.activity == nil, events.retireIfIdle() else {
                return false
            }
            closing = true
            return true
        }

        func finishClosing() async throws {
            guard closing, !workIsActive else { throw FoundationLibraryError.unavailable }
            try await source.removeSelection()
        }
    }

    struct FoundationIsolatedHomePerformanceScene: View {
        let context: FoundationHomePerformanceContext
        @StateObject private var owner = FoundationHomePerformanceOwner()
        var body: some View {
            VStack(spacing: 0) {
                HStack {
                    Text(owner.phase).accessibilityIdentifier("home-performance-phase")
                    Button("Play local silence") { owner.play() }
                    Button("Pause") { owner.pause() }
                    if context.composition && owner.holdPlaylistSearch {
                        Button("Release search") { owner.releaseSearch() }
                            .accessibilityIdentifier("release-playlist-search")
                            .accessibilityValue(
                                NSScroller.preferredScrollerStyle == .legacy ? "legacy" : "overlay"
                            )
                            .disabled(!owner.searchHeld)
                    } else {
                        Button("Inspect warm readiness") { owner.inspect() }
                    }
                    Button("Start 20 second observation") { owner.observe() }
                    if context.composition {
                        Button("Inspect composition") { owner.inspectComposition() }
                            .accessibilityIdentifier("home-composition-inspect")
                            .disabled(owner.composition == nil)
                    }
                    Button("Clean fixture") { owner.clean() }
                        .disabled(context.composition && !owner.compositionReady)
                }.font(.caption).padding(8)
                Text(owner.facts).font(.caption).accessibilityIdentifier("home-performance-facts")
                Divider()
                if let model = owner.model, let defaults = owner.fixtureDefaults {
                    if let composition = owner.composition {
                        FoundationRootView(model: model).defaultAppStorage(defaults)
                            .environment(\.foundationLocalLibrary, composition.model)
                    } else {
                        FoundationRootView(model: model).defaultAppStorage(defaults)
                    }
                }
            }
            .frame(minWidth: 1100, minHeight: 760)
            .task { await owner.start(context) }
        }
    }

    @MainActor
    private final class FoundationHomePerformanceOwner: ObservableObject {
        @Published private(set) var model: FoundationAppModel?
        @Published private(set) var composition: FoundationHomeCompositionFixture?
        @Published private(set) var compositionReady = false
        @Published private(set) var phase = "not-started"
        @Published private(set) var facts =
            "Manual warm-up and actual window/source qualification required. No smoothness acceptance."
        private var context: FoundationHomePerformanceContext?
        private var defaults: UserDefaults?
        private var catalog: FoundationHomePerformanceCatalog?
        private var tasks: [Task<Void, Never>] = []
        private var observation: Task<Void, Never>?
        private var retiredPlayer: FoundationPlayer?
        private var retiredLibrary: FoundationJellyfinLibrary?
        private var cleaning = false
        private var taskLimitExceeded = false
        private var compositionSamples = 0
        let holdPlaylistSearch = ProcessInfo.processInfo.arguments.contains(
            "-foundationHoldPlaylistSearch")
        @Published private(set) var searchHeld = false
        private let searchRelease = AsyncStream<Void>.makeStream()

        func releaseSearch() {
            searchRelease.continuation.finish()
        }

        // Keep only the synthetic no-match response pending until XCTest measures
        // loading. Cancellation, cleanup or timeout also closes the one-shot gate.
        private func waitForSearchRelease() async throws {
            try Task.checkCancellation()
            guard !cleaning else { throw CancellationError() }
            searchHeld = true
            let timeout = Task {
                try await Task.sleep(for: .seconds(30))
                releaseSearch()
            }
            defer {
                timeout.cancel()
                searchHeld = false
            }
            for await _ in searchRelease.stream {}
            try Task.checkCancellation()
        }

        var fixtureDefaults: UserDefaults? { defaults }

        func start(_ context: FoundationHomePerformanceContext) async {
            guard self.context == nil else { return }
            self.context = context
            do {
                try context.prepare()
                guard let defaults = UserDefaults(suiteName: context.suite) else {
                    throw CocoaError(.fileReadUnknown)
                }
                self.defaults = defaults
                if context.composition {
                    let composition = try FoundationHomeCompositionFixture(context: context)
                    self.composition = composition
                    try await composition.prepare()
                }
                defaults.set(
                    "data-protection-ready", forKey: FoundationAppModel.credentialBackendKey)
                let storage = FoundationScopedAccountStorage(root: context.root, defaults: defaults)
                let session = FoundationSession(
                    serverURL: URL(string: "https://synthetic.invalid")!, accessToken: "synthetic",
                    userID: FoundationHomePerformanceCatalog.userID,
                    deviceID: context.runID.uuidString)
                let scope = FoundationMusicLibraryStore.digest(
                    "jellyfin\0" + session.serverURL.absoluteString + "\0" + session.userID)
                let directory = FoundationDownloadStorage.directory(
                    scope: scope, root: storage.downloads)
                try FoundationDownloadStorage.prepare(directory)
                let bytes = FoundationHomePerformanceCatalog.silentWAV()
                let file = directory.appendingPathComponent("synthetic-silence.wav")
                try bytes.write(to: file, options: .atomic)
                try FoundationDownloadStorage.protect(file)
                let metadata = FoundationDownloadManifest.File(
                    name: file.lastPathComponent, bytes: Int64(bytes.count),
                    digest: try FoundationDownloadStorage.digest(file))
                var manifest = FoundationDownloadManifest()
                // All fixed tracks truthfully contain identical generated silence; one
                // validated local file backs these aliases, never remote media fallback.
                for index in 0..<FoundationHomePerformanceCatalog.trackCount {
                    let item = FoundationHomePerformanceCatalog.track(index)
                    manifest.files[item.id] = metadata
                    manifest.owners.append(
                        .init(
                            id: "track:" + item.id, item: .init(item), tracks: [.init(item)],
                            paused: false, expanded: true))
                }
                try FoundationDownloadStorage.save(manifest, directory: directory)
                let catalog = try FoundationHomePerformanceCatalog()
                self.catalog = catalog
                let holdSearch = context.composition && holdPlaylistSearch
                let isolation = FoundationAppRuntimeIsolation(
                    storage: storage,
                    credentials: .init(
                        update: { _, _ in errSecSuccess }, add: { _ in errSecSuccess },
                        copy: { _ in (errSecItemNotFound, nil) }, delete: { _ in errSecSuccess }),
                    load: { [weak self] request in
                        if holdSearch, let url = request.url,
                            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                                .queryItems,
                            items.contains(where: {
                                $0.name.lowercased() == "includeitemtypes" && $0.value == "Playlist"
                            }),
                            items.contains(where: {
                                $0.name.lowercased() == "searchterm" && $0.value == "zzznomatch"
                            })
                        {
                            try await self?.waitForSearchRelease()
                        }
                        return try await catalog.load(request)
                    }, revoke: { _ in Task { false } },
                    diagnostic: { _ in },
                    taskStarted: { [weak self] task in self?.record(task) },
                    revocationStarted: { _ in },
                    verifyInventoryFiles: { files, directory in
                        try await FoundationDownloadStorage.verifiedFiles(
                            files, directory: directory)
                    })
                let model = FoundationAppModel(
                    restoreAccount: { $0.restoreCredentials() }, isolation: isolation)
                _ = await model.ensureReady()
                let accept = try await model.prepareSignIn { session }
                try await accept()
                self.model = model
                let deadline = ContinuousClock.now.advanced(by: .seconds(10))
                while model.downloads?.isLoading == true, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                guard model.downloads?.isReady(FoundationHomePerformanceCatalog.firstTrack) == true,
                    model.downloads?.owners.count == FoundationHomePerformanceCatalog.trackCount,
                    model.downloads?.owners.allSatisfy({ $0.state == .ready }) == true,
                    let player = model.player
                else { throw FoundationLibraryError.unavailable }
                guard let genres = model.primaryGenres else {
                    throw FoundationLibraryError.unavailable
                }
                genres.start()
                if let preparation = genres.buildCompletion {
                    record(preparation)
                    guard await join(preparation) else {
                        genres.cancel()
                        throw FoundationLibraryError.unavailable
                    }
                }
                guard genres.record != nil, genres.errorMessage == nil else {
                    throw FoundationLibraryError.unavailable
                }
                let entry = FoundationQueueEntry(item: FoundationHomePerformanceCatalog.firstTrack)
                guard player.attachIsolatedHomePlaybackObservers() else {
                    throw FoundationLibraryError.unavailable
                }
                _ = player.restoreSavedSession(
                    .init(
                        entries: [entry], selectedEntryID: entry.id, shuffleEnabled: false,
                        repeatMode: .off), position: 0)
                if context.composition { compositionReady = true }
                phase = "prepared-not-warm"
            } catch { phase = "setup-failed-evidence-retained" }
        }

        func inspectComposition() {
            guard !cleaning, let composition, let catalog else { return }
            Task { [weak self] in
                let breakdown = await catalog.requestBreakdown
                guard let self, !cleaning, self.composition === composition else { return }
                compositionSamples += 1
                facts =
                    "compositionSample=\(compositionSamples);\(breakdown);localRecords=\(composition.model.catalog?.records.count ?? 0);localUpdating=\(composition.model.activity != nil);localWork=\(composition.workIsActive);closing=\(composition.closing);playerPlaying=\(model?.player?.state == .playing)"
            }
        }

        func play() {
            guard !cleaning, observation == nil, let player = model?.player,
                model?.downloads?.isReady(FoundationHomePerformanceCatalog.firstTrack) == true
            else { return }
            player.play()
        }

        func pause() {
            guard !cleaning, observation == nil else { return }
            model?.player?.pause()
        }

        func inspect() {
            guard !cleaning, observation == nil else { return }
            Task { [weak self] in
                guard let self, let catalog else { return }
                let requests = await catalog.requests
                let rejected = await catalog.rejected
                guard !cleaning, observation == nil else { return }
                let visibleWindows = NSApp.windows.filter { $0.isVisible && !$0.isMiniaturized }
                let window =
                    NSApp.mainWindow ?? NSApp.keyWindow
                    ?? visibleWindows.filter {
                        $0.level == .normal && $0.contentLayoutRect.width >= 500
                            && $0.contentLayoutRect.height >= 300
                    }.max {
                        $0.contentLayoutRect.width * $0.contentLayoutRect.height
                            < $1.contentLayoutRect.width * $1.contentLayoutRect.height
                    }
                let windowFrameSize = window.map { String(describing: $0.frame.size) } ?? "none"
                let contentLayoutSize =
                    window.map { String(describing: $0.contentLayoutRect.size) } ?? "none"
                let visibleWindowCount = visibleWindows.count
                facts =
                    "tracks=160;albums=40;genres=5;staticPNG=160/640;localSilence=120s;requests=\(requests);rejected=\(rejected);genreCensus=\(model?.primaryGenres?.record != nil);state=\(model?.player?.state.rawValue ?? "none");windowFrameSize=\(windowFrameSize);contentLayoutSize=\(contentLayoutSize);visibleWindowCount=\(visibleWindowCount);manual anchors/source still required"
            }
        }

        func observe() {
            guard observation == nil, !cleaning, model?.primaryGenres?.record != nil,
                let player = model?.player, player.state == .paused || player.state == .playing
            else { return }
            guard
                player.savedPlaybackPosition.map({
                    $0 <= Double(FoundationHomePerformanceCatalog.seconds - 25)
                }) == true
            else {
                phase = "restart-local-selection-before-observation"
                return
            }
            phase = "observing-20s-manual-input-required"
            // No input synthesis: an operator performs natural upward motion at4–12s.
            observation = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard let self, !cleaning else { return }
                phase = "observation-ended-not-accepted"
                observation = nil
            }
        }

        func clean() {
            guard !cleaning, let context, let defaults else { return }
            if context.composition, !compositionReady {
                phase = "composition-startup-active-evidence-retained"
                return
            }
            if let composition, !composition.beginClosing() {
                phase = "local-work-active-cleanup-not-started"
                return
            }
            cleaning = true
            releaseSearch()
            let observation = observation
            observation?.cancel()
            self.observation = nil
            let model = model
            retiredPlayer = model?.player
            retiredLibrary = model?.library
            retiredPlayer?.detachIsolatedHomePlaybackObservers()
            model?.signOut()
            self.model = nil
            Task { [self] in
                await observation?.value
                if let task = retiredPlayer?.sessionTask { record(task) }
                if let task = model?.isolatedSignOutCleanupTask { record(task) }
                var cursor = 0
                while cursor < tasks.count {
                    guard !taskLimitExceeded, cursor < 512 else {
                        phase = "cleanup-task-limit-evidence-retained"
                        return
                    }
                    let task = tasks[cursor]
                    cursor += 1
                    guard await join(task) else {
                        phase = "cleanup-timeout-evidence-retained"
                        return
                    }
                }
                guard !taskLimitExceeded, await retiredLibrary?.networkAdmission.activeCount == 0,
                    model?.signOutCleanupError == nil, model?.isCleaningDownloads == false
                else {
                    phase = "cleanup-failed-evidence-retained"
                    return
                }
                do {
                    if let composition {
                        try await composition.finishClosing()
                        self.composition = nil
                    }
                    try context.removeOwnedData(defaults: defaults)
                    retiredPlayer = nil
                    retiredLibrary = nil
                    phase = "cleaned"
                } catch { phase = "cleanup-failed-evidence-retained" }
            }
        }

        private func record(_ task: Task<Void, Never>) {
            guard tasks.count < 512 else {
                taskLimitExceeded = true
                task.cancel()
                return
            }
            tasks.append(task)
        }

        private func join(_ task: Task<Void, Never>) async -> Bool {
            let done = Task {
                await task.value
                return true
            }
            var completed = false
            let observer = Task { completed = await done.value }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !completed, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            if !completed { observer.cancel() }
            return completed
        }
    }
#endif

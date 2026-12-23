import Foundation
import XCTest

@testable import VelacantoFoundation

#if os(macOS)
    import AppKit
    import SwiftUI
#endif

@MainActor
final class FoundationLyricsTests: XCTestCase {
    private let item = FoundationItem(
        id: "00000000000000000000000000000001", title: "Synthetic", subtitle: "",
        kind: .track, duration: nil)
    private let session = FoundationSession(
        serverURL: URL(string: "https://example.invalid/proxy/")!, accessToken: "synthetic",
        userID: "00000000000000000000000000000002", deviceID: "synthetic")

    func testLayoutTaskCancellationPreservesPendingPresentationRequest() async {
        let probe = Probe()
        let library = FoundationJellyfinLibrary(session: session) { request in
            _ = await probe.increment()
            await probe.wait()
            return (
                Data(#"{"Lyrics":[{"Text":"Survives layout change"}]}"#.utf8),
                Self.response(request, status: 200)
            )
        }
        let model = FoundationLyricsModel()
        let entered = expectation(description: "presentation-owned lyrics request entered")
        await probe.acknowledgeNextEntry(entered)
        let outgoing = Task { await model.load(item: item, library: library) { true } }
        defer { model.cancel() }
        guard await waitForHeldLyrics(entered, probe: probe, task: outgoing) else { return }
        outgoing.cancel()
        // A new structural branch attaches while the original provider remains held.
        let incoming = Task { await model.load(item: item, library: library) { true } }
        guard await waitForLyricsTask(incoming, probe: probe) else { return }
        await probe.finish()
        guard await waitForLyricsTask(outgoing, probe: probe) else { return }
        XCTAssertTrue(model.isActive)
        XCTAssertEqual(model.state, .loaded(.init(text: "Survives layout change")))
        let count = await probe.count
        XCTAssertEqual(count, 1, "Reattaching the same presentation must not refetch")
    }

    func testLayoutTaskCancellationKeepsFailureActionable() async {
        let probe = Probe()
        let library = FoundationJellyfinLibrary(session: session) { request in
            let count = await probe.increment()
            if count == 1 { await probe.wait() }
            return (
                Data(#"{"Lyrics":[{"Text":"Recovered after layout change"}]}"#.utf8),
                Self.response(request, status: count == 1 ? 500 : 200)
            )
        }
        let model = FoundationLyricsModel()
        let entered = expectation(description: "failure-path lyrics request entered")
        await probe.acknowledgeNextEntry(entered)
        let outgoing = Task { await model.load(item: item, library: library) { true } }
        defer { model.cancel() }
        guard await waitForHeldLyrics(entered, probe: probe, task: outgoing) else { return }
        outgoing.cancel()
        await probe.finish()
        guard await waitForLyricsTask(outgoing, probe: probe) else { return }
        XCTAssertEqual(
            model.state, .failed(.unavailable), "A layout cancellation cannot strand Loading")
        model.prepareRetry()
        await model.load(item: item, library: library) { true }
        XCTAssertEqual(model.state, .loaded(.init(text: "Recovered after layout change")))
        let count = await probe.count
        XCTAssertEqual(count, 2, "Only explicit Retry makes another request")
    }

    func testOfflineSuspensionRejectsLateLyricsAndRetainsAlreadyLoadedWords() async {
        let probe = Probe()
        let library = FoundationJellyfinLibrary(session: session) { request in
            await probe.wait()
            return (
                Data(#"{"Lyrics":[{"Text":"Available"}]}"#.utf8),
                Self.response(request, status: 200)
            )
        }
        let model = FoundationLyricsModel()
        let firstEntry = expectation(description: "initial lyrics request entered")
        await probe.acknowledgeNextEntry(firstEntry)
        let task = Task { await model.load(item: item, library: library) { true } }
        guard await waitForHeldLyrics(firstEntry, probe: probe, task: task) else { return }
        model.suspendForOffline()
        await probe.finish()
        guard await waitForLyricsTask(task, probe: probe) else { return }
        XCTAssertEqual(model.state, .idle)
        XCTAssertTrue(model.isActive)
        let reloadEntry = expectation(description: "reloaded lyrics request entered")
        await probe.acknowledgeNextEntry(reloadEntry)
        let reload = Task { await model.load(item: item, library: library) { true } }
        guard await waitForHeldLyrics(reloadEntry, probe: probe, task: reload) else { return }
        await probe.finish()
        guard await waitForLyricsTask(reload, probe: probe) else { return }
        XCTAssertEqual(model.state, .loaded(.init(text: "Available")))
        model.suspendForOffline()
        XCTAssertEqual(model.state, .loaded(.init(text: "Available")))
    }

    func testProviderCancellationHasExplicitRetryAndNeverStaysIdleLoading() async {
        let probe = Probe()
        let library = FoundationJellyfinLibrary(session: session) { request in
            if await probe.increment() == 1 { throw CancellationError() }
            return (
                Data(#"{"Lyrics":[{"Text":"Recovered"}]}"#.utf8),
                Self.response(request, status: 200)
            )
        }
        let model = FoundationLyricsModel()
        await model.load(item: item, library: library) { true }
        XCTAssertEqual(model.state, .failed(.cancelled))
        await model.load(item: item, library: library) { true }
        let initialCount = await probe.count
        XCTAssertEqual(initialCount, 1, "No automatic retry")
        model.prepareRetry()
        await model.load(item: item, library: library) { true }
        XCTAssertEqual(model.state, .loaded(.init(text: "Recovered")))
    }

    func testKnownMissingMetadataSkipsRequestWhileUnknownStillLoads() async {
        let probe = Probe()
        let library = FoundationJellyfinLibrary(session: session) { request in
            _ = await probe.increment()
            return (Data(#"{"Lyrics":[]}"#.utf8), Self.response(request, status: 200))
        }
        var knownMissing = item
        knownMissing.hasLyrics = false
        let missing = FoundationLyricsModel()
        await missing.load(item: knownMissing, library: library) { true }
        XCTAssertEqual(missing.state, .missing)
        let before = await probe.count
        XCTAssertEqual(before, 0)
        let unknown = FoundationLyricsModel()
        await unknown.load(item: item, library: library) { true }
        XCTAssertEqual(unknown.state, .missing)
        let after = await probe.count
        XCTAssertEqual(after, 1)
    }

    func testCatalogPreservesTrueFalseAndUnknownLyricsMetadata() async throws {
        for flag in [true, false, nil] as [Bool?] {
            let library = FoundationJellyfinLibrary(session: session) { request in
                var track: [String: Any] = [
                    "Id": "00000000000000000000000000000001", "Name": "Synthetic", "Type": "Audio",
                ]
                if let flag { track["HasLyrics"] = flag }
                let data = try JSONSerialization.data(withJSONObject: [
                    "Items": [track], "TotalRecordCount": 1, "StartIndex": 0,
                ])
                return (data, Self.response(request, status: 200))
            }
            let page = try await library.songs(startIndex: 0)
            XCTAssertEqual(page.items.first?.hasLyrics, flag)
        }
    }

    #if os(macOS)
        func testMountedLyricsStructuralReflowPreservesLoadedPresentation() async {
            let probe = Probe()
            let library = FoundationJellyfinLibrary(session: session) { request in
                _ = await probe.increment()
                return (
                    Data(#"{"Lyrics":[{"Text":"Stable through reflow"}]}"#.utf8),
                    Self.response(request, status: 200)
                )
            }
            let entry = FoundationQueueEntry(item: item)
            let player = FoundationPlayer(
                resolve: { _ in throw FoundationLibraryError.unavailable }, activateSession: {},
                deactivateSession: {}, observeSystemEvents: false)
            player.restoreSession(
                .init(
                    entries: [entry], selectedEntryID: entry.id, shuffleEnabled: false,
                    repeatMode: .off))
            let model = FoundationLyricsModel()
            await model.load(item: item, library: library) { player.selectedEntryID == entry.id }
            let layout = LyricsReflowState()
            let initial = expectation(description: "initial lyrics branch appeared")
            let removed = expectation(description: "outgoing lyrics branch disappeared")
            let reattached = expectation(description: "incoming lyrics branch appeared")
            let connectivity = FoundationConnectivity(monitorConnectivity: false, retry: {})
            let host = LyricsReflowHost(
                layout: layout,
                content: FoundationLyricsView(
                    item: item, entryID: entry.id, library: library, player: player, model: model),
                initial: { initial.fulfill() }, removed: { removed.fulfill() },
                reattached: { reattached.fulfill() }
            ).environmentObject(connectivity)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 340, height: 600), styleMask: [.titled],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: host)
            window.orderFront(nil)
            defer {
                model.cancel()
                window.close()
                player.stop()
            }
            guard await XCTWaiter.fulfillment(of: [initial], timeout: 5) == .completed else {
                XCTFail("Initial lyrics branch did not mount")
                return
            }
            layout.wide = true
            guard await XCTWaiter.fulfillment(of: [removed, reattached], timeout: 5) == .completed
            else {
                XCTFail("Structural reflow did not replace the mounted lyrics branch")
                return
            }
            XCTAssertTrue(
                model.isActive, "A structural child disappearance cannot retire its owner")
            XCTAssertEqual(model.state, .loaded(.init(text: "Stable through reflow")))
            let count = await probe.count
            XCTAssertEqual(count, 1)
            XCTAssertEqual(player.selectedEntryID, entry.id)
        }

        private final class LyricsReflowState: ObservableObject {
            @Published var wide = false
        }

        private struct LyricsReflowHost: View {
            @ObservedObject var layout: LyricsReflowState
            let content: FoundationLyricsView
            let initial: () -> Void
            let removed: () -> Void
            let reattached: () -> Void

            var body: some View {
                if layout.wide {
                    HStack { content }.onAppear(perform: reattached)
                } else {
                    VStack { content }.onAppear(perform: initial).onDisappear(perform: removed)
                }
            }
        }

        func testMountedMacLyricsLoadsNewTrackWithoutClosingInspector() async {
            let first = FoundationQueueEntry(item: item)
            let other = FoundationItem(
                id: "00000000000000000000000000000003", title: "Second", subtitle: "", kind: .track,
                duration: 30)
            let second = FoundationQueueEntry(item: other)
            let initial = expectation(description: "First lyrics loaded")
            let changed = expectation(description: "Second lyrics loaded in mounted inspector")
            let library = FoundationJellyfinLibrary(session: session) { request in
                if request.url!.path.contains(other.id) {
                    changed.fulfill()
                } else {
                    initial.fulfill()
                }
                return (
                    Data(#"{"Lyrics":[{"Text":"Synthetic line"}]}"#.utf8),
                    Self.response(request, status: 200)
                )
            }
            let player = FoundationPlayer(
                resolve: { _ in throw FoundationLibraryError.unavailable }, activateSession: {},
                deactivateSession: {})
            func select(_ id: UUID) {
                player.restoreSession(
                    .init(
                        entries: [first, second], selectedEntryID: id, shuffleEnabled: false,
                        repeatMode: .off))
            }
            select(first.id)
            let connectivity = FoundationConnectivity(monitorConnectivity: false, retry: {})
            let panel = FoundationMacPlaybackPanel(
                player: player, library: library, mode: .lyrics, queuePresentation: 0,
                isPresented: true
            ).environmentObject(connectivity)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 340, height: 600), styleMask: [.titled],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: panel)
            window.orderFront(nil)
            defer {
                window.close()
                player.stop()
            }
            await fulfillment(of: [initial], timeout: 5)
            select(second.id)
            await fulfillment(of: [changed], timeout: 5)
        }
    #endif

    func testGeneratedRequestAndTimedUntimedBlankMapping() async throws {
        for body in [
            #"{"Lyrics":[{"Text":"First","Start":0},{"Text":"Second","Start":10000000}]}"#,
            #"{"Lyrics":[{"Text":"First"},{"Text":"Second"}]}"#,
        ] {
            let library = FoundationJellyfinLibrary(session: session) { request in
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(
                    request.url?.path, "/proxy/Audio/00000000000000000000000000000001/Lyrics")
                XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
                return (Data(body.utf8), Self.response(request, status: 200))
            }
            let lyrics = try await library.lyrics(for: item)
            XCTAssertEqual(lyrics?.text, "First\nSecond")
        }
        for body in [#"{"Lyrics":[]}"#, #"{"Lyrics":[{"Text":" \n "}]}"#, "{}"] {
            let library = FoundationJellyfinLibrary(session: session) { request in
                (Data(body.utf8), Self.response(request, status: 200))
            }
            let lyrics = try await library.lyrics(for: item)
            XCTAssertNil(lyrics)
        }
    }

    func testExplicitTimedBlanksRemainInstrumentalBoundariesWithoutChangingUntimedSpacing()
        async throws
    {
        let library = FoundationJellyfinLibrary(session: session) { request in
            let body =
                #"{"Lyrics":[{"Text":"First","Start":0},{"Text":" \n ","Start":20000000},{"Text":"Second","Start":40000000},{"Text":""},{"Text":"…","Start":60000000}]}"#
            return (Data(body.utf8), Self.response(request, status: 200))
        }
        let result = try await library.lyrics(for: item)
        let lyrics = try XCTUnwrap(result)
        XCTAssertEqual(lyrics.lines.map(\.id), [0, 1, 2, 3, 4])
        XCTAssertEqual(lyrics.lines.map(\.start), [0, 2, 4, nil, 6])
        XCTAssertEqual(lyrics.lines.map(\.text), ["First", "", "Second", "", "…"])
        XCTAssertEqual(lyrics.lines.map(\.isInstrumental), [false, true, false, false, false])
        XCTAssertEqual(lyrics.activeLine(at: 2, duration: 10), 1)
        XCTAssertEqual(lyrics.activeLine(at: 4, duration: 10), 2)
        // Untimed paragraphs retain their original spacing, including internal blank lines.
        let untimed = FoundationLyrics(text: "First\n\nSecond")
        XCTAssertEqual(untimed.text, "First\n\nSecond")
        XCTAssertFalse(untimed.lines[0].isInstrumental)
    }

    func testMissingResourceDoesNotSwallowAuthenticationSecurityOrMalformedResponses() async throws
    {
        for (status, expected) in [
            (404, nil), (401, FoundationLibraryError.authentication), (403, .authentication),
            (302, .secureConnection), (500, .unavailable), (200, .invalidResponse),
        ] {
            let library = FoundationJellyfinLibrary(session: session) { request in
                (Data("invalid".utf8), Self.response(request, status: status))
            }
            do {
                let lyrics = try await library.lyrics(for: item)
                XCTAssertNil(expected)
                XCTAssertNil(lyrics)
            } catch {
                XCTAssertEqual(error as? FoundationLibraryError, expected)
            }
        }
    }

    func testVisibleLoadDoesNotRepeatAndOnlyExplicitRetryRequestsAgain() async {
        let probe = Probe()
        let library = FoundationJellyfinLibrary(session: session) { request in
            let count = await probe.increment()
            return (
                Data(#"{"Lyrics":[{"Text":"Available"}]}"#.utf8),
                Self.response(request, status: count == 1 ? 500 : 200)
            )
        }
        let model = FoundationLyricsModel()
        await model.load(item: item, library: library) { true }
        XCTAssertEqual(model.state, .failed(.unavailable))
        await model.load(item: item, library: library) { true }
        var count = await probe.count
        XCTAssertEqual(count, 1)
        model.prepareRetry()
        await model.load(item: item, library: library) { true }
        XCTAssertEqual(model.state, .loaded(FoundationLyrics(text: "Available")))
        await model.load(item: item, library: library) { true }
        count = await probe.count
        XCTAssertEqual(count, 2)
    }

    func testDismissedOrObsoleteSelectionRejectsLateCompletion() async {
        for dismissed in [false, true] {
            let probe = Probe()
            let library = FoundationJellyfinLibrary(session: session) { request in
                await probe.wait()
                return (
                    Data(#"{"Lyrics":[{"Text":"Obsolete"}]}"#.utf8),
                    Self.response(request, status: 200)
                )
            }
            let model = FoundationLyricsModel()
            var current = true
            let entered = expectation(description: "obsolete lyrics request entered")
            await probe.acknowledgeNextEntry(entered)
            let task = Task { await model.load(item: item, library: library) { current } }
            guard await waitForHeldLyrics(entered, probe: probe, task: task) else { return }
            if dismissed {
                model.cancel()
                task.cancel()
            } else {
                current = false
            }
            await probe.finish()
            guard await waitForLyricsTask(task, probe: probe) else { return }
            XCTAssertNotEqual(model.state, .loaded(FoundationLyrics(text: "Obsolete")))
            XCTAssertEqual(model.state, .idle, "No request remains to complete Loading")
            let replacement = FoundationJellyfinLibrary(session: session) { request in
                (
                    Data(#"{"Lyrics":[{"Text":"Reattached"}]}"#.utf8),
                    Self.response(request, status: 200)
                )
            }
            await model.load(item: item, library: replacement) { true }
            if dismissed {
                XCTAssertFalse(model.isActive)
                XCTAssertEqual(model.state, .idle)
            } else {
                XCTAssertEqual(model.state, .loaded(FoundationLyrics(text: "Reattached")))
            }
        }
    }

    func testPendingVisibleLoadIsCoalescedAndCancellationStopsPublication() async {
        let probe = Probe()
        let library = FoundationJellyfinLibrary(session: session) { request in
            _ = await probe.increment()
            await probe.wait()
            return (
                Data(#"{"Lyrics":[{"Text":"Late"}]}"#.utf8), Self.response(request, status: 200)
            )
        }
        let model = FoundationLyricsModel()
        let entered = expectation(description: "coalesced lyrics request entered")
        await probe.acknowledgeNextEntry(entered)
        let task = Task { await model.load(item: item, library: library) { true } }
        guard await waitForHeldLyrics(entered, probe: probe, task: task) else { return }
        let coalesced = Task { await model.load(item: item, library: library) { true } }
        guard await waitForLyricsTask(coalesced, probe: probe) else {
            model.cancel()
            task.cancel()
            return
        }
        let count = await probe.count
        XCTAssertEqual(count, 1)
        model.cancel()
        task.cancel()
        await probe.finish()
        guard await waitForLyricsTask(task, probe: probe) else { return }
        XCTAssertEqual(model.state, .idle)
    }

    func testNonLyricsMissingRemainsFailureAndOversizedLyricsAreRejected() async {
        let missing = FoundationJellyfinLibrary(session: session) { request in
            (Data(), Self.response(request, status: 404))
        }
        do {
            _ = try await missing.albums(startIndex: 0)
            XCTFail("Catalog 404 must remain a failure")
        } catch { XCTAssertEqual(error as? FoundationLibraryError, .unavailable) }
        let oversized = FoundationJellyfinLibrary(session: session) { request in
            (Data(repeating: 32, count: 262_145), Self.response(request, status: 200))
        }
        do {
            _ = try await oversized.lyrics(for: item)
            XCTFail("Oversized lyrics must not publish")
        } catch { XCTAssertEqual(error as? FoundationLibraryError, .invalidResponse) }
    }

    func testActiveLineUsesTimestampThenIDIndependentOfSourceOrder() {
        let lyrics = FoundationLyrics(lines: [
            .init(id: 90, text: "Earlier", start: 2),
            .init(id: 2, text: "Later", start: 8),
            .init(id: 8, text: "Same earlier time", start: 2),
            .init(id: 12, text: "Same later time", start: 8),
            .init(id: -3, text: "", start: 12),
        ])
        XCTAssertEqual(lyrics.activeLine(at: 2, duration: 20), 90)
        XCTAssertEqual(lyrics.activeLine(at: 8, duration: 20), 12)
        XCTAssertEqual(lyrics.activeLine(at: 8, duration: 8), 90)
        XCTAssertEqual(lyrics.activeLine(at: 12, duration: 20), -3)
        XCTAssertEqual(lyrics.activeLine(at: 3, duration: 20), 90)
    }

    func testActiveLinePreservesUnknownAndNonfiniteDurationEligibility() {
        let lyrics = FoundationLyrics(lines: [
            .init(id: 0, text: "First", start: 0),
            .init(id: 1, text: "Second", start: 2),
            .init(id: 2, text: "Third", start: 5),
        ])
        for duration in [0, -1, -Double.infinity, Double.infinity] {
            XCTAssertEqual(lyrics.activeLine(at: 5, duration: duration), 2)
        }
        XCTAssertNil(lyrics.activeLine(at: 5, duration: .nan))
        XCTAssertEqual(lyrics.activeLine(at: 5, duration: 5), 1)
        XCTAssertEqual(lyrics.activeLine(at: 5, duration: Double(5).nextUp), 2)
        for elapsed in [-0.1, Double.nan, Double.infinity, -Double.infinity] {
            XCTAssertNil(lyrics.activeLine(at: elapsed, duration: 20))
        }
    }

    func testActiveLineInvalidStartsCannotHideEligibleBoundaryOrExtremeIDs() {
        let lyrics = FoundationLyrics(lines: [
            .init(id: Int.min, text: "First boundary", start: 0),
            .init(id: 1, text: "Untimed", start: nil),
            .init(id: 2, text: "Negative", start: -1),
            .init(id: 3, text: "Not finite", start: Double.nan),
            .init(id: 4, text: "Not finite", start: Double.infinity),
            .init(id: 5, text: "Not finite", start: -Double.infinity),
            .init(id: Int.max, text: "Same boundary", start: -0.0),
            .init(id: 6, text: "Next boundary", start: 0.5),
        ])
        XCTAssertEqual(lyrics.activeLine(at: 0, duration: 1), Int.max)
        XCTAssertEqual(lyrics.activeLine(at: 0.5, duration: 0.5), Int.max)
        XCTAssertEqual(lyrics.activeLine(at: 0.5, duration: Double(0.5).nextUp), 6)
        XCTAssertNil(FoundationLyrics(lines: []).activeLine(at: 0, duration: 1))
    }

    func testActiveLineMatchesPreviousSelectionContractAcrossLargeMixedTimeline() {
        let lines: [FoundationLyrics.Line] = (0..<1_024).map { index in
            let start: Double?
            switch index % 13 {
            case 0: start = nil
            case 1: start = Double.nan
            case 2: start = -Double.infinity
            case 3: start = Double.infinity
            case 4: start = -1
            default: start = Double((index * 11) % 128) / 4
            }
            return .init(
                id: (index * 37) % 1_024, text: index % 11 == 0 ? "" : "Synthetic line",
                start: start)
        }
        let lyrics = FoundationLyrics(lines: lines)
        // Two-pass reference preserves the pre-change selection contract. The explicit
        // cases above independently name its timestamp, ID and eligibility boundaries.
        func reference(elapsed: Double, duration: Double) -> Int? {
            guard elapsed.isFinite, elapsed >= 0 else { return nil }
            return lines.filter {
                guard let start = $0.start, start.isFinite, start >= 0 else { return false }
                return start <= elapsed && (duration <= 0 || start < duration)
            }.max {
                if $0.start == $1.start { return $0.id < $1.id }
                return ($0.start ?? 0) < ($1.start ?? 0)
            }?.id
        }
        for elapsed in [-1, -0.0, 0.01, 1.75, 3.5, 31.75, 32, 100, .nan, .infinity] {
            for duration in [0, -2, 3.5, 12, 32, .nan, .infinity, -.infinity] {
                XCTAssertEqual(
                    lyrics.activeLine(at: elapsed, duration: duration),
                    reference(elapsed: elapsed, duration: duration),
                    "elapsed=\(elapsed), duration=\(duration)")
            }
        }
    }

    func testTimingBoundariesDuplicatesBlankMarkersAndBackwardsPosition() {
        let lyrics = FoundationLyrics(lines: [
            .init(id: 0, text: "Later", start: 10),
            .init(id: 1, text: "First", start: 2),
            .init(id: 2, text: "Duplicate", start: 2),
            .init(id: 3, text: "", start: 5),
            .init(id: 4, text: "Untimed", start: nil),
            .init(id: 5, text: "Invalid", start: -1),
        ])
        XCTAssertNil(lyrics.activeLine(at: 1.99, duration: 20))
        XCTAssertEqual(lyrics.activeLine(at: 2, duration: 20), 2)
        XCTAssertEqual(lyrics.activeLine(at: 4.99, duration: 20), 2)
        XCTAssertEqual(lyrics.activeLine(at: 5, duration: 20), 3)
        XCTAssertEqual(lyrics.activeLine(at: 12, duration: 20), 0)
        XCTAssertEqual(lyrics.activeLine(at: 3, duration: 20), 2)
        XCTAssertNil(lyrics.activeLine(at: .nan, duration: 20))
    }

    func testTimedSeekTargetsRequireCurrentOccurrenceAndValidDuration() {
        let occurrence = UUID()
        let lyrics = FoundationLyrics(lines: [
            .init(id: 0, text: "Timed", start: 5),
            .init(id: 1, text: "Untimed", start: nil),
            .init(id: 2, text: "", start: 7),
            .init(id: 3, text: "Beyond", start: 90),
        ])
        XCTAssertEqual(
            lyrics.seekTarget(
                lineID: 0, entryID: occurrence, currentEntryID: occurrence, duration: 20), 5)
        XCTAssertNil(
            lyrics.seekTarget(lineID: 0, entryID: occurrence, currentEntryID: UUID(), duration: 20))
        XCTAssertNil(
            lyrics.seekTarget(
                lineID: 0, entryID: occurrence, currentEntryID: occurrence, duration: 0))
        for line in [1, 2, 3] {
            XCTAssertNil(
                lyrics.seekTarget(
                    lineID: line, entryID: occurrence, currentEntryID: occurrence, duration: 20))
        }
    }

    func testTickConversionUsesServerPositionsAndRetainsInvalidLinesAsText() async throws {
        let library = FoundationJellyfinLibrary(session: session) { request in
            let body =
                #"{"Metadata":{"Offset":10000000,"IsSynced":false},"Lyrics":[{"Text":"First","Start":12500000},{"Text":"Negative","Start":-1},{"Text":"Untimed"},{"Text":"","Start":30000000},{"Text":"Huge","Start":9223372036854775807}]}"#
            return (Data(body.utf8), Self.response(request, status: 200))
        }
        let boundedItem = FoundationItem(
            id: item.id, title: item.title, subtitle: "", kind: .track, duration: 60)
        let result = try await library.lyrics(for: boundedItem)
        let lyrics = try XCTUnwrap(result)
        XCTAssertEqual(lyrics.lines.map(\.start), [1.25, nil, nil, 3, nil])
        XCTAssertEqual(lyrics.lines.map(\.id), [0, 1, 2, 3, 4])
        XCTAssertEqual(lyrics.lines[1].text, "Negative")
        XCTAssertEqual(lyrics.activeLine(at: 3, duration: 60), 3)
    }

    func testRapidReopenKeepsOutgoingPresentationCancellationIndependent() async {
        let entry = FoundationQueueEntry(item: item)
        let outgoing = FoundationLyricsPresentation(entry: entry)
        let current = FoundationLyricsPresentation(entry: entry)
        XCTAssertNotEqual(outgoing.id, current.id)
        let library = FoundationJellyfinLibrary(session: session) { request in
            (Data(#"{"Lyrics":[{"Text":"Current"}]}"#.utf8), Self.response(request, status: 200))
        }
        await current.model.load(item: item, library: library) { true }
        outgoing.model.cancel()
        XCTAssertFalse(outgoing.model.isActive)
        await outgoing.model.load(item: item, library: library) { true }
        XCTAssertEqual(outgoing.model.state, .idle)
        XCTAssertEqual(current.model.state, .loaded(FoundationLyrics(text: "Current")))
    }

    nonisolated private static func response(_ request: URLRequest, status: Int) -> HTTPURLResponse
    {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    func testMissingLyricsEntryTimesOutAndDrainsHeldAndLateWork() async {
        let probe = Probe()
        let entered = expectation(description: "deliberately missing lyrics entry")
        await probe.acknowledgeNextEntry(entered)
        let task = Task { await probe.wait(announce: false) }
        let result = await XCTWaiter.fulfillment(of: [entered], timeout: 0.1)
        XCTAssertEqual(result, .timedOut, "Missing lyrics entry must time out")
        let held = await probe.waiting
        XCTAssertTrue(held, "Timeout must exercise a held lyrics request")
        task.cancel()
        await probe.cancel()
        guard await waitForLyricsTask(task, probe: probe) else { return }
        let stillHeld = await probe.waiting
        XCTAssertFalse(stillHeld, "Timeout cleanup must drain the lyrics request")
        await probe.wait()
        let lateHeld = await probe.waiting
        XCTAssertFalse(lateHeld, "A request starting after cleanup must not become stranded")
    }

    private func waitForLyricsTask(_ task: Task<Void, Never>, probe: Probe) async -> Bool {
        let finished = XCTestExpectation(description: "lyrics task returned")
        let observer = Task {
            await task.value
            finished.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            task.cancel()
            await probe.cancel()
            observer.cancel()
            XCTFail("Lyrics task did not return within 5 seconds")
            return false
        }
        return true
    }

    private func waitForHeldLyrics(
        _ entered: XCTestExpectation, probe: Probe, task: Task<Void, Never>
    ) async -> Bool {
        let result = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
        guard result == .completed else {
            XCTFail("Timed out waiting for \(entered.expectationDescription)")
            task.cancel()
            await probe.cancel()
            _ = await waitForLyricsTask(task, probe: probe)
            return false
        }
        return true
    }

    private actor Probe {
        var count = 0
        var waiting: Bool { !continuations.isEmpty }
        private var continuations: [CheckedContinuation<Void, Never>] = []
        private var entry: XCTestExpectation?
        private var closed = false

        func increment() -> Int {
            count += 1
            return count
        }

        func acknowledgeNextEntry(_ expectation: XCTestExpectation) {
            entry = expectation
        }

        func wait(announce: Bool = true) async {
            guard !closed else { return }
            await withCheckedContinuation { continuation in
                self.continuations.append(continuation)
                if announce { entry?.fulfill() }
                entry = nil
            }
        }

        func finish() {
            let held = continuations
            continuations.removeAll()
            for continuation in held { continuation.resume() }
        }

        func cancel() {
            closed = true
            entry = nil
            finish()
        }
    }
}

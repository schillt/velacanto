#if os(macOS)
    import AppKit
    import SwiftUI
    import XCTest

    @testable import VelacantoFoundation

    @MainActor
    final class FoundationMacIndexScrollPositionTests: XCTestCase {
        private final class PassivePanel: NSPanel {
            override var canBecomeKey: Bool { false }
            override var canBecomeMain: Bool { false }
        }

        @MainActor
        private final class HostedSongs: ObservableObject {
            @Published var mounted = true
            let position = FoundationMacIndexScrollPosition()
            let model = FoundationBrowseModel()
            var requests: [String] = []

            init() {
                model.installSnapshot(
                    (1...160).map {
                        FoundationItem(
                            id: String($0), title: "Song \($0)", subtitle: "", kind: .track,
                            duration: nil)
                    })
            }

            var context: FoundationMacIndexScrollPosition.Context {
                .init(
                    catalog: .init(
                        sourceScopeKey: "hosted", owner: ObjectIdentifier(self),
                        model: ObjectIdentifier(model), clearLifetime: model.catalogIdentityContext,
                        catalogScope: "songs", query: "", letter: nil),
                    kind: .track, anchorRevision: 0, rowHeight: 72, dynamicTypeSize: .large,
                    layoutDirection: .leftToRight, downloadedOnly: false, offline: false)
            }
        }

        // Keep the production List, identity projection, native probes and realization.
        // Only the row content is inert, with the measured track button's height.
        private struct HostedSongsView: View {
            @ObservedObject var owner: HostedSongs
            @State private var visible = false

            var body: some View {
                if owner.mounted {
                    let scope = owner.context
                    let rows = FoundationLibraryIndexSelection.rows(
                        in: owner.model, context: scope.catalog)
                    ScrollViewReader { proxy in
                        List {
                            ForEach(rows) { row in
                                Text(row.item.title)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .frame(height: 52)
                                    .foundationLibraryListRow()
                                    .background {
                                        FoundationMacIndexRowAnchor(
                                            position: owner.position, identity: row.id,
                                            catalog: row.intent.context,
                                            scrollID: "track:\(row.item.id)", active: visible
                                        )
                                        .allowsHitTesting(false).accessibilityHidden(true)
                                    }
                                    .id("track:\(row.item.id)")
                            }
                        }
                        .foundationBottomChromeListClearance()
                        .listStyle(.plain)
                        .background {
                            FoundationMacIndexScrollRetention(
                                position: owner.position, model: owner.model, context: scope,
                                active: visible,
                                realize: { id in
                                    owner.requests.append(id)
                                    proxy.scrollTo(id, anchor: .top)
                                }
                            )
                            .allowsHitTesting(false).accessibilityHidden(true)
                        }
                        .onScrollPhaseChange { previous, phase in
                            if (phase == .tracking || phase == .interacting)
                                && previous != .tracking && previous != .interacting
                            {
                                owner.position.userBeganScrolling()
                            }
                            if phase == .interacting { owner.position.captureUserScrollGeometry() }
                        }
                    }
                    .onAppear { visible = true }
                    .onDisappear { visible = false }
                } else {
                    Color.clear
                }
            }
        }

        private func hostedView<T: NSView>(
            _ type: T.Type, in parent: NSView, matching: (T) -> Bool
        ) -> T? {
            if let view = parent as? T, matching(view) { return view }
            for child in parent.subviews {
                if let view = hostedView(type, in: child, matching: matching) { return view }
            }
            return nil
        }

        func testHostedSongsNearThreeRemounts() async throws {
            try await checkHostedSongs(steps: 2, target: 12)
        }

        func testHostedSongsFarThreeRemounts() async throws {
            try await checkHostedSongs(steps: 23, target: 122)
        }

        private func checkHostedSongs(steps: Int, target: Int) async throws {
            let owner = HostedSongs()
            let panel = PassivePanel(
                contentRect: CGRect(x: 20, y: 40, width: 1010, height: 645),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            let host = NSHostingView(rootView: HostedSongsView(owner: owner))
            host.sizingOptions = []
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.ignoresMouseEvents = true
            panel.level = .normal
            panel.contentView = host
            panel.order(.below, relativeTo: 0)
            defer {
                panel.orderOut(nil)
                panel.contentView = nil
                panel.close()
            }
            func probe() -> FoundationMacIndexScrollProbe? {
                hostedView(FoundationMacIndexScrollProbe.self, in: host) { $0.isObserving }
            }
            func owned(_ view: FoundationMacIndexScrollProbe) -> NSScrollView? {
                let point = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
                return view.ownedScroll(at: view.convert(point, to: nil))
            }
            func offset(_ index: Int, in view: FoundationMacIndexScrollProbe) -> CGFloat? {
                guard let scroll = owned(view),
                    let row = hostedView(
                        FoundationMacIndexRowProbe.self, in: host,
                        matching: {
                            $0.scrollID == "track:\(index)" && $0.enclosingScrollView === scroll
                        })
                else { return nil }
                let frame = row.convert(row.bounds, to: nil)
                let viewport = view.convert(view.bounds, to: nil)
                guard frame.height > 0, frame.width > 0, frame.minY >= viewport.minY,
                    frame.maxY <= viewport.maxY, frame.intersects(viewport)
                else { return nil }
                return viewport.maxY - frame.maxY
            }
            func report(_ stage: String) {
                let view = probe()
                let scroll = view.flatMap { owned($0) }
                let sample = view.flatMap { offset(target, in: $0) }
                let anchor = owner.position.snapshot?.anchor
                print(
                    "HostedSongs \(stage) target=\(target) offset=\(sample ?? -1)"
                        + " y=\(scroll?.contentView.bounds.minY ?? -1)"
                        + " height=\(scroll?.documentView?.bounds.height ?? -1)"
                        + " saved=\(anchor?.scrollID ?? "none") offset=\(anchor?.offset ?? -1)"
                        + " pending=\(view?.isRestoring ?? false) requests=\(owner.requests)")
            }

            guard
                await requireNativeState(
                    "mounted native List with first rows",
                    {
                        guard let view = probe(), !view.isRestoring else { return false }
                        return offset(1, in: view) != nil && offset(2, in: view) != nil
                    })
            else {
                report("mount-failed")
                return
            }
            let initial = try XCTUnwrap(probe())
            let scroll = try XCTUnwrap(owned(initial))
            XCTAssertFalse(panel.isKeyWindow)
            XCTAssertEqual(initial.bounds.height, 645, accuracy: 2)
            let first = try XCTUnwrap(offset(1, in: initial))
            XCTAssertEqual(try XCTUnwrap(offset(2, in: initial)) - first, 68, accuracy: 0.5)
            report("mounted")
            // Move only the owned native clip. No events or accessibility input.
            for step in 1...steps {
                let point = CGPoint(x: 0, y: CGFloat(step * 350))
                scroll.contentView.scroll(to: point)
                scroll.reflectScrolledClipView(scroll.contentView)
                await nextMainTurn()
                await nextMainTurn()
            }
            let expectedY = CGFloat(steps * 350)
            guard
                await requireNativeState(
                    "measured native displacement and visible target",
                    {
                        guard let saved = owner.position.snapshot, saved.anchor != nil else {
                            return false
                        }
                        return abs(saved.origin.y - expectedY) <= 2
                            && abs(scroll.contentView.bounds.minY - expectedY) <= 2
                            && offset(target, in: initial) != nil
                    })
            else {
                report("setup-failed")
                return
            }
            report("original")
            let original = try XCTUnwrap(offset(target, in: initial))
            XCTAssertEqual(original, first + CGFloat(target - 1) * 68 - expectedY, accuracy: 2)
            XCTAssertTrue(owner.requests.isEmpty)
            for cycle in 1...3 {
                let previous = try XCTUnwrap(probe())
                owner.mounted = false
                guard
                    await requireNativeState(
                        "source removed the actual List",
                        {
                            previous.window == nil && !previous.isObserving && probe() == nil
                        })
                else { return }
                let requested = try XCTUnwrap(owner.position.snapshot?.anchor?.scrollID)
                owner.mounted = true
                guard
                    await requireNativeState(
                        "restored visible target on remount \(cycle)",
                        {
                            guard let view = probe(), view !== previous, !view.isRestoring,
                                let measured = offset(target, in: view)
                            else { return false }
                            return abs(measured - original) <= 2
                        })
                else {
                    report("failed-\(cycle)")
                    return
                }
                await nextMainTurn()
                await nextMainTurn()
                report("restored-\(cycle)")
                let current = try XCTUnwrap(probe())
                XCTAssertFalse(panel.isKeyWindow)
                XCTAssertEqual(owner.requests.count, cycle)
                XCTAssertEqual(owner.requests.last, requested)
                XCTAssertEqual(try XCTUnwrap(offset(target, in: current)), original, accuracy: 2)
            }
        }

        private final class ReflowClip: NSClipView {
            var afterScroll: (@MainActor (ReflowClip, NSPoint) -> Void)?

            override func scroll(to newOrigin: NSPoint) {
                super.scroll(to: newOrigin)
                afterScroll?(self, newOrigin)
            }
        }

        private final class Document: NSView {
            override var isFlipped: Bool { true }
        }

        @MainActor
        private final class Fixture {
            let model = FoundationBrowseModel()
            let position = FoundationMacIndexScrollPosition()
            let actionOwner = NSObject()
            let window: NSWindow
            let root: NSView
            let unrelated: NSScrollView
            var owned: NSScrollView
            var probe: FoundationMacIndexScrollProbe

            init() {
                root = NSView(frame: CGRect(x: 0, y: 0, width: 900, height: 450))
                window = NSWindow(
                    contentRect: CGRect(x: 50, y: 150, width: 900, height: 450),
                    styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = root
                owned = Self.scroll(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
                unrelated = Self.scroll(frame: CGRect(x: 450, y: 0, width: 400, height: 300))
                probe = FoundationMacIndexScrollProbe(frame: owned.frame)
                root.addSubview(owned)
                root.addSubview(unrelated)
                root.addSubview(probe)
                window.orderFront(nil)
                model.installSnapshot(Self.items())
                probe.configure(position: position, model: model, scope: context(), active: true)
                root.layoutSubtreeIfNeeded()
            }

            static func items(title: String = "A") -> [FoundationItem] {
                [
                    .init(id: "1", title: title, subtitle: "", kind: .track, duration: nil),
                    .init(id: "2", title: "B", subtitle: "", kind: .track, duration: nil),
                ]
            }

            static func scroll(frame: CGRect, clip: NSClipView? = nil) -> NSScrollView {
                let scroll = NSScrollView(frame: frame)
                scroll.borderType = .noBorder
                if let clip { scroll.contentView = clip }
                scroll.documentView = Document(
                    frame: CGRect(x: 0, y: 0, width: frame.width, height: 2500))
                scroll.layoutSubtreeIfNeeded()
                return scroll
            }

            func context(query: String = "", source: String = "synthetic-source")
                -> FoundationMacIndexScrollPosition.Context
            {
                .init(
                    catalog: .init(
                        sourceScopeKey: source, owner: ObjectIdentifier(actionOwner),
                        model: ObjectIdentifier(model), clearLifetime: model.catalogIdentityContext,
                        catalogScope: "synthetic-catalog", query: query, letter: nil),
                    kind: .track, anchorRevision: 0, rowHeight: 72, dynamicTypeSize: .large,
                    layoutDirection: .leftToRight, downloadedOnly: false, offline: false)
            }

            func move(to y: CGFloat) {
                owned.contentView.scroll(to: CGPoint(x: 0, y: y))
                owned.reflectScrolledClipView(owned.contentView)
            }

            func recreate(height: CGFloat = 300, clip: NSClipView? = nil) {
                probe.retire()
                probe.removeFromSuperview()
                owned.removeFromSuperview()
                owned = Self.scroll(
                    frame: CGRect(x: 0, y: 0, width: 400, height: height), clip: clip)
                probe = FoundationMacIndexScrollProbe(frame: owned.frame)
                root.addSubview(owned)
                root.addSubview(probe)
                probe.configure(position: position, model: model, scope: context(), active: true)
                root.layoutSubtreeIfNeeded()
            }

            func close() {
                probe.retire()
                window.orderOut(nil)
            }
        }

        @MainActor
        private final class RowFixture {
            let base = Fixture()
            var rows: [FoundationMacIndexRowProbe] = []
            var realizations: [String] = []
            var onRealize: ((String) -> Void)?
            var automaticallyCompletesRealization = true
            var documentNotificationsBeforeBinding = false
            var clipNotificationsBeforeBinding = false

            init(bind: Bool = true) {
                base.probe.retire()
                base.model.installSnapshot(
                    (1...160).map {
                        FoundationItem(
                            id: String($0), title: "Song \($0)", subtitle: "", kind: .track,
                            duration: nil)
                    })
                base.owned.documentView?.setFrameSize(CGSize(width: 400, height: 12_000))
                if bind { self.bind() }
            }

            func bind(position: FoundationMacIndexScrollPosition? = nil) {
                documentNotificationsBeforeBinding =
                    base.owned.documentView?.postsFrameChangedNotifications ?? false
                clipNotificationsBeforeBinding =
                    base.owned.contentView.postsBoundsChangedNotifications
                base.probe.configure(
                    position: position ?? base.position, model: base.model,
                    scope: base.context(), active: true,
                    realize: { [weak self] id in
                        self?.realizations.append(id)
                        self?.onRealize?(id)
                        if self?.automaticallyCompletesRealization == true {
                            self?.completeRealization(id)
                        }
                    })
            }

            @discardableResult
            func addRow(
                _ id: String, y: CGFloat, position: FoundationMacIndexScrollPosition? = nil
            ) -> FoundationMacIndexRowProbe {
                let row = FoundationMacIndexRowProbe(
                    frame: CGRect(x: 0, y: y, width: 400, height: 72))
                base.owned.documentView?.addSubview(row)
                row.configure(
                    position: position ?? base.position,
                    identity: .init(
                        sourceScopeKey: base.context().catalog.sourceScopeKey,
                        kind: .track, itemID: id),
                    catalog: base.context().catalog, scrollID: "track:\(id)", active: true)
                rows.append(row)
                return row
            }

            func completeRealization(_ requested: String? = nil) {
                guard let requested = requested ?? realizations.last,
                    let row = rows.first(where: { $0.scrollID == requested }),
                    let document = base.owned.documentView,
                    row.enclosingScrollView === base.owned
                else { return }
                let frame = row.convert(row.bounds, to: document)
                var desired = base.owned.contentView.bounds
                desired.origin.y = document.isFlipped ? frame.minY : frame.maxY - desired.height
                let constrained = base.owned.contentView.constrainBoundsRect(desired)
                // Model one pending public realization becoming fulfillable after
                // native layout; do not manufacture a clamped offscreen target.
                guard frame.intersects(constrained) else { return }
                base.owned.contentView.scroll(to: constrained.origin)
                base.owned.reflectScrolledClipView(base.owned.contentView)
            }

            func recreate(
                documentHeight: CGFloat, viewportHeight: CGFloat = 300, clip: NSClipView? = nil
            ) {
                for row in rows {
                    row.retire()
                    row.removeFromSuperview()
                }
                rows.removeAll()
                base.recreate(height: viewportHeight, clip: clip)
                // Retire Fixture's raw-only configuration before its queued callback.
                base.probe.retire()
                base.owned.documentView?.setFrameSize(CGSize(width: 400, height: documentHeight))
                bind()
            }

            func offset(of row: FoundationMacIndexRowProbe) -> CGFloat {
                base.probe.convert(base.probe.bounds, to: nil).maxY
                    - row.convert(row.bounds, to: nil).maxY
            }

            func close() {
                for row in rows {
                    row.retire()
                    row.removeFromSuperview()
                }
                rows.removeAll()
                base.close()
            }
        }

        private func nextMainTurn() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        func testOwnedViewportRestoresNativeOriginWithoutTouchingOtherScrollView() async throws {
            let fixture = Fixture()
            defer { fixture.close() }
            await nextMainTurn()
            let otherCenter = fixture.unrelated.convert(
                CGPoint(x: fixture.unrelated.bounds.midX, y: fixture.unrelated.bounds.midY), to: nil
            )
            XCTAssertNil(fixture.probe.ownedScroll(at: otherCenter))
            XCTAssertTrue(fixture.probe.isObserving)
            fixture.move(to: 500)
            await nextMainTurn()
            XCTAssertEqual(try XCTUnwrap(fixture.position.snapshot).origin.y, 500, accuracy: 0.5)
            fixture.recreate()
            await nextMainTurn()
            XCTAssertEqual(fixture.owned.contentView.bounds.origin.y, 500, accuracy: 0.5)
            XCTAssertEqual(fixture.unrelated.contentView.bounds.origin, .zero)
        }

        func testRetirementRejectsQueuedCaptureAndRemovesNativeAndDataObservers() async throws {
            let fixture = Fixture()
            defer { fixture.close() }
            await nextMainTurn()
            fixture.move(to: 500)
            fixture.probe.retire()
            await nextMainTurn()
            XCTAssertFalse(fixture.probe.isObserving)
            XCTAssertNil(fixture.position.snapshot)
            fixture.recreate()
            await nextMainTurn()
            fixture.move(to: 600)
            await nextMainTurn()
            XCTAssertEqual(try XCTUnwrap(fixture.position.snapshot).origin.y, 600, accuracy: 0.5)
            fixture.probe.retire()
            fixture.model.installSnapshot(Fixture.items(title: "Changed while hidden"))
            XCTAssertNotNil(fixture.position.snapshot, "A retired view must have no data observer")
            fixture.recreate()
            await nextMainTurn()
            XCTAssertNil(fixture.position.snapshot)
            XCTAssertEqual(fixture.owned.contentView.bounds.origin.y, 0, accuracy: 0.5)
        }

        func testChangedLayoutAndSourceQueryContextCannotReuseNativeOrigin() async throws {
            let fixture = Fixture()
            defer { fixture.close() }
            await nextMainTurn()
            fixture.move(to: 500)
            await nextMainTurn()
            XCTAssertNotNil(fixture.position.snapshot)
            fixture.recreate(height: 350)
            await nextMainTurn()
            XCTAssertNil(fixture.position.snapshot)
            XCTAssertEqual(fixture.owned.contentView.bounds.origin.y, 0, accuracy: 0.5)
            fixture.move(to: 400)
            await nextMainTurn()
            XCTAssertNotNil(fixture.position.snapshot)
            fixture.probe.configure(
                position: fixture.position, model: fixture.model,
                scope: fixture.context(query: "new query", source: "another source"), active: true)
            XCTAssertNil(fixture.position.snapshot)
            fixture.move(to: 700)
            fixture.position.clear()
            await nextMainTurn()
            XCTAssertNil(fixture.position.snapshot, "Clearing a scope revokes its queued callback")
            XCTAssertEqual(fixture.unrelated.contentView.bounds.origin, .zero)
        }
        private func requireNativeState(
            _ description: String, _ condition: @MainActor () -> Bool
        ) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !Task.isCancelled, ContinuousClock.now < deadline {
                if condition() { return true }
                await nextMainTurn()
            }
            XCTFail("Timed out waiting for owned native state: \(description)")
            return false
        }

        func testInsetLogicalViewportAdmitsOnlyItsOwnedNativeScrollView() async throws {
            let fixture = Fixture()
            defer { fixture.close() }
            fixture.probe.retire()
            // Keep the synthetic player inset independent of AppKit's window tiling.
            fixture.owned.automaticallyAdjustsContentInsets = false
            fixture.owned.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 92, right: 0)
            fixture.probe.frame = CGRect(x: 0, y: 92, width: 400, height: 208)
            fixture.root.layoutSubtreeIfNeeded()
            fixture.probe.configure(
                position: fixture.position, model: fixture.model, scope: fixture.context(),
                active: true)
            await nextMainTurn()
            XCTAssertEqual(fixture.owned.contentInsets.bottom, 92)
            XCTAssertEqual(fixture.probe.frame, CGRect(x: 0, y: 92, width: 400, height: 208))
            let center = fixture.probe.convert(
                CGPoint(x: fixture.probe.bounds.midX, y: fixture.probe.bounds.midY), to: nil)
            XCTAssertTrue(fixture.probe.ownedScroll(at: center) === fixture.owned)
            XCTAssertTrue(fixture.probe.isObserving)
            let other = fixture.unrelated.convert(
                CGPoint(x: fixture.unrelated.bounds.midX, y: fixture.unrelated.bounds.midY), to: nil
            )
            XCTAssertNil(fixture.probe.ownedScroll(at: other))
            XCTAssertEqual(fixture.unrelated.contentView.bounds.origin, .zero)
        }

        func testMeasuredRowRestoresNearOffsetAcrossChangedDocumentExtent() async throws {
            let fixture = RowFixture()
            defer { fixture.close() }
            fixture.addRow("1", y: 500)
            await nextMainTurn()
            fixture.base.move(to: 480)
            await nextMainTurn()
            guard
                await requireNativeState(
                    "near row captured",
                    {
                        fixture.base.position.snapshot?.anchor?.identity.itemID == "1"
                    })
            else { return }
            let saved = try XCTUnwrap(fixture.base.position.snapshot)
            XCTAssertEqual(saved.anchor?.identity.itemID, "1")
            let offset = try XCTUnwrap(saved.anchor?.offset)
            fixture.onRealize = { [weak fixture] _ in fixture?.addRow("1", y: 500) }
            fixture.recreate(documentHeight: 1_600)
            await nextMainTurn()
            await nextMainTurn()
            guard
                await requireNativeState(
                    "near correction complete",
                    {
                        fixture.realizations == ["track:1"] && !fixture.base.probe.isRestoring
                    })
            else { return }
            XCTAssertEqual(fixture.realizations, ["track:1"])
            let row = try XCTUnwrap(fixture.rows.first)
            XCTAssertEqual(fixture.offset(of: row), offset, accuracy: 0.5)
            XCTAssertEqual(fixture.base.owned.contentView.bounds.origin.y, 480, accuracy: 0.5)
            XCTAssertFalse(fixture.base.probe.isRestoring)
            XCTAssertEqual(
                fixture.base.owned.documentView?.postsFrameChangedNotifications,
                fixture.documentNotificationsBeforeBinding)
            fixture.base.owned.documentView?.setFrameSize(CGSize(width: 400, height: 2_000))
            row.layout()
            await nextMainTurn()
            XCTAssertEqual(fixture.realizations.count, 1)
            XCTAssertEqual(fixture.base.owned.contentView.bounds.origin.y, 480, accuracy: 0.5)
        }

        func testFarRowWaitsForRealizationAndSufficientNativeExtentBeforeOneCorrection()
            async throws
        {
            let fixture = RowFixture()
            defer { fixture.close() }
            fixture.addRow("150", y: 10_500)
            await nextMainTurn()
            fixture.base.move(to: 10_480)
            await nextMainTurn()
            guard
                await requireNativeState(
                    "far row captured",
                    {
                        fixture.base.position.snapshot?.anchor?.identity.itemID == "150"
                    })
            else { return }
            let saved = try XCTUnwrap(fixture.base.position.snapshot)
            XCTAssertEqual(saved.anchor?.identity.itemID, "150")
            let offset = try XCTUnwrap(saved.anchor?.offset)
            fixture.onRealize = { [weak fixture] _ in fixture?.addRow("150", y: 10_500) }
            fixture.recreate(documentHeight: 5_160)
            await nextMainTurn()
            await nextMainTurn()
            XCTAssertEqual(fixture.realizations, ["track:150"])
            XCTAssertTrue(fixture.base.probe.isRestoring)
            XCTAssertEqual(fixture.base.owned.contentView.bounds.origin.y, 0, accuracy: 0.5)
            fixture.base.owned.documentView?.setFrameSize(CGSize(width: 400, height: 12_000))
            fixture.completeRealization()
            await nextMainTurn()
            await nextMainTurn()
            guard
                await requireNativeState(
                    "far correction complete",
                    {
                        !fixture.base.probe.isRestoring
                            && abs(fixture.base.owned.contentView.bounds.origin.y - 10_480) <= 0.5
                    })
            else { return }
            let row = try XCTUnwrap(fixture.rows.first)
            XCTAssertEqual(fixture.offset(of: row), offset, accuracy: 0.5)
            XCTAssertEqual(fixture.base.owned.contentView.bounds.origin.y, 10_480, accuracy: 0.5)
            XCTAssertEqual(fixture.realizations.count, 1)
            XCTAssertFalse(fixture.base.probe.isRestoring)
            XCTAssertEqual(
                fixture.base.owned.documentView?.postsFrameChangedNotifications,
                fixture.documentNotificationsBeforeBinding)
        }

        func testThreeReturnsUseTheTopFullRowAfterADeepCachedRow() async throws {
            let fixture = RowFixture()
            defer { fixture.close() }
            fixture.base.window.setContentSize(CGSize(width: 900, height: 700))
            fixture.recreate(documentHeight: 10_880, viewportHeight: 645)
            fixture.addRow("124", y: 8_368)
            await nextMainTurn()
            fixture.base.move(to: 8_350)
            guard
                await requireNativeState(
                    "formerly top row captured",
                    { fixture.base.position.snapshot?.anchor?.identity.itemID == "124" })
            else { return }
            fixture.addRow("119", y: 7_993)
            fixture.addRow("122", y: 8_218)
            fixture.addRow("120", y: 8_068)
            fixture.base.move(to: 8_050)
            guard
                await requireNativeState(
                    "native movement captured",
                    { fixture.base.position.snapshot?.origin.y == 8_050 })
            else { return }
            XCTAssertEqual(fixture.base.position.snapshot?.anchor?.identity.itemID, "120")
            XCTAssertEqual(try XCTUnwrap(fixture.base.position.snapshot?.anchor?.offset), 18)
            fixture.onRealize = { [weak fixture] _ in
                fixture?.addRow("124", y: 8_368)
                fixture?.addRow("122", y: 8_218)
                fixture?.addRow("120", y: 8_068)
                fixture?.addRow("119", y: 7_993)
            }
            for cycle in 1...3 {
                fixture.recreate(documentHeight: 10_880, viewportHeight: 645)
                guard
                    await requireNativeState(
                        "exact position across successive returns",
                        { fixture.realizations.count == cycle && !fixture.base.probe.isRestoring })
                else { return }
                XCTAssertEqual(fixture.realizations.last, "track:120")
                XCTAssertEqual(fixture.base.owned.contentView.bounds.origin.y, 8_050, accuracy: 0.5)
                let row = try XCTUnwrap(fixture.rows.first { $0.scrollID == "track:122" })
                XCTAssertEqual(fixture.offset(of: row), 168, accuracy: 0.5)
            }
        }

        func testPersistentReflowStopsAfterTwoMeasuredFollowUps() async throws {
            let fixture = RowFixture()
            defer { fixture.close() }
            fixture.addRow("22", y: 1_500)
            await nextMainTurn()
            fixture.base.move(to: 1_400)
            guard
                await requireNativeState(
                    "anchor saved before persistent reflow",
                    { fixture.base.position.snapshot?.anchor?.identity.itemID == "22" })
            else { return }
            let clip = ReflowClip(frame: fixture.base.owned.contentView.frame)
            fixture.automaticallyCompletesRealization = false
            var writes = 0
            fixture.onRealize = { [weak fixture] _ in
                guard let fixture, let document = fixture.base.owned.documentView else { return }
                let row = fixture.addRow("22", y: 1_500)
                fixture.base.move(to: 1_500)
                clip.afterScroll = { _, target in
                    guard abs(target.y - (1_400 + CGFloat(writes) * 10)) <= 0.5 else { return }
                    writes += 1
                    let growth = CGFloat(writes) * 10
                    document.setFrameSize(CGSize(width: 400, height: 8_000 + growth))
                    row.setFrameOrigin(CGPoint(x: 0, y: 1_500 + growth))
                }
            }
            defer { clip.afterScroll = nil }
            fixture.recreate(documentHeight: 8_000, clip: clip)
            guard
                await requireNativeState(
                    "correction bounded despite repeated height changes",
                    { writes > 0 && !fixture.base.probe.isRestoring })
            else { return }
            await nextMainTurn()
            XCTAssertEqual(writes, 3)
            XCTAssertEqual(fixture.realizations, ["track:22"])
        }

        func testFarCorrectionRemeasuresSameRowAfterSynchronousDocumentGrowth() async throws {
            try await checkFarReflow(userScroll: false)
        }

        func testUserScrollCancelsFarCorrectionDuringDocumentGrowth() async throws {
            try await checkFarReflow(userScroll: true)
        }

        private func checkFarReflow(userScroll: Bool) async throws {
            let fixture = RowFixture()
            defer { fixture.close() }
            fixture.base.window.setContentSize(CGSize(width: 900, height: 700))
            fixture.recreate(documentHeight: 10_880, viewportHeight: 645)
            fixture.addRow("123", y: 8_368)
            await nextMainTurn()
            fixture.base.move(to: 8_050)
            guard
                await requireNativeState(
                    "far row captured",
                    { fixture.base.position.snapshot?.anchor?.identity.itemID == "123" })
            else { return }
            let saved = try XCTUnwrap(fixture.base.position.snapshot?.anchor?.offset)
            XCTAssertEqual(saved, 318, accuracy: 0.5)
            let clip = ReflowClip(frame: fixture.base.owned.contentView.frame)
            fixture.automaticallyCompletesRealization = false
            var layoutFinished = false
            fixture.onRealize = { [weak fixture] _ in
                guard let fixture, let document = fixture.base.owned.documentView else { return }
                let row = fixture.addRow("123", y: 4_408)
                fixture.base.move(to: 4_404)
                // Reproduce the native List changing height and clip origin
                // inside scroll(to:), then growing again on the next layout.
                clip.afterScroll = { [weak fixture] sender, target in
                    guard let fixture, abs(target.y - 4_090) <= 0.5 else { return }
                    sender.afterScroll = nil
                    document.setFrameSize(CGSize(width: 400, height: 7_096))
                    row.setFrameOrigin(CGPoint(x: 0, y: 4_848))
                    fixture.base.move(to: 4_178)
                    XCTAssertEqual(fixture.offset(of: row), 670, accuracy: 0.5)
                    DispatchQueue.main.async {
                        document.setFrameSize(CGSize(width: 400, height: 10_880))
                        row.setFrameOrigin(CGPoint(x: 0, y: 8_368))
                        fixture.base.move(to: 7_698)
                        if userScroll {
                            fixture.base.probe.userBeganScrolling()
                            fixture.base.move(to: 7_600)
                        }
                        layoutFinished = true
                    }
                }
            }
            fixture.recreate(documentHeight: 6_656, viewportHeight: 645, clip: clip)
            guard
                await requireNativeState(
                    "native reflow completed",
                    { layoutFinished && !fixture.base.probe.isRestoring })
            else { return }
            await nextMainTurn()
            let row = try XCTUnwrap(fixture.rows.first)
            XCTAssertEqual(fixture.offset(of: row), userScroll ? 768 : saved, accuracy: 0.5)
            XCTAssertEqual(clip.bounds.origin.y, userScroll ? 7_600 : 8_050, accuracy: 0.5)
            XCTAssertEqual(fixture.realizations, ["track:123"])
            XCTAssertEqual(fixture.base.unrelated.contentView.bounds.origin, .zero)
        }

        func testFarRealizationMayLandJustOutsideTheOwnedViewport() async throws {
            let fixture = RowFixture()
            defer { fixture.close() }
            fixture.base.window.setContentSize(CGSize(width: 900, height: 700))
            fixture.recreate(documentHeight: 12_000, viewportHeight: 647)
            fixture.addRow("122", y: 8_237)
            await nextMainTurn()
            fixture.base.move(to: 8_050)
            guard
                await requireNativeState(
                    "far anchor captured",
                    { fixture.base.position.snapshot?.anchor?.identity.itemID == "122" })
            else { return }
            let offset = try XCTUnwrap(fixture.base.position.snapshot?.anchor?.offset)
            XCTAssertEqual(offset, 187, accuracy: 0.5)
            fixture.automaticallyCompletesRealization = false
            fixture.onRealize = { [weak fixture] _ in
                guard let fixture else { return }
                let row = fixture.addRow("122", y: 8_237)
                // Native realization moved, but the target is 24 points beyond
                // the viewport. The exact same owned row is still measurable.
                fixture.base.move(to: 7_566)
                XCTAssertEqual(fixture.offset(of: row), 671, accuracy: 0.5)
            }
            fixture.recreate(documentHeight: 11_000, viewportHeight: 647)
            guard
                await requireNativeState(
                    "owned row corrected after an imprecise far realization",
                    {
                        !fixture.base.probe.isRestoring
                            && abs(fixture.base.owned.contentView.bounds.origin.y - 8_050) <= 0.5
                    })
            else { return }
            let row = try XCTUnwrap(fixture.rows.first)
            XCTAssertEqual(fixture.offset(of: row), offset, accuracy: 0.5)
            XCTAssertEqual(fixture.realizations, ["track:122"])
            XCTAssertEqual(fixture.base.unrelated.contentView.bounds.origin, .zero)
        }

        func testRowsRegisteredBeforeViewportBindingRemainMeasurableWithoutASecondRegistration()
            async throws
        {
            let fixture = RowFixture(bind: false)
            defer { fixture.close() }
            fixture.addRow("150", y: 10_500)
            XCTAssertEqual(fixture.base.position.registeredRowCount, 1)
            fixture.bind()
            await nextMainTurn()
            // No row configure/layout/draw callback between binding and capture.
            fixture.base.move(to: 10_480)
            await nextMainTurn()
            XCTAssertEqual(fixture.base.position.snapshot?.anchor?.identity.itemID, "150")
        }

        func testSameRowViewRebindingToANewPositionRegistersUnchangedGeometry() async throws {
            let fixture = RowFixture()
            defer { fixture.close() }
            let row = fixture.addRow("1", y: 500)
            await nextMainTurn()
            fixture.base.move(to: 480)
            await nextMainTurn()
            let prior = try XCTUnwrap(fixture.base.position.snapshot)
            fixture.base.probe.retire()
            let next = FoundationMacIndexScrollPosition()
            row.configure(
                position: next,
                identity: .init(
                    sourceScopeKey: fixture.base.context().catalog.sourceScopeKey,
                    kind: .track, itemID: "1"),
                catalog: fixture.base.context().catalog, scrollID: "track:1", active: true)
            fixture.bind(position: next)
            await nextMainTurn()
            fixture.base.move(to: 500)
            await nextMainTurn()
            XCTAssertEqual(fixture.base.position.registeredRowCount, 0)
            XCTAssertEqual(next.snapshot?.anchor?.identity.itemID, "1")
            XCTAssertEqual(fixture.base.position.snapshot?.origin, prior.origin)
        }

        func testUserScrollCancelsQueuedIDRealizationBeforeItStarts() async throws {
            let fixture = RowFixture()
            defer { fixture.close() }
            fixture.addRow("1", y: 500)
            await nextMainTurn()
            fixture.base.move(to: 480)
            await nextMainTurn()
            XCTAssertNotNil(fixture.base.position.snapshot?.anchor)
            fixture.recreate(documentHeight: 1_600)
            fixture.base.probe.userBeganScrolling()
            await nextMainTurn()
            await nextMainTurn()
            XCTAssertTrue(fixture.realizations.isEmpty)
            XCTAssertNil(fixture.base.position.snapshot)
            XCTAssertFalse(fixture.base.probe.isRestoring)
            XCTAssertEqual(fixture.base.owned.contentView.bounds.origin.y, 0, accuracy: 0.5)
        }

        func testUserScrollAfterRealizationRejectsLateGeometryAndKeepsNewNativeIntent() async throws
        {
            let fixture = RowFixture()
            defer { fixture.close() }
            fixture.addRow("1", y: 500)
            await nextMainTurn()
            fixture.base.move(to: 480)
            await nextMainTurn()
            fixture.recreate(documentHeight: 1_600)
            await nextMainTurn()
            await nextMainTurn()
            XCTAssertEqual(fixture.realizations, ["track:1"])
            XCTAssertTrue(fixture.base.probe.isRestoring)
            fixture.base.probe.userBeganScrolling()
            fixture.base.move(to: 120)
            fixture.addRow("2", y: 220)
            fixture.addRow("1", y: 500)
            fixture.base.owned.documentView?.setFrameSize(CGSize(width: 400, height: 2_000))
            await nextMainTurn()
            await nextMainTurn()
            XCTAssertFalse(fixture.base.probe.isRestoring)
            XCTAssertEqual(fixture.base.owned.contentView.bounds.origin.y, 120, accuracy: 0.5)
            XCTAssertEqual(fixture.base.position.snapshot?.anchor?.identity.itemID, "2")
            XCTAssertEqual(fixture.realizations.count, 1)
        }

        func testMembershipReplacementRevokesPendingCorrectionAndRestoresObserverSettings()
            async throws
        {
            let fixture = RowFixture()
            defer { fixture.close() }
            fixture.addRow("1", y: 500)
            await nextMainTurn()
            fixture.base.move(to: 480)
            await nextMainTurn()
            fixture.recreate(documentHeight: 1_600)
            await nextMainTurn()
            await nextMainTurn()
            XCTAssertTrue(fixture.base.probe.isRestoring)
            fixture.base.model.installSnapshot([Fixture.items()[1]])
            fixture.addRow("1", y: 500)
            await nextMainTurn()
            XCTAssertNil(fixture.base.position.snapshot)
            XCTAssertFalse(fixture.base.probe.isRestoring)
            XCTAssertEqual(fixture.base.owned.contentView.bounds.origin.y, 0, accuracy: 0.5)
            XCTAssertEqual(
                fixture.base.owned.documentView?.postsFrameChangedNotifications,
                fixture.documentNotificationsBeforeBinding)
        }

        func testContextFencesRejectHeldRowIdentityBeforeRealization() async throws {
            let changedOwner = NSObject()
            let changedModel = FoundationBrowseModel()
            let changes = [
                "query", "source", "catalog", "lifetime", "letter", "actionOwner", "model",
                "rail", "kind", "rowHeight", "dynamicType", "direction", "downloaded", "offline",
            ]
            for change in changes {
                let fixture = RowFixture()
                defer { fixture.close() }
                fixture.addRow("1", y: 500)
                await nextMainTurn()
                fixture.base.move(to: 480)
                await nextMainTurn()
                let old = fixture.base.context()
                fixture.recreate(documentHeight: 1_600)
                let catalog = FoundationLibraryIndexSelection.Context(
                    sourceScopeKey: change == "source"
                        ? "changed-source" : old.catalog.sourceScopeKey,
                    owner: change == "actionOwner"
                        ? ObjectIdentifier(changedOwner) : old.catalog.owner,
                    model: change == "model" ? ObjectIdentifier(changedModel) : old.catalog.model,
                    clearLifetime: change == "lifetime" ? UUID() : old.catalog.clearLifetime,
                    catalogScope: change == "catalog"
                        ? "changed-catalog" : old.catalog.catalogScope,
                    query: change == "query" ? "changed-query" : old.catalog.query,
                    letter: change == "letter" ? "F" : old.catalog.letter)
                let context = FoundationMacIndexScrollPosition.Context(
                    catalog: catalog, kind: change == "kind" ? .artist : old.kind,
                    anchorRevision: change == "rail" ? old.anchorRevision + 1 : old.anchorRevision,
                    rowHeight: change == "rowHeight" ? old.rowHeight + 1 : old.rowHeight,
                    dynamicTypeSize: change == "dynamicType" ? .xxLarge : old.dynamicTypeSize,
                    layoutDirection: change == "direction" ? .rightToLeft : old.layoutDirection,
                    downloadedOnly: change == "downloaded"
                        ? !old.downloadedOnly : old.downloadedOnly,
                    offline: change == "offline" ? !old.offline : old.offline)
                fixture.base.probe.configure(
                    position: fixture.base.position, model: fixture.base.model, scope: context,
                    active: true, realize: { [weak fixture] id in fixture?.realizations.append(id) }
                )
                await nextMainTurn()
                XCTAssertTrue(fixture.realizations.isEmpty, change)
                XCTAssertNil(fixture.base.position.snapshot, change)
                XCTAssertEqual(
                    fixture.base.owned.contentView.bounds.origin.y, 0, accuracy: 0.5, change)
            }
        }

        func testSemanticViewportResizeRejectsSavedRowIdentity() async throws {
            for size in [CGSize(width: 400, height: 350), CGSize(width: 450, height: 300)] {
                let fixture = RowFixture()
                defer { fixture.close() }
                fixture.addRow("1", y: 500)
                await nextMainTurn()
                fixture.base.move(to: 480)
                await nextMainTurn()
                fixture.recreate(documentHeight: 1_600, viewportHeight: size.height)
                if size.width != 400 {
                    fixture.base.probe.retire()
                    fixture.base.owned.setFrameSize(size)
                    fixture.base.owned.documentView?.setFrameSize(
                        CGSize(width: size.width, height: 1_600))
                    fixture.base.probe.frame = fixture.base.owned.frame
                    fixture.bind()
                }
                await nextMainTurn()
                XCTAssertTrue(fixture.realizations.isEmpty)
                XCTAssertNil(fixture.base.position.snapshot)
            }
        }

        func testRetiringPendingRealizationRejectsLateRowsAndRestoresExactNativeFlags() async throws
        {
            let fixture = RowFixture()
            defer { fixture.close() }
            fixture.addRow("1", y: 500)
            await nextMainTurn()
            fixture.base.move(to: 480)
            await nextMainTurn()
            fixture.recreate(documentHeight: 1_600)
            fixture.base.probe.retire()
            fixture.base.owned.contentView.postsBoundsChangedNotifications = true
            fixture.base.owned.documentView?.postsFrameChangedNotifications = true
            fixture.bind()
            await nextMainTurn()
            await nextMainTurn()
            XCTAssertTrue(fixture.base.probe.isRestoring)
            fixture.base.probe.retire()
            fixture.addRow("1", y: 500)
            fixture.base.owned.documentView?.setFrameSize(CGSize(width: 400, height: 2_000))
            await nextMainTurn()
            XCTAssertFalse(fixture.base.probe.isObserving)
            XCTAssertFalse(fixture.base.probe.isRestoring)
            XCTAssertTrue(fixture.base.owned.contentView.postsBoundsChangedNotifications)
            XCTAssertEqual(fixture.base.owned.documentView?.postsFrameChangedNotifications, true)
            XCTAssertEqual(fixture.base.owned.contentView.bounds.origin.y, 0, accuracy: 0.5)
        }

        func testCoalescedNativeBoundsCaptureKeepsTheLatestOriginInABurst() async throws {
            let fixture = Fixture()
            defer { fixture.close() }
            await nextMainTurn()
            fixture.move(to: 500)
            fixture.move(to: 650)
            await nextMainTurn()
            XCTAssertEqual(try XCTUnwrap(fixture.position.snapshot).origin.y, 650, accuracy: 0.5)
        }

        func testInteractingPhaseKeepsASingleWheelDeltaWhoseBoundsCallbackWasAlreadyQueued()
            async throws
        {
            let fixture = Fixture()
            defer { fixture.close() }
            await nextMainTurn()
            fixture.move(to: 500)
            fixture.probe.userBeganScrolling()
            fixture.probe.captureUserScrollGeometry()
            await nextMainTurn()
            XCTAssertEqual(try XCTUnwrap(fixture.position.snapshot).origin.y, 500, accuracy: 0.5)
        }

        func testOverlappingViewportReplacementHandsOffNotificationOwnershipBeforeLateRetirement()
            async throws
        {
            let fixture = Fixture()
            let replacement = FoundationMacIndexScrollProbe(frame: fixture.owned.frame)
            defer {
                replacement.retire()
                replacement.removeFromSuperview()
                fixture.close()
            }
            await nextMainTurn()
            fixture.move(to: 500)
            await nextMainTurn()
            fixture.root.addSubview(replacement)
            replacement.configure(
                position: fixture.position, model: fixture.model,
                scope: fixture.context(), active: true)
            await nextMainTurn()
            XCTAssertFalse(fixture.probe.isObserving)
            XCTAssertTrue(replacement.isObserving)
            fixture.probe.retire()
            XCTAssertTrue(fixture.owned.contentView.postsBoundsChangedNotifications)
            fixture.move(to: 650)
            await nextMainTurn()
            XCTAssertEqual(try XCTUnwrap(fixture.position.snapshot).origin.y, 650, accuracy: 0.5)
            XCTAssertEqual(fixture.unrelated.contentView.bounds.origin, .zero)
        }

        func testLateDuplicateRowInAnotherViewportCannotDisplaceTheOwnedSemanticRow() async throws {
            let fixture = RowFixture()
            let stale = FoundationMacIndexRowProbe(
                frame: CGRect(x: 0, y: 100, width: 400, height: 72))
            defer {
                stale.retire()
                stale.removeFromSuperview()
                fixture.close()
            }
            fixture.addRow("1", y: 500)
            await nextMainTurn()
            fixture.base.move(to: 480)
            await nextMainTurn()
            fixture.base.unrelated.documentView?.addSubview(stale)
            stale.configure(
                position: fixture.base.position,
                identity: .init(
                    sourceScopeKey: fixture.base.context().catalog.sourceScopeKey,
                    kind: .track, itemID: "1"),
                catalog: fixture.base.context().catalog, scrollID: "track:1", active: true)
            fixture.base.move(to: 500)
            await nextMainTurn()
            let snapshot = try XCTUnwrap(fixture.base.position.snapshot)
            XCTAssertEqual(snapshot.anchor?.identity.itemID, "1")
            XCTAssertEqual(try XCTUnwrap(snapshot.anchor?.offset), 0, accuracy: 0.5)
            XCTAssertEqual(fixture.base.unrelated.contentView.bounds.origin, .zero)
        }

        func testEarlyRowRegistrationCannotCorrectBeforeTheRequestedNativeMovement() async throws {
            let fixture = RowFixture()
            defer { fixture.close() }
            fixture.addRow("1", y: 500)
            await nextMainTurn()
            fixture.base.move(to: 480)
            await nextMainTurn()
            fixture.automaticallyCompletesRealization = false
            fixture.onRealize = { [weak fixture] _ in fixture?.addRow("1", y: 500) }
            fixture.recreate(documentHeight: 1_600)
            await nextMainTurn()
            await nextMainTurn()
            XCTAssertEqual(fixture.realizations, ["track:1"])
            XCTAssertTrue(fixture.base.probe.isRestoring)
            XCTAssertEqual(fixture.base.owned.contentView.bounds.origin.y, 0, accuracy: 0.5)
            fixture.completeRealization()
            guard
                await requireNativeState(
                    "realization movement acknowledged before correction",
                    {
                        !fixture.base.probe.isRestoring
                            && abs(fixture.base.owned.contentView.bounds.origin.y - 480) <= 0.5
                    })
            else { return }
            XCTAssertEqual(fixture.realizations.count, 1)
        }

        func testAlreadyVisibleSemanticAnchorNeedsOnlyOneMeasuredCorrectionWithoutRealization()
            async throws
        {
            let fixture = RowFixture()
            defer { fixture.close() }
            fixture.addRow("1", y: 200)
            await nextMainTurn()
            fixture.base.move(to: 100)
            await nextMainTurn()
            let saved = try XCTUnwrap(fixture.base.position.snapshot?.anchor?.offset)
            fixture.recreate(documentHeight: 1_600)
            let row = fixture.addRow("1", y: 200)
            guard
                await requireNativeState(
                    "already visible semantic correction",
                    {
                        !fixture.base.probe.isRestoring
                            && abs(fixture.base.owned.contentView.bounds.origin.y - 100) <= 0.5
                    })
            else { return }
            XCTAssertTrue(fixture.realizations.isEmpty)
            XCTAssertEqual(fixture.offset(of: row), saved, accuracy: 0.5)
        }

        func testWeakRowRegistryIsBoundedBeforeBindingAndDoesNotRetainViews() async throws {
            let fixture = RowFixture(bind: false)
            defer { fixture.close() }
            for index in 1...520 { fixture.addRow(String(index), y: CGFloat(index * 72)) }
            XCTAssertLessThanOrEqual(fixture.base.position.registeredRowCount, 512)
            fixture.bind()
            await nextMainTurn()
            XCTAssertLessThanOrEqual(fixture.base.position.registeredRowCount, 160)
            let position = FoundationMacIndexScrollPosition()
            weak var released: FoundationMacIndexRowProbe?
            autoreleasepool {
                let row = FoundationMacIndexRowProbe(
                    frame: CGRect(x: 0, y: 0, width: 400, height: 72))
                released = row
                row.configure(
                    position: position,
                    identity: .init(sourceScopeKey: "synthetic-source", kind: .track, itemID: "1"),
                    catalog: fixture.base.context().catalog, scrollID: "track:1", active: true)
            }
            XCTAssertNil(released, "The position owner must not retain a native row")
        }

    }
#endif

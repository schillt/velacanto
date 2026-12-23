import Foundation

/// Song title ranges use Name ordering. Jellyfin's name* filters instead constrain metadata SortName.
enum FoundationSongAlphabetSeek {
    struct Probe: Sendable {
        let startIndex: Int
        let totalCount: Int
        let items: [FoundationItem]
    }

    static func key(_ item: FoundationItem) -> String {
        FoundationSearchResolver.normalize(item.title)
    }

    static func letter(_ item: FoundationItem) -> String {
        guard let scalar = key(item).unicodeScalars.first, (97...122).contains(scalar.value) else {
            return "#"
        }
        return String(scalar).uppercased()
    }

    /// One count read and a logarithmic offset seek, never a catalog walk.
    static func lowerBound(
        letter: String, read: @Sendable (Int) async throws -> Probe
    ) async throws -> Int {
        try Task.checkCancellation()
        guard
            letter == "#"
                || (letter.utf8.count == 1
                    && letter.first.map { ("A"..."Z").contains(String($0)) } == true)
        else { throw FoundationLibraryError.invalidResponse }
        let initial = try await read(0)
        try Task.checkCancellation()
        guard initial.startIndex == 0, (0...1_000_000).contains(initial.totalCount),
            initial.items.count == (initial.totalCount == 0 ? 0 : 1),
            initial.items.allSatisfy({ $0.kind == .track })
        else { throw FoundationLibraryError.invalidResponse }
        guard initial.totalCount > 0, letter != "#" else { return 0 }
        let target = letter.lowercased()
        var lower = 0
        var upper = initial.totalCount
        var seen: [Int: String] = [0: key(initial.items[0])]
        var seenIDs: [String: Int] = [initial.items[0].id: 0]
        var reads = 1
        while lower < upper {
            try Task.checkCancellation()
            let offset = lower + (upper - lower) / 2
            let value: String
            if let retained = seen[offset] {
                value = retained
            } else {
                guard reads < 24 else { throw FoundationLibraryError.unavailable }
                reads += 1
                let probe = try await read(offset)
                try Task.checkCancellation()
                guard probe.startIndex == offset, probe.totalCount == initial.totalCount,
                    probe.items.count == 1, probe.items[0].kind == .track
                else { throw FoundationLibraryError.invalidResponse }
                let item = probe.items[0]
                guard seenIDs[item.id] == nil else { throw FoundationLibraryError.unavailable }
                seenIDs[item.id] = offset
                value = key(item)
                // Detect ignored offsets, title ordering incompatible with this server, or changed catalogs.
                guard
                    seen.allSatisfy({ index, previous in
                        index < offset ? previous <= value : previous >= value
                    })
                else { throw FoundationLibraryError.unavailable }
                seen[offset] = value
            }
            if value < target { lower = offset + 1 } else { upper = offset }
        }
        // Prove the final boundary, including its predecessor, before accepting a distant jump.
        for offset in [lower - 1, lower] where offset >= 0 && offset < initial.totalCount {
            if seen[offset] == nil {
                guard reads < 24 else { throw FoundationLibraryError.unavailable }
                reads += 1
                let probe = try await read(offset)
                try Task.checkCancellation()
                guard probe.startIndex == offset, probe.totalCount == initial.totalCount,
                    probe.items.count == 1, probe.items[0].kind == .track,
                    seenIDs[probe.items[0].id] == nil
                else { throw FoundationLibraryError.invalidResponse }
                let value = key(probe.items[0])
                guard
                    seen.allSatisfy({ index, previous in
                        index < offset ? previous <= value : previous >= value
                    })
                else { throw FoundationLibraryError.unavailable }
                seen[offset] = value
                seenIDs[probe.items[0].id] = offset
            }
            guard let value = seen[offset], offset < lower ? value < target : value >= target
            else { throw FoundationLibraryError.unavailable }
        }
        return lower
    }
}

#if os(iOS)
    import SwiftUI
    import UIKit

    /// Loaded sections share the full catalog membership and its scroll anchors.
    struct FoundationAlphabetSection: Identifiable, Equatable {
        enum Availability: Equatable { case notLoaded, loading, loaded, unavailableOffline }
        let id: String
        let title: String
        let availability: Availability
        var rows: [FoundationAlphabetRow]
    }

    /// Occurrence identity must survive cell reuse without matching another canonical item.
    struct FoundationAlphabetRow: Identifiable, Equatable {
        let id: String
        let item: FoundationItem
    }

    /// One mounted index's last user-scrolled position. No disk or shared owner.
    @MainActor
    final class FoundationAlphabetScrollPosition {
        struct Context: Equatable {
            let metadataScope: String
            let kind: FoundationItem.Kind
            let query: String
            let letter: String?
            let downloadedOnly: Bool
            let offline: Bool
        }
        struct Snapshot {
            let context: Context
            let anchorRevision: Int
            let rowID: String
            let offsetFromTop: CGFloat
            let rowHeight: CGFloat
            let columns: Int
            let isCoverGrid: Bool
        }
        private(set) var snapshot: Snapshot?
        private(set) var generation: UInt = 0

        func record(_ snapshot: Snapshot) {
            generation &+= 1
            self.snapshot = snapshot
        }

        func clear() {
            generation &+= 1
            snapshot = nil
        }
    }

    /// Native rows retain normal scrolling while the adjacent rail selects loaded anchors.
    struct FoundationLibraryAlphabetIndex<Row: View>: UIViewRepresentable {
        let contextID: String
        let sections: [FoundationAlphabetSection]
        var columnCount = 1
        var isCoverGrid = false
        var rowHeight: CGFloat = 72
        var allowsDemand = false
        var isRefreshing = false
        var nextPageIdentity: String?
        var anchorRowID: String?
        var anchorRevision = 0
        var retainedPosition: FoundationAlphabetScrollPosition?
        var positionContext: FoundationAlphabetScrollPosition.Context?
        let onDemandNextPage: () -> Void
        let onRefresh: () -> Void
        @ViewBuilder let row: (FoundationAlphabetRow) -> Row

        func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

        func makeUIView(context: Context) -> UITableView {
            makeTable(coordinator: context.coordinator)
        }

        func makeTable(coordinator: Coordinator) -> UITableView {
            let table = FoundationDemandTableView(frame: .zero, style: .plain)
            table.onAccessibilityScroll = { [weak coordinator] in
                coordinator?.hasScrollDemand = true
            }
            table.dataSource = coordinator
            table.delegate = coordinator
            table.rowHeight = isCoverGrid ? UITableView.automaticDimension : rowHeight
            // Songs have fixed metrics. Estimates and hosted self-sizing can move a distant
            // anchor again when previously offscreen cells settle after the rail is released.
            table.estimatedRowHeight = isCoverGrid ? rowHeight : 0
            table.selfSizingInvalidation = isCoverGrid ? .enabled : .disabled
            table.sectionHeaderHeight = 28
            table.estimatedSectionHeaderHeight = 0
            table.sectionFooterHeight = 0
            table.estimatedSectionFooterHeight = 0
            table.sectionHeaderTopPadding = 0
            table.separatorStyle = isCoverGrid ? .none : .singleLine
            table.register(UITableViewCell.self, forCellReuseIdentifier: "catalog-row")
            let refresh = UIRefreshControl()
            refresh.addTarget(
                coordinator, action: #selector(Coordinator.refreshRequested),
                for: .valueChanged)
            table.refreshControl = refresh
            return table
        }

        func updateUIView(_ table: UITableView, context: Context) {
            updateTable(table, coordinator: context.coordinator)
        }

        func updateTable(_ table: UITableView, coordinator: Coordinator) {
            let contextChanged = coordinator.parent.contextID != contextID
            let layoutChanged =
                coordinator.parent.columnCount != columnCount
                || coordinator.parent.isCoverGrid != isCoverGrid
                || coordinator.parent.rowHeight != rowHeight
            if contextChanged || (!coordinator.parent.allowsDemand && allowsDemand) {
                coordinator.lastDemandIdentity = nil
            }
            if contextChanged { coordinator.hasScrollDemand = false }
            let visibleAnchor = contextChanged ? nil : coordinator.visibleAnchor(in: table)
            coordinator.parent = self
            // Snapshot changes are explicit; the table never discovers/fetches another letter.
            table.separatorStyle = isCoverGrid ? .none : .singleLine
            table.rowHeight = isCoverGrid ? UITableView.automaticDimension : rowHeight
            // Songs have fixed metrics. Estimates and hosted self-sizing can move a distant
            // anchor again when previously offscreen cells settle after the rail is released.
            table.estimatedRowHeight = isCoverGrid ? rowHeight : 0
            table.selfSizingInvalidation = isCoverGrid ? .enabled : .disabled
            if contextChanged || layoutChanged || coordinator.snapshot != sections {
                coordinator.snapshot = sections
                coordinator.geometryRevision += 1
                table.reloadData()
                table.layoutIfNeeded()
                if coordinator.appliedAnchorRevision == anchorRevision, let visibleAnchor {
                    coordinator.restoreVisibleAnchor(visibleAnchor, in: table)
                }
            }
            if let saved = coordinator.takeRetainedPosition() {
                coordinator.hasScrollDemand = false
                coordinator.appliedAnchorRevision = anchorRevision
                coordinator.restoreRetainedPosition(saved, in: table)
            } else if coordinator.appliedAnchorRevision != anchorRevision {
                coordinator.hasScrollDemand = false
                coordinator.appliedAnchorRevision = anchorRevision
                coordinator.scrollToAnchor(in: table)
            }
            coordinator.checkVisibleDemandAfterLayout(in: table)
            if !isRefreshing { table.refreshControl?.endRefreshing() }
        }

        static func dismantleUIView(_ table: UITableView, coordinator: Coordinator) {
            table.refreshControl?.endRefreshing()
            table.dataSource = nil
            table.delegate = nil
        }

        @MainActor
        final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
            var parent: FoundationLibraryAlphabetIndex
            var snapshot: [FoundationAlphabetSection] = []
            var lastDemandIdentity: String?
            var hasScrollDemand = false
            var geometryRevision = 0
            var appliedAnchorRevision = 0
            private var firstPositionUpdate = true

            init(parent: FoundationLibraryAlphabetIndex) { self.parent = parent }

            func numberOfSections(in tableView: UITableView) -> Int { parent.sections.count }

            func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
                FoundationLibraryGridLayout.rowCount(
                    itemCount: parent.sections[section].rows.count, columns: parent.columnCount)
            }

            func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath)
                -> UITableViewCell
            {
                let columns = max(1, parent.columnCount)
                let sectionRows = parent.sections[indexPath.section].rows
                let range = FoundationLibraryGridLayout.itemRange(
                    row: indexPath.row, itemCount: sectionRows.count, columns: columns)
                let entries = Array(sectionRows[range])
                let cell = tableView.dequeueReusableCell(
                    withIdentifier: "catalog-row", for: indexPath)
                // The caller injects existing account-owned environments, source namespace,
                // and canonical row callbacks; this adapter creates no second transition owner.
                cell.contentConfiguration = UIHostingConfiguration {
                    HStack(alignment: .top, spacing: self.parent.isCoverGrid ? 18 : 0) {
                        ForEach(entries) { entry in
                            self.parent.row(entry).id(entry.id)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                        ForEach(entries.count..<columns, id: \.self) { _ in
                            Color.clear.frame(maxWidth: .infinity).accessibilityHidden(true)
                        }
                    }
                }.margins(.vertical, parent.isCoverGrid ? 11 : 4)
                cell.selectionStyle = .none
                return cell
            }

            func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView?
            {
                let header = UITableViewHeaderFooterView()
                var content = header.defaultContentConfiguration()
                content.text = parent.sections[section].title
                content.textProperties.font = .preferredFont(forTextStyle: .caption1)
                content.textProperties.color = .secondaryLabel
                header.contentConfiguration = content
                header.accessibilityIdentifier =
                    "library-letter-section-" + parent.sections[section].title
                return header
            }

            struct VisibleAnchor {
                let rowID: String
                let offsetFromTop: CGFloat
            }

            func takeRetainedPosition() -> FoundationAlphabetScrollPosition.Snapshot? {
                guard firstPositionUpdate else { return nil }
                firstPositionUpdate = false
                guard let saved = parent.retainedPosition?.snapshot,
                    saved.context == parent.positionContext,
                    saved.anchorRevision == parent.anchorRevision,
                    saved.rowHeight == parent.rowHeight,
                    saved.columns == parent.columnCount,
                    saved.isCoverGrid == parent.isCoverGrid,
                    saved.offsetFromTop.isFinite,
                    parent.sections.contains(where: {
                        $0.rows.contains(where: { $0.id == saved.rowID })
                    })
                else { return nil }
                return saved
            }

            private func recordVisiblePosition(in table: UITableView) {
                guard hasScrollDemand, !parent.isRefreshing,
                    let context = parent.positionContext,
                    let position = parent.retainedPosition,
                    table.window != nil, table.bounds.width > 0, table.bounds.height > 0,
                    let anchor = visibleAnchor(in: table), anchor.offsetFromTop.isFinite
                else { return }
                position.record(
                    .init(
                        context: context, anchorRevision: parent.anchorRevision,
                        rowID: anchor.rowID, offsetFromTop: anchor.offsetFromTop,
                        rowHeight: parent.rowHeight, columns: parent.columnCount,
                        isCoverGrid: parent.isCoverGrid))
            }

            func restoreRetainedPosition(
                _ saved: FoundationAlphabetScrollPosition.Snapshot, in table: UITableView
            ) {
                guard let position = parent.retainedPosition else { return }
                let generation = position.generation
                // The same one-turn layout seam as rail landing; a new owner,
                // query/rail intent, user scroll or explicit clear revokes it.
                DispatchQueue.main.async { [weak self, weak table, weak position] in
                    guard let self, let table, let position,
                        table.delegate === self, self.parent.retainedPosition === position,
                        position.generation == generation, !self.hasScrollDemand,
                        self.parent.positionContext == saved.context,
                        self.parent.anchorRevision == saved.anchorRevision,
                        self.parent.rowHeight == saved.rowHeight,
                        self.parent.columnCount == saved.columns,
                        self.parent.isCoverGrid == saved.isCoverGrid
                    else { return }
                    table.layoutIfNeeded()
                    guard table.bounds.width > 0, table.bounds.height > 0 else { return }
                    self.restoreVisibleAnchor(
                        .init(rowID: saved.rowID, offsetFromTop: saved.offsetFromTop), in: table)
                }
            }

            func visibleAnchor(in table: UITableView) -> VisibleAnchor? {
                // Ignore the previous row hidden behind the pinned section header.
                let visibleTop =
                    table.contentOffset.y + table.adjustedContentInset.top
                    + table.sectionHeaderHeight
                guard
                    let path = table.indexPathsForVisibleRows?.sorted().first(where: {
                        table.rectForRow(at: $0).maxY > visibleTop
                    }), parent.sections.indices.contains(path.section)
                else { return nil }
                let rows = parent.sections[path.section].rows
                let index = path.row * max(1, parent.columnCount)
                guard rows.indices.contains(index) else { return nil }
                return VisibleAnchor(
                    rowID: rows[index].id,
                    offsetFromTop: table.rectForRow(at: path).minY - table.contentOffset.y)
            }

            func restoreVisibleAnchor(_ anchor: VisibleAnchor, in table: UITableView) {
                // New pages can sort before the visible section. Preserve the row and its
                // on-screen position rather than leaving the same offset on different songs.
                for (section, value) in parent.sections.enumerated() {
                    guard let row = value.rows.firstIndex(where: { $0.id == anchor.rowID }) else {
                        continue
                    }
                    let path = IndexPath(row: row / max(1, parent.columnCount), section: section)
                    let minimum = -table.adjustedContentInset.top
                    let maximum = max(
                        minimum,
                        table.contentSize.height - table.bounds.height
                            + table.adjustedContentInset.bottom)
                    let offset = min(
                        maximum,
                        max(minimum, table.rectForRow(at: path).minY - anchor.offsetFromTop))
                    table.setContentOffset(
                        CGPoint(x: table.contentOffset.x, y: offset), animated: false)
                    return
                }
            }

            func scrollToAnchor(in table: UITableView) {
                guard let target = parent.anchorRowID else { return }
                let contextID = parent.contextID
                let request = parent.anchorRevision
                // Coalesce layout work; a newer scrub revokes this scroll.
                DispatchQueue.main.async { [weak self, weak table] in
                    guard let self, let table, table.delegate === self,
                        self.parent.contextID == contextID, self.parent.anchorRevision == request,
                        self.parent.anchorRowID == target
                    else { return }
                    for (section, value) in self.parent.sections.enumerated() {
                        if let row = value.rows.firstIndex(where: { $0.id == target }) {
                            table.layoutIfNeeded()
                            table.scrollToRow(
                                at: IndexPath(
                                    row: row / max(1, self.parent.columnCount), section: section),
                                at: .top, animated: false)
                            return
                        }
                    }
                }
            }

            func tableView(
                _ tableView: UITableView, willDisplay cell: UITableViewCell,
                forRowAt indexPath: IndexPath
            ) {
                checkDemandAfterLayout(in: tableView, cell: cell, indexPath: indexPath)
            }

            func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
                hasScrollDemand = true
            }

            func scrollViewDidScroll(_ scrollView: UIScrollView) {
                guard let table = scrollView as? UITableView else { return }
                recordVisiblePosition(in: table)
                checkVisibleDemandAfterLayout(in: table)
            }

            func checkVisibleDemandAfterLayout(in table: UITableView) {
                for indexPath in table.indexPathsForVisibleRows ?? [] {
                    if let cell = table.cellForRow(at: indexPath) {
                        checkDemandAfterLayout(in: table, cell: cell, indexPath: indexPath)
                    }
                }
            }

            private func checkDemandAfterLayout(
                in table: UITableView, cell: UITableViewCell, indexPath: IndexPath
            ) {
                // Rail jumps reposition retained rows; user scrolling (or a short initial
                // viewport) supplies demand. Snapshot reloads alone cannot drain a catalog.
                guard hasScrollDemand || table.contentSize.height <= table.bounds.height,
                    parent.allowsDemand, let identity = parent.nextPageIdentity,
                    lastDemandIdentity != identity,
                    let finalSection = parent.sections.lastIndex(where: { !$0.rows.isEmpty }),
                    indexPath.section == finalSection,
                    indexPath.row >= max(0, table.numberOfRows(inSection: finalSection) - 3)
                else { return }
                let contextID = parent.contextID
                let revision = geometryRevision
                // willDisplay can describe estimated/offscreen hosted cells during reload or AX
                // enumeration. One main turn lets self-sizing settle; no callback owns a fetch.
                DispatchQueue.main.async { [weak self, weak table, weak cell] in
                    guard let self, let table, let cell,
                        self.parent.contextID == contextID, self.geometryRevision == revision,
                        self.parent.allowsDemand, self.parent.nextPageIdentity == identity,
                        self.hasScrollDemand || table.contentSize.height <= table.bounds.height,
                        self.lastDemandIdentity != identity,
                        table.delegate === self,
                        let window = table.window, !window.isHidden, cell.window === window,
                        table.bounds.width > 0, table.bounds.height > 0,
                        table.cellForRow(at: indexPath) === cell,
                        table.indexPathsForVisibleRows?.contains(indexPath) == true,
                        let finalSection = self.parent.sections.lastIndex(where: {
                            !$0.rows.isEmpty
                        }),
                        indexPath.section == finalSection,
                        indexPath.row >= max(0, table.numberOfRows(inSection: finalSection) - 3)
                    else { return }
                    let viewport = table.bounds.inset(by: table.adjustedContentInset)
                    let rowFrame = table.rectForRow(at: indexPath)
                    let cellFrame = cell.convert(cell.bounds, to: table)
                    guard !viewport.isEmpty, !rowFrame.isEmpty, !cellFrame.isEmpty,
                        rowFrame.intersection(viewport).height > 1,
                        cellFrame.intersection(viewport).height > 1,
                        cellFrame.intersection(viewport).width > 1
                    else { return }
                    self.lastDemandIdentity = identity
                    // The caller retains active/offline/loading/error/end and cancellation guards.
                    self.parent.onDemandNextPage()
                }
            }

            @objc func refreshRequested() { parent.onRefresh() }
        }
    }

    /// Accessibility paging is scroll intent even when UIKit does not start a touch drag.
    final class FoundationDemandTableView: UITableView {
        var onAccessibilityScroll: (() -> Void)?

        override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
            if direction == .up || direction == .down { onAccessibilityScroll?() }
            return super.accessibilityScroll(direction)
        }
    }
#endif

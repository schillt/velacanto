import Foundation
import XCTest

@testable import VelacantoFoundation

#if os(iOS)
    import SwiftUI
    import UIKit
#endif

#if os(iOS)
    @MainActor
    final class FoundationAlphabetTableLayoutTests: XCTestCase {
        private func section(_ letter: String, count: Int) -> FoundationAlphabetSection {
            .init(
                id: letter, title: letter, availability: .loaded,
                rows: (0..<count).map { index in
                    let id = letter + "-" + String(index)
                    return .init(
                        id: id,
                        item: FoundationItem(
                            id: id, title: id, subtitle: "", kind: .track, duration: nil))
                })
        }

        private func view(_ sections: [FoundationAlphabetSection])
            -> FoundationLibraryAlphabetIndex<Text>
        {
            FoundationLibraryAlphabetIndex(
                contextID: "synthetic-layout", sections: sections,
                onDemandNextPage: {}, onRefresh: {}, row: { Text($0.item.title) })
        }

        private func positionContext(
            scope: String = "synthetic-layout", kind: FoundationItem.Kind = .track,
            query: String = "", letter: String? = "M", downloadedOnly: Bool = false,
            offline: Bool = false
        ) -> FoundationAlphabetScrollPosition.Context {
            .init(
                metadataScope: scope, kind: kind, query: query, letter: letter,
                downloadedOnly: downloadedOnly, offline: offline)
        }

        private func mount(_ table: UITableView) throws -> UIWindow {
            guard
                let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }
                )
                .first
            else { throw XCTSkip("A connected host scene is required for native table layout") }
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
            let controller = UIViewController()
            window.rootViewController = controller
            table.frame = window.bounds
            controller.view.addSubview(table)
            window.isHidden = false
            return window
        }

        func testRecreatedTableRestoresUserPositionWithoutRepeatingRailOrDemand() async throws {
            let position = FoundationAlphabetScrollPosition()
            var demands = 0
            let initial = FoundationLibraryAlphabetIndex(
                contextID: "synthetic-layout",
                sections: [
                    section("A", count: 30), section("M", count: 30), section("Z", count: 30),
                ],
                allowsDemand: true, nextPageIdentity: "next", anchorRowID: "M-0",
                anchorRevision: 1, retainedPosition: position,
                positionContext: positionContext(), onDemandNextPage: { demands += 1 },
                onRefresh: {}, row: { Text($0.item.title) })
            let original = initial.makeCoordinator()
            let firstTable = initial.makeTable(coordinator: original)
            let window = try mount(firstTable)
            defer { window.isHidden = true }
            initial.updateTable(firstTable, coordinator: original)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            original.scrollViewWillBeginDragging(firstTable)
            firstTable.setContentOffset(
                CGPoint(
                    x: 0,
                    y: firstTable.rectForRow(at: IndexPath(row: 19, section: 1)).minY - 44),
                animated: false)
            firstTable.layoutIfNeeded()
            let before = try XCTUnwrap(original.visibleAnchor(in: firstTable))
            let saved = try XCTUnwrap(position.snapshot)
            XCTAssertEqual(saved.rowID, before.rowID)
            XCTAssertEqual(saved.offsetFromTop, before.offsetFromTop, accuracy: 0.5)
            XCTAssertNotEqual(before.rowID, "M-0")
            FoundationLibraryAlphabetIndex<Text>.dismantleUIView(firstTable, coordinator: original)
            firstTable.removeFromSuperview()

            let recreated = initial.makeCoordinator()
            let secondTable = initial.makeTable(coordinator: recreated)
            secondTable.frame = window.bounds
            window.rootViewController?.view.addSubview(secondTable)
            initial.updateTable(secondTable, coordinator: recreated)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            secondTable.layoutIfNeeded()
            let restored = try XCTUnwrap(recreated.visibleAnchor(in: secondTable))
            XCTAssertEqual(restored.rowID, before.rowID)
            XCTAssertEqual(restored.offsetFromTop, before.offsetFromTop, accuracy: 0.5)
            XCTAssertFalse(recreated.hasScrollDemand)
            XCTAssertEqual(demands, 0)
        }

        func testRecreatedTableRejectsForeignQueryLetterLayoutAndUnavailableRows() throws {
            let position = FoundationAlphabetScrollPosition()
            let context = positionContext()
            position.record(
                .init(
                    context: context, anchorRevision: 1, rowID: "M-12", offsetFromTop: 44,
                    rowHeight: 72, columns: 1, isCoverGrid: false))
            var initial = view([section("M", count: 30)])
            initial.retainedPosition = position
            initial.positionContext = context
            initial.anchorRevision = 1
            for changed in [
                positionContext(scope: "different-account-or-catalog"),
                positionContext(query: "different query"), positionContext(letter: "Z"),
                positionContext(downloadedOnly: true), positionContext(offline: true),
                positionContext(kind: .album),
            ] {
                var replacement = initial
                replacement.positionContext = changed
                XCTAssertNil(replacement.makeCoordinator().takeRetainedPosition())
            }
            var layout = initial
            layout.rowHeight = 80
            XCTAssertNil(layout.makeCoordinator().takeRetainedPosition())
            layout = initial
            layout.columnCount = 2
            XCTAssertNil(layout.makeCoordinator().takeRetainedPosition())
            layout = initial
            layout.isCoverGrid = true
            XCTAssertNil(layout.makeCoordinator().takeRetainedPosition())
            let unavailable = FoundationLibraryAlphabetIndex(
                contextID: initial.contextID, sections: [section("Z", count: 30)],
                anchorRevision: 1, retainedPosition: position, positionContext: context,
                onDemandNextPage: {}, onRefresh: {}, row: { Text($0.item.title) })
            XCTAssertNil(unavailable.makeCoordinator().takeRetainedPosition())
            var newerRail = initial
            newerRail.anchorRevision = 2
            XCTAssertNil(newerRail.makeCoordinator().takeRetainedPosition())
        }

        func testNewRailAndClearRevokeQueuedRestorationOnRecreatedTable() async throws {
            let position = FoundationAlphabetScrollPosition()
            position.record(
                .init(
                    context: positionContext(), anchorRevision: 0, rowID: "M-12",
                    offsetFromTop: 44, rowHeight: 72, columns: 1, isCoverGrid: false))
            var initial = view([
                section("A", count: 30), section("M", count: 30), section("Z", count: 30),
            ])
            initial.retainedPosition = position
            initial.positionContext = positionContext()
            let coordinator = initial.makeCoordinator()
            let table = initial.makeTable(coordinator: coordinator)
            let window = try mount(table)
            defer { window.isHidden = true }
            initial.updateTable(table, coordinator: coordinator)
            // This superseding native rail intent arrives before the queued old restore.
            position.clear()
            var next = initial
            next.anchorRowID = "Z-0"
            next.anchorRevision = 1
            next.updateTable(table, coordinator: coordinator)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            table.layoutIfNeeded()
            XCTAssertEqual(try XCTUnwrap(coordinator.visibleAnchor(in: table)).rowID, "Z-0")
            XCTAssertNil(position.snapshot)
            XCTAssertFalse(coordinator.hasScrollDemand)
        }

        func testAccessibilityScrollCreatesDemandAndRailLandingClearsIt() throws {
            let initial = view([section("A", count: 30)])
            let coordinator = initial.makeCoordinator()
            let table = initial.makeTable(coordinator: coordinator)
            initial.updateTable(table, coordinator: coordinator)
            XCTAssertFalse(coordinator.hasScrollDemand)
            let accessible = try XCTUnwrap(table as? FoundationDemandTableView)
            _ = accessible.accessibilityScroll(.down)
            XCTAssertTrue(coordinator.hasScrollDemand)
            var jump = initial
            jump.anchorRowID = "A-29"
            jump.anchorRevision = 1
            jump.updateTable(table, coordinator: coordinator)
            XCTAssertFalse(coordinator.hasScrollDemand)
        }

        func testDistantRailLandingSurvivesHostedLayoutAndSortedPageReload() async throws {
            let initial = view([
                section("A", count: 30), section("M", count: 30), section("Z", count: 30),
            ])
            let coordinator = initial.makeCoordinator()
            let table = initial.makeTable(coordinator: coordinator)
            let controller = UIViewController()
            guard
                let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }
                ).first
            else {
                throw XCTSkip("A connected host scene is required for native table layout")
            }
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
            window.rootViewController = controller
            table.frame = window.bounds
            controller.view.addSubview(table)
            window.isHidden = false
            defer { window.isHidden = true }
            initial.updateTable(table, coordinator: coordinator)
            XCTAssertEqual(table.estimatedRowHeight, 0)
            XCTAssertEqual(table.estimatedSectionHeaderHeight, 0)
            XCTAssertEqual(table.selfSizingInvalidation, .disabled)

            var jump = initial
            jump.anchorRowID = "M-0"
            jump.anchorRevision = 1
            jump.updateTable(table, coordinator: coordinator)
            // Let the real deferred rail callback run, then force subsequent hosted layout.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            table.layoutIfNeeded()
            let landed = try XCTUnwrap(coordinator.visibleAnchor(in: table))
            XCTAssertEqual(landed.rowID, "M-0")
            let landedOffset = table.contentOffset.y
            table.setNeedsLayout()
            table.layoutIfNeeded()
            XCTAssertEqual(table.contentOffset.y, landedOffset, accuracy: 0.5)

            var appended = view([
                section("A", count: 30), section("B", count: 25),
                section("M", count: 30), section("Z", count: 30),
            ])
            appended.anchorRowID = "M-0"
            appended.anchorRevision = 1
            appended.updateTable(table, coordinator: coordinator)
            table.setNeedsLayout()
            table.layoutIfNeeded()
            let retained = try XCTUnwrap(coordinator.visibleAnchor(in: table))
            XCTAssertEqual(retained.rowID, landed.rowID)
            XCTAssertEqual(retained.offsetFromTop, landed.offsetFromTop, accuracy: 0.5)
            XCTAssertGreaterThan(table.contentOffset.y, landedOffset)
        }
    }
#endif

import XCTest

@testable import VelacantoFoundation

@MainActor
final class FoundationCatalogPageCacheTests: XCTestCase {
    private let album = FoundationItem(
        id: "synthetic-album", title: "Example album", subtitle: "Example artist",
        kind: .album, duration: nil)

    private func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    #if os(macOS)
        func testMacNewPageRetainsExpiredPreviewAndLoadsExplicitChanges() async {
            let directory = root()
            defer { try? FileManager.default.removeItem(at: directory) }
            var now = Date()
            let model = FoundationBrowseModel(now: { now })
            model.configureCache(
                FoundationCatalogPageCache(scope: "library-new", root: directory), key: "albums")
            let visit = FoundationMacLibraryVisit()
            var reads = 0
            func enter() async {
                await visit.load(model, allowsNetwork: true) { _ in
                    reads += 1
                    return .init(items: [self.album], nextStartIndex: nil)
                }
            }
            await enter()
            now.addTimeInterval(90)
            await enter()
            XCTAssertEqual(reads, 1)
            model.request(.refresh)
            await enter()
            XCTAssertEqual(reads, 2)
            now.addTimeInterval(90)
            visit.leave()
            await enter()
            XCTAssertEqual(reads, 3)
            model.clearRetainedData()
            await enter()
            XCTAssertEqual(reads, 4)
        }

        func testMacFavoritesChangedDuringScrollLoadsOnceAndRetiresWithPage() async {
            let visit = FoundationMacLibraryVisit()
            let model = FoundationBrowseModel()
            var reads = 0
            @MainActor func enter(_ revision: UInt, retry: Int = 0) async {
                await visit.load(
                    model, allowsNetwork: true, favoriteKind: .album,
                    favoriteRevision: revision, retryRevision: retry
                ) { _ in
                    reads += 1
                    return .init(items: [], nextStartIndex: nil)
                }
            }
            await enter(0)
            await enter(0)
            XCTAssertEqual(reads, 1)
            visit.motion.setMoving(true)
            let queued = Task { await enter(1) }
            await Task.yield()
            XCTAssertEqual(reads, 1)
            visit.motion.setMoving(false)
            await queued.value
            await enter(1)
            XCTAssertEqual(reads, 2)
            await enter(1, retry: 1)
            XCTAssertEqual(reads, 3)
            visit.motion.setMoving(true)
            let retired = Task { await enter(2, retry: 1) }
            await Task.yield()
            retired.cancel()
            visit.leave()
            await retired.value
            XCTAssertEqual(reads, 3)
            await enter(1, retry: 1)
            XCTAssertEqual(reads, 4)
            XCTAssertFalse(model.needsContentPlaceholder(reservingInitialSpace: true))
        }

        func testHomeVisitSkipsExpiredPageUntilInvalidatedOrReactivated() async {
            let directory = root()
            defer { try? FileManager.default.removeItem(at: directory) }
            var now = Date()
            let cache = FoundationCatalogPageCache(scope: "visit", root: directory)
            let model = FoundationBrowseModel(now: { now })
            model.configureCache(cache, key: "home-history")
            let visit = UUID()
            var reads = 0
            func load(_ visit: UUID) async {
                await FoundationHomeShelfRefresh.history.load(
                    model: model, allowsNetwork: true, visit: visit
                ) { _ in
                    reads += 1
                    return .init(items: [], nextStartIndex: nil)
                }
            }
            await load(visit)
            now.addTimeInterval(61)
            await load(visit)
            XCTAssertEqual(reads, 1)
            model.request(.refresh)
            await load(visit)
            await load(visit)
            XCTAssertEqual(reads, 2)
            now.addTimeInterval(61)
            await load(UUID())
            XCTAssertEqual(reads, 3)
        }

        func testHomeCanceledRefreshTransfersOnlyUnfinishedDemand() async {
            let model = FoundationBrowseModel()
            let visit = UUID()
            await model.loadHomePage(visit: visit, allowsNetwork: true) { _ in
                .init(items: [], nextStartIndex: nil)
            }
            model.request(.refresh)
            let gate = HeldPage()
            let old = Task {
                await model.loadHomePage(visit: visit, allowsNetwork: true) { _ in
                    await gate.hold()
                }
            }
            let entered = await XCTWaiter.fulfillment(of: [gate.entered], timeout: 2)
            old.cancel()
            gate.release(.init(items: [], nextStartIndex: nil))
            await old.value
            XCTAssertEqual(entered, .completed)
            var reads = 0
            for _ in 0..<2 {
                await model.loadHomePage(visit: visit, allowsNetwork: true) { _ in
                    reads += 1
                    return .init(items: [self.album], nextStartIndex: nil)
                }
            }
            XCTAssertEqual(reads, 1)
            XCTAssertEqual(model.items, [album])
        }

        func testContentPlaceholderRetiresAfterEmptyPageUntilScopeReset() async {
            let model = FoundationBrowseModel()
            XCTAssertFalse(model.needsContentPlaceholder())
            XCTAssertTrue(model.needsContentPlaceholder(reservingInitialSpace: true))
            await model.load(.initial) { _ in
                XCTAssertTrue(model.needsContentPlaceholder())
                XCTAssertTrue(model.needsContentPlaceholder(reservingInitialSpace: true))
                return FoundationPage(items: [], nextStartIndex: nil)
            }
            XCTAssertTrue(model.loaded)
            XCTAssertTrue(model.items.isEmpty)
            XCTAssertFalse(model.needsContentPlaceholder(reservingInitialSpace: true))

            var refreshed = false
            await model.load(.refresh) { _ in
                refreshed = true
                XCTAssertTrue(model.isLoading)
                XCTAssertTrue(model.loaded)
                XCTAssertTrue(model.items.isEmpty)
                XCTAssertFalse(model.needsContentPlaceholder())
                XCTAssertFalse(model.needsContentPlaceholder(reservingInitialSpace: true))
                return FoundationPage(items: [self.album], nextStartIndex: nil)
            }
            XCTAssertTrue(refreshed)
            XCTAssertEqual(model.items, [album])
            model.clearRetainedData()
            XCTAssertTrue(model.needsContentPlaceholder(reservingInitialSpace: true))
        }
    #endif

    func testHistoryShelfDispatchFinishesWithoutTimerAndRefreshesOnlyOnDemand() async {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FoundationCatalogPageCache(scope: "history-events", root: directory)
        var date = Date()
        let model = FoundationBrowseModel(now: { date })
        model.configureCache(cache, key: "home-history")
        var reads = 0
        let loader: (Int) async throws -> FoundationPage = { offset in
            XCTAssertEqual(offset, 0)
            reads += 1
            return .init(items: [self.album], nextStartIndex: nil)
        }
        // Await the actual shelf dispatch. A recurring visible refresh would not return.
        await FoundationHomeShelfRefresh.history.load(
            model: model, allowsNetwork: true, using: loader)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(reads, 1)
        date = date.addingTimeInterval(3_600)
        XCTAssertEqual(reads, 1, "Advancing the clock cannot create another history read")
        XCTAssertEqual(model.items, [album])
        model.request(.refresh)  // Existing Home pull-to-refresh demand.
        await FoundationHomeShelfRefresh.history.load(
            model: model, allowsNetwork: true, using: loader)
        XCTAssertEqual(reads, 2, "One explicit refresh performs one bounded page read")
        await FoundationHomeShelfRefresh.history.load(
            model: model, allowsNetwork: true, using: loader)
        XCTAssertEqual(reads, 2, "Fresh visible reentry does not add duplicate work")
        date = date.addingTimeInterval(61)
        await FoundationHomeShelfRefresh.history.load(
            model: model, allowsNetwork: true, using: loader)
        XCTAssertEqual(
            reads, 3, "A later foreground/visible reactivation may refresh a stale page once")
    }

    func testHistoryShelfDispatchPreservesOfflineCacheAndPendingConnectivityRetry() async {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FoundationCatalogPageCache(scope: "history-offline", root: directory)
        await cache.write(.init(items: [album], nextStartIndex: nil), key: "home-history")
        let model = FoundationBrowseModel()
        model.configureCache(cache, key: "home-history")
        model.request(.refresh)
        var reads = 0
        let loader: (Int) async throws -> FoundationPage = { _ in
            reads += 1
            return .init(items: [self.album], nextStartIndex: nil)
        }
        await FoundationHomeShelfRefresh.history.load(
            model: model, allowsNetwork: false, using: loader)
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(model.items, [album])
        await FoundationHomeShelfRefresh.history.load(
            model: model, allowsNetwork: true, using: loader)
        await FoundationHomeShelfRefresh.history.load(
            model: model, allowsNetwork: true, using: loader)
        XCTAssertEqual(
            reads, 1, "Existing connectivity activation consumes the pending refresh only once")
        XCTAssertEqual(model.items, [album])
    }

    @MainActor
    private final class HeldPage {
        let entered = XCTestExpectation(description: "catalog read entered hold")
        private var continuation: CheckedContinuation<FoundationPage, Never>?
        private var released: FoundationPage?

        func hold() async -> FoundationPage {
            entered.fulfill()
            if let released { return released }
            return await withCheckedContinuation { continuation = $0 }
        }

        func release(_ page: FoundationPage) {
            released = page
            continuation?.resume(returning: page)
            continuation = nil
        }
    }

    private func completeWhilePageHeld(
        gate: HeldPage, old: Task<Void, Never>, operation: @escaping @MainActor () async -> Void
    ) async -> Bool {
        let finished = XCTestExpectation(description: "replacement catalog operation returned")
        let task = Task {
            await operation()
            finished.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            task.cancel()
            old.cancel()
            gate.release(.init(items: [], nextStartIndex: nil))
            XCTFail("Replacement catalog operation did not finish within 5 seconds")
            return false
        }
        return true
    }

    func testHistoryShelfDispatchDropsCancelledOldAccountResponseBeforeReactivation() async {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldCache = FoundationCatalogPageCache(scope: "history-account-a", root: directory)
        let newCache = FoundationCatalogPageCache(scope: "history-account-b", root: directory)
        let model = FoundationBrowseModel()
        model.configureCache(oldCache, key: "home-history")
        let gate = HeldPage()
        let finished = XCTestExpectation(description: "held catalog read returned")
        let old = Task {
            defer { finished.fulfill() }
            await FoundationHomeShelfRefresh.history.load(model: model, allowsNetwork: true) { _ in
                await gate.hold()
            }
        }
        guard await XCTWaiter.fulfillment(of: [gate.entered], timeout: 2) == .completed else {
            old.cancel()
            gate.release(.init(items: [], nextStartIndex: nil))
            XCTFail("Catalog read did not enter its hold within 2 seconds")
            return
        }
        old.cancel()
        model.configureCache(newCache, key: "home-history")
        gate.release(.init(items: [album], nextStartIndex: nil))
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            old.cancel()
            XCTFail("Held catalog read did not finish within 5 seconds")
            return
        }
        XCTAssertTrue(model.items.isEmpty)
        let oldRecord = await oldCache.read("home-history")
        let newRecord = await newCache.read("home-history")
        XCTAssertNil(oldRecord)
        XCTAssertNil(newRecord)
        let replacement = FoundationItem(
            id: "new-account", title: "Other", subtitle: "", kind: .track, duration: 1)
        var reads = 0
        await FoundationHomeShelfRefresh.history.load(model: model, allowsNetwork: true) { _ in
            reads += 1
            return .init(items: [replacement], nextStartIndex: nil)
        }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(model.items, [replacement])
        let persisted = await newCache.read("home-history")
        XCTAssertEqual(persisted?.page.items, [replacement])
    }

    func testLastContentRefreshUsesSuccessfulAccountScopedRecords() async {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let instant = Date(timeIntervalSince1970: 1_700_000_000)
        let cache = FoundationCatalogPageCache(
            scope: "refresh/account-a", root: directory, now: { instant })
        let other = FoundationCatalogPageCache(
            scope: "refresh/account-b", root: directory, now: { instant })
        let empty = await cache.latestSavedAt()
        XCTAssertNil(empty)
        await cache.write(FoundationPage(items: [album], nextStartIndex: nil), key: "home")
        let refreshed = await cache.latestSavedAt()
        XCTAssertEqual(refreshed, instant)
        let isolated = await other.latestSavedAt()
        XCTAssertNil(isolated)
        _ = await cache.invalidate()
        let retired = await cache.latestSavedAt()
        XCTAssertNil(retired)
    }

    func testStorageMetricsCountOnlyCurrentAccountPageFilesAndBecomeUnavailableAfterRetirement()
        async throws
    {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FoundationCatalogPageCache(scope: "metrics/account-a", root: directory)
        let other = FoundationCatalogPageCache(scope: "metrics/account-b", root: directory)
        let before = await cache.storageBytes()
        XCTAssertEqual(before, 0)
        await cache.write(FoundationPage(items: [album], nextStartIndex: nil), key: "home")
        let scoped = directory.appendingPathComponent(cache.scope)
        let urls = try FileManager.default.contentsOfDirectory(
            at: scoped, includingPropertiesForKeys: [.fileSizeKey])
        let expected = try urls.reduce(Int64(0)) {
            $0 + Int64(try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        try Data(repeating: 0, count: 999).write(to: scoped.appendingPathComponent("unrelated.tmp"))
        let measured = await cache.storageBytes()
        let isolated = await other.storageBytes()
        XCTAssertGreaterThan(expected, 0)
        XCTAssertEqual(measured, expected)
        XCTAssertEqual(isolated, 0)
        _ = await cache.invalidate()
        let retired = await cache.storageBytes()
        XCTAssertNil(retired)
    }

    func testStorageMetricsRejectSymbolicPageFilesWithoutReadingTarget() async throws {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FoundationCatalogPageCache(scope: "metrics", root: directory)
        let scoped = directory.appendingPathComponent(cache.scope)
        try FileManager.default.createDirectory(at: scoped, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("private.bin")
        try Data(repeating: 0, count: 10).write(to: target)
        try FileManager.default.createSymbolicLink(
            at: scoped.appendingPathComponent("linked.page"), withDestinationURL: target)
        let measured = await cache.storageBytes()
        XCTAssertNil(measured)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
    }

    func testRelaunchRestoresOfflineWithoutAnyLoaderRead() async {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FoundationCatalogPageCache(scope: "account-a/server-a", root: directory)
        let first = FoundationBrowseModel()
        first.configureCache(cache, key: "home.recent")
        await first.loadPending { _ in FoundationPage(items: [self.album], nextStartIndex: 24) }
        let relaunched = FoundationBrowseModel()
        relaunched.configureCache(cache, key: "home.recent")
        await relaunched.loadPending(allowsNetwork: false) { _ in
            XCTFail("Offline restore started network work")
            return FoundationPage(items: [], nextStartIndex: nil)
        }
        XCTAssertEqual(relaunched.items, [album])
        XCTAssertEqual(relaunched.nextStartIndex, 24)
        XCTAssertTrue(relaunched.loaded)
    }

    func testServerAccountAndGenreKeysAreIsolated() async {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = FoundationCatalogPageCache(scope: "account-a/server-a", root: directory)
        let second = FoundationCatalogPageCache(scope: "account-a/server-b", root: directory)
        let third = FoundationCatalogPageCache(scope: "account-b/server-a", root: directory)
        await first.write(FoundationPage(items: [album], nextStartIndex: nil), key: "genre.a")
        let same = await first.read("genre.a")
        let genre = await first.read("genre.b")
        let server = await second.read("genre.a")
        let account = await third.read("genre.a")
        XCTAssertEqual(same?.page.items, [album])
        XCTAssertNil(genre)
        XCTAssertNil(server)
        XCTAssertNil(account)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        XCTAssertTrue(names.allSatisfy { $0.count == 64 && $0.allSatisfy(\.isHexDigit) })
    }

    func testRefreshRetainsSnapshotThrottlesReentryAndManualRefreshBypasses() async {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FoundationCatalogPageCache(scope: "fixture", root: directory)
        await cache.write(FoundationPage(items: [album], nextStartIndex: nil), key: "new")
        var date = Date()
        let model = FoundationBrowseModel(now: { date })
        model.configureCache(cache, key: "new")
        var reads = 0
        let loader: (Int) async throws -> FoundationPage = { _ in
            XCTAssertEqual(model.items, [self.album])
            reads += 1
            throw URLError(.timedOut)
        }
        await model.loadPending(using: loader)
        await model.loadPending(using: loader)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(model.items, [album])
        model.request(.refresh)
        await model.loadPending(using: loader)
        XCTAssertEqual(reads, 2)
        date = date.addingTimeInterval(61)
        await model.loadPending(using: loader)
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(model.items, [album])
    }

    func testCancelledAndSupersededResponseCannotReachDisk() async {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FoundationCatalogPageCache(scope: "fixture", root: directory)
        let model = FoundationBrowseModel()
        model.configureCache(cache, key: "home")
        let gate = HeldPage()
        let finished = XCTestExpectation(description: "held catalog read returned")
        let old = Task {
            defer { finished.fulfill() }
            await model.loadPending { _ in
                await gate.hold()
            }
        }
        guard await XCTWaiter.fulfillment(of: [gate.entered], timeout: 2) == .completed else {
            old.cancel()
            gate.release(.init(items: [], nextStartIndex: nil))
            XCTFail("Catalog read did not enter its hold within 2 seconds")
            return
        }
        old.cancel()
        guard
            await completeWhilePageHeld(
                gate: gate, old: old,
                operation: {
                    await model.load(.refresh) { _ in
                        FoundationPage(items: [self.album], nextStartIndex: nil)
                    }
                })
        else { return }
        gate.release(FoundationPage(items: [], nextStartIndex: nil))
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            old.cancel()
            XCTFail("Held catalog read did not finish within 5 seconds")
            return
        }
        let record = await cache.read("home")
        XCTAssertEqual(record?.page.items, [album])
        let permit = FoundationPageWritePermit()
        permit.revoke()
        await cache.write(
            FoundationPage(items: [], nextStartIndex: nil), key: "home", permit: permit)
        let retained = await cache.read("home")
        XCTAssertEqual(retained?.page.items, [album])
    }

    func testPendingRefreshSupersedesSuspendedReadWithoutStarvation() async {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FoundationCatalogPageCache(scope: "fixture", root: directory)
        let model = FoundationBrowseModel()
        model.configureCache(cache, key: "home")
        let gate = HeldPage()
        let finished = XCTestExpectation(description: "held catalog read returned")
        let old = Task {
            defer { finished.fulfill() }
            await model.loadPending { _ in
                await gate.hold()
            }
        }
        guard await XCTWaiter.fulfillment(of: [gate.entered], timeout: 2) == .completed else {
            old.cancel()
            gate.release(.init(items: [], nextStartIndex: nil))
            XCTFail("Catalog read did not enter its hold within 2 seconds")
            return
        }
        XCTAssertTrue(model.isLoading)
        model.request(.refresh)
        var refreshReads = 0
        guard
            await completeWhilePageHeld(
                gate: gate, old: old,
                operation: {
                    await model.loadPending { offset in
                        XCTAssertEqual(offset, 0)
                        refreshReads += 1
                        return FoundationPage(items: [self.album], nextStartIndex: nil)
                    }
                })
        else { return }
        XCTAssertEqual(refreshReads, 1)
        XCTAssertEqual(model.items, [album])
        XCTAssertFalse(model.isLoading)
        gate.release(FoundationPage(items: [], nextStartIndex: 24))
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            old.cancel()
            XCTFail("Held catalog read did not finish within 5 seconds")
            return
        }
        XCTAssertEqual(model.items, [album])
        XCTAssertNil(model.nextStartIndex)
        let persisted = await cache.read("home")
        XCTAssertEqual(persisted?.page.items, [album])
    }

    func testExplicitRefreshWaitsForNetworkPermissionWithoutLosingCachedShelf() async {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FoundationCatalogPageCache(scope: "fixture", root: directory)
        await cache.write(FoundationPage(items: [album], nextStartIndex: nil), key: "home")
        let model = FoundationBrowseModel()
        model.configureCache(cache, key: "home")
        model.request(.refresh)
        var reads = 0
        let loader: (Int) async throws -> FoundationPage = { _ in
            reads += 1
            return FoundationPage(items: [self.album], nextStartIndex: nil)
        }
        await model.loadPending(allowsNetwork: false, using: loader)
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(model.items, [album])
        await model.loadPending(ifActive: false, using: loader)
        XCTAssertEqual(reads, 0)
        await model.loadPending(allowsNetwork: true, using: loader)
        await model.loadPending(allowsNetwork: true, using: loader)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(model.items, [album])
    }

    func testCancelledSuspendedOwnerAllowsReplacementAppearanceToLoad() async {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FoundationCatalogPageCache(scope: "fixture", root: directory)
        let model = FoundationBrowseModel()
        model.configureCache(cache, key: "home")
        let gate = HeldPage()
        let finished = XCTestExpectation(description: "held catalog read returned")
        let old = Task {
            defer { finished.fulfill() }
            await model.loadPending { _ in
                await gate.hold()
            }
        }
        guard await XCTWaiter.fulfillment(of: [gate.entered], timeout: 2) == .completed else {
            old.cancel()
            gate.release(.init(items: [], nextStartIndex: nil))
            XCTFail("Catalog read did not enter its hold within 2 seconds")
            return
        }
        XCTAssertTrue(model.isLoading)
        guard
            await completeWhilePageHeld(
                gate: gate, old: old,
                operation: {
                    await model.loadPending { _ in
                        XCTFail("A genuinely live shared owner must not start a duplicate load")
                        return FoundationPage(items: [], nextStartIndex: nil)
                    }
                })
        else { return }
        old.cancel()
        var replacementReads = 0
        guard
            await completeWhilePageHeld(
                gate: gate, old: old,
                operation: {
                    await model.loadPending { offset in
                        XCTAssertEqual(offset, 0)
                        replacementReads += 1
                        return FoundationPage(items: [self.album], nextStartIndex: nil)
                    }
                })
        else { return }
        XCTAssertEqual(replacementReads, 1)
        XCTAssertEqual(model.items, [album])
        XCTAssertFalse(model.isLoading)
        gate.release(FoundationPage(items: [], nextStartIndex: 24))
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            old.cancel()
            XCTFail("Held catalog read did not finish within 5 seconds")
            return
        }
        XCTAssertEqual(model.items, [album])
        XCTAssertNil(model.nextStartIndex)
        let persisted = await cache.read("home")
        XCTAssertEqual(persisted?.page.items, [album])
    }

    func testBoundsRejectOversizedPagesAndEvictOldest() async {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        var limits = FoundationCatalogPageCache.Limits()
        limits.pages = 2
        limits.itemsPerPage = 1
        let cache = FoundationCatalogPageCache(scope: "fixture", root: directory, limits: limits)
        await cache.write(
            FoundationPage(items: [album, album], nextStartIndex: nil), key: "oversized")
        let oversized = await cache.read("oversized")
        XCTAssertNil(oversized)
        for (index, key) in ["one", "two", "three"].enumerated() {
            await cache.write(FoundationPage(items: [album], nextStartIndex: nil), key: key)
            let file = directory.appendingPathComponent(cache.scope)
                .appendingPathComponent(FoundationArtworkCache.digest(key) + ".page")
            try? FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(Double(index - 3))],
                ofItemAtPath: file.path)
        }
        let first = await cache.read("one")
        let last = await cache.read("three")
        XCTAssertNil(first)
        XCTAssertEqual(last?.page.items, [album])
        limits.entryBytes = 10
        let tiny = FoundationCatalogPageCache(scope: "tiny", root: directory, limits: limits)
        await tiny.write(FoundationPage(items: [album], nextStartIndex: nil), key: "tiny")
        let rejected = await tiny.read("tiny")
        XCTAssertNil(rejected)
    }

    func testExpiredAndCorruptMetadataAreOptionalMisses() async {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let saved = Date()
        let original = FoundationCatalogPageCache(scope: "fixture", root: directory, now: { saved })
        await original.write(FoundationPage(items: [album], nextStartIndex: nil), key: "expired")
        let later = FoundationCatalogPageCache(
            scope: "fixture", root: directory, now: { saved.addingTimeInterval(8 * 24 * 60 * 60) })
        let expired = await later.read("expired")
        XCTAssertNil(expired)
        let file = directory.appendingPathComponent(original.scope)
            .appendingPathComponent(FoundationArtworkCache.digest("corrupt") + ".page")
        try? Data("invalid metadata".utf8).write(to: file)
        let corrupt = await original.read("corrupt")
        XCTAssertNil(corrupt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAccountCleanupCannotRemoveNewSameScopeOwner() async {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = FoundationCatalogPageCache(scope: "fixture", root: directory)
        let new = FoundationCatalogPageCache(scope: "fixture", root: directory)
        await new.write(FoundationPage(items: [album], nextStartIndex: nil), key: "home")
        let retired = await old.invalidate(removeDisk: true)
        let cleared = await FoundationCatalogPageCache.clearStoredPages(root: directory)
        XCTAssertTrue(retired)
        XCTAssertTrue(cleared)
        let preserved = await new.read("home")
        XCTAssertEqual(preserved?.page.items, [album])
        let removed = await new.invalidate(removeDisk: true)
        XCTAssertTrue(removed)
        let dead = await new.read("home")
        XCTAssertNil(dead)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(new.scope).path))
    }
}

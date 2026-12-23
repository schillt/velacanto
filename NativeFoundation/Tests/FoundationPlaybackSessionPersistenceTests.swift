import Foundation
import XCTest

@testable import VelacantoFoundation

@MainActor
final class FoundationPlaybackSessionPersistenceTests: XCTestCase {
    private typealias Persistence = FoundationPlaybackSessionPersistence

    func testBackgroundQueueCoalescesLatestSnapshotAndPositionWithoutBlockingMainActor()
        async throws
    {
        try await withPersistence(holds: 1) { store, owner, probe, _ in
            let first = self.snapshot(count: 2)
            owner.submitSnapshot(first, position: 1)
            try await self.entered(probe, at: 0)
            // Reaching this actor while the real writer is held proves admission did not
            // perform or await disk work. Position updates fold into the latest full value.
            for count in 3...12 { owner.submitSnapshot(self.snapshot(count: count), position: 2) }
            let latest = try XCTUnwrap(owner.latestRestoration)
            let selected = try XCTUnwrap(latest.snapshot.selectedEntryID)
            for position in 3...20 {
                owner.submitCheckpoint(occurrence: selected, position: Double(position))
            }
            XCTAssertEqual(probe.snapshot().requests.count, 1)
            XCTAssertTrue(probe.snapshot().offMain.allSatisfy { $0 })
            probe.releaseAll()
            let result1 = try await self.flushed(owner)
            XCTAssertEqual(result1, .saved)
            let record = try XCTUnwrap(store.loadRecord())
            XCTAssertEqual(record.snapshot.entries.map(\.id), latest.snapshot.entries.map(\.id))
            XCTAssertEqual(record.snapshot.selectedEntryID, selected)
            XCTAssertEqual(record.snapshot.entries.count, 12)
            XCTAssertEqual(record.position, 20)
            XCTAssertEqual(
                probe.snapshot().requests.count, 2, "Only in-flight and newest queue may write")
            XCTAssertTrue(probe.snapshot().offMain.allSatisfy { $0 })
        }
    }

    func testOldCheckpointCannotOverwriteNewQueueRevision() async throws {
        let original = snapshot(count: 2)
        let seed: (FoundationPlaybackSessionStore) -> FoundationPlaybackSessionStore.Record? = {
            $0.saveRecord(original, position: 3)
        }
        try await withPersistence(holds: 1, seed: seed) {
            store, owner, probe, _ in
            owner.submitCheckpoint(occurrence: try XCTUnwrap(original.selectedEntryID), position: 8)
            try await self.entered(probe, at: 0)
            let replacement = self.snapshot(count: 3)
            owner.submitSnapshot(replacement, position: 1)
            owner.submitCheckpoint(
                occurrence: try XCTUnwrap(replacement.selectedEntryID), position: 4)
            probe.releaseAll()
            let result2 = try await self.flushed(owner)
            XCTAssertEqual(result2, .saved)
            let restored = try XCTUnwrap(store.loadRecord())
            XCTAssertEqual(restored.snapshot.entries.map(\.id), replacement.entries.map(\.id))
            XCTAssertEqual(restored.position, 4)
            let requests = probe.snapshot().requests
            XCTAssertEqual(requests.count, 2)
            XCTAssertNotEqual(requests[0].revision, requests[1].revision)
            if case .queue = requests[1].payload {
            } else {
                XCTFail("Newest queue must commit last")
            }
        }
    }

    func testFailedQueueSuppressesDependentCheckpointsUntilNextMutation() async throws {
        let original = snapshot(count: 2)
        let seed: (FoundationPlaybackSessionStore) -> FoundationPlaybackSessionStore.Record? = {
            $0.saveRecord(original, position: 3)
        }
        try await withPersistence(holds: 1, seed: seed) {
            store, owner, probe, failures in
            let before = try Data(contentsOf: store.file)
            probe.failQueueWrites(true)
            let replacement = self.snapshot(count: 3)
            owner.submitSnapshot(replacement, position: 1)
            try await self.entered(probe, at: 0)
            owner.submitCheckpoint(
                occurrence: try XCTUnwrap(replacement.selectedEntryID), position: 4)
            probe.releaseAll()
            let result3 = try await self.flushed(owner)
            XCTAssertEqual(result3, .failed(.queue))
            XCTAssertEqual(try Data(contentsOf: store.file), before)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.checkpointFile.path))
            XCTAssertEqual(probe.snapshot().requests.count, 1)
            XCTAssertTrue(owner.queueSaveFailed)
            let fencedSequence = owner.admittedSequence
            XCTAssertNil(
                owner.submitCheckpoint(
                    occurrence: try XCTUnwrap(replacement.selectedEntryID), position: 5))
            XCTAssertEqual(
                owner.latestRestoration?.position, 5,
                "A failed disk save fences I/O without discarding the live occurrence's time")
            XCTAssertEqual(owner.admittedSequence, fencedSequence)
            XCTAssertEqual(probe.snapshot().requests.count, 1)
            XCTAssertEqual(try Data(contentsOf: store.file), before)
            XCTAssertEqual(failures.values, [.queue])
            probe.failQueueWrites(false)
            owner.submitSnapshot(replacement, position: 6)
            let result4 = try await self.flushed(owner)
            XCTAssertEqual(result4, .saved)
            XCTAssertEqual(try store.loadRecord()?.position, 6)
        }
    }

    func testRetirementClosesAdmissionAndJoinsIOBeforeRemovalAndLeaseRelease() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        let locks = root.appendingPathComponent("locks", isDirectory: true)
        // Scoped removal admits production's opaque 64-character account digest.
        // The human-readable fixture label is not a removable account namespace.
        let scope = FoundationMusicLibraryStore.digest("synthetic-playback-retirement-account")
        let store = FoundationPlaybackSessionStore(
            scope: scope, root: root.appendingPathComponent("sessions", isDirectory: true))
        let probe = FoundationPlaybackSessionWriteProbe(root: store.root, holds: 1)
        var lease: FoundationAccountLifetimeLease? = try .acquire(root: locks)
        let owner = Persistence(
            store: store, accountLease: lease,
            write: { @Sendable request in probe.write(request) })
        lease = nil
        owner.submitSnapshot(snapshot(count: 2), position: 3)
        do {
            try await entered(probe, at: 0)
            let retirement = owner.retireAndDrain()
            retirement.cancel()
            XCTAssertFalse(owner.acceptsWrites)
            XCTAssertNil(owner.submitSnapshot(snapshot(count: 1), position: 0))
            XCTAssertThrowsError(try FoundationAccountLifetimeLease.acquire(root: locks))
            let returned = XCTestExpectation(description: "physical writer drained")
            let observation = Task {
                _ = await retirement.value
                returned.fulfill()
            }
            let result5 = await XCTWaiter.fulfillment(of: [returned], timeout: 0.1)
            XCTAssertEqual(result5, .timedOut)
            probe.releaseAll()
            let result6 = try await outcome(retirement)
            XCTAssertEqual(result6, .saved)
            await observation.value
            let nextLease = try FoundationAccountLifetimeLease.acquire(root: locks)
            let result7 = await FoundationPlaybackSessionStore.clearScope(
                store.scope, root: store.root)
            XCTAssertTrue(result7)
            XCTAssertNil(owner.submitSnapshot(snapshot(count: 2), position: 1))
            let result8 = await owner.flush()
            XCTAssertEqual(result8, .saved)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.directory.path))
            withExtendedLifetime(nextLease) {}
            try FileManager.default.removeItem(at: root)
        } catch {
            probe.releaseAll()
            _ = await owner.retireAndDrain().value
            throw error  // Keep failed fixture evidence.
        }
    }

    func testFlushSettlesCapturedSequenceWithoutWaitingForLaterHeldWrite() async throws {
        try await withPersistence(holds: 2) { store, owner, probe, _ in
            owner.submitSnapshot(self.snapshot(count: 2), position: 1)
            try await self.entered(probe, at: 0)
            let captured = XCTestExpectation(description: "flush captures current sequence")
            let first = Task {
                captured.fulfill()
                return await owner.flush()
            }
            guard await XCTWaiter.fulfillment(of: [captured], timeout: 5) == .completed else {
                throw WaitFailure.timedOut
            }
            owner.submitSnapshot(self.snapshot(count: 3), position: 2)
            probe.release(0)
            try await self.entered(probe, at: 1)
            let result9 = try await self.outcome(first)
            XCTAssertEqual(result9, .saved)
            XCTAssertLessThan(owner.settledSequence, owner.admittedSequence)
            probe.failQueueWrites(true)
            probe.release(1)
            let result10 = try await self.flushed(owner)
            XCTAssertEqual(result10, .failed(.queue))
            XCTAssertEqual(try store.loadRecord()?.snapshot.entries.count, 2)
        }
    }

    func testCapturedPendingQueueJoinsItsCoalescedReplacementAndReportsActualFailure() async throws
    {
        try await withPersistence(holds: 2) { _, owner, probe, failures in
            owner.submitSnapshot(self.snapshot(count: 1), position: 1)
            try await self.entered(probe, at: 0)
            owner.submitSnapshot(self.snapshot(count: 2), position: 2)
            let captured = XCTestExpectation(description: "pending queue boundary captured")
            let flush = Task {
                captured.fulfill()
                return await owner.flush()
            }
            guard await XCTWaiter.fulfillment(of: [captured], timeout: 5) == .completed else {
                throw WaitFailure.timedOut
            }
            // This replaces the pending value covering the captured boundary, so
            // the flush must join its real completion even with a newer sequence.
            owner.submitSnapshot(self.snapshot(count: 3), position: 3)
            probe.release(0)
            try await self.entered(probe, at: 1)
            probe.failQueueWrites(true)
            probe.release(1)
            let result = try await self.outcome(flush)
            XCTAssertEqual(result, .failed(.queue))
            XCTAssertEqual(failures.values, [.queue])
            XCTAssertEqual(probe.snapshot().requests.count, 2)
        }
    }

    func testCapturedFlushIgnoresLaterRejectionWithoutErasingItsRetirementFailure() async throws {
        try await withPersistence(holds: 1) { _, owner, probe, failures in
            owner.submitSnapshot(self.snapshot(count: 1), position: 1)
            try await self.entered(probe, at: 0)
            let captured = XCTestExpectation(description: "old flush boundary captured")
            let first = Task {
                captured.fulfill()
                return await owner.flush()
            }
            guard await XCTWaiter.fulfillment(of: [captured], timeout: 5) == .completed else {
                throw WaitFailure.timedOut
            }
            let entry = FoundationQueueEntry(
                item: .init(
                    id: "synthetic", title: "Synthetic oversized queue", subtitle: "", kind: .track,
                    duration: 60))
            let oversized = FoundationPlaybackSnapshot(
                entries: Array(
                    repeating: entry, count: FoundationPlaybackSessionStore.maximumEntries + 1),
                selectedEntryID: entry.id, shuffleEnabled: false, repeatMode: .off)
            owner.submitSnapshot(oversized, position: 0)
            XCTAssertTrue(owner.queueSaveFailed)
            probe.releaseAll()
            let oldResult = try await self.outcome(first)
            XCTAssertEqual(oldResult, .saved)
            let retiredResult = try await self.outcome(owner.retireAndDrain())
            XCTAssertEqual(retiredResult, .failed(.queue))
            XCTAssertTrue(owner.needsTerminationFlush)
            XCTAssertEqual(failures.values, [.queue])
        }
    }

    func testCapturedPendingQueueReportsLaterRejectionThatDiscardsItsCoalescedValue() async throws {
        try await withPersistence(holds: 1) { _, owner, probe, _ in
            owner.submitSnapshot(self.snapshot(count: 1), position: 1)
            try await self.entered(probe, at: 0)
            owner.submitSnapshot(self.snapshot(count: 2), position: 2)
            let captured = XCTestExpectation(description: "discarded pending boundary captured")
            let flush = Task {
                captured.fulfill()
                return await owner.flush()
            }
            guard await XCTWaiter.fulfillment(of: [captured], timeout: 5) == .completed else {
                throw WaitFailure.timedOut
            }
            owner.submitSnapshot(self.snapshot(count: 3), position: 3)
            let entry = FoundationQueueEntry(
                item: .init(
                    id: "synthetic", title: "Too many synthetic entries", subtitle: "",
                    kind: .track, duration: 60))
            let oversized = FoundationPlaybackSnapshot(
                entries: Array(
                    repeating: entry, count: FoundationPlaybackSessionStore.maximumEntries + 1),
                selectedEntryID: entry.id, shuffleEnabled: false, repeatMode: .off)
            owner.submitSnapshot(oversized, position: 0)
            probe.releaseAll()
            let result = try await self.outcome(flush)
            XCTAssertEqual(result, .failed(.queue))
            XCTAssertEqual(probe.snapshot().requests.count, 1)
            let retired = try await self.outcome(owner.retireAndDrain())
            XCTAssertEqual(retired, .failed(.queue))
        }
    }

    func testOversizeBackgroundRecordPreservesPreviouslyDurableQueue() async throws {
        let original = snapshot(count: 1)
        let seed: (FoundationPlaybackSessionStore) -> FoundationPlaybackSessionStore.Record? = {
            $0.saveRecord(original, position: 2)
        }
        try await withPersistence(seed: seed) {
            store, owner, _, failures in
            let before = try Data(contentsOf: store.file)
            let tooLarge = self.snapshot(
                count: 1,
                title: String(repeating: "T", count: FoundationPlaybackSessionStore.maximumBytes))
            owner.submitSnapshot(tooLarge, position: 3)
            let result11 = try await self.flushed(owner)
            XCTAssertEqual(result11, .failed(.queue))
            XCTAssertEqual(try Data(contentsOf: store.file), before)
            XCTAssertEqual(
                try store.loadRecord()?.snapshot.entries.map(\.id), original.entries.map(\.id))
            XCTAssertEqual(failures.values, [.queue])
        }
    }

    func testLegacyRecordRequiresFullWriteBeforeCheckpointAndKeepsLegacyCodecReadable() async throws
    {
        let original = snapshot(count: 2)
        let seed:
            (FoundationPlaybackSessionStore) throws -> FoundationPlaybackSessionStore.Record? = {
                store in
                try FileManager.default.createDirectory(
                    at: store.directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(original).write(to: store.file, options: .atomic)
                return try store.loadRecord()
            }
        try await withPersistence(seed: seed) { store, owner, _, _ in
            XCTAssertTrue(owner.needsSnapshot(for: original.selectedEntryID))
            XCTAssertNil(
                owner.submitCheckpoint(
                    occurrence: try XCTUnwrap(original.selectedEntryID), position: 3))
            owner.submitSnapshot(original, position: 4)
            let result12 = try await self.flushed(owner)
            XCTAssertEqual(result12, .saved)
            let bytes = try Data(contentsOf: store.file)
            let legacy = try JSONDecoder().decode(FoundationPlaybackSnapshot.self, from: bytes)
            XCTAssertEqual(legacy.entries.map(\.id), original.entries.map(\.id))
            XCTAssertEqual(try store.loadRecord()?.position, 4)
            let attributes = try FileManager.default.attributesOfItem(atPath: store.file.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            let rootAttributes = try FileManager.default.attributesOfItem(atPath: store.root.path)
            XCTAssertEqual((rootAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
            XCTAssertEqual(
                try store.file.resourceValues(forKeys: [.isExcludedFromBackupKey])
                    .isExcludedFromBackup, true)
        }
    }

    private func snapshot(count: Int, title: String = "Synthetic session")
        -> FoundationPlaybackSnapshot
    {
        let item = FoundationItem(
            id: "synthetic", title: title, subtitle: "", kind: .track, duration: 60)
        let entries = (0..<count).map { _ in FoundationQueueEntry(item: item) }
        return .init(
            entries: entries, selectedEntryID: entries[0].id, shuffleEnabled: true, repeatMode: .all
        )
    }

    @MainActor
    private final class Failures { var values: [Persistence.Failure] = [] }
    private enum WaitFailure: Error { case timedOut }

    private func entered(_ probe: FoundationPlaybackSessionWriteProbe, at index: Int) async throws {
        guard await XCTWaiter.fulfillment(of: [probe.entered[index]], timeout: 5) == .completed
        else {
            probe.releaseAll()
            XCTFail("Background session writer did not enter its bounded hold")
            throw WaitFailure.timedOut
        }
    }

    private func flushed(_ owner: Persistence) async throws -> Persistence.FlushOutcome {
        try await outcome(Task { await owner.flush() })
    }

    private func outcome(_ task: Task<Persistence.FlushOutcome, Never>) async throws
        -> Persistence.FlushOutcome
    {
        var value: Persistence.FlushOutcome?
        let done = XCTestExpectation(description: "session write barrier completed")
        let observer = Task {
            value = await task.value
            done.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [done], timeout: 5) == .completed else {
            observer.cancel()
            XCTFail("Session write barrier did not complete within five seconds")
            throw WaitFailure.timedOut
        }
        await observer.value
        return try XCTUnwrap(value)
    }

    private func withPersistence(
        holds: Int = 0,
        seed: (FoundationPlaybackSessionStore) throws -> FoundationPlaybackSessionStore.Record? = {
            _ in nil
        },
        _ body: (
            FoundationPlaybackSessionStore, Persistence, FoundationPlaybackSessionWriteProbe,
            Failures
        ) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        let store = FoundationPlaybackSessionStore(scope: "synthetic", root: root)
        let initial = try seed(store)
        let probe = FoundationPlaybackSessionWriteProbe(root: root, holds: holds)
        let failures = Failures()
        let owner = Persistence(
            store: store, initial: initial, write: { @Sendable request in probe.write(request) },
            onFailure: { _, failure in
                failures.values.append(failure)
            })
        do {
            try await body(store, owner, probe, failures)
            probe.releaseAll()
            _ = try await outcome(owner.retireAndDrain())
            XCTAssertFalse(probe.snapshot().timedOut)
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        } catch {
            probe.releaseAll()
            _ = await owner.retireAndDrain().value
            throw error  // Keep failed fixture evidence.
        }
    }
}

/// Test-only fixed holds around the production writer; every hold has a five-second failure bound.
final class FoundationPlaybackSessionWriteProbe: @unchecked Sendable {
    let entered: [XCTestExpectation]
    private let root: URL
    private let gates: [DispatchSemaphore]
    private let lock = NSLock()
    private var requests: [FoundationPlaybackSessionPersistence.Request] = []
    private var offMain: [Bool] = []
    private var timedOut = false
    private var failsQueue = false

    init(root: URL, holds: Int = 0) {
        self.root = root
        gates = (0..<holds).map { _ in DispatchSemaphore(value: 0) }
        entered = (0..<holds).map { XCTestExpectation(description: "session write hold \($0)") }
    }

    func failQueueWrites(_ value: Bool) { lock.withLock { failsQueue = value } }
    func release(_ index: Int) { gates[index].signal() }
    func releaseAll() { for gate in gates { gate.signal() } }
    func snapshot() -> (
        requests: [FoundationPlaybackSessionPersistence.Request], offMain: [Bool], timedOut: Bool
    ) {
        lock.withLock { (requests, offMain, timedOut) }
    }

    func write(_ request: FoundationPlaybackSessionPersistence.Request) -> Bool {
        let index = lock.withLock {
            let index = requests.count
            requests.append(request)
            offMain.append(!Thread.isMainThread)
            return index
        }
        if index < gates.count {
            entered[index].fulfill()
            guard gates[index].wait(timeout: .now() + 5) == .success else {
                lock.withLock { timedOut = true }
                return false
            }
        }
        switch request.payload {
        case .queue(let record):
            if lock.withLock({ failsQueue }) { return false }
            return FoundationPlaybackSessionStore(scope: record.scope, root: root).commit(record)
        case .position(let binding, let occurrence, let position):
            return FoundationPlaybackSessionStore(scope: binding.scope, root: root).saveCheckpoint(
                binding, occurrence: occurrence, position: position)
        }
    }
}

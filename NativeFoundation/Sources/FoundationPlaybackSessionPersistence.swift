import Foundation

/// Persistent personal metadata belongs in protected, backup-excluded account files.
struct FoundationPlaybackSessionStore: Sendable {
    // Read/write limits reject excess data without truncating or deleting the last
    // durable queue. The in-memory queue remains available if saving is rejected.
    static let maximumBytes = 16 * 1_024 * 1_024
    static let maximumEntries = 100_000
    static let maximumCheckpointBytes = 1_024

    struct Record: Codable, Sendable {
        let version: Int
        let scope: String
        let revision: UUID
        let snapshot: FoundationPlaybackSnapshot
        var position: Double?
        var wasLegacy = false
        var checkpointFailed = false

        init(
            version: Int, scope: String, revision: UUID, snapshot: FoundationPlaybackSnapshot,
            position: Double?, wasLegacy: Bool = false
        ) {
            self.version = version
            self.scope = scope
            self.revision = revision
            self.snapshot = snapshot
            self.position = position
            self.wasLegacy = wasLegacy
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: RecordKeys.self)
            version = try values.decode(Int.self, forKey: .localSessionVersion)
            scope = try values.decode(String.self, forKey: .localSessionScope)
            revision = try values.decode(UUID.self, forKey: .localSessionRevision)
            position = try values.decodeIfPresent(Double.self, forKey: .localSessionPosition)
            snapshot = try FoundationPlaybackSnapshot(from: decoder)
        }

        func encode(to encoder: any Encoder) throws {
            // Keep the original queue at top level so an older installed review app
            // can decode it. Handoff's snapshot encoder itself remains unchanged.
            try snapshot.encode(to: encoder)
            var values = encoder.container(keyedBy: RecordKeys.self)
            try values.encode(version, forKey: .localSessionVersion)
            try values.encode(scope, forKey: .localSessionScope)
            try values.encode(revision, forKey: .localSessionRevision)
            try values.encodeIfPresent(position, forKey: .localSessionPosition)
        }

        var isValid: Bool {
            version == 2
                && snapshot.entries.count <= FoundationPlaybackSessionStore.maximumEntries
                && snapshot.isValid
                && (position.map(FoundationPlayer.validSavedPosition) ?? true)
                && (position == nil || snapshot.selectedEntryID != nil)
        }
    }

    private enum RecordKeys: String, CodingKey, CaseIterable {
        case localSessionVersion, localSessionScope, localSessionRevision, localSessionPosition
    }

    private struct DecodedRecord: Decodable {
        let record: Record?
        let legacy: FoundationPlaybackSnapshot?

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: RecordKeys.self)
            if RecordKeys.allCases.contains(where: { values.contains($0) }) {
                // Any local field requires a complete supported local record. A
                // removed/null/unknown marker must not bypass scope validation.
                record = try Record(from: decoder)
                legacy = nil
            } else {
                record = nil
                legacy = try FoundationPlaybackSnapshot(from: decoder)
            }
        }
    }

    private struct Checkpoint: Codable {
        let version: Int
        let scope: String
        let revision: UUID
        let occurrence: UUID
        let position: Double
    }

    enum StorageError: LocalizedError {
        case cleanupFailed, invalidSnapshot
        var errorDescription: String? {
            switch self {
            case .cleanupFailed: "Saved playback sessions could not be removed from this device."
            case .invalidSnapshot: "Saved playback session could not be read on this device."
            }
        }
    }
    let scope: String
    var root: URL = Self.defaultRoot
    static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Velacanto/PlaybackSessions", isDirectory: true)
    }
    var directory: URL { root.appendingPathComponent(scope, isDirectory: true) }
    var file: URL { directory.appendingPathComponent("session-v1.json") }
    var checkpointFile: URL { directory.appendingPathComponent("position-v1.json") }

    func load() throws -> FoundationPlaybackSnapshot? {
        try loadRecord()?.snapshot
    }

    func loadRecord() throws -> Record? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let data = try readBounded(file, maximum: Self.maximumBytes)
        let decoded = try JSONDecoder().decode(DecodedRecord.self, from: data)
        if let snapshot = decoded.legacy {
            guard snapshot.entries.count <= Self.maximumEntries, snapshot.isValid else {
                throw StorageError.invalidSnapshot
            }
            return Record(
                version: 2, scope: scope, revision: UUID(), snapshot: snapshot,
                position: nil, wasLegacy: true)
        }
        guard var record = decoded.record, record.scope == scope, record.isValid else {
            throw StorageError.invalidSnapshot
        }
        if FileManager.default.fileExists(atPath: checkpointFile.path) {
            do {
                let checkpoint = try JSONDecoder().decode(
                    Checkpoint.self,
                    from: readBounded(checkpointFile, maximum: Self.maximumCheckpointBytes))
                guard checkpoint.version == 1,
                    FoundationPlayer.validSavedPosition(checkpoint.position)
                else { throw StorageError.invalidSnapshot }
                // Interrupted queue replacement may leave an older sidecar. It is
                // harmless stale data, never authority for the newly committed queue.
                if checkpoint.scope == scope, checkpoint.revision == record.revision,
                    checkpoint.occurrence == record.snapshot.selectedEntryID
                {
                    record.position = checkpoint.position
                }
            } catch { record.checkpointFailed = true }
        }
        return record
    }

    func save(_ snapshot: FoundationPlaybackSnapshot) -> Bool {
        saveRecord(snapshot, position: nil) != nil
    }

    func saveRecord(
        _ snapshot: FoundationPlaybackSnapshot, position: Double?, revision: UUID = UUID()
    ) -> Record? {
        let record = Record(
            version: 2, scope: scope, revision: revision, snapshot: snapshot, position: position)
        return commit(record) ? record : nil
    }

    func commit(_ record: Record) -> Bool {
        guard record.scope == scope, record.isValid else { return false }
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            try Self.protect(root)
            try Self.protect(directory)
            let data = try JSONEncoder().encode(record)
            guard data.count <= Self.maximumBytes else { return false }
            try write(data, to: file)
            return true
        } catch { return false }
    }

    struct CheckpointBinding: Sendable {
        let scope: String
        let revision: UUID
        let occurrence: UUID?

        init(_ record: Record) {
            scope = record.scope
            revision = record.revision
            occurrence = record.snapshot.selectedEntryID
        }
    }

    /// Periodic position writes are compact; the full ordered queue is encoded only
    /// at its existing mutation boundaries. This method never recreates a retired directory.
    func saveCheckpoint(_ record: Record, occurrence: UUID, position: Double) -> Bool {
        guard record.scope == scope, record.version == 2, !record.wasLegacy else { return false }
        return saveCheckpoint(.init(record), occurrence: occurrence, position: position)
    }

    func saveCheckpoint(_ binding: CheckpointBinding, occurrence: UUID, position: Double) -> Bool {
        guard binding.scope == scope, occurrence == binding.occurrence,
            FoundationPlayer.validSavedPosition(position),
            FileManager.default.fileExists(atPath: file.path)
        else { return false }
        do {
            let value = Checkpoint(
                version: 1, scope: scope, revision: binding.revision,
                occurrence: occurrence, position: position)
            let data = try JSONEncoder().encode(value)
            guard data.count <= Self.maximumCheckpointBytes else { return false }
            try write(data, to: checkpointFile)
            return true
        } catch { return false }
    }

    private func readBounded(_ url: URL, maximum: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximum + 1) ?? Data()
        guard !data.isEmpty, data.count <= maximum else { throw StorageError.invalidSnapshot }
        return data
    }

    private func write(_ data: Data, to url: URL) throws {
        #if os(iOS)
            try data.write(
                to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
            try data.write(to: url, options: .atomic)
        #endif
        try Self.protect(url)
    }

    private static func protect(_ url: URL) throws {
        var protectedURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try protectedURL.setResourceValues(values)
        try FileManager.default.setAttributes(
            [
                .posixPermissions: url.hasDirectoryPath ? 0o700 : 0o600
            ], ofItemAtPath: url.path)
        #if os(iOS)
            try FileManager.default.setAttributes(
                [
                    .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
                ], ofItemAtPath: url.path)
        #endif
    }

    static func clearScope(_ scope: String, root: URL = defaultRoot) async -> Bool {
        await FoundationScopedAccountRemoval.removeAsync(root: root, scope: scope)
    }

    static func clear(retaining scope: String? = nil, root: URL = defaultRoot) -> Bool {
        let manager = FileManager.default
        guard manager.fileExists(atPath: root.path) else { return true }
        do {
            let directories = try manager.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil)
            for directory in directories where directory.lastPathComponent != scope {
                try manager.removeItem(at: directory)
            }
            return try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .allSatisfy { $0.lastPathComponent == scope }
        } catch { return false }
    }
}

/// One account owns admission and immutable values; only the detached job touches disk.
@MainActor
final class FoundationPlaybackSessionPersistence {
    enum Failure: Sendable, Equatable { case queue, position }
    enum FlushOutcome: Sendable, Equatable {
        case saved
        case failed(Failure)
    }
    struct Restoration: Sendable {
        let snapshot: FoundationPlaybackSnapshot
        let position: Double?
    }
    struct Request: Sendable {
        enum Payload: Sendable {
            case queue(FoundationPlaybackSessionStore.Record)
            case position(FoundationPlaybackSessionStore.CheckpointBinding, UUID, Double)
        }
        var sequence: UInt64
        var firstSequence: UInt64
        var payload: Payload
        var revision: UUID {
            switch payload {
            case .queue(let record): record.revision
            case .position(let binding, _, _): binding.revision
            }
        }
        var failure: Failure {
            switch payload {
            case .queue: .queue
            case .position: .position
            }
        }
    }
    typealias Write = @Sendable (Request) -> Bool

    let id = UUID()
    let scope: String
    private(set) var acceptsWrites = true
    private(set) var queueSaveFailed = false
    private(set) var admittedSequence: UInt64 = 0
    private(set) var settledSequence: UInt64 = 0
    private let store: FoundationPlaybackSessionStore
    private let write: Write
    private let onFailure: @MainActor (UUID, Failure) -> Void
    private var accountLease: FoundationAccountLifetimeLease?
    private var latest: FoundationPlaybackSessionStore.Record?
    private var currentRevision: UUID
    private var durable: FoundationPlaybackSessionStore.CheckpointBinding?
    private var pendingQueue: Request?
    private var pendingPosition: Request?
    private var inFlight: Request?
    private var completion: Task<FlushOutcome, Never>?
    private var retirement: Task<FlushOutcome, Never>?
    private var rejectedThrough: UInt64 = 0
    private var lastFailure: (sequence: UInt64, firstSequence: UInt64, kind: Failure)?

    init(
        store: FoundationPlaybackSessionStore,
        initial: FoundationPlaybackSessionStore.Record? = nil,
        accountLease: FoundationAccountLifetimeLease? = nil,
        write: Write? = nil, onFailure: @escaping @MainActor (UUID, Failure) -> Void = { _, _ in }
    ) {
        self.store = store
        scope = store.scope
        self.accountLease = accountLease
        self.onFailure = onFailure
        let initial = initial.flatMap { $0.scope == store.scope ? $0 : nil }
        latest = initial
        currentRevision = initial?.revision ?? UUID()
        if let initial, !initial.wasLegacy { durable = .init(initial) }
        self.write =
            write ?? { request in
                switch request.payload {
                case .queue(let record): return store.commit(record)
                case .position(let binding, let occurrence, let position):
                    return store.saveCheckpoint(binding, occurrence: occurrence, position: position)
                }
            }
    }

    /// Pending values can restore a same-account runtime; they are not durable-file authority.
    var latestRestoration: Restoration? {
        latest.map { Restoration(snapshot: $0.snapshot, position: $0.position) }
    }

    var needsTerminationFlush: Bool {
        inFlight != nil || pendingQueue != nil || pendingPosition != nil
            || admittedSequence > settledSequence || lastFailure != nil
    }

    func needsSnapshot(for occurrence: UUID?) -> Bool {
        latest == nil || latest?.wasLegacy == true || latest?.snapshot.selectedEntryID != occurrence
    }

    @discardableResult
    func submitSnapshot(_ snapshot: FoundationPlaybackSnapshot, position: Double?) -> UInt64? {
        guard acceptsWrites else { return nil }
        admittedSequence += 1
        currentRevision = UUID()
        let firstSequence = min(
            pendingQueue?.firstSequence ?? admittedSequence,
            pendingPosition?.firstSequence ?? admittedSequence)
        pendingPosition = nil
        queueSaveFailed = false
        guard snapshot.entries.count <= FoundationPlaybackSessionStore.maximumEntries else {
            // Do not retain an oversized pending queue or permit its position to target an older file.
            latest = nil
            pendingQueue = nil
            queueSaveFailed = true
            rejectedThrough = admittedSequence
            lastFailure = (admittedSequence, firstSequence, .queue)
            if inFlight == nil { settledSequence = admittedSequence }
            onFailure(id, .queue)
            return admittedSequence
        }
        let record = FoundationPlaybackSessionStore.Record(
            version: 2, scope: scope, revision: currentRevision, snapshot: snapshot,
            position: position)
        latest = record
        pendingQueue = Request(
            sequence: admittedSequence, firstSequence: firstSequence, payload: .queue(record))
        pump()
        return admittedSequence
    }

    @discardableResult
    func submitCheckpoint(occurrence: UUID, position: Double) -> UInt64? {
        guard acceptsWrites, var record = latest,
            !record.wasLegacy, record.snapshot.selectedEntryID == occurrence,
            FoundationPlayer.validSavedPosition(position)
        else { return nil }
        // Remember the current occurrence even when its full disk save failed.
        // This is memory only: no admission, I/O or recovery claim while fenced.
        record.position = position
        latest = record
        guard !queueSaveFailed else { return nil }
        admittedSequence += 1
        if pendingQueue?.revision == record.revision {
            pendingQueue = Request(
                sequence: admittedSequence,
                firstSequence: pendingQueue?.firstSequence ?? admittedSequence,
                payload: .queue(record))
        } else {
            pendingPosition = Request(
                sequence: admittedSequence,
                firstSequence: pendingPosition?.firstSequence ?? admittedSequence,
                payload: .position(.init(record), occurrence, position))
        }
        pump()
        return admittedSequence
    }

    func flush() async -> FlushOutcome { await flush(through: admittedSequence) }

    /// Admission closes before returning. Caller cancellation cannot cancel or fake the I/O join.
    func retireAndDrain() -> Task<FlushOutcome, Never> {
        if let retirement { return retirement }
        acceptsWrites = false
        let target = admittedSequence
        let retirement = Task {
            let result = await self.flush(through: target)
            self.accountLease = nil
            return result
        }
        self.retirement = retirement
        return retirement
    }

    private func flush(through target: UInt64) async -> FlushOutcome {
        // A caller joins only the work covering its captured admission boundary.
        // Later rejected admissions must neither poison this outcome nor be erased
        // by an older successful completion. Coalesced work may cover this boundary.
        var failure = lastFailure.flatMap { $0.firstSequence <= target ? $0 : nil }
        while settledSequence < target || inFlight.map({ $0.sequence <= target }) == true {
            pump()
            guard let completion, let request = inFlight else { break }
            let outcome = await completion.value
            if request.sequence >= (failure?.sequence ?? 0) {
                switch outcome {
                case .saved: failure = nil
                case .failed(let kind): failure = (request.sequence, request.firstSequence, kind)
                }
            }
        }
        if let current = lastFailure, current.firstSequence <= target,
            current.sequence >= (failure?.sequence ?? 0)
        {
            failure = current
        }
        return failure.map { .failed($0.kind) } ?? .saved
    }

    private func pump() {
        guard inFlight == nil else { return }
        let request: Request
        if let queue = pendingQueue {
            pendingQueue = nil
            request = queue
        } else if let position = pendingPosition {
            pendingPosition = nil
            guard let durable, durable.revision == position.revision,
                !queueSaveFailed
            else {
                settledSequence = max(settledSequence, position.sequence)
                lastFailure = (position.sequence, position.firstSequence, .queue)
                return
            }
            request = position
        } else {
            settledSequence = max(settledSequence, rejectedThrough)
            return
        }
        inFlight = request
        let write = write
        let job = Task.detached(priority: .utility) { write(request) }
        completion = Task {
            let succeeded = await job.value
            self.finished(request, succeeded: succeeded)
            return succeeded ? .saved : .failed(request.failure)
        }
    }

    private func finished(_ request: Request, succeeded: Bool) {
        if succeeded {
            if case .queue(let record) = request.payload {
                durable = .init(record)
                if currentRevision == record.revision { queueSaveFailed = false }
            }
            if (lastFailure?.sequence ?? .max) <= request.sequence { lastFailure = nil }
        } else {
            if (lastFailure?.sequence ?? 0) <= request.sequence {
                lastFailure = (request.sequence, request.firstSequence, request.failure)
            }
            if case .queue = request.payload, currentRevision == request.revision {
                queueSaveFailed = true
                if pendingPosition?.revision == request.revision {
                    settledSequence = max(settledSequence, pendingPosition?.sequence ?? 0)
                    pendingPosition = nil
                }
            }
            if acceptsWrites, currentRevision == request.revision { onFailure(id, request.failure) }
        }
        settledSequence = max(settledSequence, request.sequence)
        inFlight = nil
        completion = nil
        pump()
    }
}

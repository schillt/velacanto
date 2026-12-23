import CoreMedia
import CryptoKit
import Darwin
import Foundation

extension FoundationManagedOriginalFLAC {
    static func capacityAboveReserve(blocks: UInt64, blockSize: UInt64, required: Int) throws
        -> Int64
    {
        let (free, overflow) = blocks.multipliedReportingOverflow(by: blockSize)
        let reserve = FoundationDownloadTransport.storageReserve
        guard !overflow, let measured = Int64(exactly: free), measured > reserve,
            required >= 0, measured - reserve >= Int64(required)
        else { throw FoundationDownloadError.storage }
        return measured - reserve
    }

    /// Local validation only. No file, fragment, URL or authority escapes the operation.
    /// The caller must own the active account and bound the local pull. No network reads.
    static func verifyLocal(
        owner: String, root: URL? = nil, packetsPerSegment: Int, expectedSHA256: Data,
        isCurrent: @escaping @Sendable () -> Bool,
        snapshot: (Binding.Phase) async throws -> Binding.Snapshot,
        pull: @escaping Binding.Pull
    ) async throws {
        try await processLocal(
            owner: owner, root: root, packetsPerSegment: packetsPerSegment,
            expectedSHA256: expectedSHA256, isCurrent: isCurrent, snapshot: snapshot, pull: pull,
            expose: false
        ) { _ in }
    }

    /// One serialized consumer after the final authorization check. A successful
    /// return requires every byte, then closes the remaining output. No publication.
    static func withVerifiedResources(
        owner: String, root: URL? = nil, packetsPerSegment: Int, expectedSHA256: Data,
        isCurrent: @escaping @Sendable () -> Bool,
        snapshot: (Binding.Phase) async throws -> Binding.Snapshot,
        pull: @escaping Binding.Pull,
        consume: (VerifiedResources) async throws -> Void
    ) async throws {
        try await processLocal(
            owner: owner, root: root, packetsPerSegment: packetsPerSegment,
            expectedSHA256: expectedSHA256, isCurrent: isCurrent, snapshot: snapshot, pull: pull,
            expose: true, consume: consume)
    }

    static func convertedPresentationDigest(original: Data, derivative: Data) throws -> Data {
        guard original.count == SHA256.Digest.byteCount,
            derivative.count == SHA256.Digest.byteCount
        else { throw Binding.Failure.invalidDigest }
        var binding = Data("VelaCanto-Original-to-FLAC-v1".utf8)
        binding.append(original)
        binding.append(derivative)
        return Data(SHA256.hash(data: binding))
    }

    /// Constructed only after a full independent read of the original and decoded
    /// equality between the native source reference and the encoded FLAC.
    struct Derivative: Sendable {
        let original: Binding.Snapshot
        let originalDigest: Data
        let bytes: Int
        let frames: Int

        fileprivate init(original: Binding.Snapshot, originalDigest: Data, bytes: Int, frames: Int)
        {
            self.original = original
            self.originalDigest = originalDigest
            self.bytes = bytes
            self.frames = frames
        }
    }

    @concurrent private static func encodeStaged(
        _ original: FLACWorkspace, candidate: Binding.Candidate, digest: Data
    ) async throws -> (flac: Data, frames: Int) {
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        let check: @Sendable () throws -> Void = {
            try original.checkOwner()
            guard ContinuousClock.now < deadline else { throw Failure.limit }
        }
        try check()
        var source = Data(capacity: candidate.sourceBytes)
        let read = original.cursor()
        while let page = try read(65_536) {
            try check()
            source.append(page)
        }
        let bound = try StagedOriginal(source, bytes: candidate.sourceBytes, digest: digest)
        try original.checkLocation()
        let encoded: (flac: Data, frames: Int)
        do {
            encoded = try encodeOriginal(
                bound, codec: candidate.codec, container: candidate.decoderContainer,
                rate: candidate.sampleRate, durationTicks: candidate.durationTicks, check: check)
        } catch {
            try check()
            throw conversionError(error, codec: candidate.codec)
        }
        try check()
        guard (1...64 * 1024 * 1024).contains(encoded.flac.count),
            encoded.frames > 0, encoded.frames <= 64 * 1024 * 1024
        else { throw Failure.limit }
        return encoded
    }

    private static func prepareConversion(
        receipt: Binding.Snapshot, candidate: Binding.Candidate, files: FLACWorkspace,
        owner: String, root: URL?, isCurrent: @escaping @Sendable () -> Bool,
        next: (Int) async throws -> Data?
    ) async throws -> PreparedInput {
        let original = FLACWorkspace(owner: owner, root: root, isCurrent: isCurrent)
        do {
            try original.bind(candidate.sourceBytes)
            let digest = try await original.ingest(next: next)
            let encoded = try await encodeStaged(original, candidate: candidate, digest: digest)
            try original.checkLocation()
            // Bind the output in the same account while the original directory
            // descriptor is still pinned. No named media file is left behind.
            try files.bind(encoded.flac.count)
            try original.checkLocation()
            try original.close()
            let proof = Derivative(
                original: receipt, originalDigest: digest, bytes: encoded.flac.count,
                frames: encoded.frames)
            var offset = 0
            let stored = try await files.ingest { limit in
                guard offset < encoded.flac.count else { return nil }
                let end = min(encoded.flac.count, offset + limit)
                defer { offset = end }
                return encoded.flac.subdata(in: offset..<end)
            }
            guard stored == Data(SHA256.hash(data: encoded.flac)) else {
                throw Binding.Failure.substituted
            }
            return PreparedInput(
                digest: stored, pull: files.cursor(), receipt: receipt, derivative: proof)
        } catch {
            try original.close()
            throw error
        }
    }

    private struct PreparedInput {
        let digest: Data
        let pull: Binding.Pull
        let receipt: Binding.Snapshot?
        var derivative: Derivative? = nil
    }

    /// The transfer owner supplies one bounded chunk at a time, then nil.
    /// No file handle or writer is lent to the producer. It must cooperate
    /// with task cancellation and bound the duration of each suspension.
    static func withIngestedResources(
        owner: String, root: URL? = nil, packetsPerSegment: Int,
        isCurrent: @escaping @Sendable () -> Bool,
        snapshot: (Binding.Phase) async throws -> Binding.Snapshot,
        next: (Int) async throws -> Data?,
        consume: (VerifiedResources) async throws -> Void
    ) async throws {
        guard (1...512).contains(packetsPerSegment) else { throw Failure.limit }
        try await processLocal(
            owner: owner, root: root, packetsPerSegment: packetsPerSegment,
            isCurrent: isCurrent, snapshot: snapshot, expose: true,
            prepare: { files in
                try files.checkOwner()
                let (receipt, candidate) = try await Binding.preflight(
                    owner: owner, snapshot: snapshot)
                guard let method = candidate.packaging else { throw Failure.candidate }
                if method != .directFLAC {
                    return try await prepareConversion(
                        receipt: receipt, candidate: candidate, files: files, owner: owner,
                        root: root, isCurrent: isCurrent, next: next)
                }
                try checkCandidate(candidate)
                try files.bind(candidate.sourceBytes)
                let digest = try await files.ingest(next: next)
                return PreparedInput(digest: digest, pull: files.cursor(), receipt: receipt)
            }, consume: consume)
    }

    private static func processLocal(
        owner: String, root: URL?, packetsPerSegment: Int, expectedSHA256: Data,
        isCurrent: @escaping @Sendable () -> Bool,
        snapshot: (Binding.Phase) async throws -> Binding.Snapshot,
        pull: @escaping Binding.Pull, expose: Bool,
        consume: (VerifiedResources) async throws -> Void
    ) async throws {
        try await processLocal(
            owner: owner, root: root, packetsPerSegment: packetsPerSegment,
            isCurrent: isCurrent, snapshot: snapshot, expose: expose,
            prepare: { files in
                PreparedInput(
                    digest: expectedSHA256,
                    pull: { limit in
                        try files.checkOwner()
                        guard let chunk = try pull(limit) else { return nil }
                        guard !chunk.isEmpty else { throw Binding.Failure.stalled }
                        guard chunk.count <= limit else { throw Binding.Failure.oversized }
                        try files.append(chunk, source: true)
                        return chunk
                    }, receipt: nil)
            }, consume: consume)
    }

    private static func processLocal(
        owner: String, root: URL?, packetsPerSegment: Int,
        isCurrent: @escaping @Sendable () -> Bool,
        snapshot: (Binding.Phase) async throws -> Binding.Snapshot,
        expose: Bool, prepare: (FLACWorkspace) async throws -> PreparedInput,
        consume: (VerifiedResources) async throws -> Void
    ) async throws {
        var index = VerifiedResources.Index()
        let files = FLACWorkspace(owner: owner, root: root, isCurrent: isCurrent)
        do {
            let input = try await prepare(files)
            let report = try await stage(
                packetsPerSegment: packetsPerSegment, expectedSHA256: input.digest,
                snapshot: { phase in
                    try files.checkOwner()
                    let current = try await snapshot(phase)
                    let size = try current.sourceLength(for: owner, phase: phase)
                    if let receipt = input.receipt {
                        try current.requireSameSource(as: receipt)
                        try files.checkLocation()
                        if let derivative = input.derivative {
                            return try current.representation(derivative)
                        }
                    } else {
                        try files.bind(size)
                    }
                    return current
                },
                validate: { report in
                    try files.seal()
                    try await report.verifyNativePCM(
                        source: { try files.read($0, source: true) },
                        joined: { try files.read($0, source: false) })
                    try files.releaseInput()
                    try files.checkLocation()
                },
                pull: input.pull,
                emitProvisional: { name, bytes in
                    try files.append(bytes, source: false)
                    if expose { try index.record(name, bytes: bytes) }
                })
            try files.checkLocation()
            if expose {
                try index.finish(report)
                try files.requireHandoffSpace(for: report.outputBytes)
                let resources = try VerifiedResources(
                    files: files, index: index, report: report, derivative: input.derivative)
                defer { resources.revoke() }
                try await withTaskCancellationHandler {
                    try files.checkOwner()
                    try await consume(resources)
                    try resources.finish()
                } onCancel: {
                    resources.revoke()
                }
                try files.checkLocation()
            }
        } catch {
            try files.close()
            throw error
        }
        try files.close()
        try files.checkOwner()
    }
}

/// One writer until seal. Reads can overlap input release and final cleanup.
/// Descriptor lifetime stays under the same lock even for a late AV callback.
private final class FLACWorkspace: @unchecked Sendable {
    private let owner: String
    private let root: URL?
    private let isCurrent: @Sendable () -> Bool
    private let lock = NSLock()
    private var directory: Int32 = -1
    private var input = Scratch()
    private var output = Scratch()
    private var expected = 0
    private var total = 0
    private var budget: FoundationDownloadByteBudget?
    private var sealed = false
    private var closed = false

    init(owner: String, root: URL?, isCurrent: @escaping @Sendable () -> Bool) {
        self.owner = owner
        self.root = root
        self.isCurrent = isCurrent
    }

    deinit { try? close() }

    func checkOwner() throws {
        try Task.checkCancellation()
        guard !owner.isEmpty, isCurrent() else { throw FoundationDownloadError.cancelled }
    }

    private static func same(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    // Only an existing prepared account directory is eligible. The isolated
    // test root must be one UUID child of this process's temporary directory.
    private func openDirectory() throws -> Int32 {
        let files = FileManager.default
        let anchor: URL
        let component: String
        if let root {
            anchor = files.temporaryDirectory
            guard let names = FoundationTrustedAccountPath.components(root, below: anchor),
                names.count == 1, let name = names.first, UUID(uuidString: name) != nil,
                root.pathComponents == anchor.pathComponents + [name]
            else { throw FoundationDownloadError.storage }
            component = name
        } else {
            guard
                let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                    .first
            else { throw FoundationDownloadError.storage }
            anchor = support
            component = FoundationDownloadStorage.base.lastPathComponent
        }
        var path = anchor.path
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { path = "/private" + path }
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
        let parent = Darwin.open(path, flags | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw FoundationDownloadError.storage }
        defer { Darwin.close(parent) }
        let base = openat(parent, component, flags | O_NOFOLLOW)
        guard base >= 0 else { throw FoundationDownloadError.storage }
        defer { Darwin.close(base) }
        let scope = FoundationDownloadStorage.directory(scope: owner, root: root).lastPathComponent
        let fd = openat(base, scope, flags | O_NOFOLLOW)
        guard fd >= 0 else { throw FoundationDownloadError.storage }
        var info = stat()
        for entry in [base, fd] {
            guard fstat(entry, &info) == 0, info.st_uid == geteuid(), info.st_nlink > 0,
                (info.st_mode & 0o022) == 0
            else {
                Darwin.close(fd)
                throw FoundationDownloadError.storage
            }
        }
        #if os(macOS)
            guard info.st_mode & 0o077 == 0 else {
                Darwin.close(fd)
                throw FoundationDownloadError.storage
            }
        #endif
        return fd
    }

    func checkLocation() throws {
        try checkOwner()
        try lock.withLock {
            guard !closed else { throw FoundationDownloadError.storage }
            try currentLocation()
        }
    }

    private func currentLocation() throws {
        let current = try openDirectory()
        defer { Darwin.close(current) }
        var old = stat()
        var live = stat()
        guard fstat(directory, &old) == 0, fstat(current, &live) == 0, Self.same(old, live)
        else { throw FoundationDownloadError.storage }
    }

    private func capacity(required: Int = 0) throws -> Int64 {
        var values = statfs()
        guard fstatfs(directory, &values) == 0 else { throw FoundationDownloadError.storage }
        return try FoundationManagedOriginalFLAC.capacityAboveReserve(
            blocks: UInt64(values.f_bavail), blockSize: UInt64(values.f_bsize), required: required)
    }

    // Re-sample the staging volume after closing the input. Never assume
    // those blocks are free. Include both playlists in the handoff cost.
    func requireHandoffSpace(for bytes: Int) throws {
        try checkOwner()
        try lock.withLock {
            guard !closed, sealed, input.disposed, bytes > 0 else {
                throw FoundationDownloadError.storage
            }
            try currentLocation()
            _ = try capacity(required: bytes)
        }
    }

    func bind(_ size: Int) throws {
        try checkOwner()
        if directory >= 0 {
            guard sealed, expected == size else { throw FoundationDownloadError.incomplete }
            return try checkLocation()
        }
        guard size > 0, size <= 512 * 1024 * 1024 else { throw FoundationDownloadError.storage }
        directory = try openDirectory()
        let allowed = try FoundationDownloadByteBudget(
            expectedBytes: nil, availableBytes: capacity())
        try allowed.check(received: 0, announced: Int64(size))
        budget = allowed
        expected = size
        try input.create(directory)
        try output.create(directory)
        try checkLocation()
    }

    // Complete the transfer into the sole anonymous source. Ownership and
    // cancellation are rechecked on both sides of every producer await.
    func ingest(next: (Int) async throws -> Data?) async throws -> Data {
        typealias Failure = FoundationManagedOriginalFLAC.Binding.Failure
        var received = SHA256()
        var remainingCalls = 1_000_000
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        while true {
            try checkOwner()
            guard remainingCalls > 0, ContinuousClock.now < deadline else {
                throw FoundationManagedOriginalFLAC.Failure.limit
            }
            remainingCalls -= 1
            let remaining = expected - input.count
            let limit = min(65_536, remaining + 1)
            let bytes = try await next(limit)
            try checkLocation()
            guard ContinuousClock.now < deadline else {
                throw FoundationManagedOriginalFLAC.Failure.limit
            }
            guard let bytes else {
                guard remaining == 0 else { throw Failure.truncated }
                break
            }
            guard !bytes.isEmpty else { throw Failure.stalled }
            guard bytes.count <= limit, bytes.count <= remaining else { throw Failure.oversized }
            received.update(data: bytes)
            try append(bytes, source: true)
        }
        try input.seal()
        // This independent pass covers every byte, including metadata the
        // parser may skip. Binding.verify hashes the later packaging pass.
        var stored = SHA256()
        let read = cursor()
        while let page = try read(65_536) {
            guard ContinuousClock.now < deadline else {
                throw FoundationManagedOriginalFLAC.Failure.limit
            }
            stored.update(data: page)
        }
        let digest = Data(stored.finalize())
        guard Data(received.finalize()) == digest else { throw Failure.substituted }
        try checkLocation()
        return digest
    }

    // Only the serialized ingestion and binding passes receive these cursors.
    func cursor() -> FoundationManagedOriginalFLAC.Binding.Pull {
        var offset = 0
        return { limit in
            try self.checkOwner()
            guard self.input.readOnly, !self.sealed, limit > 0 else {
                throw FoundationManagedOriginalFLAC.Binding.Failure.invalidRead
            }
            if offset == self.expected { return nil }
            let end = min(self.expected, offset + min(limit, 65_536))
            let page = try self.input.read(offset..<end)
            offset = end
            return page
        }
    }

    func append(_ bytes: Data, source: Bool) throws {
        try checkOwner()
        guard !sealed, let budget, (1...4_194_304).contains(bytes.count),
            try capacity() >= Int64(bytes.count)
        else { throw FoundationDownloadError.storage }
        let next = total + bytes.count
        try budget.check(received: Int64(next), announced: Int64(expected))
        if source {
            guard !input.readOnly, bytes.count <= expected - input.count else {
                throw FoundationDownloadError.incomplete
            }
            try input.append(bytes)
        } else {
            try output.append(bytes)
        }
        total = next
    }

    func seal() throws {
        try checkLocation()
        guard !sealed, input.count == expected, output.count > 0 else {
            throw FoundationDownloadError.incomplete
        }
        if !input.readOnly { try input.seal() }
        try output.seal()
        sealed = true
    }

    func releaseInput() throws {
        try lock.withLock {
            guard !closed, sealed, !input.disposed, input.dispose() else {
                throw FoundationDownloadError.cleanup
            }
        }
    }

    func read(_ range: Range<Int>, source: Bool) throws -> Data {
        try checkOwner()
        return try lock.withLock {
            guard !closed, sealed, !source || !input.disposed else {
                throw FoundationDownloadError.storage
            }
            return try (source ? input : output).read(range)
        }
    }

    func close() throws {
        try lock.withLock {
            guard !closed else { return }
            closed = true
            let first = input.dispose()
            let second = output.dispose()
            let last = directory < 0 || Darwin.close(directory) == 0
            directory = -1
            guard first && second && last else { throw FoundationDownloadError.cleanup }
        }
    }

    private struct Scratch {
        private var writer: Int32 = -1
        private var reader: Int32 = -1
        private(set) var count = 0
        var disposed: Bool { writer < 0 && reader < 0 }
        var readOnly: Bool { writer < 0 && reader >= 0 }

        private func owned(_ fd: Int32) throws -> stat {
            var s = stat()
            guard fstat(fd, &s) == 0, s.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                s.st_uid == geteuid(), s.st_nlink == 0, s.st_mode & 0o077 == 0,
                s.st_size == count
            else { throw FoundationDownloadError.storage }
            return s
        }

        mutating func create(_ parent: Int32) throws {
            let name = ".flac-" + UUID().uuidString
            let flags = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
            writer = openat(parent, name, flags | O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
            guard writer >= 0 else { throw FoundationDownloadError.storage }
            reader = openat(parent, name, flags | O_RDONLY)
            var file = stat()
            var entry = stat()
            guard fstat(writer, &file) == 0,
                fstatat(parent, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                FLACWorkspace.same(file, entry),
                unlinkat(parent, name, 0) == 0
            else { throw FoundationDownloadError.cleanup }
            // No media has been written yet. The kernel releases unlinked bytes
            // when both private descriptors close, including on process exit.
            let first = try owned(writer)
            let second = try owned(reader)
            guard FLACWorkspace.same(first, second) else { throw FoundationDownloadError.storage }
        }

        mutating func append(_ data: Data) throws {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { throw FoundationDownloadError.storage }
                var offset = 0
                while offset < raw.count {
                    try Task.checkCancellation()
                    let n = Darwin.write(writer, base.advanced(by: offset), raw.count - offset)
                    guard n > 0 else { throw FoundationDownloadError.storage }
                    offset += n
                }
                count += offset
            }
        }

        mutating func seal() throws {
            let fd = writer
            writer = -1
            guard Darwin.close(fd) == 0 else { throw FoundationDownloadError.cleanup }
            _ = try owned(reader)
        }

        func read(_ range: Range<Int>) throws -> Data {
            guard range.lowerBound >= 0, range.lowerBound <= count,
                range.upperBound <= count + 1, (1...65536).contains(range.count)
            else { throw FoundationDownloadError.storage }
            if range.lowerBound == count { return Data() }
            var data = Data(count: range.count)
            let n = data.withUnsafeMutableBytes {
                pread(reader, $0.baseAddress!, $0.count, off_t(range.lowerBound))
            }
            guard n == range.count else { throw FoundationDownloadError.storage }
            return data
        }

        mutating func dispose() -> Bool {
            let a = writer < 0 || Darwin.close(writer) == 0
            let b = reader < 0 || Darwin.close(reader) == 0
            writer = -1
            reader = -1
            return a && b
        }
    }
}

extension FoundationManagedOriginalFLAC {
    /// Coverage of issued and acknowledged bytes is tracked independently.
    struct IssuedRanges {
        private var covered = IndexSet()
        let length: Int

        init(length: Int) throws {
            guard (1...4_194_304).contains(length) else { throw Failure.limit }
            self.length = length
        }

        var complete: Bool { covered.count == length }

        mutating func include(_ range: Range<Int>) throws {
            guard range.lowerBound >= 0, range.upperBound <= length,
                !range.isEmpty, range.count <= 65_536
            else { throw Failure.limit }
            var next = covered
            next.insert(integersIn: range)
            guard next.rangeView.count <= 128 else { throw Failure.limit }
            covered = next
        }
    }

    /// One already-framed request from a future loopback-only acceptor.
    /// Unopened or silent peers belong to the scheduler, not this parser.
    struct Endpoint: Sendable {
        let host: String
        let prefix: String

        init(port: UInt16) throws {
            guard port != 0 else { throw Failure.limit }
            host = "127.0.0.1:\(port)"
            var random = SystemRandomNumberGenerator()
            let token = (0..<32).map { _ in
                String(format: "%02x", UInt8.random(in: .min ... .max, using: &random))
            }.joined()
            prefix = "/" + token + "/"
        }

        struct Request {
            let name: String
            fileprivate let head: Bool
            fileprivate let bytes: String?

            func plan(_ info: VerifiedResources.Info) throws -> (header: Data, body: Range<Int>?) {
                guard (1...4_194_304).contains(info.length),
                    info.mime
                        == (name.hasSuffix(".m3u8") ? "application/vnd.apple.mpegurl" : "audio/mp4")
                else { throw Failure.segment }
                var range = 0..<info.length
                var status = "200 OK"
                var extra = ""
                if let bytes {
                    guard bytes.hasPrefix("bytes=") else { throw Failure.segment }
                    let fields = bytes.dropFirst(6).split(
                        separator: "-", omittingEmptySubsequences: false)
                    guard fields.count == 2,
                        fields.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
                        let lower = Int(fields[0]), lower < info.length,
                        let end = fields[1].isEmpty ? info.length - 1 : Int(fields[1]), lower <= end
                    else { throw Failure.segment }
                    range = lower..<(min(end, info.length - 1) + 1)
                    status = "206 Partial Content"
                    extra =
                        "Content-Range: bytes \(lower)-\(range.upperBound - 1)/\(info.length)\r\n"
                }
                let header =
                    "HTTP/1.1 \(status)\r\nContent-Type: \(info.mime)\r\n"
                    + "Content-Length: \(range.count)\r\n" + extra
                    + "Cache-Control: no-store\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"
                return (Data(header.utf8), head ? nil : range)
            }
        }

        func parse(_ input: Data) throws -> Request {
            guard input.count <= 16_384, input.suffix(4).elementsEqual("\r\n\r\n".utf8),
                input.allSatisfy({ (32...126).contains($0) || $0 == 13 || $0 == 10 || $0 == 9 })
            else { throw Failure.segment }
            let lines = String(decoding: input.dropLast(4), as: UTF8.self)
                .components(separatedBy: "\r\n")
            guard (2...49).contains(lines.count),
                lines.allSatisfy({ !$0.isEmpty && !$0.utf8.contains(13) && !$0.utf8.contains(10) })
            else { throw Failure.segment }
            let fields = lines[0].components(separatedBy: " ")
            guard fields.count == 3, fields[0] == "HEAD" || fields[0] == "GET",
                fields[2] == "HTTP/1.1" || fields[2] == "HTTP/1.0",
                fields[1].hasPrefix(prefix)
            else { throw Failure.segment }
            let name = String(fields[1].dropFirst(prefix.count))
            if name != "master.m3u8" && name != "finite.m3u8" && name != "init.mp4" {
                guard name.hasSuffix(".m4s"), let index = Int(name.dropLast(4)),
                    (0..<4096).contains(index), name == "\(index).m4s"
                else { throw Failure.segment }
            }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { throw Failure.segment }
                let key = line[..<colon].lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard headers[key] == nil, !value.isEmpty else { throw Failure.segment }
                switch key {
                case "host", "range", "user-agent", "accept", "accept-language", "accept-encoding",
                    "cache-control", "pragma", "x-playback-session-id":
                    break
                case "connection":
                    guard ["close", "keep-alive"].contains(value.lowercased()) else {
                        throw Failure.segment
                    }
                case "content-length":
                    guard value == "0" else { throw Failure.segment }
                default: throw Failure.segment
                }
                headers[key] = value
            }
            guard headers["host"] == host else { throw Failure.segment }
            return Request(name: name, head: fields[0] == "HEAD", bytes: headers["range"])
        }
    }

    /// The only names come from the packet writer. There is no filesystem
    /// lookup, raw source, URL, caller-supplied route or decoder fallback.
    final class VerifiedResources: @unchecked Sendable {
        struct Info: Equatable, Sendable {
            let length: Int
            let mime: String
        }

        fileprivate struct Entry {
            let info: Info
            let body: Data?
            let offset: Int
            let hashes: [SHA256.Digest]

            func slice(_ range: Range<Int>, files: FLACWorkspace) throws -> Data {
                if let body { return body.subdata(in: range) }
                var cursor = range.lowerBound
                var result = Data()
                while cursor < range.upperBound {
                    let index = cursor / 65_536
                    let start = index * 65_536
                    let end = min(info.length, start + 65_536)
                    let page = try files.read((offset + start)..<(offset + end), source: false)
                    guard hashes.indices.contains(index), page.count == end - start,
                        SHA256.hash(data: page) == hashes[index]
                    else { throw PCMFailure.identity }
                    let stop = min(end, range.upperBound)
                    result.append(page[(cursor - start)..<(stop - start)])
                    cursor = stop
                }
                guard result.count == range.count else { throw FoundationDownloadError.incomplete }
                return result
            }
        }

        fileprivate struct Index {
            var entries: [String: Entry] = [:]
            var count = 0

            mutating func record(_ name: String, bytes: Data) throws {
                let expected = entries.isEmpty ? "init.mp4" : "\(entries.count - 1).m4s"
                guard name == expected, entries.count <= 4096,
                    (1...4_194_304).contains(bytes.count)
                else { throw Failure.segment }
                var hashes: [SHA256.Digest] = []
                for start in stride(from: 0, to: bytes.count, by: 65_536) {
                    try Task.checkCancellation()
                    hashes.append(
                        SHA256.hash(data: bytes[start..<min(bytes.count, start + 65_536)]))
                }
                entries[name] = Entry(
                    info: Info(length: bytes.count, mime: "audio/mp4"),
                    body: nil, offset: count, hashes: hashes)
                count += bytes.count
            }

            mutating func finish(_ report: Provisional) throws {
                guard report.fragments > 0, entries.count == report.fragments + 1 else {
                    throw Failure.segment
                }
                for (name, bytes) in [
                    ("master.m3u8", report.masterPlaylist),
                    ("finite.m3u8", report.mediaPlaylist),
                ] {
                    guard (1...1_048_576).contains(bytes.count) else { throw Failure.limit }
                    entries[name] = Entry(
                        info: Info(length: bytes.count, mime: "application/vnd.apple.mpegurl"),
                        body: bytes, offset: 0, hashes: [])
                    count += bytes.count
                }
                guard count == report.outputBytes else { throw FoundationDownloadError.incomplete }
            }
        }

        private let lock = NSLock()
        private let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        private var files: FLACWorkspace?
        private var entries: [String: Entry]
        private var issued: [String: IssuedRanges]
        private var busy = false
        private var calls = 0
        private var remaining: Int

        struct Timeline: Codable, Equatable, Sendable {
            let frames: Int
            let rate: Int
            let channels: Int

            var duration: Double { Double(frames) / Double(rate) }

            var isSupported: Bool {
                (rate == 44_100 || rate == 48_000) && channels == 2
                    && frames > 0 && frames <= rate * 7200
            }

            // HLS clocks can be coarser than audio samples. Accept only the nearest
            // representable tick (either adjacent tick for a true half-tick tie).
            func matches(_ time: CMTime) -> Bool {
                guard isSupported, time.isNumeric,
                    time.epoch == 0, time.timescale >= 600, time.value > 0
                else { return false }
                let ticks = Int64(frames) * Int64(time.timescale)
                let divisor = Int64(rate)
                let low = (ticks + (divisor - 1) / 2) / divisor
                let high = (ticks + divisor / 2) / divisor
                return (low...high).contains(time.value)
            }
        }

        fileprivate let presentationDigest: Data
        let timeline: Timeline
        var duration: Double { timeline.duration }

        fileprivate init(
            files: FLACWorkspace, index: Index, report: Provisional, derivative: Derivative?
        ) throws {
            timeline = Timeline(frames: report.frames, rate: report.rate, channels: report.channels)
            if let derivative {
                guard derivative.frames == report.frames, derivative.bytes == report.inputBytes,
                    derivative.originalDigest.count == SHA256.Digest.byteCount
                else { throw Binding.Failure.changed }
                // Bind original bytes independently of the verified derivative,
                // fragmented payload and playlists. Direct FLAC retains v1 receipts.
                presentationDigest = try FoundationManagedOriginalFLAC.convertedPresentationDigest(
                    original: derivative.originalDigest, derivative: report.presentationDigest)
            } else {
                presentationDigest = report.presentationDigest
            }
            self.files = files
            entries = index.entries
            issued = try index.entries.mapValues { try IssuedRanges(length: $0.info.length) }
            remaining = index.count * 16 + 1_048_576
        }

        /// A writer acknowledges only the prefix actually accepted. It must bound
        /// its own wait for progress and cooperate with cancellation. No retained
        /// state in this component grows with the number of acknowledged bytes.
        struct Responses: Sendable {
            let endpoint: Endpoint
            fileprivate let source: VerifiedResources

            func respond(
                to request: Data, send: (Data) async throws -> Int
            ) async throws {
                do {
                    try await withTaskCancellationHandler {
                        try await source.respond(to: request, endpoint: endpoint, send: send)
                    } onCancel: {
                        source.revoke()
                    }
                } catch {
                    source.revoke()
                    throw error
                }
            }
        }

        private var sent: [String: IssuedRanges]?
        private var writing = false
        private var deliveryClosed = false
        private var requests = 0
        private var sends = 0

        /// A verified set has one mode for its entire lifetime. Taking a raw
        /// handle operation before, during or after delivery invalidates the set.
        func withResponses(
            port: UInt16, deliver: (Responses) async throws -> Void
        ) async throws {
            do {
                try Task.checkCancellation()
                let endpoint = try Endpoint(port: port)
                let owner = try lock.withLock {
                    guard let files, calls == 0, sent == nil, !busy, ContinuousClock.now < deadline
                    else { throw FoundationDownloadError.incomplete }
                    sent = issued
                    return files
                }
                try owner.checkLocation()
                try await withTaskCancellationHandler {
                    try await deliver(Responses(endpoint: endpoint, source: self))
                } onCancel: {
                    revoke()
                }
                try owner.checkLocation()
                try lock.withLock {
                    guard files === owner, !busy, !writing, ContinuousClock.now < deadline,
                        let sent, !sent.isEmpty
                    else { throw FoundationDownloadError.originalProblem(.delivery) }
                    guard sent.values.allSatisfy({ $0.complete }) else {
                        throw FoundationDownloadError.originalProblem(.missingParts)
                    }
                    deliveryClosed = true
                }
            } catch {
                revoke()
                throw error
            }
        }

        private func respond(
            to input: Data, endpoint: Endpoint, send: (Data) async throws -> Int
        ) async throws {
            try Task.checkCancellation()
            let owner = try lock.withLock {
                guard let files, sent != nil, !writing, !deliveryClosed,
                    requests < 16_384, ContinuousClock.now < deadline
                else { throw FoundationDownloadError.incomplete }
                writing = true
                requests += 1
                return files
            }
            let request = try endpoint.parse(input)
            let info = try access(request.name, range: nil, delivery: true).0
            let response = try request.plan(info)

            func write(_ data: Data) async throws {
                var tail = data
                while !tail.isEmpty {
                    try owner.checkOwner()
                    try lock.withLock {
                        guard files === owner, writing, sends < 524_288,
                            ContinuousClock.now < deadline
                        else { throw FoundationDownloadError.incomplete }
                        sends += 1
                    }
                    let count = try await send(tail)
                    try owner.checkOwner()
                    guard count > 0, count <= tail.count else { throw Failure.stall }
                    tail = tail.dropFirst(count)
                }
            }

            try await write(response.header)
            if let body = response.body {
                var offset = body.lowerBound
                while offset < body.upperBound {
                    let page = offset..<min(body.upperBound, offset + 65_536)
                    let data = try access(request.name, range: page, delivery: true).1
                    try await write(data)
                    try lock.withLock {
                        guard files === owner, writing, ContinuousClock.now < deadline,
                            sent?[request.name] != nil
                        else { throw FoundationDownloadError.incomplete }
                        try sent?[request.name]?.include(page)
                    }
                    offset = page.upperBound
                }
            }
            try owner.checkLocation()
            try lock.withLock {
                guard files === owner, writing, ContinuousClock.now < deadline
                else { throw FoundationDownloadError.incomplete }
                writing = false
            }
        }

        func info(_ name: String) throws -> Info {
            try access(name, range: nil).0
        }

        /// Read one exact, nonempty, half-open range of at most 64 KiB.
        func read(_ name: String, range: Range<Int>) throws -> Data {
            try access(name, range: range).1
        }

        private func access(
            _ name: String, range: Range<Int>?, delivery: Bool = false
        ) throws -> (Info, Data) {
            do {
                try Task.checkCancellation()
                // Serialize admission, never arbitrary owner callbacks. A nested
                // read or swallowed error must invalidate the outer read too.
                let (owner, entry) = try lock.withLock { () throws -> (FLACWorkspace, Entry) in
                    guard let files, !busy, ContinuousClock.now < deadline, calls < 524_288,
                        !deliveryClosed, delivery == (sent != nil), delivery == writing,
                        name.utf8.prefix(17).count <= 16, name.utf8.allSatisfy({ $0 < 128 }),
                        let entry = entries[name]
                    else { throw FoundationDownloadError.incomplete }
                    if let range {
                        guard range.lowerBound >= 0, range.upperBound <= entry.info.length,
                            !range.isEmpty, range.count <= 65_536, range.count <= remaining
                        else { throw Failure.limit }
                        remaining -= range.count
                    }
                    busy = true
                    calls += 1
                    return (files, entry)
                }
                try owner.checkLocation()
                let data = try range.map { try entry.slice($0, files: owner) } ?? Data()
                try owner.checkOwner()
                try lock.withLock {
                    guard files === owner, busy, ContinuousClock.now < deadline else {
                        throw FoundationDownloadError.cancelled
                    }
                    if let range { try issued[name]?.include(range) }
                    busy = false
                }
                return (entry.info, data)
            } catch {
                revoke()
                throw error
            }
        }

        fileprivate func finish() throws {
            try Task.checkCancellation()
            try lock.withLock {
                defer { invalidate() }
                guard files != nil, !busy, ContinuousClock.now < deadline,
                    !writing, sent == nil || deliveryClosed,
                    !issued.isEmpty, issued.values.allSatisfy({ $0.complete })
                else {
                    throw FoundationDownloadError.incomplete
                }
            }
        }

        fileprivate func revoke() { lock.withLock { invalidate() } }

        private func invalidate() {
            files = nil
            entries.removeAll()
            issued.removeAll()
            sent = nil
        }
    }
}

extension FoundationManagedOriginalFLAC {
    /// Single-task ownership. take/read/write are nonblocking. A nil result
    /// means no progress yet; an empty read means the peer has closed.
    protocol PeerIO: AnyObject {
        var port: UInt16 { get }
        var now: ContinuousClock.Instant { get }
        func take() throws -> Int32?
        func read(_ id: Int32, limit: Int) throws -> Data?
        func write(_ id: Int32, prefix: Data) throws -> Int?
        func wait(_ delay: Duration) async throws
        func release(_ id: Int32) -> Bool
        func stop() -> Bool
    }

    /// One origin-form request per connection. The endpoint checks the full
    /// request syntax before sending anything. No incomplete bytes enter it.
    struct RequestBuffer {
        private(set) var bytes = Data()
        private(set) var framed = false
        var limit: Int { min(2048, 16_384 - bytes.count) }

        /// False only for a speculative peer closing before the first byte.
        mutating func receive(_ chunk: Data) throws -> Bool {
            guard !framed, chunk.count <= limit else { throw Failure.limit }
            if chunk.isEmpty {
                guard bytes.isEmpty else { throw Failure.shortInput }
                return false
            }
            let start = max(0, bytes.count - 3)
            bytes.append(chunk)
            if let marker = bytes.range(of: Data([13, 10, 13, 10]), in: start..<bytes.count) {
                guard marker.upperBound == bytes.endIndex else { throw Failure.trailing }
                framed = true
            } else if limit == 0 {
                throw Failure.limit
            }
            return true
        }
    }

    fileprivate final class Pump {
        typealias Instant = ContinuousClock.Instant

        private struct Client {
            let order: Int
            var expiry: Instant
            var request = RequestBuffer()
        }

        private let io: any PeerIO
        private var clients: [Int32: Client] = [:]
        private let end: Instant
        private var accepted = 0
        private var budget = 1_048_576
        private var stopped = false

        init(_ io: any PeerIO) {
            self.io = io
            end = io.now.advanced(by: .seconds(120))
        }

        private func tick() throws {
            try Task.checkCancellation()
            guard !stopped, budget > 0, io.now < end else { throw Failure.limit }
            budget -= 1
        }

        private func close(_ id: Int32) throws {
            guard clients.removeValue(forKey: id) != nil, io.release(id) else {
                throw FoundationDownloadError.cleanup
            }
        }

        func stop() -> Bool {
            guard !stopped else { return false }
            stopped = true
            var ok = io.stop()
            for id in clients.keys where !io.release(id) { ok = false }
            clients.removeAll()
            return ok
        }

        // Every open reader gets one bounded turn, including while a different
        // client waits for a writable socket. No response is built for idle peers.
        private func poll(excluding writer: Int32? = nil) throws -> Bool {
            var progress = false
            while clients.count < 8 {
                try tick()
                guard let id = try io.take() else { break }
                guard id >= 0, clients[id] == nil else { throw Failure.segment }
                accepted += 1
                clients[id] = Client(order: accepted, expiry: io.now.advanced(by: .seconds(2)))
                guard accepted <= 32_768 else { throw Failure.limit }
                progress = true
            }
            for id in clients.keys.sorted() where id != writer {
                try tick()
                guard let expiry = clients[id]?.expiry else { throw Failure.segment }
                if io.now >= expiry {
                    guard clients[id]?.request.bytes.isEmpty == true else { throw Failure.stall }
                    try close(id)
                    progress = true
                    continue
                }
                guard clients[id]?.request.framed == false,
                    let limit = clients[id]?.request.limit,
                    let bytes = try io.read(id, limit: limit)
                else { continue }
                progress = true
                guard try clients[id]?.request.receive(bytes) == true else {
                    try close(id)
                    continue
                }
                if clients[id]?.request.framed == true {
                    clients[id]?.expiry = io.now.advanced(by: .seconds(10))
                }
            }
            return progress
        }

        func run(
            _ responses: VerifiedResources.Responses, completed: () throws -> Bool
        ) async throws {
            var delay = 4
            while true {
                try tick()
                try responses.source.checkActiveDelivery()
                // Full byte coverage does not substitute for native finality.
                if try completed() {
                    guard clients.values.allSatisfy({ $0.request.bytes.isEmpty }) else {
                        throw FoundationDownloadError.incomplete
                    }
                    return
                }
                let progress = try poll()
                if progress { delay = 4 }
                guard
                    let (id, client) = clients.filter({ $0.value.request.framed }).min(by: {
                        $0.value.order < $1.value.order
                    })
                else {
                    if !progress {
                        try await io.wait(.milliseconds(delay))
                        delay = min(64, delay * 2)
                    }
                    continue
                }
                let until = io.now.advanced(by: .seconds(10))
                var nextPoll = io.now.advanced(by: .milliseconds(20))
                try await responses.respond(to: client.request.bytes) { data in
                    let stall = io.now.advanced(by: .seconds(2))
                    while true {
                        try tick()
                        try responses.source.checkActiveDelivery()
                        guard io.now < until, io.now < stall, try completed() == false else {
                            throw Failure.stall
                        }
                        if io.now >= nextPoll {
                            _ = try poll(excluding: id)
                            nextPoll = io.now.advanced(by: .milliseconds(20))
                        }
                        if let count = try io.write(id, prefix: data) {
                            guard io.now < until, io.now < stall else { throw Failure.stall }
                            return count
                        }
                        try await io.wait(.milliseconds(4))
                    }
                }
                try close(id)
            }
        }
    }
}

extension FoundationManagedOriginalFLAC.VerifiedResources {
    fileprivate func checkActiveDelivery() throws {
        let owner = try lock.withLock {
            guard let files, sent != nil, !deliveryClosed, ContinuousClock.now < deadline else {
                throw FoundationDownloadError.cancelled
            }
            return files
        }
        try owner.checkOwner()
        try lock.withLock {
            guard files === owner, sent != nil, !deliveryClosed, ContinuousClock.now < deadline
            else { throw FoundationDownloadError.cancelled }
        }
    }

    // Created only by a successful pump. A direct resource read or a
    // completed response callback alone cannot establish native delivery.
    struct Delivery: Sendable {
        fileprivate let source: FoundationManagedOriginalFLAC.VerifiedResources

        func digest(for owner: FoundationManagedOriginalFLAC.VerifiedResources) throws -> Data {
            guard owner === source else { throw FoundationDownloadError.incomplete }
            return source.presentationDigest
        }
    }

    /// Takes sole ownership of the peer source. The two callbacks must be
    /// nonblocking. Failure or cancellation never produces a delivery receipt.
    @discardableResult func serve(
        _ io: any FoundationManagedOriginalFLAC.PeerIO,
        start: (FoundationManagedOriginalFLAC.Endpoint) throws -> Void,
        completed: () throws -> Bool
    ) async throws -> Delivery {
        let pump = FoundationManagedOriginalFLAC.Pump(io)
        var closed = false
        do {
            try await withResponses(port: io.port) { responses in
                try checkActiveDelivery()
                try start(responses.endpoint)
                try await pump.run(responses, completed: completed)
                closed = true
                guard pump.stop() else { throw FoundationDownloadError.cleanup }
            }
            try Task.checkCancellation()
            return Delivery(source: self)
        } catch {
            if !closed && !pump.stop() { throw FoundationDownloadError.cleanup }
            throw error
        }
    }
}

#if os(iOS)
    extension FoundationManagedOriginalFLAC {
        // No production issuer constructs a permit or activates this adapter.
        static func devicePeers(_ permit: FoundationNativeDownloadTransport.OriginalPermit) throws
            -> any PeerIO
        {
            try FLACLoopbackPeers()
        }
    }

    private final class FLACLoopbackPeers: FoundationManagedOriginalFLAC.PeerIO {
        private var listener: Int32
        let port: UInt16
        var now: ContinuousClock.Instant { .now }

        private static func configure(_ fd: Int32) throws {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                fcntl(fd, F_SETFL, O_NONBLOCK) == 0
            else { throw FoundationDownloadError.response }
        }

        fileprivate init() throws {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw FoundationDownloadError.response }
            var ready = false
            defer { if !ready { _ = Darwin.close(fd) } }
            try Self.configure(fd)
            var address = sockaddr_in()
            let size = socklen_t(MemoryLayout<sockaddr_in>.size)
            address.sin_len = UInt8(size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = 0
            var length = size
            let bound = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, size) == 0 && getsockname(fd, $0, &length) == 0
                }
            }
            guard bound, length == size, address.sin_family == sa_family_t(AF_INET),
                address.sin_addr.s_addr == inet_addr("127.0.0.1"), address.sin_port != 0,
                Darwin.listen(fd, 8) == 0
            else { throw FoundationDownloadError.response }
            port = UInt16(bigEndian: address.sin_port)
            listener = fd
            ready = true
        }

        deinit {
            if listener >= 0 { _ = Darwin.close(listener) }
        }

        private static func transient(_ code: Int32) -> Bool {
            code == EAGAIN || code == EWOULDBLOCK || code == EINTR
        }

        func take() throws -> Int32? {
            var peer = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let fd = withUnsafeMutablePointer(to: &peer) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listener, $0, &size)
                }
            }
            if fd < 0 && Self.transient(errno) { return nil }
            guard fd >= 0 else { throw FoundationDownloadError.response }
            var ready = false
            defer { if !ready { _ = Darwin.close(fd) } }
            var flag: Int32 = 1
            guard size == socklen_t(MemoryLayout<sockaddr_in>.size),
                peer.sin_family == sa_family_t(AF_INET), peer.sin_port != 0,
                peer.sin_addr.s_addr == inet_addr("127.0.0.1"),
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size))
                    == 0
            else { throw FoundationDownloadError.response }
            try Self.configure(fd)
            ready = true
            return fd
        }

        func read(_ id: Int32, limit: Int) throws -> Data? {
            guard (1...2048).contains(limit) else { throw FoundationDownloadError.response }
            var bytes = Data(count: limit)
            let count = bytes.withUnsafeMutableBytes {
                Darwin.recv(id, $0.baseAddress!, $0.count, 0)
            }
            if count < 0 {
                let code = errno
                if Self.transient(code) { return nil }
                if code == ECONNRESET { return Data() }
                throw FoundationDownloadError.response
            }
            return bytes.prefix(count)
        }

        func write(_ id: Int32, prefix: Data) throws -> Int? {
            guard (1...65_536).contains(prefix.count) else {
                throw FoundationDownloadError.response
            }
            let count = prefix.withUnsafeBytes { Darwin.send(id, $0.baseAddress!, $0.count, 0) }
            if count < 0 && Self.transient(errno) { return nil }
            guard count > 0 else { throw FoundationDownloadError.response }
            return count
        }

        func wait(_ delay: Duration) async throws { try await Task.sleep(for: delay) }

        func release(_ id: Int32) -> Bool { Darwin.close(id) == 0 }

        func stop() -> Bool {
            guard listener >= 0 else { return false }
            let fd = listener
            listener = -1
            return Darwin.close(fd) == 0
        }
    }
#endif

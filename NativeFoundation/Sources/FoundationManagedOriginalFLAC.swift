import CryptoKit
import Foundation
import os

/// Local packet copy only. The caller owns private staging and must discard every emitted
/// byte on failure. Neither a returned playlist nor a fragment grants delivery authority.
enum FoundationManagedOriginalFLAC {
    typealias Binding = FoundationJellyfinLibrary.ManagedOriginalBinding

    enum Failure: String, Error {
        case candidate, duration
        case limit, stall, shortInput, metadata, profile, badHeader, frameNumber, blockLength
        case headerCRC, subframe, residual, padding, frameCRC, packetSize, trailing, segment
    }
    private struct Limits {
        var sourceBytes = 512 * 1024 * 1024
        var metadataBytes = 8 * 1024 * 1024
        var outputBytes = 528 * 1024 * 1024
        var segmentBytes = 4 * 1024 * 1024
        var segments = 4096
        var packets = 200_000
        var reads = 1_000_000
        var deadline = ContinuousClock.now.advanced(by: .seconds(120))
        func check() throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.limit }
        }
    }

    /// A trusted decoder adapter must hash the exact immutable encoded input it reads,
    /// reject format changes, and yield only packed, interleaved signed stereo S16LE.
    /// Positions and durations are exact frames on the unedited source clock.
    struct DecodedPCM {
        enum Event {
            case samples(
                position: Int, frames: Int, leadingTrim: Int, trailingTrim: Int, bytes: Data)
            /// Only after successful native completion. Failures and stalls must throw.
            case completed
        }
        let encodedSHA256: Data
        let encodedBytes: Int
        let rate: Int
        let next: () async throws -> Event
    }

    enum PCMFailure: Error {
        case identity, format, timeline, buffer, incomplete, checksum, mismatch
    }

    struct Provisional {
        let frames, rate, channels, packets, fragments, inputBytes, outputBytes, bandwidth: Int
        let mediaPlaylist: Data
        let masterPlaylist: Data
        fileprivate let sourceSHA256, joinedSHA256, streamChecksum: Data
        fileprivate let joinedBytes: Int

        // Local consistency identifier only. Fixed-width fields bind both inputs
        // to the specific finite presentation without retaining paths or tokens.
        var presentationDigest: Data {
            var material = Data("FLAC-HLS-v1".utf8)
            material.append(sourceSHA256)
            material.append(joinedSHA256)
            material.append(contentsOf: SHA256.hash(data: masterPlaylist))
            material.append(contentsOf: SHA256.hash(data: mediaPlaylist))
            for value in [frames, rate, channels] {
                withUnsafeBytes(of: UInt64(value).bigEndian) { material.append(contentsOf: $0) }
            }
            return Data(SHA256.hash(data: material))
        }

        /// Compares all decoded bytes independent of buffer boundaries. The adapter owns
        /// cancellation and timeouts while blocked inside next(). No delivery authority.
        func verifyPCM(source: DecodedPCM, joined: DecodedPCM) async throws {
            let limits = Limits()
            try limits.check()
            guard source.encodedBytes == inputBytes, joined.encodedBytes == joinedBytes,
                source.encodedSHA256 == sourceSHA256, joined.encodedSHA256 == joinedSHA256
            else { throw PCMFailure.identity }
            guard source.rate == rate, joined.rate == rate else { throw PCMFailure.format }

            func fingerprint(_ stream: DecodedPCM, checkSource: Bool) async throws -> SHA256.Digest
            {
                var sha = SHA256()
                // STREAMINFO uses MD5 as an optional codec checksum, never as an identity.
                var checksum = Insecure.MD5()
                let hasChecksum = checkSource && streamChecksum.contains { $0 != 0 }
                var position = 0
                for _ in 0..<limits.reads {
                    try limits.check()
                    let event = try await stream.next()
                    try limits.check()
                    switch event {
                    case .completed:
                        guard position == frames else { throw PCMFailure.incomplete }
                        if hasChecksum && Data(checksum.finalize()) != streamChecksum {
                            throw PCMFailure.checksum
                        }
                        return sha.finalize()
                    case .samples(let start, let count, let leading, let trailing, let bytes):
                        guard start == position, leading == 0, trailing == 0 else {
                            throw PCMFailure.timeline
                        }
                        guard (1...262_144).contains(count), count <= frames - position,
                            bytes.count == count * 4
                        else { throw PCMFailure.buffer }
                        sha.update(data: bytes)
                        if hasChecksum { checksum.update(data: bytes) }
                        position += count
                    }
                }
                throw Failure.limit
            }

            let original = try await fingerprint(source, checkSource: true)
            let packaged = try await fingerprint(joined, checkSource: false)
            try limits.check()
            guard original == packaged else { throw PCMFailure.mismatch }
        }
    }

    static func checkCandidate(_ candidate: Binding.Candidate) throws {
        guard candidate.container == "flac", candidate.codec == "flac",
            candidate.channels == 2, candidate.bitDepth == 16,
            candidate.sampleRate == 44_100 || candidate.sampleRate == 48_000,
            candidate.sourceBytes > 0, candidate.sourceBytes <= Limits().sourceBytes
        else { throw Failure.candidate }
    }

    /// No unbound entry point. Pull must refer to the independently hashed local source.
    /// Only init.mp4 and numbered fragments are emitted before the final recheck.
    static func stage(
        packetsPerSegment: Int, expectedSHA256: Data,
        snapshot: (Binding.Phase) async throws -> Binding.Snapshot,
        validate: (Provisional) async throws -> Void = { _ in },
        pull: @escaping Binding.Pull, emitProvisional: (String, Data) throws -> Void
    ) async throws -> Provisional {
        let limits = Limits()
        let package = try await Binding.verify(
            expectedSHA256: expectedSHA256, snapshot: snapshot, validate: validate, pull: pull
        ) { candidate, read in
            try limits.check()
            try checkCandidate(candidate)
            return try write(
                packetsPerSegment: packetsPerSegment, limits: limits,
                candidate: candidate, sourceSHA256: expectedSHA256, pull: read,
                emit: emitProvisional)
        }
        try limits.check()
        return package
    }

    private struct Format {
        let info: Data
        let block, rate, total, smallest, largest: Int
        init(_ d: Data) throws {
            guard d.count == 34 else { throw Failure.metadata }
            func number(_ start: Int, _ end: Int) -> Int {
                d[start..<end].reduce(0) { ($0 << 8) | Int($1) }
            }
            info = d
            block = number(0, 2)
            smallest = number(4, 7)
            largest = number(7, 10)
            rate = number(10, 13) >> 4
            total = number(13, 18) & 0xf_ffff_ffff
            guard block >= 16, block <= 32768, block == number(2, 4),
                smallest >= 10, largest >= smallest, largest <= 262144,
                rate == 44100 || rate == 48000,
                (d[12] >> 1) & 7 == 1,
                number(12, 14) >> 4 & 31 == 15, total > 0, total <= rate * 7200
            else { throw Failure.profile }
        }
    }

    // The source returns a nonempty prefix of the requested length or nil for final EOF.
    private struct Input {
        let limits: Limits
        let pull: (Int) throws -> Data?
        var buf = Data()
        var index = 0, size = 0, calls = 0
        var end = false
        mutating func fill(_ n: Int) throws {
            guard n >= 0 && n <= 262144 else { throw Failure.limit }
            if index > 0 && (buf.count - index < n || index > 262144) {
                buf = Data(buf.dropFirst(index))
                index = 0
            }
            while !end && buf.count - index < n {
                try limits.check()
                calls += 1
                guard calls <= limits.reads else { throw Failure.limit }
                let request = min(65536, limits.sourceBytes - size + 1)
                guard let part = try pull(request) else {
                    end = true
                    break
                }
                guard !part.isEmpty else { throw Failure.stall }
                guard part.count <= request && part.count <= limits.sourceBytes - size else {
                    throw Failure.limit
                }
                size += part.count
                buf.append(part)
            }
        }
        mutating func take(_ n: Int) throws -> Data {
            try fill(n)
            guard buf.count - index >= n else { throw Failure.shortInput }
            defer { index += n }
            return Data(buf[index..<(index + n)])
        }
        mutating func header() throws -> Format {
            guard try take(4) == Data("fLaC".utf8) else { throw Failure.metadata }
            var metadata = 4
            var format: Format?
            for i in 0..<128 {
                let h = try take(4)
                let kind = h[0] & 127
                let size = h.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
                metadata += 4 + size
                guard metadata <= limits.metadataBytes else { throw Failure.limit }
                if i == 0 {
                    guard kind == 0 && size == 34 else { throw Failure.metadata }
                    format = try Format(take(34))
                } else {
                    guard (1...6).contains(kind) else { throw Failure.metadata }
                    var left = size
                    while left > 0 {
                        let n = min(left, 65536)
                        _ = try take(n)
                        left -= n
                    }
                }
                if h[0] >= 128, let format { return format }
            }
            throw Failure.metadata
        }
        mutating func packet(_ fmt: Format, _ number: Int, _ samples: Int) throws -> Data {
            try fill(fmt.largest)
            let start = index
            let length = try buf.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int in
                let slice = UnsafeRawBufferPointer(
                    rebasing: raw[start..<min(start + fmt.largest, raw.count)])
                var bits = Bits(bytes: slice)
                return try bits.frame(fmt, number, samples)
            }
            return try take(length)
        }
    }
    private static func crcTable(_ high: Int, _ poly: Int) -> [Int] {
        (0..<256).map { i in
            var r = i << high
            for _ in 0..<8 { r = (r << 1) ^ (r & (128 << high) == 0 ? 0 : poly) }
            return r
        }
    }
    private static let crc8 = crcTable(0, 0x107)
    private static let crc16 = crcTable(8, 0x18005)

    // Account for every coded bit to locate the CRC. No scanning for another sync word.
    private struct Bits {
        let bytes: UnsafeRawBufferPointer
        var bit = 0
        mutating func skip(_ n: Int) throws {
            guard n >= 0 && n <= bytes.count * 8 - bit else { throw Failure.shortInput }
            bit += n
        }
        mutating func read(_ n: Int) throws -> Int {
            guard n > 0 && n <= 24 && n <= bytes.count * 8 - bit else { throw Failure.shortInput }
            var left = n
            var value = 0
            while left > 0 {
                let width = min(left, 8 - (bit & 7))
                let shift = 8 - (bit & 7) - width
                value = (value << width) | (Int(bytes[bit / 8]) >> shift & ((1 << width) - 1))
                bit += width
                left -= width
            }
            return value
        }
        mutating func unary() throws -> Int {
            let start = bit
            while bit < bytes.count * 8 {
                let offset = bit & 7
                let byte = bytes[bit / 8] << offset
                if byte != 0 {
                    bit += byte.leadingZeroBitCount + 1
                    return bit - start - 1
                }
                bit += 8 - offset
            }
            throw Failure.shortInput
        }
        mutating func subframe(_ samples: Int, _ chanBits: Int) throws {
            guard try read(1) == 0 else { throw Failure.subframe }
            let type = try read(6)
            var wasted = 0
            if try read(1) == 1 { wasted = try unary() + 1 }
            let depth = chanBits - wasted
            guard depth > 0 else { throw Failure.subframe }
            if type == 0 {
                try skip(depth)
                return
            }
            if type == 1 {
                try skip(depth * samples)
                return
            }
            guard (8...12).contains(type) || type >= 32 else { throw Failure.subframe }
            let order = type >= 32 ? type - 31 : type - 8
            guard samples > order else { throw Failure.subframe }
            try skip(depth * order)
            if type >= 32 {
                let precision = try read(4) + 1
                let shift = try read(5)
                guard precision <= 15 && shift <= 15 else { throw Failure.subframe }
                try skip(order * precision)
            }
            let method = try read(2)
            let partitions = 1 << (try read(4))
            guard method <= 1 && samples % partitions == 0 && samples / partitions > order
            else { throw Failure.residual }
            let width = method + 4
            for i in 0..<partitions {
                let n = samples / partitions - (i == 0 ? order : 0)
                let parameter = try read(width)
                if parameter == (1 << width) - 1 {
                    let raw = try read(5)
                    try skip(n * raw)
                } else {
                    for _ in 0..<n {
                        let q = try unary()
                        guard q <= (0xffff_ffff >> parameter) else { throw Failure.residual }
                        try skip(parameter)
                    }
                }
            }
        }
        mutating func frame(_ f: Format, _ number: Int, _ samples: Int) throws -> Int {
            guard try read(16) == 0xfff8 else { throw Failure.badHeader }
            let sizeCode = try read(4)
            let rateCode = try read(4)
            let assignment = try read(4)
            let depth = try read(3)
            let reserved = try read(1)
            guard
                (assignment == 1 || (8...10).contains(assignment)) && (depth == 0 || depth == 4)
                    && reserved == 0
            else { throw Failure.badHeader }
            let first = try read(8)
            let leading = UInt8(~UInt8(first)).leadingZeroBitCount
            if leading == 0 {
                guard first == number else { throw Failure.frameNumber }
            } else {
                guard (2...4).contains(leading) else { throw Failure.frameNumber }
                var id = first & (127 >> leading)
                for _ in 1..<leading {
                    guard try read(2) == 2 else { throw Failure.frameNumber }
                    id = (id << 6) | (try read(6))
                }
                guard id == number && id >= [0, 0, 128, 2048, 65536][leading] else {
                    throw Failure.frameNumber
                }
            }
            let n: Int
            switch sizeCode {
            case 1: n = 192
            case 2...5: n = 576 << (sizeCode - 2)
            case 6: n = try read(8) + 1
            case 7: n = try read(16) + 1
            case 8...15: n = 256 << (sizeCode - 8)
            default: throw Failure.badHeader
            }
            guard n == samples else { throw Failure.blockLength }
            let rate: Int
            switch rateCode {
            case 0: rate = f.rate
            case 9: rate = 44100
            case 10: rate = 48000
            case 12: rate = try read(8) * 1000
            case 13: rate = try read(16)
            case 14: rate = try read(16) * 10
            default: throw Failure.badHeader
            }
            guard rate == f.rate else { throw Failure.badHeader }
            try skip(8)
            var crc = 0
            for i in 0..<(bit / 8) { crc = crc8[crc ^ Int(bytes[i])] }
            guard crc == 0 else { throw Failure.headerCRC }
            try subframe(n, assignment == 9 ? 17 : 16)
            try subframe(n, assignment == 8 || assignment == 10 ? 17 : 16)
            let pad = (8 - bit % 8) % 8
            if pad > 0 { guard try read(pad) == 0 else { throw Failure.padding } }
            try skip(16)
            let length = bit / 8
            guard length >= f.smallest && length <= f.largest else { throw Failure.packetSize }
            for i in 0..<length { crc = ((crc & 255) << 8) ^ crc16[(crc >> 8) ^ Int(bytes[i])] }
            guard crc == 0 else { throw Failure.frameCRC }
            return length
        }
    }

    private static func u(_ numbers: Int...) -> Data {
        var out = Data()
        for n in numbers { withUnsafeBytes(of: UInt32(n).bigEndian) { out.append(contentsOf: $0) } }
        return out
    }
    private static func box(_ name: String, _ payload: Data) -> Data {
        u(8 + payload.count) + Data(name.utf8) + payload
    }
    private static func full(_ name: String, _ body: Data, _ flags: Int = 0) -> Data {
        box(name, u(flags) + body)
    }
    private static func initialization(_ f: Format) -> Data {
        let matrix = u(65536, 0, 0, 0, 65536, 0, 0, 0, 1 << 30)
        var movie = u(0, 0, f.rate, 0, 65536, 1 << 24, 0, 0) + matrix
        movie.append(Data(count: 24))
        movie.append(u(2))
        let mvhd = full("mvhd", movie)
        let tkhd = full("tkhd", u(0, 0, 1, 0, 0, 0, 0, 0, 1 << 24) + matrix + u(0, 0), 7)
        let mdhd = full("mdhd", u(0, 0, f.rate, 0, 0x55c4_0000))
        let hdlr = full("hdlr", u(0, 0x736f_756e, 0, 0, 0) + Data("SoundHandler\0".utf8))
        let dinf = box("dinf", full("dref", u(1) + full("url ", Data(), 1)))
        let dfla = full("dfLa", u(0x8000_0022) + f.info)
        let entry = box("fLaC", u(0, 1, 0, 0, 0x0002_0010, 0, f.rate << 16) + dfla)
        var table = full("stsd", u(1) + entry)
        for name in ["stts", "stsc", "stsz", "stco"] {
            table.append(full(name, name == "stsz" ? u(0, 0) : u(0)))
        }
        let minf = box("minf", full("smhd", u(0)) + dinf + box("stbl", table))
        let trak = box("trak", tkhd + box("mdia", mdhd + hdlr + minf))
        let mvex = box("mvex", full("trex", u(1, 1, 0, 0, 0)))
        return box("ftyp", Data("iso6".utf8) + u(1) + Data("iso6mp41".utf8))
            + box("moov", mvhd + trak + mvex)
    }
    private static func fragment(
        _ number: Int, _ start: Int, _ count: Int, _ table: Data, _ payload: Data
    ) -> Data {
        let mfhd = full("mfhd", u(number))
        let tfhd = full("tfhd", u(1), 0x20000)
        let tfdt = full("tfdt", u(0, start), 1 << 24)
        func header(_ offset: Int) -> Data {
            let trun = full("trun", u(count, offset) + table, 0x301)
            return box("moof", mfhd + box("traf", tfhd + tfdt + trun))
        }
        return header(header(0).count + 8) + box("mdat", payload)
    }
    // A downloader may quantize each EXTINF separately. Put interior boundaries
    // on the shared 5 ms grid of 600, 1,000 and 90,000 Hz clocks. Keep the final
    // endpoint at nanosecond precision. No audio, tfdt or trun timestamps change.
    // Inputs are bounded by the validated STREAMINFO and segment limits.
    static func playlistBoundary(_ frame: Int, total: Int, rate: Int, groupFrames: Int) -> Int {
        if frame == total || groupFrames * 100 < rate {
            // At very small group sizes keep the exact grid so spans stay positive.
            return (frame * 1_000_000_000 + rate / 2) / rate
        }
        let point = (frame * 200 + rate / 2) / rate
        // Reserve against the lower neighbor at an exact half tick.
        let finalTicks = (total * 600 + (rate - 1) / 2) / rate
        // Three 600 Hz ticks per grid interval. Reserve at least one tick
        // even for a one-sample tail, without rounding the final endpoint.
        return min(point, (finalTicks - 1) / 3) * 5_000_000
    }

    static func playlistDecimal(_ ns: Int) -> String {
        let fraction = String(ns % 1_000_000_000)
        return String(ns / 1_000_000_000) + "." + String(repeating: "0", count: 9 - fraction.count)
            + fraction
    }
    // A catalog duration may have been rescaled to 100 ns ticks from a
    // microsecond or millisecond clock. Match only an actual representation
    // on one of those clocks. Never round the media or its receipt to match.
    static func matchesMetadataClock(_ ticks: Int, frames: Int, rate: Int) -> Bool {
        guard ticks > 0, frames > 0, frames <= 48_000 * 7200,
            rate == 44_100 || rate == 48_000
        else { return false }
        let numerator = frames * 10_000_000
        for unit in [1, 10, 10_000] where ticks.isMultiple(of: unit) {
            let divisor = rate * unit
            let reported = ticks / unit
            if unit > 1 && reported == numerator / divisor { return true }
            let low = (numerator + (divisor - 1) / 2) / divisor
            let high = (numerator + divisor / 2) / divisor
            if (low...high).contains(reported) { return true }
        }
        return false
    }

    private static func write(
        packetsPerSegment group: Int, limits l: Limits, candidate: Binding.Candidate,
        sourceSHA256: Data,
        pull: @escaping Binding.Pull, emit: (String, Data) throws -> Void
    ) throws -> Provisional {
        try l.check()
        guard (1...512).contains(group), (1...1_073_741_824).contains(l.sourceBytes),
            (1...16_777_216).contains(l.metadataBytes), (1...1_200_000_000).contains(l.outputBytes),
            (1...8_388_608).contains(l.segmentBytes), (1...8192).contains(l.segments),
            (1...500_000).contains(l.packets), (1...2_000_000).contains(l.reads)
        else { throw Failure.limit }
        var input = Input(limits: l, pull: pull)
        let f = try input.header()
        guard f.rate == candidate.sampleRate else { throw Failure.candidate }
        guard matchesMetadataClock(candidate.durationTicks, frames: f.total, rate: f.rate)
        else { throw Failure.duration }
        let packetCount = (f.total + f.block - 1) / f.block
        let segmentCount = (packetCount + group - 1) / group
        guard
            packetCount <= l.packets && segmentCount <= l.segments && f.block * group <= f.rate * 10
        else { throw Failure.limit }
        var joined = SHA256()
        var written = 0
        func send(_ name: String, _ data: Data) throws {
            try l.check()
            guard !data.isEmpty && data.count <= l.outputBytes - written else {
                throw Failure.limit
            }
            joined.update(data: data)
            try emit(name, data)
            written += data.count
            try l.check()
        }
        try send("init.mp4", initialization(f))
        var number = 0
        var position = 0
        var maxSpan = 0
        var peak = 0
        var mediaBytes = 0
        var smallest = Int.max
        var largest = 0
        var playlist = ""
        var boundary = 0
        for seg in 0..<segmentCount {
            let start = position
            let count = min(group, packetCount - number)
            var payload = Data()
            var table = Data()
            for _ in 0..<count {
                try l.check()
                let span = min(f.block, f.total - position)
                let bytes = try input.packet(f, number, span)
                guard bytes.count <= l.segmentBytes - payload.count else { throw Failure.segment }
                payload.append(bytes)
                table.append(u(span, bytes.count))
                smallest = min(smallest, bytes.count)
                largest = max(largest, bytes.count)
                number += 1
                position += span
            }
            let clip = fragment(seg + 1, start, count, table, payload)
            guard clip.count <= l.segmentBytes else { throw Failure.segment }
            let span = position - start
            maxSpan = max(maxSpan, span)
            // Conservative upper bound for any contiguous group, including short final clips.
            peak = max(peak, (clip.count * 8 * f.rate + span - 1) / span)
            let end = playlistBoundary(
                position, total: f.total, rate: f.rate, groupFrames: f.block * group)
            let ns = end - boundary
            guard ns > 0 else { throw Failure.segment }
            boundary = end
            // The advertised duration may be a little shorter than the audio.
            peak = max(peak, (clip.count * 8 * 1_000_000_000 + ns - 1) / ns)
            mediaBytes += clip.count
            let name = "\(seg).m4s"
            try send(name, clip)
            playlist += "#EXTINF:\(playlistDecimal(ns)),\n\(name)\n"
        }
        try input.fill(1)
        guard input.end && input.index == input.buf.count else { throw Failure.trailing }
        guard input.size == candidate.sourceBytes else { throw Failure.candidate }
        guard smallest == f.smallest && largest == f.largest else { throw Failure.packetSize }
        let target = (maxSpan + f.rate - 1) / f.rate
        let prefix =
            "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-TARGETDURATION:\(target)\n"
            + "#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-MAP:URI=\"init.mp4\"\n"
        let media = Data((prefix + playlist + "#EXT-X-ENDLIST\n").utf8)
        let average = (mediaBytes * 8 * f.rate + position - 1) / position
        let master =
            "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-STREAM-INF:BANDWIDTH=\(peak),AVERAGE-BANDWIDTH=\(average),CODECS=\"fLaC\"\nfinite.m3u8\n"
        let masterData = Data(master.utf8)
        let playlists = media.count + masterData.count
        guard playlists <= l.outputBytes - written else { throw Failure.limit }
        return Provisional(
            frames: position, rate: f.rate, channels: candidate.channels, packets: number,
            fragments: segmentCount,
            inputBytes: input.size, outputBytes: written + playlists, bandwidth: peak,
            mediaPlaylist: media, masterPlaylist: masterData,
            sourceSHA256: sourceSHA256, joinedSHA256: Data(joined.finalize()),
            streamChecksum: Data(f.info.suffix(16)), joinedBytes: written)
    }
}

extension FoundationManagedOriginalFLAC {
    /// Bounded local reads, exact until EOF. Return empty data for the one-byte
    /// EOF probe. The provider is responsible for interrupting blocked I/O.
    typealias ReadRange = @Sendable (Range<Int>) throws -> Data

    /// Never expose an unchecked range to a decoder. Bind each full page to the
    /// same bytes used for the writer digest. A failed read permanently revokes it.
    final class Pinned: Sendable {
        private static let size = 65_536
        let count: Int
        let digest: Data
        private let read: ReadRange
        private let pages: [SHA256.Digest]
        private let deadline: ContinuousClock.Instant
        private let state = OSAllocatedUnfairLock(initialState: State())

        private struct State: Sendable {
            var revoked = false
            var busy = false
            var reads = 0
        }

        fileprivate init(
            count: Int, expected: Data, deadline: ContinuousClock.Instant,
            read: @escaping ReadRange
        ) throws {
            guard count > 0, count <= 528 * 1024 * 1024 else { throw Failure.limit }
            self.count = count
            self.deadline = deadline
            self.read = read
            var sha = SHA256()
            var hashes: [SHA256.Digest] = []
            for start in stride(from: 0, to: count, by: Self.size) {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw Failure.limit }
                let range = start..<min(start + Self.size, count)
                let page = try Self.copy(read(range), count: range.count)
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw Failure.limit }
                hashes.append(SHA256.hash(data: page))
                sha.update(data: page)
            }
            digest = Data(sha.finalize())
            guard digest == expected, try read(count..<(count + 1)).isEmpty else {
                throw PCMFailure.identity
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.limit }
            pages = hashes
        }

        private static func copy(_ data: Data, count: Int) throws -> Data {
            guard count > 0, count <= size, data.count == count else { throw PCMFailure.identity }
            return data.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: count) }
        }

        func revoke() { state.withLock { $0.revoked = true } }

        func check() throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.limit }
            guard !state.withLock({ $0.revoked }) else { throw PCMFailure.identity }
        }

        /// One verified page suffix per call. Empty only at or beyond the bound.
        func chunk(offset: Int, maximum: Int) throws -> Data {
            do {
                try check()
                let admitted = state.withLock { state in
                    guard !state.busy, !state.revoked, state.reads < 1_000_000 else {
                        state.revoked = true
                        return false
                    }
                    state.busy = true
                    state.reads += 1
                    return true
                }
                guard admitted, offset >= 0, maximum > 0 else { throw PCMFailure.identity }
                var success = false
                defer {
                    state.withLock { [success] state in
                        if !success { state.revoked = true }
                        state.busy = false
                    }
                }
                guard offset < count else {
                    success = true
                    return Data()
                }
                let index = offset / Self.size
                let start = index * Self.size
                let range = start..<min(count, start + Self.size)
                let page = try Self.copy(read(range), count: range.count)
                guard SHA256.hash(data: page) == pages[index] else { throw PCMFailure.identity }
                let lower = offset - start
                let upper = lower + min(maximum, range.upperBound - offset)
                let result = page.subdata(in: lower..<upper)
                try check()
                success = true
                return result
            } catch {
                revoke()
                throw error
            }
        }
    }
}

extension FoundationManagedOriginalFLAC.Provisional {
    typealias FLAC = FoundationManagedOriginalFLAC

    func pin(
        source: @escaping FLAC.ReadRange, joined: @escaping FLAC.ReadRange,
        deadline: ContinuousClock.Instant = ContinuousClock.now.advanced(by: .seconds(120))
    ) throws -> (source: FLAC.Pinned, joined: FLAC.Pinned) {
        let deadline = min(deadline, ContinuousClock.now.advanced(by: .seconds(120)))
        let original = try FLAC.Pinned(
            count: inputBytes, expected: sourceSHA256, deadline: deadline, read: source)
        let packaged = try FLAC.Pinned(
            count: joinedBytes, expected: joinedSHA256, deadline: deadline, read: joined)
        return (original, packaged)
    }
}

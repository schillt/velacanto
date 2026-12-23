import AVFoundation
import AudioToolbox
import CoreMedia
import CryptoKit
import Foundation
import UniformTypeIdentifiers

extension FoundationManagedOriginalFLAC.Provisional {
    /// Local comparison only. Use bounded synchronous reads from private staging,
    /// never network or a callback that depends on the decoder queue. No playback,
    /// publication, session credentials or authority to deliver the result.
    func verifyNativePCM(
        source: @escaping FLAC.ReadRange, joined: @escaping FLAC.ReadRange,
        budget: Duration = .seconds(120)
    ) async throws {
        try Task.checkCancellation()
        guard budget > .zero, budget <= .seconds(120) else { throw FLAC.Failure.limit }
        let deadline = ContinuousClock.now.advanced(by: budget)
        do {
            let pair = try pin(source: source, joined: joined, deadline: deadline)
            let revoke: @Sendable () -> Void = {
                pair.source.revoke()
                pair.joined.revoke()
            }
            defer { revoke() }
            try await withTaskCancellationHandler {
                let decoder = try FLACSourceReader(pair.source, rate: rate, frames: frames)
                defer { decoder.close() }
                try await FLACJoinedReader.withPCM(
                    pair.joined, rate: rate, length: frames, deadline: deadline
                ) { output in
                    let original = FLAC.DecodedPCM(
                        encodedSHA256: pair.source.digest, encodedBytes: pair.source.count,
                        rate: rate
                    ) {
                        try decoder.next()
                    }
                    try await verifyPCM(source: original, joined: output)
                    try pair.source.check()
                }
            } onCancel: {
                revoke()
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw FLAC.Failure.limit }
        } catch {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw FLAC.Failure.limit }
            throw error
        }
    }
}

private typealias FLACPinnedBytes = FoundationManagedOriginalFLAC.Pinned
private typealias FLACDecodedPCM = FoundationManagedOriginalFLAC.DecodedPCM

private enum FLACReaderFailure: String, Error {
    case sourceOpen, wrap, sourceFormat, length, client, read, close
    case loader, requestBound, mime, track, compressedFormat, duration, start, complete
    case block, pcm, timing, trim, stalled, decoderEOF
}

// The callback context lives until the wrapped ExtAudioFile and AudioFile are
// both closed. Decoder ownership is serial, including its explicit close path.
private final class FLACSourceReader {
    private let bytes: FLACPinnedBytes
    private var file: AudioFileID?
    private var ext: ExtAudioFileRef?
    private var position = 0

    init(_ bytes: FLACPinnedBytes, rate: Int, frames: Int) throws {
        self.bytes = bytes
        try bytes.check()
        let raw = Unmanaged.passUnretained(bytes).toOpaque()
        let rc = AudioFileOpenWithCallbacks(
            raw,
            { raw, offset, wanted, buffer, actual in
                guard let context = raw as UnsafeMutableRawPointer?,
                    let target = buffer as UnsafeMutableRawPointer?,
                    let count = actual as UnsafeMutablePointer<UInt32>?
                else { return -50 }
                count.pointee = 0
                let pin = Unmanaged<FLACPinnedBytes>.fromOpaque(context).takeUnretainedValue()
                do {
                    try pin.check()
                    guard offset >= 0 else { throw FLACReaderFailure.read }
                    guard offset < Int64(pin.count) else { return noErr }
                    var cursor = Int(offset)
                    let end = cursor + min(Int(wanted), pin.count - cursor)
                    while cursor < end {
                        let data = try pin.chunk(offset: cursor, maximum: end - cursor)
                        guard !data.isEmpty else { throw FLACReaderFailure.read }
                        data.copyBytes(
                            to: target.advanced(by: cursor - Int(offset))
                                .assumingMemoryBound(to: UInt8.self), count: data.count)
                        cursor += data.count
                    }
                    count.pointee = UInt32(cursor - Int(offset))
                    return noErr
                } catch {
                    pin.revoke()
                    return -50
                }
            }, nil,
            { raw in
                guard let context = raw as UnsafeMutableRawPointer? else { return 0 }
                return Int64(
                    Unmanaged<FLACPinnedBytes>.fromOpaque(context).takeUnretainedValue().count)
            }, nil, kAudioFileFLACType, &file)
        guard rc == noErr, let file else { throw FLACReaderFailure.sourceOpen }
        guard ExtAudioFileWrapAudioFileID(file, false, &ext) == noErr, let ext else {
            throw FLACReaderFailure.wrap
        }
        var format = AudioStreamBasicDescription()
        let stride = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var size = stride
        guard
            ExtAudioFileGetProperty(ext, kExtAudioFileProperty_FileDataFormat, &size, &format)
                == noErr,
            size == stride, format.mFormatID == kAudioFormatFLAC, format.mChannelsPerFrame == 2,
            format.mSampleRate == Double(rate)
        else { throw FLACReaderFailure.sourceFormat }
        size = 8
        var length: Int64 = -1
        guard
            ExtAudioFileGetProperty(ext, kExtAudioFileProperty_FileLengthFrames, &size, &length)
                == noErr,
            size == 8, length == Int64(frames)
        else { throw FLACReaderFailure.length }
        var client = AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16,
            mReserved: 0)
        guard
            ExtAudioFileSetProperty(ext, kExtAudioFileProperty_ClientDataFormat, stride, &client)
                == noErr
        else { throw FLACReaderFailure.client }
        try bytes.check()
    }

    @discardableResult func close() -> Bool {
        let a = ext.map { ExtAudioFileDispose($0) } ?? noErr
        ext = nil
        let b = file.map { AudioFileClose($0) } ?? noErr
        file = nil
        return a == noErr && b == noErr
    }

    deinit { close() }

    func next() throws -> FLACDecodedPCM.Event {
        try bytes.check()
        guard let ext else { throw FLACReaderFailure.decoderEOF }
        var samples = Data(count: 16384)
        var n: UInt32 = 4096
        var size: UInt32 = 0
        let rc = samples.withUnsafeMutableBytes { ptr -> OSStatus in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(ptr.count), mData: ptr.baseAddress))
            let status = ExtAudioFileRead(ext, &n, &list)
            size = list.mBuffers.mDataByteSize
            return status
        }
        try bytes.check()
        guard rc == noErr, n <= 4096 else { throw FLACReaderFailure.read }
        if n == 0 {
            guard close() else { throw FLACReaderFailure.close }
            try bytes.check()
            return .completed
        }
        guard size == n * 4 else { throw FLACReaderFailure.read }
        defer { position += Int(n) }
        return .samples(
            position: position, frames: Int(n), leadingTrim: 0, trailingTrim: 0,
            bytes: Data(samples.prefix(Int(size))))
    }
}

// One generated, non-routable identifier. No fallback loader, file path,
// redirect, external resource reference, network fetch or player.
private final class FLACResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    let queue = DispatchQueue(label: "FLAC.LocalReader")
    let bytes: FLACPinnedBytes
    let url: URL
    private var requests = 0
    private var served = 0
    private var failure: FLACReaderFailure?

    init(_ bytes: FLACPinnedBytes) throws {
        guard let id = URL(string: "vela-flac-copy://local/" + UUID().uuidString + "/joined.mp4")
        else { throw FLACReaderFailure.loader }
        self.url = id
        self.bytes = bytes
    }

    static func window(start: Int64, current: Int64, length: Int, toEnd: Bool, count: Int) throws
        -> Range<Int>
    {
        guard start >= 0, start <= Int64(count), current >= start, current <= Int64(count),
            toEnd || length > 0
        else { throw FLACReaderFailure.requestBound }
        let end = toEnd ? count : Int(start) + min(length, count - Int(start))
        guard current <= Int64(end) else { throw FLACReaderFailure.requestBound }
        return Int(current)..<end
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
        do {
            try bytes.check()
            requests += 1
            guard requests <= 65_536, request.request.url == url, request.redirect == nil,
                request.contentInformationRequest != nil || request.dataRequest != nil
            else { throw FLACReaderFailure.loader }
            if request.isCancelled { return true }
            if let info = request.contentInformationRequest {
                let choices = [UTType.mpeg4Movie.identifier, UTType.mpeg4Audio.identifier]
                guard
                    let type = choices.first(where: {
                        info.allowedContentTypes?.contains($0) ?? true
                    })
                else { throw FLACReaderFailure.mime }
                info.contentType = type
                info.contentLength = Int64(bytes.count)
                info.isByteRangeAccessSupported = true
                // This immutable resource is already fully staged and pinned.
                // Allow AVFoundation to request local ranges without repeatedly
                // streaming the remaining file during metadata inspection.
                info.isEntireLengthAvailableOnDemand = true
            }
            if let data = request.dataRequest {
                let window = try Self.window(
                    start: data.requestedOffset, current: data.currentOffset,
                    length: data.requestedLength, toEnd: data.requestsAllDataToEndOfResource,
                    count: bytes.count)
                var cursor = window.lowerBound
                while cursor < window.upperBound {
                    if request.isCancelled { return true }
                    let n = try autoreleasepool { () throws -> Int in
                        let part = try bytes.chunk(
                            offset: cursor, maximum: window.upperBound - cursor)
                        guard !part.isEmpty, served <= 16 * bytes.count + 1_048_576 - part.count
                        else { throw FLACReaderFailure.requestBound }
                        data.respond(with: part)
                        return part.count
                    }
                    cursor += n
                    served += n
                    if request.isCancelled { return true }
                    guard data.currentOffset == Int64(cursor) else {
                        throw FLACReaderFailure.requestBound
                    }
                }
            }
            try bytes.check()
            if !request.isCancelled { request.finishLoading() }
        } catch {
            failure = error as? FLACReaderFailure ?? .loader
            bytes.revoke()
            if !request.isCancelled { request.finishLoading(with: error) }
        }
        return true
    }

    func finish() throws {
        try queue.sync {
            if let failure { throw failure }
            guard served > 0 else { throw FLACReaderFailure.loader }
            try bytes.check()
        }
    }
}

// Cancel may be delivered inside a resource-loader callback. Deny all further
// reads immediately. Never call back into AVFoundation under the lock or on
// the cancelling stack. Only cancellation crosses the normal reader task.
private final class FLACReadControl: @unchecked Sendable {
    private let bytes: FLACPinnedBytes
    private let asset: AVURLAsset
    private let lock = NSLock()
    private var reader: AVAssetReader?
    private var stopped = false

    init(_ bytes: FLACPinnedBytes, _ asset: AVURLAsset) {
        self.bytes = bytes
        self.asset = asset
    }

    func attach(_ value: AVAssetReader) throws {
        try lock.withLock {
            guard !stopped, reader == nil else { throw FLACReaderFailure.start }
            reader = value
        }
        try bytes.check()
    }

    func abort() {
        bytes.revoke()
        let first = lock.withLock {
            guard !stopped else { return false }
            stopped = true
            return true
        }
        guard first else { return }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let current = lock.withLock { reader }
            current?.cancelReading()
            asset.cancelLoading()
        }
    }
}

private enum FLACJoinedReader {
    static func frames(_ value: CMTime, _ rate: Int) throws -> Int {
        guard value.isNumeric, value.epoch == 0 else { throw FLACReaderFailure.timing }
        let scaled = CMTimeConvertScale(value, timescale: Int32(rate), method: .default)
        guard scaled.isNumeric, CMTimeCompare(scaled, value) == 0 else {
            throw FLACReaderFailure.timing
        }
        return Int(scaled.value)
    }

    static func event(_ b: CMSampleBuffer, rate: Int) throws -> FLACDecodedPCM.Event? {
        guard CMSampleBufferDataIsReady(b) else { throw FLACReaderFailure.block }
        let count = CMSampleBufferGetNumSamples(b)
        let size = CMSampleBufferGetTotalSampleSize(b)
        for key in [
            kCMSampleBufferAttachmentKey_TrimDurationAtStart,
            kCMSampleBufferAttachmentKey_TrimDurationAtEnd,
        ] {
            if let value = CMGetAttachment(b, key: key, attachmentModeOut: nil) {
                guard let dict = value as? NSDictionary,
                    try frames(CMTimeMakeFromDictionary(dict as CFDictionary), rate) == 0
                else { throw FLACReaderFailure.trim }
            }
        }
        if count == 0 && size == 0 { return nil }
        guard (1...262_144).contains(count), size == count * 4,
            let desc = CMSampleBufferGetFormatDescription(b),
            let f = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
            f.mFormatID == kAudioFormatLinearPCM, f.mSampleRate == Double(rate),
            f.mChannelsPerFrame == 2, f.mBitsPerChannel == 16, f.mBytesPerFrame == 4,
            f.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
            f.mFormatFlags
                & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian
                    | kAudioFormatFlagIsNonInterleaved) == 0,
            let block = CMSampleBufferGetDataBuffer(b), CMBlockBufferGetDataLength(block) == size
        else { throw FLACReaderFailure.pcm }
        let position = try frames(CMSampleBufferGetPresentationTimeStamp(b), rate)
        guard try frames(CMSampleBufferGetOutputPresentationTimeStamp(b), rate) == position,
            try frames(CMSampleBufferGetDuration(b), rate) == count,
            try frames(CMSampleBufferGetOutputDuration(b), rate) == count
        else { throw FLACReaderFailure.timing }
        var data = Data(count: size)
        let rc = data.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(
                block, atOffset: 0, dataLength: size, destination: $0.baseAddress!)
        }
        guard rc == noErr else { throw FLACReaderFailure.block }
        return .samples(
            position: position, frames: count, leadingTrim: 0, trailingTrim: 0, bytes: data)
    }

    static func withPCM(
        _ bytes: FLACPinnedBytes, rate: Int, length: Int, deadline: ContinuousClock.Instant,
        consume: (FLACDecodedPCM) async throws -> Void
    ) async throws {
        try bytes.check()
        let loader = try FLACResourceLoader(bytes)
        let asset = AVURLAsset(
            url: loader.url,
            options: [
                AVURLAssetReferenceRestrictionsKey: NSNumber(
                    value: AVAssetReferenceRestrictions.forbidAll.rawValue),
                AVURLAssetAllowsCellularAccessKey: false,
                AVURLAssetAllowsExpensiveNetworkAccessKey: false,
                AVURLAssetAllowsConstrainedNetworkAccessKey: false,
                AVURLAssetPreferPreciseDurationAndTimingKey: true,
            ])
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        let watch = FLACReadControl(bytes, asset)
        let timeout = Task.detached {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            watch.abort()
        }
        var finished = false
        defer {
            timeout.cancel()
            if !finished { watch.abort() }
            asset.resourceLoader.setDelegate(nil, queue: nil)
            withExtendedLifetime(loader) {}
        }
        try await withTaskCancellationHandler {
            try bytes.check()
            let protected = try await asset.load(.hasProtectedContent)
            guard !protected else { throw FLACReaderFailure.track }
            try bytes.check()
            let tracks = try await asset.load(.tracks)
            guard tracks.count == 1, let track = tracks.first, track.mediaType == .audio else {
                throw FLACReaderFailure.track
            }
            try bytes.check()
            let formats = try await track.load(.formatDescriptions)
            guard formats.count == 1, let desc = formats.first,
                CMFormatDescriptionGetMediaType(desc) == kCMMediaType_Audio,
                CMFormatDescriptionGetMediaSubType(desc) == kAudioFormatFLAC,
                let f = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
                f.mFormatID == kAudioFormatFLAC, f.mChannelsPerFrame == 2,
                f.mSampleRate == Double(rate)
            else { throw FLACReaderFailure.compressedFormat }
            try bytes.check()
            let duration = try await asset.load(.duration)
            guard try frames(duration, rate) == length else { throw FLACReaderFailure.duration }
            try bytes.check()
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(
                track: track,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                    AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ])
            guard reader.canAdd(output) else { throw FLACReaderFailure.start }
            let provider = reader.outputProvider(for: output)
            try watch.attach(reader)
            try reader.start()
            var eof = false
            let decoded = FLACDecodedPCM(
                encodedSHA256: bytes.digest, encodedBytes: bytes.count, rate: rate
            ) {
                guard !eof else { throw FLACReaderFailure.decoderEOF }
                for _ in 0...4 {
                    try bytes.check()
                    guard let sample = try await provider.next() else {
                        try bytes.check()
                        guard reader.status == .completed else { throw FLACReaderFailure.complete }
                        eof = true
                        return .completed
                    }
                    try bytes.check()
                    var result: FLACDecodedPCM.Event?
                    try sample.withUnsafeSampleBuffer { buffer in
                        result = try event(buffer, rate: rate)
                    }
                    if let result { return result }
                }
                throw FLACReaderFailure.stalled
            }
            try await consume(decoded)
            guard eof, reader.status == .completed else { throw FLACReaderFailure.complete }
            try loader.finish()
            try bytes.check()
        } onCancel: {
            watch.abort()
        }
        finished = true
    }
}

// Scoped to synchronous AudioToolbox calls. No URL or file path is supplied to
// the decoder. Closing the AudioFile before releasing its callbacks is required.
private final class OriginalAudioBytes {
    static let maximum = 64 * 1024 * 1024
    var data: Data
    init(_ data: Data) { self.data = data }

    static let read: AudioFile_ReadProc = { raw, offset, length, buffer, actual in
        guard let raw = raw as UnsafeMutableRawPointer?,
            let buffer = buffer as UnsafeMutableRawPointer?,
            let actual = actual as UnsafeMutablePointer<UInt32>?, offset >= 0
        else { return -50 }
        let data = Unmanaged<OriginalAudioBytes>.fromOpaque(raw).takeUnretainedValue().data
        actual.pointee = 0
        guard offset < Int64(data.count) else { return noErr }
        let n = min(data.count - Int(offset), Int(length))
        guard n > 0 else { return noErr }
        data.withUnsafeBytes { bytes in
            buffer.copyMemory(from: bytes.baseAddress!.advanced(by: Int(offset)), byteCount: n)
        }
        actual.pointee = UInt32(n)
        return noErr
    }

    static let size: AudioFile_GetSizeProc = { raw in
        guard let raw = raw as UnsafeMutableRawPointer? else { return 0 }
        return Int64(Unmanaged<OriginalAudioBytes>.fromOpaque(raw).takeUnretainedValue().data.count)
    }

}

private enum OriginalConversion {
    enum Failure: Error {
        case table, frameCount, sourceClock, readbackClock, tooLong, packetCoverage
        case open, wrap, inspect, format, client, decode, precision, create, write, close,
            mismatch
    }

    static func pcm(_ rate: Int, floating: Bool) -> AudioStreamBasicDescription {
        let width: UInt32 = floating ? 8 : 4
        return AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsPacked
                | (floating ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger),
            mBytesPerPacket: width, mFramesPerPacket: 1, mBytesPerFrame: width,
            mChannelsPerFrame: 2, mBitsPerChannel: width * 4, mReserved: 0)
    }

    static func access<T>(
        _ bytes: OriginalAudioBytes, hint: AudioFileTypeID,
        rate: Int, floating: Bool = false,
        run: (AudioFileID, ExtAudioFileRef) throws -> T
    ) throws -> T {
        typealias B = OriginalAudioBytes
        defer { withExtendedLifetime(bytes) {} }
        var handle: AudioFileID?
        let raw = Unmanaged.passUnretained(bytes).toOpaque()
        guard AudioFileOpenWithCallbacks(raw, B.read, nil, B.size, nil, hint, &handle) == noErr,
            let file = handle
        else { throw Failure.open }
        var wrapper: ExtAudioFileRef?
        var closed = false
        defer {
            if !closed {
                if let wrapper { ExtAudioFileDispose(wrapper) }
                AudioFileClose(file)
            }
        }
        guard ExtAudioFileWrapAudioFileID(file, false, &wrapper) == noErr, let ext = wrapper
        else { throw Failure.wrap }
        var format = pcm(rate, floating: floating)
        guard
            ExtAudioFileSetProperty(
                ext, kExtAudioFileProperty_ClientDataFormat,
                UInt32(MemoryLayout.size(ofValue: format)), &format) == noErr
        else { throw Failure.client }
        let result = try run(file, ext)
        let finished = ExtAudioFileDispose(ext)
        let status = AudioFileClose(file)
        closed = true
        guard finished == noErr && status == noErr else { throw Failure.close }
        return result
    }

    static func inspect(_ file: AudioFileID, codec: String, container: String, rate: Int) throws
        -> AudioFilePacketTableInfo?
    {
        var fmt = AudioStreamBasicDescription()
        var n = UInt32(MemoryLayout.size(ofValue: fmt))
        var kind: AudioFileTypeID = 0
        var width: UInt32 = 4
        guard AudioFileGetProperty(file, kAudioFilePropertyFileFormat, &width, &kind) == noErr,
            AudioFileGetProperty(file, kAudioFilePropertyDataFormat, &n, &fmt) == noErr,
            fmt.mChannelsPerFrame == 2, fmt.mSampleRate == Double(rate)
        else { throw Failure.inspect }
        let m4 = kind == kAudioFileM4AType || kind == kAudioFileMPEG4Type
        switch (container, codec) {
        case ("mp3", "mp3")
        where kind == kAudioFileMP3Type && fmt.mFormatID == kAudioFormatMPEGLayer3: break
        case ("m4a", "aac"), ("mp4", "aac"):
            guard m4 && fmt.mFormatID == kAudioFormatMPEG4AAC else { throw Failure.format }
        case ("m4a", "alac"), ("mp4", "alac"):
            guard
                m4 && fmt.mFormatID == kAudioFormatAppleLossless
                    && fmt.mFormatFlags == kAppleLosslessFormatFlag_16BitSourceData
            else { throw Failure.format }
        case ("wav", "pcm_s16le"), ("aiff", "pcm_s16be"):
            guard kind == (container == "wav" ? kAudioFileWAVEType : kAudioFileAIFFType),
                fmt.mFormatID == kAudioFormatLinearPCM, fmt.mBitsPerChannel == 16,
                fmt.mBytesPerFrame == 4, fmt.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
                (fmt.mFormatFlags & kAudioFormatFlagIsBigEndian != 0) == (container == "aiff")
            else { throw Failure.format }
        case ("flac", "flac") where kind == kAudioFileFLACType && fmt.mFormatID == kAudioFormatFLAC:
            break
        default: throw Failure.format
        }
        var table = AudioFilePacketTableInfo()
        n = UInt32(MemoryLayout.size(ofValue: table))
        if AudioFileGetProperty(file, kAudioFilePropertyPacketTableInfo, &n, &table) == noErr {
            guard n == UInt32(MemoryLayout.size(ofValue: table)),
                table.mNumberValidFrames > 0, table.mPrimingFrames >= 0,
                table.mRemainderFrames >= 0
            else { throw Failure.table }
            return table
        }
        if codec == "aac" { throw Failure.table }
        return nil
    }

    // A conflicting catalog estimate is never a reason to shorten or extend
    // audio. Only the independently bound, complete source can overrule it.
    static func proveDuration(
        _ source: Data, codec: String, container: String, rate: Int, decoded: Int,
        check: @Sendable () throws -> Void
    ) throws {
        let hint: AudioFileTypeID
        switch container {
        case "mp3": hint = kAudioFileMP3Type
        case "m4a": hint = kAudioFileM4AType
        case "mp4": hint = kAudioFileMPEG4Type
        case "wav": hint = kAudioFileWAVEType
        case "aiff": hint = kAudioFileAIFFType
        default: throw Failure.sourceClock
        }
        try access(OriginalAudioBytes(source), hint: hint, rate: rate, floating: true) { file, _ in
            let table = try inspect(file, codec: codec, container: container, rate: rate)
            if let table, table.mNumberValidFrames != Int64(decoded) { throw Failure.frameCount }
            let coded =
                decoded + Int(table?.mPrimingFrames ?? 0) + Int(table?.mRemainderFrames ?? 0)
            try source.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                if codec == "mp3" {
                    try proveMP3(raw, rate: rate, coded: coded, check: check)
                    return
                }
                let aac = codec == "aac"
                guard
                    (aac && table != nil && coded.isMultiple(of: 1024))
                        || (container == "wav" || container == "aiff") && coded == decoded
                else { throw Failure.sourceClock }
                let packets = aac ? coded / 1024 : decoded
                let payload = try payloadRange(raw, container: container, check: check)
                try provePackets(
                    file, bytes: raw, payload: payload, packets: packets,
                    aac: aac, check: check)
            }
        }
    }

    // MPEG-1 Layer III stereo. AudioToolbox may estimate the packet count
    // from bitrate without a seek table, so walk frame boundaries to EOF.
    private static func proveMP3(
        _ b: UnsafeRawBufferPointer, rate: Int, coded: Int, check: @Sendable () throws -> Void
    ) throws {
        let kbps = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
        var start = 0
        var end = b.count
        if b.count >= 10, b.prefix(3).elementsEqual("ID3".utf8) {
            guard (2...4).contains(b[3]), b[5] & 0x10 == 0, b[6..<10].allSatisfy({ $0 < 128 })
            else { throw Failure.packetCoverage }
            start = 10 + b[6..<10].reduce(0) { ($0 << 7) | Int($1) }
        }
        if end - start >= 128, b[(end - 128)..<(end - 125)].elementsEqual("TAG".utf8) {
            end -= 128
        }
        var p = start
        var packets = 0
        var declared: Int?
        while p < end {
            if packets.isMultiple(of: 128) { try check() }
            guard end - p >= 4, b[p] == 0xff, b[p + 1] == 0xfb,
                (b[p + 2] >> 2) & 3 == (rate == 44_100 ? 0 : 1),
                b[p + 3] >> 6 != 3, b[p + 3] & 3 != 2
            else { throw Failure.packetCoverage }
            let bitrate = kbps[Int(b[p + 2] >> 4)]
            let length = (144_000 * bitrate) / rate + Int((b[p + 2] >> 1) & 1)
            guard bitrate > 0, length <= end - p else { throw Failure.packetCoverage }
            // MPEG-1 stereo has 32 bytes of side information after the header.
            let tag = b[(p + 36)..<(p + 40)]
            if tag.elementsEqual("Xing".utf8) || tag.elementsEqual("Info".utf8) {
                guard p == start, b[(p + 40)..<(p + 43)].allSatisfy({ $0 == 0 }),
                    b[p + 43] & 0xf1 == 1
                else { throw Failure.packetCoverage }
                let flags = b[p + 43]
                let bytes = flags & 2 != 0
                let minimum =
                    48 + (bytes ? 4 : 0) + (flags & 4 != 0 ? 100 : 0)
                    + (flags & 8 != 0 ? 4 : 0)
                guard minimum <= length else { throw Failure.packetCoverage }
                declared = b[(p + 44)..<(p + 48)].reduce(0) { ($0 << 8) | Int($1) }
                if bytes {
                    let size = b[(p + 48)..<(p + 52)].reduce(0) { ($0 << 8) | Int($1) }
                    guard size == end - start else { throw Failure.packetCoverage }
                }
            } else {
                guard !tag.elementsEqual("VBRI".utf8) else { throw Failure.packetCoverage }
                packets += 1
            }
            p += length
        }
        guard p == end, packets > 0, declared == nil || declared == packets,
            packets * 1152 == coded
        else { throw Failure.packetCoverage }
    }

    // Only unfragmented, single-payload files qualify. No implicit offsets,
    // extension lengths, or guessed end positions.
    private static func payloadRange(
        _ b: UnsafeRawBufferPointer, container: String, check: @Sendable () throws -> Void
    ) throws -> Range<Int> {
        let wav = container == "wav"
        let aiff = container == "aiff"
        let pcm = wav || aiff
        func word(_ p: Int) -> Int {
            var value = 0
            for i in 0..<4 { value = (value << 8) | Int(b[p + (wav ? 3 - i : i)]) }
            return value
        }
        if pcm {
            guard b.count >= 12, b.prefix(4).elementsEqual((wav ? "RIFF" : "FORM").utf8),
                b[8..<12].elementsEqual((wav ? "WAVE" : "AIFF").utf8), word(4) == b.count - 8
            else { throw Failure.packetCoverage }
        }
        var p = pcm ? 12 : 0
        var payload: Range<Int>?
        var chunks = 0
        while p < b.count {
            try check()
            chunks += 1
            guard chunks <= 4096, b.count - p >= 8 else { throw Failure.packetCoverage }
            let length = pcm ? 8 + word(p + 4) : word(p)
            guard length >= 8, length <= b.count - p else { throw Failure.packetCoverage }
            let kind = b[(p + (pcm ? 0 : 4))..<(p + (pcm ? 4 : 8))]
            if kind.elementsEqual((wav ? "data" : (aiff ? "SSND" : "mdat")).utf8) {
                guard payload == nil, length > (aiff ? 16 : 8) else { throw Failure.packetCoverage }
                if aiff, word(p + 8) != 0 || word(p + 12) != 0 { throw Failure.packetCoverage }
                payload = (p + (aiff ? 16 : 8))..<(p + length)
            }
            if !pcm && kind.elementsEqual("moof".utf8) { throw Failure.packetCoverage }
            p += length + (pcm ? length % 2 : 0)
        }
        guard p == b.count, let payload else { throw Failure.packetCoverage }
        return payload
    }

    private static func provePackets(
        _ file: AudioFileID, bytes: UnsafeRawBufferPointer, payload: Range<Int>,
        packets: Int, aac: Bool, check: @Sendable () throws -> Void
    ) throws {
        var count: UInt64 = 0
        var width: UInt32 = 8
        guard packets > 0,
            AudioFileGetProperty(file, kAudioFilePropertyAudioDataPacketCount, &width, &count)
                == noErr, width == 8, count == UInt64(packets)
        else { throw Failure.packetCoverage }
        var packet = 0
        var offset = payload.lowerBound
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while packet < packets {
            try check()
            let requested = aac ? 1 : min(packets - packet, buffer.count / 4)
            var n = UInt32(requested)
            var size = UInt32(buffer.count)
            var desc = AudioStreamPacketDescription()
            let status = buffer.withUnsafeMutableBytes { raw in
                if aac {
                    return AudioFileReadPacketData(
                        file, false, &size, &desc, Int64(packet), &n, raw.baseAddress)
                }
                return AudioFileReadPacketData(
                    file, false, &size, nil, Int64(packet), &n, raw.baseAddress)
            }
            let length = Int(size)
            guard status == noErr, Int(n) == requested, length > 0, length <= buffer.count,
                length <= payload.upperBound - offset,
                buffer.prefix(length).elementsEqual(bytes[offset..<(offset + length)])
            else { throw Failure.packetCoverage }
            if aac {
                guard desc.mStartOffset == 0, desc.mDataByteSize == size,
                    desc.mVariableFramesInPacket == 0 || desc.mVariableFramesInPacket == 1024
                else { throw Failure.packetCoverage }
            } else if length != requested * 4 {
                throw Failure.packetCoverage
            }
            packet += requested
            offset += length
        }
        guard offset == payload.upperBound else { throw Failure.packetCoverage }
    }

    // The synchronous converter owns one temporary input chunk. Never give
    // the encoder the same frames twice when it requests several input buffers.
    private final class Feed: @unchecked Sendable {
        let pcm: AVAudioPCMBuffer
        var chunk = Data()
        var offset = 0
        var finished = false
        init(_ pcm: AVAudioPCMBuffer) { self.pcm = pcm }

        func supply(
            _ request: AVAudioPacketCount,
            _ state: UnsafeMutablePointer<AVAudioConverterInputStatus>
        ) -> AVAudioBuffer? {
            guard request > 0, offset < chunk.count, let output = pcm.int16ChannelData else {
                state.pointee = finished ? .endOfStream : .noDataNow
                return nil
            }
            let frames = min(Int(request), (chunk.count - offset) / 4)
            pcm.frameLength = AVAudioFrameCount(frames)
            chunk.copyBytes(
                to: UnsafeMutableRawBufferPointer(start: output[0], count: frames * 4),
                from: offset..<(offset + frames * 4))
            offset += frames * 4
            state.pointee = .haveData
            return pcm
        }
    }

    // The native codec emits bare FLAC packets. Assemble the seek-free stream
    // in memory, using measured packet bounds and the input PCM checksum.
    struct Encoder {
        private let feed: Feed
        private let converter: AVAudioConverter
        private let output: AVAudioCompressedBuffer
        private let rate: Int
        private var data = Data(count: 42)
        private var smallest = Int.max
        private var largest = 0
        private var block = 0
        private var md5 = Insecure.MD5()

        init(rate: Int) throws {
            guard
                let input = AVAudioFormat(
                    commonFormat: .pcmFormatInt16, sampleRate: Double(rate), channels: 2,
                    interleaved: true),
                let pcm = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4096),
                let format = AVAudioFormat(settings: [
                    AVFormatIDKey: kAudioFormatFLAC,
                    AVNumberOfChannelsKey: 2, AVSampleRateKey: Double(rate),
                    AVEncoderBitDepthHintKey: 16,
                ]),
                let writer = AVAudioConverter(from: input, to: format)
            else { throw Failure.create }
            self.rate = rate
            feed = Feed(pcm)
            converter = writer
            output = AVAudioCompressedBuffer(
                format: writer.outputFormat, packetCapacity: 1, maximumPacketSize: 262144)
        }

        mutating func push(_ ptr: UnsafeMutableRawPointer, frames: Int) throws {
            guard frames > 0, frames <= 4096 else { throw Failure.write }
            md5.update(bufferPointer: UnsafeRawBufferPointer(start: ptr, count: frames * 4))
            feed.chunk = Data(bytes: ptr, count: frames * 4)
            feed.offset = 0
            try pump()
            guard feed.offset == feed.chunk.count else { throw Failure.write }
        }
        private mutating func pump() throws {
            let reader = feed
            for _ in 0..<512 {
                var error: NSError?
                output.packetCount = 0
                output.byteLength = 0
                let status = converter.convert(to: output, error: &error) { n, state in
                    reader.supply(n, state)
                }
                if let error { throw error }
                if output.packetCount != 0 {
                    let bytes = Int(output.byteLength)
                    guard output.packetCount == 1, bytes >= 10, bytes <= 262144
                    else { throw Failure.write }
                    guard data.count <= OriginalAudioBytes.maximum - bytes else {
                        throw FoundationDownloadError.originalProblem(.size)
                    }
                    let ptr = output.data.assumingMemoryBound(to: UInt8.self)
                    guard ptr[0] == 0xff, ptr[1] == 0xf8 else { throw Failure.format }
                    if block == 0 {
                        guard ptr[4] == 0 else { throw Failure.format }
                        let code = Int(ptr[2] >> 4)
                        switch code {
                        case 1: block = 192
                        case 2...5: block = 576 << (code - 2)
                        case 6: block = Int(ptr[5]) + 1
                        case 7: block = 256 * Int(ptr[5]) + Int(ptr[6]) + 1
                        case 8...15: block = 256 << (code - 8)
                        default: throw Failure.format
                        }
                    }
                    data.append(ptr, count: bytes)
                    smallest = min(smallest, bytes)
                    largest = max(largest, bytes)
                }
                switch status {
                case .haveData: guard output.packetCount > 0 else { throw Failure.write }
                case .inputRanDry where !reader.finished: return
                case .endOfStream where reader.finished: return
                default: throw Failure.write
                }
            }
            throw Failure.write
        }

        mutating func finish(frames: Int) throws -> Data {
            feed.finished = true
            try pump()
            guard (16...32768).contains(block) else { throw Failure.write }
            let hi = UInt8(block >> 8)
            let lo = UInt8(truncatingIfNeeded: block)
            var header: [UInt8] = [0x66, 0x4c, 0x61, 0x43, 0x80, 0, 0, 34, hi, lo, hi, lo]
            for n in [smallest, largest] {
                header += [
                    UInt8(n >> 16), UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n),
                ]
            }
            let word =
                (UInt64(rate) << 44) | (UInt64(1) << 41) | (UInt64(15) << 36) | UInt64(frames)
            for i in (0..<8).reversed() {
                header.append(UInt8(truncatingIfNeeded: word >> (8 * i)))
            }
            header.append(contentsOf: md5.finalize())
            data.replaceSubrange(0..<42, with: header)
            return data
        }
    }

    static func decode(
        _ source: Data, codec: String, container: String, rate: Int,
        check: @Sendable () throws -> Void,
        emit: (UnsafeMutableRawPointer, Int) throws -> Void
    ) throws -> (valid: Int, packetFrames: Int?) {
        let hint: AudioFileTypeID
        switch container {
        case "mp3": hint = kAudioFileMP3Type
        case "m4a": hint = kAudioFileM4AType
        case "mp4": hint = kAudioFileMPEG4Type
        case "wav": hint = kAudioFileWAVEType
        case "aiff": hint = kAudioFileAIFFType
        case "flac": hint = kAudioFileFLACType
        default: throw Failure.format
        }
        return try access(OriginalAudioBytes(source), hint: hint, rate: rate, floating: true) {
            file, ext in
            let expected = try inspect(file, codec: codec, container: container, rate: rate)
            let lossy = codec == "mp3" || codec == "aac"
            var input = [Float](repeating: 0, count: 8192)
            var output = [Int16](repeating: 0, count: 8192)
            var total = 0
            while true {
                try check()
                var frames: UInt32 = 4096
                try input.withUnsafeMutableBytes { raw in
                    var buffers = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: 2, mDataByteSize: UInt32(raw.count),
                            mData: raw.baseAddress))
                    guard ExtAudioFileRead(ext, &frames, &buffers) == noErr, frames <= 4096,
                        frames == 0 || buffers.mBuffers.mDataByteSize == frames * 8
                    else { throw Failure.decode }
                }
                if frames == 0 { break }
                total += Int(frames)
                guard total <= rate * 60 * 20 else { throw Failure.tooLong }
                for i in 0..<(2 * Int(frames)) {
                    output[i] = try FoundationManagedOriginalFLAC.referenceSample(
                        input[i], lossy: lossy)
                }
                try output.withUnsafeMutableBytes { raw in
                    guard let pointer = raw.baseAddress else { throw Failure.decode }
                    try emit(pointer, Int(frames))
                }
            }
            guard total > 0 else { throw Failure.frameCount }
            guard let expected else { return (total, nil) }
            guard expected.mNumberValidFrames == Int64(total) else {
                throw codec == "flac" ? Failure.readbackClock : Failure.frameCount
            }
            // Only recognize the second clock when the table and the number of
            // packets independently account for every frame, including padding.
            guard lossy else { return (total, nil) }
            let coded = total + Int(expected.mPrimingFrames) + Int(expected.mRemainderFrames)
            let block = codec == "mp3" ? 1152 : 1024
            var count: UInt64 = 0
            var size = UInt32(MemoryLayout.size(ofValue: count))
            guard coded.isMultiple(of: block),
                AudioFileGetProperty(file, kAudioFilePropertyAudioDataPacketCount, &size, &count)
                    == noErr, size == 8, count == UInt64(coded / block)
            else { return (total, nil) }
            return (total, coded)
        }
    }
}

extension FoundationManagedOriginalFLAC {
    /// MP3 and AAC reconstruction can overshoot full scale. Round once and
    /// saturate only those peaks in the signed 16-bit reference. Reject nonfinite
    /// values and excursions beyond twice full scale (about 6 dB of headroom).
    /// Do not change gain or relax the exact check for lossless input or FLAC readback.
    static func referenceSample(_ value: Float, lossy: Bool) throws -> Int16 {
        guard value.isFinite, abs(value) <= 2 else { throw OriginalConversion.Failure.precision }
        let scaled = value * 32768
        if lossy {
            return Int16(clamping: Int(scaled.rounded(.toNearestOrEven)))
        }
        guard let exact = Int16(exactly: scaled) else { throw OriginalConversion.Failure.precision }
        return exact
    }

    /// The second read from pinned staging must match the original transfer.
    struct StagedOriginal {
        fileprivate let data: Data

        init(_ source: Data, bytes: Int, digest: Data) throws {
            guard bytes > 0, bytes <= OriginalAudioBytes.maximum,
                source.count == bytes, Data(SHA256.hash(data: source)) == digest
            else { throw Binding.Failure.substituted }
            data = source
        }
    }

    static func encodeOriginal(
        _ source: StagedOriginal, codec: String, container: String,
        rate: Int, durationTicks: Int, check: @escaping @Sendable () throws -> Void
    ) throws -> (flac: Data, frames: Int) {
        try encode(
            source.data, codec: codec, container: container, rate: rate,
            durationTicks: durationTicks, staged: true, check: check)
    }

    static func encodeOriginal(
        _ source: Data, codec: String, container: String,
        rate: Int, durationTicks: Int, check: @escaping @Sendable () throws -> Void
    ) throws -> (flac: Data, frames: Int) {
        try encode(
            source, codec: codec, container: container, rate: rate,
            durationTicks: durationTicks, staged: false, check: check)
    }

    private static func encode(
        _ source: Data, codec: String, container: String,
        rate: Int, durationTicks: Int, staged: Bool, check: @escaping @Sendable () throws -> Void
    ) throws -> (flac: Data, frames: Int) {
        typealias C = OriginalConversion
        try check()
        guard !source.isEmpty, source.count <= OriginalAudioBytes.maximum, codec != "flac",
            rate == 44_100 || rate == 48_000, (1...12_000_000_000).contains(durationTicks)
        else { throw Failure.candidate }
        var writer = try C.Encoder(rate: rate)
        var reference = SHA256()
        let (length, packetFrames) = try C.decode(
            source, codec: codec, container: container, rate: rate, check: check
        ) { pointer, frames in
            try check()
            reference.update(
                bufferPointer: UnsafeRawBufferPointer(start: pointer, count: frames * 4))
            try writer.push(pointer, frames: frames)
        }
        let output = try writer.finish(frames: length)
        try check()
        // Container durations may count encoder delay and padding. They are
        // only a consistency check, never permission to trim or pad decoded PCM.
        let tolerance = codec == "mp3" ? 2304 : (codec == "aac" ? 2048 : (rate + 999) / 1000)
        let packetClock =
            packetFrames.map {
                matchesMetadataClock(durationTicks, frames: $0, rate: rate)
            } ?? false
        if !packetClock && abs(durationTicks * rate - length * 10_000_000) > tolerance * 10_000_000
        {
            guard staged else { throw C.Failure.sourceClock }
            try C.proveDuration(
                source, codec: codec, container: container, rate: rate, decoded: length,
                check: check)
        }
        guard !output.isEmpty, output.count <= OriginalAudioBytes.maximum else {
            throw FoundationDownloadError.originalProblem(.size)
        }
        var verified = SHA256()
        let (count, _) = try C.decode(
            output, codec: "flac", container: "flac", rate: rate, check: check
        ) { pointer, frames in
            verified.update(
                bufferPointer: UnsafeRawBufferPointer(start: pointer, count: frames * 4))
        }
        try check()
        guard count == length, verified.finalize() == reference.finalize() else {
            throw C.Failure.mismatch
        }
        return (output, length)
    }
}

extension FoundationManagedOriginalFLAC {
    static func conversionError(_ error: Error, codec: String) -> FoundationDownloadError {
        if let known = error as? FoundationDownloadError { return known }
        if case Failure.duration = error { return .originalProblem(.timing) }
        guard let failure = error as? OriginalConversion.Failure else {
            return .originalProblem(.encoding)
        }
        switch failure {
        case .precision:
            return .originalProblem(codec == "mp3" || codec == "aac" ? .peak : .depth)
        case .table: return .originalProblem(.packetTable)
        case .frameCount: return .originalProblem(.decodedFrames)
        case .sourceClock: return .originalProblem(.sourceClock)
        case .packetCoverage: return .originalProblem(.sourceClock)
        case .readbackClock: return .originalProblem(.readbackClock)
        case .tooLong: return .originalProblem(.durationLimit)
        case .mismatch: return .originalProblem(.mismatch)
        case .create, .write, .close, .client: return .originalProblem(.encoding)
        case .open, .wrap, .inspect, .format, .decode: return .unsupportedManagedOriginalSource
        }
    }
}

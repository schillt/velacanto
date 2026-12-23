import AVFoundation
import CryptoKit
import Foundation
import XCTest
import os

@testable import VelacantoFoundation

final class FoundationDownloadTransportTests: XCTestCase {
    private let itemID = "00000000000000000000000000000001"
    private var track: FoundationItem {
        FoundationItem(id: itemID, title: "Fixture", subtitle: "", kind: .track, duration: 1)
    }
    private var session: FoundationSession {
        FoundationSession(
            serverURL: URL(string: "https://example.invalid")!, accessToken: "fixture-token",
            userID: "00000000000000000000000000000002", deviceID: "fixture-device")
    }
    private func library(container: String = "flac", codec: String = "flac", allowed: Bool = true)
        -> FoundationJellyfinLibrary
    {
        let id = itemID
        return FoundationJellyfinLibrary(session: session) { request in
            XCTAssertEqual(request.url?.path, "/Items/\(id)")
            let json = """
                {"Id":"\(id)","Type":"Audio","CanDownload":\(allowed),
                 "MediaSources":[{"Protocol":"File","Container":"\(container)","Size":123,
                    "MediaStreams":[{"Type":"Audio","Codec":"\(codec)"}]}]}
                """
            return (
                Data(json.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
    }

    func testSourceUsesVerifiedOriginalAndTransientHeaderAuthentication() async throws {
        let source = try await library().downloadSource(for: track)
        XCTAssertEqual(source.request.url?.path, "/Items/\(itemID)/Download")
        XCTAssertFalse(source.request.url!.absoluteString.contains("fixture-token"))
        XCTAssertEqual(
            URLComponents(url: source.request.url!, resolvingAgainstBaseURL: false)?.queryItems
                ?? [], [])
        XCTAssertTrue(
            source.request.value(forHTTPHeaderField: "Authorization")?.contains("fixture-token")
                == true)
        XCTAssertEqual(source.fileExtension, "flac")
        XCTAssertEqual(source.expectedBytes, 123)
        XCTAssertEqual(source.request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    }

    func testUnsupportedOriginalAndDeniedDownloadStayUnavailable() async {
        for library in [library(container: "ogg", codec: "opus"), library(allowed: false)] {
            do {
                _ = try await library.downloadSource(for: track)
                XCTFail("Ineligible originals must not fall back to transcoding")
            } catch { XCTAssertEqual(error as? FoundationDownloadError, .unsupported) }
        }
    }

    func testAmbiguousOriginalSourcesAreRejectedBeforeReturningDownloadRequest() async {
        let id = itemID
        let library = FoundationJellyfinLibrary(session: session) { request in
            XCTAssertEqual(request.url?.path, "/Items/\(id)")
            let json = """
                {"Id":"\(id)","Type":"Audio","CanDownload":true,
                 "MediaSources":[
                    {"Protocol":"File","Container":"flac","Size":123,
                     "MediaStreams":[{"Type":"Audio","Codec":"flac"}]},
                    {"Protocol":"File","Container":"mp3","Size":456,
                     "MediaStreams":[{"Type":"Audio","Codec":"mp3"}]}]}
                """
            return (
                Data(json.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        do {
            _ = try await library.downloadSource(for: track)
            XCTFail("An unqualified original endpoint must not guess between multiple sources")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .unsupported) }
    }

    func testNativePolicyRequiresExplicitCellularOptIn() {
        let wifi = FoundationDownloadTransport.configuration(allowsCellular: false)
        XCTAssertFalse(wifi.allowsCellularAccess)
        XCTAssertFalse(wifi.allowsExpensiveNetworkAccess)
        XCTAssertFalse(wifi.allowsConstrainedNetworkAccess)
        XCTAssertNil(wifi.urlCache)
        XCTAssertFalse(wifi.waitsForConnectivity)
        XCTAssertGreaterThan(wifi.timeoutIntervalForResource, 0)
        let cellular = FoundationDownloadTransport.configuration(allowsCellular: true)
        XCTAssertTrue(cellular.allowsCellularAccess)
        XCTAssertTrue(cellular.allowsExpensiveNetworkAccess)
    }

    func testReceiveBudgetRejectsForgedMetadataAndBoundsUnknownLengths() throws {
        XCTAssertThrowsError(
            try FoundationDownloadByteBudget(expectedBytes: Int64.max, availableBytes: 16)
        ) { XCTAssertEqual($0 as? FoundationDownloadError, .storage) }
        XCTAssertThrowsError(
            try FoundationDownloadByteBudget(expectedBytes: nil, availableBytes: 0)
        ) { XCTAssertEqual($0 as? FoundationDownloadError, .storage) }
        let unknown = try FoundationDownloadByteBudget(expectedBytes: nil, availableBytes: 16)
        XCTAssertNoThrow(try unknown.check(received: 16, announced: -1))
        XCTAssertThrowsError(try unknown.check(received: 17, announced: -1)) {
            XCTAssertEqual($0 as? FoundationDownloadError, .storage)
        }
        XCTAssertThrowsError(try unknown.check(received: 1, announced: Int64.max)) {
            XCTAssertEqual($0 as? FoundationDownloadError, .storage)
        }
    }

    func testNativeDelegateCancelsOversizedAnnouncedChunkedAndFalseLengths() throws {
        let budget = try FoundationDownloadByteBudget(expectedBytes: 4, availableBytes: 16)
        for (received, announced) in [(1, 5), (5, -1), (5, 1)] {
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let task = session.downloadTask(with: URL(string: "https://example.invalid/original")!)
            let delegate = FoundationDownloadDelegate(budget: budget) { _, _ in
                XCTFail("Rejected bytes must not be published as ordinary progress")
            }
            delegate.urlSession(
                session, downloadTask: task, didWriteData: 1,
                totalBytesWritten: Int64(received), totalBytesExpectedToWrite: Int64(announced))
            XCTAssertEqual(delegate.failure, .incomplete)
            XCTAssertNotEqual(task.state, .suspended)
            // A later callback cannot revive progress or erase the first budget failure.
            delegate.urlSession(
                session, downloadTask: task, didWriteData: 0,
                totalBytesWritten: 4, totalBytesExpectedToWrite: 4)
            XCTAssertEqual(delegate.failure, .incomplete)
        }
    }

    func testNativeDelegateAcceptsExactExpectedOriginal() throws {
        let budget = try FoundationDownloadByteBudget(expectedBytes: 4, availableBytes: 16)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: URL(string: "https://example.invalid/original")!)
        let progress = expectation(description: "Permitted original progress")
        let delegate = FoundationDownloadDelegate(budget: budget) { bytes, total in
            XCTAssertEqual(bytes, 4)
            XCTAssertEqual(total, 4)
            progress.fulfill()
        }
        delegate.urlSession(
            session, downloadTask: task, didWriteData: 4,
            totalBytesWritten: 4, totalBytesExpectedToWrite: 4)
        XCTAssertNil(delegate.failure)
        XCTAssertEqual(task.state, .suspended)
        wait(for: [progress], timeout: 1)
    }

    func testOversizedCompletedFileCannotBypassBudgetThroughInjectedLoader() async throws {
        let fixture = try DownloadFileFixture()
        defer { fixture.remove() }
        try Data(repeating: 0, count: 8_192).write(to: fixture.temporary)
        do {
            try await FoundationDownloadTransport.transfer(
                source: fixture.source, to: fixture.destination, allowsCellular: false,
                progress: { _, _ in },
                load: { _, _, _, _ in
                    (fixture.temporary, fixture.response(length: 8_192))
                }, validate: { _ in XCTFail("Oversized bytes must not reach native validation") })
            XCTFail("Injected loaders cannot publish oversized files")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .incomplete) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.temporary.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.path))
    }

    func testOriginalBeyondLocalFreeSpaceFailsBeforeNetworkLoad() async throws {
        let fixture = try DownloadFileFixture()
        defer { fixture.remove() }
        let source = FoundationDownloadSource(
            request: fixture.source.request, fileExtension: "m4a", expectedBytes: Int64.max)
        do {
            try await FoundationDownloadTransport.transfer(
                source: source, to: fixture.destination, allowsCellular: false,
                progress: { _, _ in },
                load: { _, _, _, _ in
                    XCTFail("Insufficient local space must stop before loading")
                    return (fixture.temporary, fixture.response())
                }, validate: { _ in XCTFail("No file may be promoted") })
            XCTFail("Server metadata cannot enlarge the local storage budget")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .storage) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.path))
    }

    func testTransferStagesOriginalAndPassesNativeConnectionPolicy() async throws {
        let fixture = try DownloadFileFixture()
        defer { fixture.remove() }
        try await FoundationDownloadTransport.transfer(
            source: fixture.source, to: fixture.destination, allowsCellular: false,
            progress: { _, _ in },
            load: { request, cellular, budget, progress in
                XCTAssertFalse(cellular)
                XCTAssertEqual(budget.maximumBytes, 4)
                XCTAssertFalse(request.allowsCellularAccess)
                XCTAssertFalse(request.allowsExpensiveNetworkAccess)
                progress(4, 4)
                return (fixture.temporary, fixture.response())
            },
            validate: { url in
                XCTAssertEqual(url, fixture.destination)
                XCTAssertEqual(try Data(contentsOf: url), Data([1, 2, 3, 4]))
            })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.temporary.path))
        XCTAssertEqual(
            try fixture.destination.resourceValues(forKeys: [.isExcludedFromBackupKey])
                .isExcludedFromBackup, true)
    }

    func testUnverifiedResponseAndTruncatedBytesNeverBecomeReady() async throws {
        for responseCase in 0..<3 {
            let fixture = try DownloadFileFixture()
            defer { fixture.remove() }
            let response = fixture.response(
                status: responseCase == 0 ? 302 : 200,
                url: responseCase == 1 ? URL(string: "https://elsewhere.invalid/file") : nil,
                length: responseCase == 2 ? 5 : 4)
            do {
                try await FoundationDownloadTransport.transfer(
                    source: fixture.source, to: fixture.destination, allowsCellular: false,
                    progress: { _, _ in }, load: { _, _, _, _ in (fixture.temporary, response) },
                    validate: { _ in XCTFail("Rejected response must not reach validation") })
                XCTFail("Unverified download must fail")
            } catch {
                XCTAssertEqual(
                    error as? FoundationDownloadError, responseCase == 2 ? .incomplete : .response)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.temporary.path))
        }
    }

    func testMetadataSizeMismatchRemovesPartialFile() async throws {
        let fixture = try DownloadFileFixture()
        defer { fixture.remove() }
        let source = FoundationDownloadSource(
            request: fixture.source.request, fileExtension: "m4a", expectedBytes: 7)
        do {
            try await FoundationDownloadTransport.transfer(
                source: source, to: fixture.destination, allowsCellular: false,
                progress: { _, _ in },
                load: { _, _, _, _ in (fixture.temporary, fixture.response()) }, validate: { _ in })
            XCTFail("Server metadata length must be honored")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .incomplete) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.temporary.path))
    }

    func testCancellationAndCorruptionRemoveStaging() async throws {
        for cancelled in [true, false] {
            let fixture = try DownloadFileFixture()
            defer { fixture.remove() }
            do {
                try await FoundationDownloadTransport.transfer(
                    source: fixture.source, to: fixture.destination, allowsCellular: false,
                    progress: { _, _ in },
                    load: { _, _, _, _ in (fixture.temporary, fixture.response()) },
                    validate: { _ in
                        if cancelled { throw CancellationError() }
                        throw FoundationDownloadError.incomplete
                    })
                XCTFail("Incomplete downloads must remain unavailable")
            } catch {
                XCTAssertEqual(
                    error as? FoundationDownloadError, cancelled ? .cancelled : .incomplete)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.path))
        }
    }

    func testNativeAssetValidationAcceptsFinitePCMOriginal() async throws {
        let fixture = try DownloadFileFixture()
        defer { fixture.remove() }
        let audio = fixture.root.appendingPathComponent("synthetic.wav")
        var bytes = Data("RIFF".utf8)
        func word(_ value: UInt32) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { bytes.append(contentsOf: $0) }
        }
        func short(_ value: UInt16) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { bytes.append(contentsOf: $0) }
        }
        word(1636)
        bytes.append(Data("WAVEfmt ".utf8))
        word(16)
        short(1)
        short(1)
        word(8000)
        word(16000)
        short(2)
        short(16)
        bytes.append(Data("data".utf8))
        word(1600)
        bytes.append(Data(repeating: 0, count: 1600))
        try bytes.write(to: audio)
        try await FoundationDownloadTransport.validateAsset(audio)
    }

    func testNativeAssetValidationRejectsSyntheticGarbage() async throws {
        let fixture = try DownloadFileFixture()
        defer { fixture.remove() }
        do {
            try await FoundationDownloadTransport.validateAsset(fixture.temporary)
            XCTFail("Garbage must not be promoted to ready audio")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .incomplete) }
    }
    #if DEBUG
        func testNativeRenditionDiagnosticReportsOnlyBoundedShapeAndRecognizedErrors() {
            let secret = "https://private.invalid/media?api_key=never-log-this"
            let underlying = NSError(
                domain: NSOSStatusErrorDomain, code: -12780,
                userInfo: [NSLocalizedDescriptionKey: secret, NSFilePathErrorKey: secret])
            let error = NSError(
                domain: AVFoundationErrorDomain, code: -11800,
                userInfo: [NSLocalizedDescriptionKey: secret, NSUnderlyingErrorKey: underlying])
            let diagnostic = FoundationConvertedDownload.RenditionDiagnostic(
                stage: .readerInit, readable: false, audioTracks: 1, videoTracks: 0,
                formats: 100, sawPacket: false)
            let event = diagnostic.failure(error)
            XCTAssertEqual(
                event,
                "download.native stage=rendition.inspect substage=readerInit outcome=failed readable=no audioTracks=1 videoTracks=0 formats=2 sawPacket=0 domain=AVFoundation code=-11800 underlyingDomain=OSStatus underlyingCode=-12780"
            )
            for value in [secret, "private.invalid", "api_key", "never-log-this"] {
                XCTAssertFalse(event.contains(value))
            }
            let unknown = diagnostic.failure(
                NSError(domain: secret, code: 123, userInfo: [NSLocalizedDescriptionKey: secret]))
            XCTAssertTrue(
                unknown.hasSuffix("domain=other code=0 underlyingDomain=other underlyingCode=0"))
            XCTAssertFalse(unknown.contains(secret))
        }
    #endif
}

final class FoundationDownloadQualityTests: XCTestCase {
    func testManagedOriginalFLACRejectsUnboundMetadataBeforeFactory() throws {
        typealias Request = FoundationNativeDownloadTransport.OriginalRequest
        let (_, directory) = try stagingRoot("original523")
        let id =
            "dev.novoluxor.velacanto.offline." + directory.lastPathComponent + "."
            + UUID().uuidString
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: id, trackID: "track")
        try Request(trackID: "track", title: "Music", artwork: nil).validate(for: store)
        for request in [
            Request(trackID: "other", title: "Music", artwork: nil),
            Request(trackID: "track", title: " ", artwork: nil),
            Request(trackID: "track", title: "Music\n", artwork: nil),
            Request(trackID: "track", title: "Music", artwork: Data([0])),
            Request(
                trackID: "track", title: "Music",
                artwork: Data(count: FoundationCurrentArtwork.maximumBytes + 1)),
        ] {
            XCTAssertThrowsError(try request.validate(for: store))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.receiptURL.path))
    }

    func testManagedOriginalFLACPeerFramingSeparatesSilenceFromPartialEOF() throws {
        var silent = FLACStage.RequestBuffer()
        XCTAssertFalse(try silent.receive(Data()))
        XCTAssertFalse(silent.framed)
        var partial = FLACStage.RequestBuffer()
        XCTAssertTrue(try partial.receive(Data("GET ".utf8)))
        XCTAssertThrowsError(try partial.receive(Data()))
        let endpoint = try FLACStage.Endpoint(port: 49_157)
        let input = requestBytes(endpoint)
        for split in 1..<input.count {
            var reader = FLACStage.RequestBuffer()
            XCTAssertTrue(try reader.receive(input.prefix(split)))
            XCTAssertFalse(reader.framed)
            XCTAssertTrue(try reader.receive(input.dropFirst(split)))
            XCTAssertTrue(reader.framed)
            XCTAssertEqual(try endpoint.parse(reader.bytes).name, "0.m4s")
            XCTAssertThrowsError(try reader.receive(input))
        }
        var pipeline = FLACStage.RequestBuffer()
        XCTAssertThrowsError(try pipeline.receive(input + input))
    }

    func testManagedOriginalFLACPeerFramingBoundsEachReadAndTotalBytes() throws {
        var reader = FLACStage.RequestBuffer()
        XCTAssertThrowsError(try reader.receive(Data(repeating: 65, count: 2049)))
        for _ in 0..<7 {
            XCTAssertTrue(try reader.receive(Data(repeating: 65, count: 2048)))
        }
        XCTAssertTrue(try reader.receive(Data(repeating: 65, count: 2044)))
        XCTAssertEqual(reader.limit, 4)
        var malformed = reader
        XCTAssertThrowsError(try malformed.receive(Data(repeating: 65, count: 4)))
        XCTAssertTrue(try reader.receive(Data([13, 10, 13, 10])))
        XCTAssertTrue(reader.framed)
        XCTAssertEqual(reader.bytes.count, 16_384)
    }

    func testManagedOriginalFLACPeerFramingByteAtATimeAtLimit() throws {
        var reader = FLACStage.RequestBuffer()
        var bytes = Data(repeating: 65, count: 16_380)
        bytes.append(contentsOf: [13, 10, 13, 10])
        for byte in bytes {
            guard !reader.framed, try reader.receive(Data([byte])) else {
                return XCTFail("Premature completion")
            }
        }
        XCTAssertTrue(reader.framed)
        XCTAssertEqual(reader.bytes, bytes)
    }

    private func requestBytes(
        _ endpoint: FLACStage.Endpoint, name: String = "0.m4s", method: String = "GET",
        headers: String = ""
    ) -> Data {
        Data(
            ("\(method) \(endpoint.prefix)\(name) HTTP/1.1\r\nHost: \(endpoint.host)\r\n"
                + headers + "\r\n").utf8)
    }

    func testManagedOriginalFLACResponsePlanAndExactRanges() throws {
        let endpoint = try FLACStage.Endpoint(port: 49_157)
        XCTAssertEqual(endpoint.host, "127.0.0.1:49157")
        XCTAssertEqual(endpoint.prefix.utf8.count, 66)
        XCTAssertNotEqual(try FLACStage.Endpoint(port: 49_157).prefix, endpoint.prefix)
        XCTAssertThrowsError(try FLACStage.Endpoint(port: 0))
        let info = FLACStage.VerifiedResources.Info(length: 101_685, mime: "audio/mp4")
        for (raw, expected) in [
            ("0-0", 0..<1), ("1-3", 1..<4), ("65535-", 65_535..<101_685),
            ("101684-9223372036854775807", 101_684..<101_685),
        ] {
            for method in ["GET", "HEAD"] {
                let data = requestBytes(
                    endpoint, method: method,
                    headers: "rAnGe: bytes=\(raw)\r\nContent-Length: 0\r\n")
                let response = try endpoint.parse(data).plan(info)
                let header = String(decoding: response.header, as: UTF8.self)
                XCTAssertTrue(header.hasPrefix("HTTP/1.1 206 Partial Content\r\n"))
                XCTAssertTrue(header.contains("Content-Length: \(expected.count)\r\n"))
                XCTAssertTrue(
                    header.contains(
                        "Content-Range: bytes \(expected.lowerBound)-\(expected.upperBound - 1)/101685\r\n"
                    ))
                XCTAssertTrue(header.hasSuffix("Connection: close\r\n\r\n"))
                XCTAssertEqual(response.body, method == "GET" ? expected : nil)
            }
        }
        let playlist = try endpoint.parse(requestBytes(endpoint, name: "finite.m3u8"))
        let response = try playlist.plan(.init(length: 123, mime: "application/vnd.apple.mpegurl"))
        XCTAssertEqual(response.body, 0..<123)
        XCTAssertTrue(String(decoding: response.header, as: UTF8.self).hasPrefix("HTTP/1.1 200 OK"))
        XCTAssertThrowsError(try playlist.plan(info))
    }

    func testManagedOriginalFLACResponseRefusesForeignAndAmbiguousRequests() throws {
        let endpoint = try FLACStage.Endpoint(port: 49_157)
        let good = requestBytes(endpoint)
        let route = "GET " + endpoint.prefix + "0.m4s HTTP/1.1\r\n"
        for input in [
            Data(), good.dropLast(), good + good, good + Data([0]),
            Data((route + "Host: localhost:49157\r\n\r\n").utf8),
            Data((route + "Host: 127.0.0.1:49158\r\n\r\n").utf8),
            Data(
                ("GET http://\(endpoint.host)\(endpoint.prefix)0.m4s HTTP/1.1\r\n"
                    + "Host: \(endpoint.host)\r\n\r\n").utf8),
            requestBytes(try FLACStage.Endpoint(port: 49_157)),
            requestBytes(endpoint, method: "POST"),
            requestBytes(
                endpoint, headers: "Accept: " + String(repeating: "A", count: 16_384) + "\r\n"),
        ] {
            XCTAssertThrowsError(try endpoint.parse(input))
        }
        for name in [
            "", "../init.mp4", "init.mp4?token", "%30.m4s", "00.m4s", "4096.m4s", "a.m4s", "1.M4S",
        ] {
            XCTAssertThrowsError(try endpoint.parse(requestBytes(endpoint, name: name)))
        }
        for invalid in [
            "Host: \(endpoint.host)", "Transfer-Encoding: chunked", "Content-Length: 1",
            "Authorization: private", "Proxy-Authorization: private", "Cookie: private",
            "Connection: Upgrade", "Range: bytes=1-\r\nrange: bytes=2-", " Accept: *",
            "Accept: text\nRange: bytes=1-", "Accept: *\r\n\r\nUser-Agent: extra",
        ] {
            XCTAssertThrowsError(
                try endpoint.parse(requestBytes(endpoint, headers: invalid + "\r\n")))
        }
    }

    func testManagedOriginalFLACResponseRejectsInvalidRanges() throws {
        let endpoint = try FLACStage.Endpoint(port: 49_157)
        for raw in [
            "", "0", "-1", "4-2", "0--", "1-2,4-5", "6-", "0-9223372036854775808",
            "+1-2", "1-+2", "0-1 2",
        ] {
            let input = requestBytes(endpoint, headers: "Range: bytes=\(raw)\r\n")
            XCTAssertThrowsError(
                try endpoint.parse(input).plan(.init(length: 6, mime: "audio/mp4")))
        }
    }

    func testManagedOriginalFLACDamagedColdBindingPreservesOtherFiles() async throws {
        let (_, directory) = try stagingRoot("damaged")
        let data = Data([7, 5, 2])
        try data.write(to: directory.appendingPathComponent("good.bin"))
        let digest = try FoundationDownloadStorage.digest(
            directory.appendingPathComponent("good.bin"))
        let body = """
            {"version":3,"owners":[],"allowsCellular":false,"files":{
              "local":{"name":"good.bin","bytes":3,"digest":"\(digest)"},
              "bad":{"name":"original-1.movpkg","bytes":1,"digest":"","original":42},
              "missing":{"name":"original-2.movpkg","bytes":1,"digest":""}
            }}
            """
        let decoded = try FoundationDownloadStorage.decodeManifest(Data(body.utf8))
        XCTAssertNil(decoded.files["bad"]?.original?.record)
        XCTAssertEqual(decoded.files["bad"]?.requiresOriginalCheck, true)
        XCTAssertEqual(decoded.files["missing"]?.requiresOriginalCheck, true)
        XCTAssertEqual(decoded.files["local"]?.requiresOriginalCheck, false)
        let accepted = try await FoundationDownloadStorage.verifiedFiles(
            decoded.files, directory: directory)
        XCTAssertEqual(Set(accepted.keys), ["local"])
        let roundTrip = try FoundationDownloadStorage.decodeManifest(JSONEncoder().encode(decoded))
        XCTAssertEqual(roundTrip.files, decoded.files)
    }

    func testManagedOriginalFLACColdBindingSeparatesTrackTaskAndClock() throws {
        typealias Binding = FoundationDownloadManifest.File.Original
        func proof(_ id: String, _ task: Int, _ frames: Int) throws -> Binding {
            let receipt = FoundationNativeAllocationStore.Receipt(
                scope: "test", sessionIdentifier: "session", taskIdentifier: task, trackID: id,
                nativeURL: nil, phase: .reserved)
            return try Binding(
                timeline: .init(frames: frames, rate: 48_000, channels: 2),
                name: "original-test.movpkg", bytes: 1024, receipt: receipt)
        }
        let original = try proof("a", 7, 96_017)
        let decoded = try JSONDecoder().decode(Binding.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
        XCTAssertNotEqual(try proof("a", 7, 96_018), original)
        XCTAssertNotEqual(try proof("b", 7, 96_017), original)
        XCTAssertNotEqual(try proof("a", 8, 96_017), original)
        XCTAssertFalse(Offline.Timeline(frames: Int.max, rate: Int.max, channels: 2).isSupported)
    }

    func testManagedOriginalFLACDeliveryBindingSeparatesSourceAndReceipt() async throws {
        typealias Original = FoundationDownloadManifest.File.Original
        func stage(_ raw: Data) async throws -> (Data, Data) {
            var joined = Data()
            let result = try await stageTinyFLAC(raw, library: flacStageLibrary(bytes: raw.count)) {
                _, part in joined.append(part)
            }
            return (result.presentationDigest, joined)
        }
        let first = try await stage(tinyFLAC)
        var padded = tinyFLAC
        padded[4] = 0
        padded.insert(contentsOf: [0x81, 0, 0, 1, 0], at: 42)
        let second = try await stage(padded)
        XCTAssertEqual(first.1, second.1)
        XCTAssertEqual(first.0.count, 32)
        XCTAssertNotEqual(first.0, second.0)

        func proof(_ digest: Data?, task: Int = 7) throws -> Original {
            let receipt = FoundationNativeAllocationStore.Receipt(
                scope: "test", sessionIdentifier: "session", taskIdentifier: task, trackID: "track",
                nativeURL: nil, phase: .reserved)
            return try Original(
                timeline: .init(frames: 16, rate: 48_000, channels: 2),
                name: "original-test.movpkg", bytes: 1024, receipt: receipt, deliveryV1: digest)
        }
        let value = try proof(first.0)
        let binding = try XCTUnwrap(value.record?.binding)
        XCTAssertNotEqual(binding, try proof(nil).record?.binding)
        XCTAssertNotEqual(binding, try proof(second.0).record?.binding)
        XCTAssertNotEqual(binding, try proof(first.0, task: 8).record?.binding)
        XCTAssertThrowsError(try proof(Data(count: 31)))
        for sample in [value, try proof(nil)] {
            let data = try JSONEncoder().encode(sample)
            XCTAssertEqual(try JSONDecoder().decode(Original.self, from: data), sample)
        }
    }

    func testManagedOriginalFLACEmptyEnumerationIsDistinctFromLoaderFailure() async throws {
        let empty = try await Offline.readTrack(loading: { [] })
        XCTAssertNil(empty)
        do {
            _ = try await Offline.readTrack(loading: { throw FoundationDownloadError.response })
            XCTFail("A track-loading error was converted to absent metadata")
        } catch FoundationDownloadError.response {}
        let clock = Offline.Timeline(frames: 96_017, rate: 48_000, channels: 2)
        XCTAssertThrowsError(try offlineEvidence(tracks: 0).requireMatch(clock))
    }

    // Metadata-only receipt fixture. No package resolution, decoder or device session.
    func testManagedOriginalFLACTracklessRequiresCurrentBoundReceipt() async throws {
        typealias File = FoundationDownloadManifest.File
        let (_, directory) = try stagingRoot("trackless")
        let scope = directory.lastPathComponent
        let session = "dev.novoluxor.velacanto.offline." + scope + "." + UUID().uuidString
        let url = directory.appendingPathComponent("fixture.movpkg", isDirectory: true)
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: session, trackID: "track")
        let package = FoundationNativeDownloadPackage(
            nativeURL: url, bookmark: Data([1]), sessionIdentifier: session,
            namespaceBookmark: Data([2]))
        var receipt = FoundationNativeAllocationStore.Receipt(
            scope: scope, sessionIdentifier: session, taskIdentifier: 7, trackID: "track",
            nativeURL: url, phase: .allocated, namespaceBookmark: package.namespaceBookmark,
            package: package, creationVersion: 1, completionAttempted: true)
        let timeline = Offline.Timeline(frames: 96_017, rate: 48_000, channels: 2)
        func makeFile(_ digest: Data?, clock: Offline.Timeline? = nil) throws -> File {
            let selected = clock ?? timeline
            let proof = try File.Original(
                timeline: selected, name: "original-test.movpkg", bytes: 1024,
                receipt: receipt, deliveryV1: digest)
            return File(
                name: "original-test.movpkg", bytes: 1024, digest: "",
                nativePackage: package,
                nativeRendition: .init(
                    requestedQuality: .original,
                    declaredAudioCodec: "flac", container: "hls", duration: selected.duration),
                original: proof)
        }
        let file = try makeFile(Data(repeating: 1, count: 32))
        let legacy = try makeFile(nil)
        func validate(_ value: File, before: Int64 = 1024, after: Int64 = 1024) throws -> File
            .BoundDelivery?
        {
            try value.revalidateOriginal(
                trackID: "track", directory: directory, before: before, after: after)
        }
        XCTAssertThrowsError(try validate(file))
        try JSONEncoder().encode(receipt).write(to: store.receiptURL)
        let delivery = try XCTUnwrap(validate(file))
        func empty(
            cache: Bool = true, protected: Bool = false, variant: Bool = true, ticks: Int64 = 2000
        )
            async throws -> Offline
        {
            try await Offline.loaded(
                playableOffline: { cache }, protected: protected, singleAudioFLACVariant: variant,
                duration: CMTime(value: ticks, timescale: 1000), loading: { [] })
        }
        // 2,000.833… ms. The 1 kHz asset may use 2,000 only when the complete
        // song has its own intact receipt. Track duration remains sample-exact.
        let fractional = Offline.Timeline(frames: 96_040, rate: 48_000, channels: 2)
        let bound = try makeFile(Data(repeating: 2, count: 32), clock: fractional)
        let evidence = try XCTUnwrap(validate(bound))
        let floor = CMTime(value: 2_000, timescale: 1_000)
        let exact = CMTime(value: 96_040, timescale: 48_000)
        let tracked = offlineEvidence(duration: floor, span: exact)
        let trackless = try await empty()
        for record in [tracked, trackless] {
            try record.requireMatch(fractional, delivery: evidence)
            XCTAssertThrowsError(try record.checkObservedMetadata(fractional))
            XCTAssertThrowsError(try record.requireMatch(fractional))
            XCTAssertThrowsError(try record.requireMatch(fractional, delivery: delivery))
            XCTAssertThrowsError(
                try record.requireMatch(fractional, delivery: validate(bound, before: 1023)))
            XCTAssertThrowsError(
                try record.requireMatch(fractional, delivery: validate(bound, after: 1025)))
        }
        for bad in [
            offlineEvidence(duration: floor, span: CMTime(value: 96_039, timescale: 48_000)),
            offlineEvidence(duration: floor, span: floor),
            offlineEvidence(duration: CMTime(value: 1_999, timescale: 1_000), span: exact),
            offlineEvidence(duration: CMTime(value: 2_000_832, timescale: 1_000_000), span: exact),
            offlineEvidence(
                duration: CMTime(value: 2_000, timescale: 1_000, flags: .valid, epoch: 1),
                span: exact),
        ] {
            XCTAssertThrowsError(try bad.requireMatch(fractional, delivery: evidence))
        }
        // A complete song ending on a millisecond boundary cannot lose one tick.
        let whole = Offline.Timeline(frames: 96_000, rate: 48_000, channels: 2)
        let onGrid = try makeFile(Data(repeating: 3, count: 32), clock: whole)
        let short = try await empty(ticks: 1_999)
        let wholeDelivery = try XCTUnwrap(validate(onGrid))
        XCTAssertThrowsError(try short.requireMatch(whole, delivery: wholeDelivery))
        let cd = Offline.Timeline(frames: 88_273, rate: 44_100, channels: 2)
        let cdFile = try makeFile(Data(repeating: 4, count: 32), clock: cd)
        let cdDelivery = try XCTUnwrap(validate(cdFile))
        let cdFloor = try await empty(ticks: 2_001)
        try cdFloor.requireMatch(cd, delivery: cdDelivery)
        let coarse = offlineEvidence(
            duration: CMTime(value: 1_200, timescale: 600),
            span: CMTime(value: 88_273, timescale: 44_100), rate: 44_100)
        XCTAssertThrowsError(try coarse.requireMatch(cd, delivery: cdDelivery))

        let observation = try await empty()
        try observation.requireMatch(timeline, delivery: delivery)
        XCTAssertThrowsError(try observation.requireMatch(timeline, delivery: validate(legacy)))
        XCTAssertThrowsError(
            try observation.requireMatch(timeline, delivery: validate(file, before: 1023)))
        XCTAssertThrowsError(
            try observation.requireMatch(timeline, delivery: validate(file, after: 1025)))
        try offlineEvidence().requireMatch(timeline, delivery: validate(legacy))
        try offlineEvidence().requireMatch(timeline, delivery: validate(file, after: 1025))
        XCTAssertThrowsError(try validate(file, before: 0))
        XCTAssertThrowsError(
            try observation.requireMatch(
                .init(frames: 96_018, rate: 48_000, channels: 2), delivery: delivery))
        for bad in [
            try await empty(cache: false), try await empty(protected: true),
            try await empty(variant: false), try await empty(ticks: 2001),
            offlineEvidence(tracks: 0), offlineEvidence(tracks: 2),
            offlineEvidence(descriptions: 0), offlineEvidence(rate: 44_100),
        ] {
            XCTAssertThrowsError(try bad.requireMatch(timeline, delivery: delivery))
        }
        do {
            _ = try await Offline.loaded(
                playableOffline: { true }, protected: false,
                singleAudioFLACVariant: true, duration: observation.duration,
                loading: { throw FoundationDownloadError.response })
            XCTFail("Failed enumeration supplied a trackless observation")
        } catch FoundationDownloadError.response {}
        // A changed field not rejected by activeOriginal must still invalidate the binding.
        receipt.retired = false
        try JSONEncoder().encode(receipt).write(to: store.receiptURL)
        XCTAssertThrowsError(try validate(file))
        receipt.retired = true
        try JSONEncoder().encode(receipt).write(to: store.receiptURL)
        XCTAssertThrowsError(try validate(file))
    }

    private typealias Offline = FoundationNativeDownloadTransport.OfflineFLAC

    private func offlineEvidence(
        cache: Bool = true, protected: Bool = false, variant: Bool = true,
        duration: CMTime = CMTime(value: 1200, timescale: 600),
        tracks: Int = 1, mediaType: AVMediaType = .audio, descriptions: Int = 1,
        media: FourCharCode = kCMMediaType_Audio, subtype: FourCharCode = kAudioFormatFLAC,
        start: CMTime = .zero, span: CMTime = CMTime(value: 96_017, timescale: 48_000),
        format: AudioFormatID? = kAudioFormatFLAC, rate: Double = 48_000, channels: UInt32 = 2
    ) -> Offline {
        let stream = format.map { id in
            var result = AudioStreamBasicDescription()
            result.mFormatID = id
            result.mSampleRate = rate
            result.mChannelsPerFrame = channels
            return result
        }
        return Offline(
            playableOffline: cache, protected: protected, singleAudioFLACVariant: variant,
            duration: duration,
            track: tracks == 0
                ? nil
                : .init(
                    count: tracks, mediaType: mediaType,
                    range: CMTimeRange(start: start, duration: span), descriptions: descriptions,
                    media: media, subtype: subtype, stream: stream))
    }

    func testOfflineOriginalReportsFailedStageWithoutWeakeningVerification() async throws {
        let source = Offline.Timeline(frames: 96_017, rate: 48_000, channels: 2)
        let cases: [(Offline, FoundationDownloadError.OriginalProblem)] = [
            (offlineEvidence(cache: false), .offlineCache),
            (offlineEvidence(variant: false), .offlineFormat),
            (offlineEvidence(protected: true), .offlineFormat),
            (offlineEvidence(rate: 44_100), .offlineTrack),
            (offlineEvidence(span: CMTime(value: 96_016, timescale: 48_000)), .offlineTrack),
            (offlineEvidence(duration: CMTime(value: 2_001, timescale: 1_000)), .offlineDuration),
        ]
        for (record, stage) in cases {
            XCTAssertThrowsError(try record.requireMatch(source)) { error in
                XCTAssertEqual(error as? FoundationDownloadError, .originalProblem(stage))
            }
        }
        let empty = try await Offline.loaded(
            playableOffline: { true }, protected: false, singleAudioFLACVariant: true,
            duration: CMTime(value: 2_000, timescale: 1_000), loading: { [] })
        try empty.checkObservedMetadata(source)
        XCTAssertThrowsError(try empty.requireMatch(source)) { error in
            XCTAssertEqual(error as? FoundationDownloadError, .originalProblem(.offlineCoverage))
        }
    }

    func testOfflineOriginalWholeSongClockRejectsAccumulatedFragmentRounding() throws {
        // 180 seconds, 44.1 kHz. Multiplying rounded fragment durations can drift.
        let frames = 7_938_000
        let source = Offline.Timeline(frames: frames, rate: 44_100, channels: 2)
        let span = CMTime(value: Int64(frames), timescale: 44_100)
        let full = CMTime(value: 180_000, timescale: 1_000)
        try offlineEvidence(duration: full, span: span, rate: 44_100).requireMatch(source)
        let segment = 32 * 4_608
        let rounded = (segment * 1_000 + 22_050) / 44_100
        let partial = ((frames % segment) * 1_000 + 22_050) / 44_100
        let accumulated = CMTime(
            value: Int64((frames / segment) * rounded + partial), timescale: 1_000)
        XCTAssertThrowsError(
            try offlineEvidence(duration: accumulated, span: span, rate: 44_100).requireMatch(
                source)
        ) { error in
            XCTAssertEqual(error as? FoundationDownloadError, .originalProblem(.offlineDuration))
        }
    }

    private func playlistClocks(frames: Int, rate: Int, group: Int) throws -> (Int, Int) {
        var previous = 0
        var milliseconds = 0
        var transport = 0
        var coarse = 0
        var microseconds = 0
        for start in stride(from: 0, to: frames, by: group) {
            let end = min(frames, start + group)
            let boundary = FLACStage.playlistBoundary(
                end, total: frames, rate: rate, groupFrames: group)
            let ns = boundary - previous
            XCTAssertGreaterThan(ns, 0)
            let text = FLACStage.playlistDecimal(ns)
            let parsed = try XCTUnwrap(Int(text.replacingOccurrences(of: ".", with: "")))
            XCTAssertEqual(parsed, ns)
            let ms = (parsed + 500_000) / 1_000_000
            let ticks = (parsed * 600 + 500_000_000) / 1_000_000_000
            if group * 100 >= rate && frames >= group {
                XCTAssertGreaterThan(ticks, 0)
                XCTAssertGreaterThan(ms, 0)
            }
            coarse += ticks
            microseconds += (parsed + 500) / 1_000
            milliseconds += ms
            transport += (parsed * 90_000 + 500_000_000) / 1_000_000_000
            previous = boundary
        }
        XCTAssertEqual(previous, (frames * 1_000_000_000 + rate / 2) / rate)
        if group * 100 >= rate {
            let source = Offline.Timeline(frames: frames, rate: rate, channels: 2)
            let observed = CMTime(value: Int64(coarse), timescale: 600)
            if frames * 1_200 < rate {
                // A positive song below half a tick cannot be verified on this clock.
                XCTAssertEqual(coarse, 0)
                XCTAssertFalse(source.matches(observed))
            } else {
                XCTAssertTrue(source.matches(observed))
            }
            XCTAssertEqual(microseconds, (frames * 1_000_000 + rate / 2) / rate)
        }
        return (milliseconds, transport)
    }

    func testOriginalPlaylistPreventsCumulativeDurationDrift() throws {
        let group = 32 * 4_608
        let frames = 7_938_000
        _ = try playlistClocks(frames: frames, rate: 44_100, group: 32 * 4_096)
        let (ms, transport) = try playlistClocks(frames: frames, rate: 44_100, group: group)
        XCTAssertEqual(ms, 180_000)
        XCTAssertEqual(transport, 16_200_000)
        let source = Offline.Timeline(frames: frames, rate: 44_100, channels: 2)
        try offlineEvidence(
            duration: CMTime(value: Int64(ms), timescale: 1_000),
            span: CMTime(value: Int64(frames), timescale: 44_100),
            rate: 44_100
        ).requireMatch(source)
        XCTAssertFalse(source.matches(CMTime(value: 180_017, timescale: 1_000)))
    }

    func testOriginalPlaylistTinyTailsTiesAndLongClocks() throws {
        // At 27.5 ticks on the 600 Hz clock, leave a positive final
        // segment even when the nanosecond endpoint rounds down.
        _ = try playlistClocks(frames: 2_200, rate: 48_000, group: 512)
        for rate in [44_100, 48_000] {
            for group in [32 * 16, 32 * 4_096, 32 * 4_608, 10 * rate] {
                for extra in [0, 1, 4, 12, 21, 22, 23, 24, 25, 47, 48, 49] {
                    let frames = group * 3 + extra
                    let (ms, transport) = try playlistClocks(
                        frames: frames, rate: rate, group: group)
                    XCTAssertEqual(ms, (frames * 1_000 + rate / 2) / rate)
                    // At 48 kHz a half tick at 90 kHz can round to either
                    // neighboring tick after the final nanosecond serialization.
                    let source = Offline.Timeline(frames: frames, rate: rate, channels: 2)
                    XCTAssertTrue(
                        source.matches(CMTime(value: Int64(transport), timescale: 90_000)))
                }
            }
            let long = try playlistClocks(frames: rate * 7_200, rate: rate, group: rate * 10)
            XCTAssertEqual(long.0, 7_200_000)
            XCTAssertEqual(long.1, 648_000_000)
            _ = try playlistClocks(frames: 49, rate: rate, group: 16)
            let tiny = try playlistClocks(frames: 1, rate: rate, group: 32 * 4_608)
            let sample = Offline.Timeline(frames: 1, rate: rate, channels: 2)
            XCTAssertEqual(tiny.0, 0)
            XCTAssertFalse(sample.matches(CMTime(value: Int64(tiny.0), timescale: 1_000)))
            XCTAssertTrue(sample.matches(CMTime(value: Int64(tiny.1), timescale: 90_000)))
        }
    }

    #if DEBUG
        func testOfflineOriginalClockDiagnosticUsesOnlyDeltaAndScale() {
            let source = Offline.Timeline(frames: 7_938_000, rate: 44_100, channels: 2)
            let longer = offlineEvidence(duration: CMTime(value: 180_017, timescale: 1_000))
            XCTAssertEqual(
                longer.clockFailure(source),
                .offlineMilliseconds(delta: 17, remainder: 0, rate: 44_100)
            )
            let fractional = Offline.Timeline(frames: 96_040, rate: 48_000, channels: 2)
            let short = offlineEvidence(duration: CMTime(value: 2_000, timescale: 1_000))
            XCTAssertEqual(
                short.clockFailure(fractional),
                .offlineMilliseconds(delta: -1, remainder: 40_000, rate: 48_000))
            let shorter = offlineEvidence(duration: CMTime(value: 107_999, timescale: 600))
            XCTAssertEqual(shorter.clockFailure(source), .offlineClock(scale: 600, delta: -1))
            let invalid = offlineEvidence(duration: .indefinite)
            XCTAssertEqual(
                invalid.clockFailure(source),
                .offlineClock(scale: invalid.duration.timescale, delta: nil))
        }
    #endif
    func testManagedOriginalDurationMismatchUsesStableFailure() {
        let source = Offline.Timeline(frames: 7_938_000, rate: 44_100, channels: 2)
        let longer = offlineEvidence(duration: CMTime(value: 180_017, timescale: 1_000))
        XCTAssertThrowsError(try longer.checkObservedMetadata(source)) { error in
            XCTAssertEqual(error as? FoundationDownloadError, .originalProblem(.offlineDuration))
        }
    }

    func testManagedOriginalFLACProtectionPrecheckNeverAuthorizesEmptyTracks() async throws {
        let source = Offline.Timeline(frames: 96_017, rate: 48_000, channels: 2)
        try offlineEvidence().checkObservedMetadata(source)
        let empty = try await Offline.loaded(
            playableOffline: { true }, protected: false, singleAudioFLACVariant: true,
            duration: CMTime(value: 2000, timescale: 1000), loading: { [] })
        try empty.checkObservedMetadata(source)
        XCTAssertThrowsError(try empty.requireMatch(source))
        for bad in [
            offlineEvidence(cache: false), offlineEvidence(protected: true),
            offlineEvidence(variant: false), offlineEvidence(tracks: 0), offlineEvidence(tracks: 2),
            offlineEvidence(rate: 44_100), offlineEvidence(channels: 1),
            offlineEvidence(duration: CMTime(value: 2001, timescale: 1000)),
        ] {
            XCTAssertThrowsError(try bad.checkObservedMetadata(source))
            XCTAssertThrowsError(try bad.requireMatch(source))
        }
    }

    func testManagedOriginalFLACProtectionAttributeDoesNotAssumeClassD() {
        typealias Native = FoundationNativeDownloadTransport
        func classify(_ attribute: Any?) -> Native.ProtectionClass {
            Native.ProtectionClass(protection: Native.protectionName(attribute))
        }
        XCTAssertEqual(classify(nil), .unavailable)
        XCTAssertEqual(classify(NSNull()), .unavailable)
        XCTAssertEqual(classify("unknown"), .other)
        XCTAssertEqual(classify("NSFileProtectionNone"), .none)
        XCTAssertEqual(classify("NSFileProtectionComplete"), .complete)
        XCTAssertEqual(
            classify("NSFileProtectionCompleteUntilFirstUserAuthentication"),
            .untilFirstAuthentication)
        #if os(iOS)
            XCTAssertEqual(classify(FileProtectionType.none), .none)
            XCTAssertEqual(classify(FileProtectionType.complete), .complete)
            XCTAssertEqual(
                classify(FileProtectionType.completeUntilFirstUserAuthentication),
                .untilFirstAuthentication)
        #endif
    }

    func testManagedOriginalFLACRequiresOfflineAudioAndUnambiguousFormat() throws {
        let source = Offline.Timeline(frames: 96_017, rate: 48_000, channels: 2)
        try offlineEvidence().requireMatch(source)
        for bad in [
            offlineEvidence(cache: false), offlineEvidence(protected: true),
            offlineEvidence(variant: false), offlineEvidence(tracks: 0), offlineEvidence(tracks: 2),
            offlineEvidence(mediaType: .video), offlineEvidence(descriptions: 0),
            offlineEvidence(descriptions: 2), offlineEvidence(media: kCMMediaType_Video),
            offlineEvidence(subtype: kAudioFormatMPEG4AAC), offlineEvidence(format: nil),
            offlineEvidence(format: kAudioFormatMPEG4AAC), offlineEvidence(rate: .nan),
            offlineEvidence(rate: 44_100), offlineEvidence(channels: 0),
            offlineEvidence(channels: 1),
        ] {
            XCTAssertThrowsError(try bad.requireMatch(source))
        }
    }

    func testManagedOriginalFLACRejectsTrackAndAssetTimelineConflicts() throws {
        let source = Offline.Timeline(frames: 96_017, rate: 48_000, channels: 2)
        for bad in [
            offlineEvidence(start: .invalid),
            offlineEvidence(start: CMTime(value: 1, timescale: 48_000)),
            offlineEvidence(span: .indefinite), offlineEvidence(duration: .positiveInfinity),
            offlineEvidence(duration: CMTime(value: 1201, timescale: 600)),
            offlineEvidence(span: CMTime(value: 96_016, timescale: 48_000)),
            offlineEvidence(duration: CMTime(value: 96_018, timescale: 48_000)),
        ] {
            XCTAssertThrowsError(try bad.requireMatch(source))
        }
    }

    func testManagedOriginalFLACClockRoundingHasNoSampleTolerance() {
        let tie = Offline.Timeline(frames: 96_040, rate: 48_000, channels: 2)
        XCTAssertTrue(tie.matches(CMTime(value: 1200, timescale: 600)))
        XCTAssertTrue(tie.matches(CMTime(value: 1201, timescale: 600)))
        XCTAssertFalse(tie.matches(CMTime(value: 1202, timescale: 600)))
        XCTAssertFalse(tie.matches(CMTime(value: 2, timescale: 1)))
        XCTAssertFalse(
            tie.matches(CMTime(value: 96_040, timescale: 48_000, flags: .valid, epoch: 1)))
        XCTAssertFalse(tie.matches(CMTime(value: .max, timescale: .max)))
        let next = Offline.Timeline(frames: 96_041, rate: 48_000, channels: 2)
        XCTAssertFalse(next.matches(CMTime(value: 1200, timescale: 600)))
        XCTAssertTrue(next.matches(CMTime(value: 1201, timescale: 600)))
        let cd = Offline.Timeline(frames: 88_201, rate: 44_100, channels: 2)
        XCTAssertTrue(cd.matches(CMTime(value: 88_201, timescale: 44_100)))
        XCTAssertFalse(cd.matches(CMTime(value: 88_200, timescale: 44_100)))
    }

    private let base = URL(string: "https://example.invalid/jellyfin")!

    private func proposalLibrary(
        userID: String = "00000000000000000000000000000002",
        policy: String = """
        "IsDisabled":false,"EnableMediaPlayback":true,
        "EnableContentDownloading":true,"EnableAudioPlaybackTranscoding":true
        """,
        metadata: String? = nil, server: URL? = nil,
        observe: @escaping @Sendable (String) -> Void = { _ in }
    ) -> FoundationJellyfinLibrary {
        let itemID = "00000000000000000000000000000001"
        let metadata =
            metadata ?? """
                {"Id":"\(itemID)","Type":"Audio","CanDownload":true,"RunTimeTicks":1800000000,
                 "MediaSources":[{"Id":"fixture-source","Protocol":"File","RunTimeTicks":1800000000,
                   "MediaStreams":[{"Type":"Audio","Codec":"opus","Index":0}]}]}
                """
        let session = FoundationSession(
            serverURL: server ?? base, accessToken: "fixture-token",
            userID: "00000000000000000000000000000002", deviceID: "fixture-device")
        return FoundationJellyfinLibrary(session: session) { request in
            let path = request.url!.path
            observe(path)
            let json: String
            if path == "/jellyfin/Users/00000000000000000000000000000002" {
                let permissions = policy.isEmpty ? "" : "," + policy
                json = """
                    {"Id":"\(userID)","Policy":{
                      "AuthenticationProviderId":"fixture-auth",
                      "PasswordResetProviderId":"fixture-reset"\(permissions)}}
                    """
            } else {
                XCTAssertEqual(path, "/jellyfin/Items/\(itemID)")
                json = metadata
            }
            return (
                Data(json.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
    }

    private var proposalTrack: FoundationItem {
        FoundationItem(
            id: "00000000000000000000000000000001", title: "Fixture", subtitle: "", kind: .track,
            duration: 180)
    }

    private var copyPolicy: String {
        """
        "IsDisabled":false,"EnableMediaPlayback":true,"EnableContentDownloading":true,
        "EnablePlaybackRemuxing":true,"EnableAudioPlaybackTranscoding":true
        """
    }

    private var copyMetadata: String {
        """
        {"Id":"\(proposalTrack.id)","Type":"Audio","CanDownload":true,"RunTimeTicks":1800000000,
         "MediaSources":[{"Id":"fixture-source","Protocol":"File","Container":"M4A",
          "Size":25000000,"RunTimeTicks":1800000000,"MediaStreams":[
          {"Type":"Audio","Index":1,"Codec":"ALAC","BitRate":950000,"SampleRate":48000,
           "Channels":2,"BitDepth":24}]}]}
        """
    }

    private typealias Binding = FoundationJellyfinLibrary.ManagedOriginalBinding

    private typealias FLACStage = FoundationManagedOriginalFLAC

    private func flacStageLibrary(
        bytes: Int = 57, ticks: Int = 3333, rate: Int = 48_000, depth: Int = 16
    ) -> FoundationJellyfinLibrary {
        let metadata = """
            {"Id":"\(proposalTrack.id)","Type":"Audio","CanDownload":true,"RunTimeTicks":\(ticks),
             "MediaSources":[{"Id":"fixture-source","Protocol":"File","Container":"FLAC",
              "Size":\(bytes),"RunTimeTicks":\(ticks),"MediaStreams":[
              {"Type":"Audio","Index":0,"Codec":"FLAC","BitRate":1204715,
               "SampleRate":\(rate),"Channels":2,"BitDepth":\(depth)}]}]}
            """
        return proposalLibrary(policy: copyPolicy, metadata: metadata)
    }

    // Single 16-sample stereo frame. Both subframes are constant, with valid CRCs.
    private var tinyFLAC: Data {
        var data = Data([
            0x66, 0x4c, 0x61, 0x43, 0x80, 0, 0, 34,
            0, 16, 0, 16, 0, 0, 15, 0, 0, 15, 0x0b, 0xb8, 0x02, 0xf0, 0, 0, 0, 16,
        ])
        data.append(Data(count: 16))
        data.append(
            Data([
                0xff, 0xf8, 0x6a, 0x18, 0, 15, 0xa8, 0, 0x12, 0x34, 0, 0xab, 0xcd, 0x45, 0xbb,
            ]))
        return data
    }

    private func stageTinyFLAC(
        _ source: Data, library: FoundationJellyfinLibrary,
        digest: Data? = nil, emit: (String, Data) throws -> Void
    ) async throws -> FLACStage.Provisional {
        var offset = 0
        return try await FLACStage.stage(
            packetsPerSegment: 1, expectedSHA256: digest ?? Data(SHA256.hash(data: source)),
            snapshot: {
                try await library.managedOriginalSnapshot(for: self.proposalTrack, phase: $0)
            },
            pull: { limit in
                guard offset < source.count else { return nil }
                let end = min(offset + min(3, limit), source.count)
                defer { offset = end }
                return Data(source[offset..<end])
            }, emitProvisional: emit)
    }

    func testManagedOriginalFLACStagesOnlyProvisionalFragments() async throws {
        let source = tinyFLAC
        var outputs: [String: Data] = [:]
        let result = try await stageTinyFLAC(source, library: flacStageLibrary()) {
            outputs[$0] = $1
        }
        XCTAssertEqual(outputs.keys.sorted(), ["0.m4s", "init.mp4"])
        let fragment = try XCTUnwrap(outputs["0.m4s"])
        XCTAssertEqual(fragment.suffix(15), source.suffix(15))
        XCTAssertEqual(result.frames, 16)
        XCTAssertEqual(result.inputBytes, 57)
        XCTAssertEqual(result.packets, 1)
        XCTAssertEqual(result.fragments, 1)
        XCTAssertTrue(
            String(decoding: result.mediaPlaylist, as: UTF8.self).contains("#EXTINF:0.000333333,"))
        XCTAssertTrue(
            String(decoding: result.mediaPlaylist, as: UTF8.self).contains("#EXT-X-ENDLIST"))
        XCTAssertTrue(String(decoding: result.masterPlaylist, as: UTF8.self).contains("fLaC"))
    }

    func testManagedOriginalFLACUsesDecodedClockForMicrosecondMetadata() async throws {
        // 16 samples at 48 kHz is 333.333… µs. Jellyfin may carry only 333 µs.
        let result = try await stageTinyFLAC(tinyFLAC, library: flacStageLibrary(ticks: 3330)) {
            _, _ in
        }
        XCTAssertEqual(result.frames, 16)
        XCTAssertEqual(result.rate, 48_000)
        XCTAssertEqual(result.inputBytes, tinyFLAC.count)
    }

    func testManagedOriginalFLACRejectsCandidateAndClockMismatchBeforeEmission() async throws {
        let cases: [(FoundationJellyfinLibrary, FLACStage.Failure)] = [
            (bindingLibrary, .candidate),
            (flacStageLibrary(depth: 24), .candidate),
            (flacStageLibrary(rate: 44_100), .candidate),
            (flacStageLibrary(bytes: 536_870_913), .candidate),
            (flacStageLibrary(ticks: 3332), .duration),
            (flacStageLibrary(ticks: 3334), .duration),
        ]
        for (library, reason) in cases {
            do {
                _ = try await stageTinyFLAC(tinyFLAC, library: library) { _, _ in
                    XCTFail("Mismatched input emitted a resource")
                }
                XCTFail("Mismatched input returned playlists")
            } catch let failure as FLACStage.Failure {
                XCTAssertEqual(failure, reason)
            }
        }
    }

    func testManagedOriginalFLACRejectsDamagedOrUnboundSource() async throws {
        var damaged = tinyFLAC
        damaged[56] ^= 1
        do {
            _ = try await stageTinyFLAC(damaged, library: flacStageLibrary()) { name, _ in
                XCTAssertEqual(name, "init.mp4")
            }
            XCTFail("Frame CRC mismatch returned playlists")
        } catch FLACStage.Failure.frameCRC {}
        for (bytes, reason) in [(56, Binding.Failure.oversized), (58, .truncated)] {
            try await expectBindingFailure(reason) {
                _ = try await self.stageTinyFLAC(
                    self.tinyFLAC, library: self.flacStageLibrary(bytes: bytes)
                ) { name, _ in
                    XCTAssertFalse(name.hasSuffix(".m3u8"))
                }
            }
        }
        try await expectBindingFailure(.substituted) {
            _ = try await self.stageTinyFLAC(
                self.tinyFLAC, library: self.flacStageLibrary(), digest: Data(count: 32)
            ) { name, _ in
                XCTAssertFalse(name.hasSuffix(".m3u8"))
            }
        }
    }

    private typealias PCM = FLACStage.DecodedPCM

    private func pcmPackage() async throws -> (FLACStage.Provisional, Data) {
        var joined = Data()
        let report = try await stageTinyFLAC(tinyFLAC, library: flacStageLibrary()) { _, bytes in
            joined.append(bytes)
        }
        return (report, joined)
    }

    private static func decoded(
        _ encoded: Data, _ events: [PCM.Event], rate: Int = 48_000, cancelAtEnd: Bool = false
    ) -> PCM {
        var index = 0
        return PCM(
            encodedSHA256: Data(SHA256.hash(data: encoded)), encodedBytes: encoded.count, rate: rate
        ) {
            guard index < events.count else {
                if cancelAtEnd { withUnsafeCurrentTask { $0?.cancel() } }
                return .completed
            }
            defer { index += 1 }
            return events[index]
        }
    }

    // The two constant subframes in tinyFLAC encode 0x1234 and 0xabcd.
    private func pcmSamples(
        _ start: Int, _ count: Int, trim: Int = 0, changeLast: Bool = false
    ) -> PCM.Event {
        var bytes = Data()
        for _ in 0..<count { bytes.append(contentsOf: [0x34, 0x12, 0xcd, 0xab]) }
        if changeLast { bytes[bytes.count - 1] ^= 1 }
        return .samples(
            position: start, frames: count, leadingTrim: 0, trailingTrim: trim, bytes: bytes)
    }

    func testManagedOriginalFLACPCMComparesAcrossBufferBoundaries() async throws {
        let (report, joined) = try await pcmPackage()
        try await report.verifyPCM(
            source: Self.decoded(tinyFLAC, [pcmSamples(0, 7), pcmSamples(7, 9)]),
            joined: Self.decoded(joined, [pcmSamples(0, 16)]))
        do {
            try await report.verifyPCM(
                source: Self.decoded(tinyFLAC, [pcmSamples(0, 16)]),
                joined: Self.decoded(
                    joined, [pcmSamples(0, 15), pcmSamples(15, 1, changeLast: true)]))
            XCTFail("Accepted a changed final sample")
        } catch FLACStage.PCMFailure.mismatch {}
    }

    func testManagedOriginalFLACPCMRejectsSubstitutionBeforeRead() async throws {
        let (report, joined) = try await pcmPackage()
        for changeSource in [true, false] {
            var source = tinyFLAC
            var output = joined
            if changeSource { source[0] ^= 1 } else { output[0] ^= 1 }
            func unread(_ data: Data) -> PCM {
                PCM(
                    encodedSHA256: Data(SHA256.hash(data: data)), encodedBytes: data.count,
                    rate: 48_000
                ) {
                    XCTFail("Read a substituted input")
                    return .completed
                }
            }
            do {
                try await report.verifyPCM(source: unread(source), joined: unread(output))
                XCTFail("Accepted substituted bytes")
            } catch FLACStage.PCMFailure.identity {}
        }
    }

    func testManagedOriginalFLACPCMRejectsGapsTrimAndEarlyEOF() async throws {
        let (report, joined) = try await pcmPackage()
        let cases: [([PCM.Event], FLACStage.PCMFailure)] = [
            ([], .incomplete), ([pcmSamples(0, 15)], .incomplete),
            ([pcmSamples(0, 8), pcmSamples(9, 8)], .timeline),
            ([pcmSamples(0, 16, trim: 1)], .timeline),
            ([pcmSamples(0, 0)], .buffer), ([pcmSamples(0, 16), pcmSamples(16, 1)], .buffer),
            (
                [
                    .samples(
                        position: 0, frames: 16, leadingTrim: 0, trailingTrim: 0,
                        bytes: Data(count: 63))
                ], .buffer
            ),
            (
                [
                    .samples(
                        position: 0, frames: .max, leadingTrim: 0, trailingTrim: 0, bytes: Data())
                ], .buffer
            ),
        ]
        for (events, expected) in cases {
            do {
                try await report.verifyPCM(
                    source: Self.decoded(tinyFLAC, [pcmSamples(0, 16)]),
                    joined: Self.decoded(joined, events))
                XCTFail("Accepted a malformed PCM stream")
            } catch let reason as FLACStage.PCMFailure {
                XCTAssertEqual(reason, expected)
            }
        }
        do {
            try await report.verifyPCM(
                source: Self.decoded(tinyFLAC, [pcmSamples(0, 16)], rate: 44_100),
                joined: Self.decoded(joined, [pcmSamples(0, 16)]))
            XCTFail("Accepted a changed rate")
        } catch FLACStage.PCMFailure.format {}
    }

    func testManagedOriginalFLACPCMCancellationOnFinalRead() async throws {
        let (report, joined) = try await pcmPackage()
        let raw = tinyFLAC
        let samples = pcmSamples(0, 16)
        let check = Task {
            let source = Self.decoded(raw, [samples])
            let output = Self.decoded(joined, [samples], cancelAtEnd: true)
            try await report.verifyPCM(source: source, joined: output)
        }
        do {
            try await check.value
            XCTFail("Ignored cancellation on completion")
        } catch is CancellationError {}
    }

    func testManagedOriginalFLACPCMRejectsBadSourceChecksum() async throws {
        var source = tinyFLAC
        source[26] = 1  // First byte of the optional STREAMINFO checksum.
        var joined = Data()
        let report = try await stageTinyFLAC(source, library: flacStageLibrary()) { _, bytes in
            joined.append(bytes)
        }
        do {
            try await report.verifyPCM(
                source: Self.decoded(source, [pcmSamples(0, 16)]),
                joined: Self.decoded(joined, [pcmSamples(0, 16)]))
            XCTFail("Both streams agreed with one another but failed the FLAC checksum")
        } catch FLACStage.PCMFailure.checksum {}
    }

    func testManagedOriginalFLACPCMPropagatesDecoderFailureAfterAllFrames() async throws {
        enum DecodeFailure: Error { case failed }
        let (report, joined) = try await pcmPackage()
        let final = pcmSamples(0, 16)
        var sent = false
        let output = PCM(
            encodedSHA256: Data(SHA256.hash(data: joined)), encodedBytes: joined.count, rate: 48_000
        ) {
            guard !sent else { throw DecodeFailure.failed }
            sent = true
            return final
        }
        do {
            try await report.verifyPCM(source: Self.decoded(tinyFLAC, [final]), joined: output)
            XCTFail("Accepted a failed decoder without a clean EOF")
        } catch DecodeFailure.failed {}
    }

    private static func localPages(_ data: Data) -> FLACStage.ReadRange {
        { range in
            guard range.lowerBound < data.count else { return Data() }
            return data.subdata(in: range.lowerBound..<min(range.upperBound, data.count))
        }
    }

    func testManagedOriginalFLACPinnedExactEOFAndInvalidOffsets() async throws {
        let (report, joined) = try await pcmPackage()
        let pair = try report.pin(
            source: Self.localPages(tinyFLAC), joined: Self.localPages(joined))
        XCTAssertEqual(try pair.source.chunk(offset: 1, maximum: .max), tinyFLAC.dropFirst())
        XCTAssertEqual(try pair.joined.chunk(offset: 0, maximum: 3), joined.prefix(3))
        XCTAssertTrue(try pair.joined.chunk(offset: joined.count, maximum: 1).isEmpty)
        XCTAssertThrowsError(try pair.source.chunk(offset: -1, maximum: 3))
        XCTAssertThrowsError(try pair.source.chunk(offset: 0, maximum: 3))
        pair.joined.revoke()
        XCTAssertThrowsError(try pair.joined.chunk(offset: 0, maximum: 3))
    }

    func testManagedOriginalFLACPinnedRejectsLengthsAndSubstitution() async throws {
        let (report, joined) = try await pcmPackage()
        var changed = joined
        changed[changed.count - 1] ^= 1
        for invalid in [Data(), Data(joined.dropLast()), changed, joined + Data([0])] {
            XCTAssertThrowsError(
                try report.pin(source: Self.localPages(tinyFLAC), joined: Self.localPages(invalid)))
        }
        let altered = changed
        let current = OSAllocatedUnfairLock(initialState: false)
        let pair = try report.pin(source: Self.localPages(tinyFLAC)) { range in
            try Self.localPages(current.withLock { $0 } ? altered : joined)(range)
        }
        current.withLock { $0 = true }
        // Even the unchanged first byte cannot escape a substituted page.
        XCTAssertThrowsError(try pair.joined.chunk(offset: 0, maximum: 1))
        current.withLock { $0 = false }
        XCTAssertThrowsError(try pair.joined.check())
    }

    // No fixture music or playback. Integer triangle waves with different periods
    // and a changing stereo image give the encoder predictable, nonconstant samples.
    private func appleEncodedStereoFLAC(rate: Int, frames: Int) throws -> Data {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("stereo.flac")
        let writer = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: Double(rate),
                AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: 16,
            ], commonFormat: .pcmFormatInt16, interleaved: false)
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(
                pcmFormat: writer.processingFormat, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let channels = try XCTUnwrap(buffer.int16ChannelData)
        var expected = [Int16]()
        expected.reserveCapacity(frames * 2)
        func triangle(_ t: Int, _ span: Int) -> Int {
            abs(t % (4 * span) - 2 * span) - span
        }
        for i in 0..<frames {
            let center = 97 * triangle(i, 113) + 29 * triangle(i, 61)
            let side = 43 * triangle(i + i / 997, 83)
            let left = Int16(center + side + 17 * triangle(i, 31))
            let right = Int16(center - side + 23 * triangle(i + 7, 47))
            channels[0][i] = left
            channels[1][i] = right
            expected.append(left.littleEndian)
            expected.append(right.littleEndian)
        }
        try writer.write(from: buffer)
        writer.close()
        let source = try Data(contentsOf: url)
        guard source.count > 42, source.prefix(4) == Data("fLaC".utf8),
            source[4] & 127 == 0, source[5..<8] == Data([0, 0, 34])
        else { throw FLACStage.Failure.metadata }
        let checksum = source.subdata(in: 26..<42)
        let recorded = checksum.contains { $0 != 0 }
        let block = Int(source[8]) * 256 + Int(source[9])
        func number(_ range: Range<Int>) -> Int {
            source[range].reduce(0) { ($0 << 8) | Int($1) }
        }
        var first = 4
        var kinds = [Int]()
        while true {
            guard first + 4 <= source.count else { throw FLACStage.Failure.metadata }
            let kind = source[first]
            kinds.append(Int(kind & 127))
            first += 4 + number((first + 1)..<(first + 4))
            if kind & 128 != 0 { break }
        }
        let stats =
            "rate=\(rate) frames=\(frames) bytes=\(source.count) metadata=\(kinds)"
            + " blocks=\(block)...\(number(10..<12)) packets=\(number(12..<15))...\(number(15..<18))"
            + " declaredFrames=\(number(21..<26) & 0xf_ffff_ffff) md5Present=\(recorded)"
        print("Apple FLAC " + stats)
        if recorded {
            let pcm = expected.withUnsafeBytes { Data($0) }
            XCTAssertEqual(checksum, Data(Insecure.MD5.hash(data: pcm)), stats)
        }
        XCTAssertLessThan(source.count, 4 * frames, stats)
        guard block > 0, first + 11 < source.count else { throw FLACStage.Failure.profile }
        XCTAssertNotEqual(frames % block, 0, stats)
        // First block or sample number is zero, a single byte. Skip any explicit
        // block size and sample rate, then the header CRC, before reading type.
        XCTAssertEqual(source[first + 4], 0, stats)
        let sizes = source[first + 2] >> 4
        let rates = source[first + 2] & 15
        let sizeBytes = sizes == 6 ? 1 : (sizes == 7 ? 2 : 0)
        let rateBytes = rates == 12 ? 1 : ((rates == 13 || rates == 14) ? 2 : 0)
        let predictor = Int(source[first + 6 + sizeBytes + rateBytes] >> 1) & 63
        XCTAssertTrue(
            (8...12).contains(predictor) || (32...63).contains(predictor),
            "Expected a fixed or LPC predictor, got \(predictor). " + stats)

        // Check every source sample independently, even for an encoder that omits
        // the optional STREAMINFO checksum. Never alter the emitted FLAC bytes.
        let reader = try AVAudioFile(
            forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        defer { reader.close() }
        XCTAssertEqual(reader.processingFormat.channelCount, 2)
        XCTAssertEqual(reader.processingFormat.sampleRate, Double(rate))
        let decoded = try XCTUnwrap(
            AVAudioPCMBuffer(
                pcmFormat: reader.processingFormat, frameCapacity: 8192))
        var offset = 0
        XCTAssertEqual(reader.length, AVAudioFramePosition(frames))
        while offset < frames {
            let requested = min(frames - offset, Int(decoded.frameCapacity))
            try reader.read(into: decoded, frameCount: AVAudioFrameCount(requested))
            let count = Int(decoded.frameLength)
            guard count > 0, count <= requested, decoded.format.channelCount == 2 else {
                throw FLACStage.PCMFailure.timeline
            }
            let samples = try XCTUnwrap(decoded.int16ChannelData)
            for i in 0..<count {
                let index = 2 * (offset + i)
                guard samples[0][i].littleEndian == expected[index],
                    samples[1][i].littleEndian == expected[index + 1]
                else {
                    XCTFail("Source sample differs at frame \(offset + i). " + stats)
                    throw FLACStage.PCMFailure.mismatch
                }
            }
            offset += count
        }
        XCTAssertEqual(offset, frames, stats)
        return source
    }

    private func verifyAppleEncodedStereoFLAC(rate: Int) async throws {
        let frames = rate * 12 + 173
        let source = try appleEncodedStereoFLAC(rate: rate, frames: frames)
        let library = flacStageLibrary(
            bytes: source.count, ticks: (frames * 10_000_000 + rate / 2) / rate, rate: rate)
        var offset = 0
        var joined = Data()
        let report = try await FLACStage.stage(
            packetsPerSegment: 32, expectedSHA256: Data(SHA256.hash(data: source)),
            snapshot: {
                try await library.managedOriginalSnapshot(for: self.proposalTrack, phase: $0)
            },
            pull: { limit in
                guard offset < source.count else { return nil }
                let end = min(offset + limit, source.count)
                defer { offset = end }
                return source.subdata(in: offset..<end)
            },
            emitProvisional: { _, bytes in joined.append(bytes) })
        XCTAssertEqual(offset, source.count)
        XCTAssertEqual(report.inputBytes, source.count)
        XCTAssertEqual(report.rate, rate)
        XCTAssertEqual(report.frames, frames)
        XCTAssertEqual(report.channels, 2)
        let block = Int(source[8]) * 256 + Int(source[9])
        XCTAssertEqual(report.packets, (frames + block - 1) / block)
        XCTAssertGreaterThan(report.fragments, 1)
        XCTAssertEqual(report.fragments, (report.packets + 31) / 32)
        try await report.verifyNativePCM(
            source: Self.localPages(source), joined: Self.localPages(joined))
    }

    func testManagedOriginalFLACAppleEncoderStereo44100() async throws {
        try await verifyAppleEncodedStereoFLAC(rate: 44_100)
    }

    func testManagedOriginalFLACAppleEncoderStereo48000() async throws {
        try await verifyAppleEncodedStereoFLAC(rate: 48_000)
    }

    // Verbatim subframes keep a full song's byte volume without a stored audio fixture.
    // Each 4096-sample block has a unique first stereo pair. The final block has 4065.
    private func fullLengthFLAC() throws -> Data {
        // STREAMINFO for 44.1 kHz stereo S16. Its final 16 bytes are the independently
        // computed MD5 of all interleaved little-endian PCM, checked by verifyNativePCM.
        var source = Data([
            0x66, 0x4c, 0x61, 0x43, 0x80, 0, 0, 34, 16, 0, 16, 0, 0, 63, 145, 0, 64, 11,
            10, 196, 66, 240, 0, 121, 31, 225,
            242, 79, 221, 33, 84, 66, 80, 88, 5, 239, 209, 128, 30, 35, 50, 84,
        ])
        source.reserveCapacity(31_773_302)
        func bigEndian(_ value: Int) -> [UInt8] {
            [UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
        }
        var left = [UInt8]()
        var right = [UInt8]()
        for i in 1..<4096 {
            left += bigEndian((i * 997 + (i / 16) * 53) % 59003 - 29501)
            right += bigEndian((i * 317 - (i / 4) * 11) % 60013 - 30006)
        }
        // FLAC CRC-16 table keeps generation linear with one lookup per byte.
        let table = (0..<256).map { index -> UInt16 in
            var value = UInt16(index) << 8
            for _ in 0..<8 { value = (value << 1) ^ (value & 0x8000 == 0 ? 0 : 0x8005) }
            return value
        }
        for index in 0..<1938 {
            let samples = index == 1937 ? 4065 : 4096
            var packet: [UInt8] = [0xff, 0xf8, samples == 4096 ? 0xc9 : 0x79, 0x18]
            packet.reserveCapacity(16_395)
            let scalar = try XCTUnwrap(Unicode.Scalar(index))
            packet.append(contentsOf: String(scalar).utf8)
            if samples != 4096 { packet += bigEndian(samples - 1) }
            var crc: UInt8 = 0
            for byte in packet {
                crc ^= byte
                for _ in 0..<8 { crc = (crc << 1) ^ (crc & 128 == 0 ? 0 : 7) }
            }
            packet.append(crc)
            packet.append(2)
            packet += bigEndian(index + 1)
            packet.append(contentsOf: left.prefix(2 * (samples - 1)))
            packet.append(2)
            packet += bigEndian(-index - 1)
            packet.append(contentsOf: right.prefix(2 * (samples - 1)))
            var checksum: UInt16 = 0
            for byte in packet {
                let key = Int(checksum >> 8) ^ Int(byte)
                checksum = (checksum << 8) ^ table[key]
            }
            packet += bigEndian(Int(checksum))
            source.append(contentsOf: packet)
        }
        return source
    }

    // This length exposed repeated reads to EOF during AVFoundation metadata loading
    // on iOS. The local loader must finish within the normal request and byte budgets.
    func testManagedOriginalFLACNativeVerifiesFullLengthLocalAsset() async throws {
        let source = try fullLengthFLAC()
        let digest = SHA256.hash(data: source)
        XCTAssertEqual(source.count, 31_773_302)
        XCTAssertEqual(
            digest.map { String(format: "%02x", $0) }.joined(),
            "f5755cccad3d49e5752b2387b771f1e77520c24ce56e8061b1c0c846d1a53a5c")
        let frames = 7_938_017
        let library = flacStageLibrary(
            bytes: source.count, ticks: (frames * 10_000_000 + 22_050) / 44_100, rate: 44_100)
        var offset = 0
        var joined = Data(capacity: 31_795_223)
        let report = try await FLACStage.stage(
            packetsPerSegment: 32, expectedSHA256: Data(digest),
            snapshot: {
                try await library.managedOriginalSnapshot(for: self.proposalTrack, phase: $0)
            },
            pull: { limit in
                guard offset < source.count else { return nil }
                let end = min(offset + limit, source.count)
                defer { offset = end }
                return source.subdata(in: offset..<end)
            },
            emitProvisional: { _, bytes in joined.append(bytes) })
        XCTAssertEqual(report.frames, frames)
        XCTAssertEqual(report.rate, 44_100)
        XCTAssertEqual(report.channels, 2)
        XCTAssertEqual(report.packets, 1938)
        XCTAssertEqual(report.fragments, 61)
        XCTAssertEqual(joined.count, 31_795_223)
        // The initial pin reads every page once and probes EOF. Only subsequent
        // reads measure AVFoundation's demand on the verified page reader.
        let length = joined.count
        let page = Self.localPages(joined)
        let reads = OSAllocatedUnfairLock(initialState: (pin: 0, eof: 0, decode: 0))
        try await report.verifyNativePCM(
            source: Self.localPages(source),
            joined: { range in
                let data = try page(range)
                let count = data.count
                reads.withLock { totals in
                    if range.lowerBound == length && count == 0 {
                        totals.eof += 1
                    } else if totals.eof == 0 {
                        totals.pin += count
                    } else {
                        totals.decode += count
                    }
                }
                return data
            })
        let totals = reads.withLock { $0 }
        XCTAssertEqual(totals.pin, length)
        XCTAssertEqual(totals.eof, 1)
        XCTAssertGreaterThan(totals.decode, 0)
        // A healthy iOS run requested one pass plus 81 bytes in 298 ranges.
        // Two partial 64 KiB pages per range bring that to at most 2.23 passes.
        // Allow four for request variation, well below the repeated EOF reads.
        XCTAssertLessThanOrEqual(totals.decode, 4 * length)
    }

    func testManagedOriginalFLACNativeRejectsChangedInputsAndInvalidBudget() async throws {
        let (report, joined) = try await pcmPackage()
        let raw = tinyFLAC
        var changed = joined
        changed[0] ^= 1
        do {
            try await report.verifyNativePCM(
                source: Self.localPages(raw), joined: Self.localPages(changed))
            XCTFail("Accepted substituted media")
        } catch FLACStage.PCMFailure.identity {}
        for invalid in [Duration.zero, .seconds(121)] {
            do {
                try await report.verifyNativePCM(
                    source: { _ in
                        XCTFail("Unexpected read")
                        return Data()
                    },
                    joined: { _ in
                        XCTFail("Unexpected read")
                        return Data()
                    }, budget: invalid)
                XCTFail("Accepted invalid time budget")
            } catch FLACStage.Failure.limit {}
        }
    }

    func testManagedOriginalFLACNativeCancellationInsideInput() async throws {
        let (report, joined) = try await pcmPackage()
        let raw = tinyFLAC
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let task = Task {
            try await report.verifyNativePCM(
                source: { range in
                    calls.withLock { $0 += 1 }
                    withUnsafeCurrentTask { $0?.cancel() }
                    return try Self.localPages(raw)(range)
                }, joined: Self.localPages(joined))
        }
        do {
            try await task.value
            XCTFail("Accepted cancellation during the first read")
        } catch is CancellationError {}
        XCTAssertEqual(calls.withLock { $0 }, 1)
    }

    private func stagingRoot(_ account: String) throws -> (URL, URL) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        try fm.createDirectory(
            at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let directory = FoundationDownloadStorage.directory(scope: account, root: root)
        try fm.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return (root, directory)
    }

    private func confirmNoStageFiles(_ directory: URL) throws {
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testManagedOriginalFLACLocalRequiresMatchingOwnerAndScopedDirectory() async throws {
        let library = flacStageLibrary()
        let owner = library.catalogAccountIdentity
        let (root, account) = try stagingRoot(owner)
        let fm = FileManager.default
        let other = root.appendingPathComponent("untouched", isDirectory: true)
        try fm.moveItem(at: account, to: other)
        try fm.createSymbolicLink(atPath: account.path, withDestinationPath: other.path)
        for wrongOwner in [true, false] {
            do {
                try await FLACStage.verifyLocal(
                    owner: wrongOwner ? "another" : owner, root: root, packetsPerSegment: 1,
                    expectedSHA256: Data(SHA256.hash(data: tinyFLAC)), isCurrent: { true },
                    snapshot: {
                        try await library.managedOriginalSnapshot(
                            for: self.proposalTrack, phase: $0)
                    },
                    pull: { _ in
                        XCTFail("Read before ownership proof")
                        return nil
                    })
                XCTFail("Accepted the wrong owner or a symlink")
            } catch Binding.Failure.unauthorized {
                XCTAssertTrue(wrongOwner)
            } catch FoundationDownloadError.storage {
                XCTAssertFalse(wrongOwner)
            }
            try confirmNoStageFiles(other)
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: account.path), other.path)
        }
    }

    func testManagedOriginalFLACLocalRetirementAndCorruptionLeaveNoFiles() async throws {
        let library = flacStageLibrary()
        let owner = library.catalogAccountIdentity
        let (root, directory) = try stagingRoot(owner)
        let raw = tinyFLAC
        for retired in [false, true] {
            let current = OSAllocatedUnfairLock(initialState: true)
            var reads = 0
            var snapshots = 0
            do {
                try await FLACStage.verifyLocal(
                    owner: owner, root: root, packetsPerSegment: 1, expectedSHA256: Data(count: 32),
                    isCurrent: { current.withLock { $0 } },
                    snapshot: {
                        snapshots += 1
                        return try await library.managedOriginalSnapshot(
                            for: self.proposalTrack, phase: $0)
                    },
                    pull: { limit in
                        try self.confirmNoStageFiles(directory)
                        let start = reads
                        guard start < raw.count else { return nil }
                        if retired && start > 0 { current.withLock { $0 = false } }
                        reads += min(16, limit, raw.count - start)
                        return raw.subdata(in: start..<reads)
                    })
                XCTFail("Expected invalidation")
            } catch Binding.Failure.substituted {
                XCTAssertFalse(retired)
            } catch FoundationDownloadError.cancelled {
                XCTAssertTrue(retired)
            }
            XCTAssertEqual(snapshots, 1)
            XCTAssertGreaterThan(reads, 16)
            try confirmNoStageFiles(directory)
        }
    }

    func testManagedOriginalFLACLocalTaskCancellationAfterWrites() async throws {
        let library = flacStageLibrary()
        let owner = library.catalogAccountIdentity
        let (root, directory) = try stagingRoot(owner)
        let raw = tinyFLAC
        let track = proposalTrack
        let operation = Task {
            var offset = 0
            try await FLACStage.verifyLocal(
                owner: owner, root: root, packetsPerSegment: 1,
                expectedSHA256: Data(SHA256.hash(data: raw)), isCurrent: { true },
                snapshot: { try await library.managedOriginalSnapshot(for: track, phase: $0) },
                pull: { limit in
                    guard offset < raw.count else {
                        withUnsafeCurrentTask { $0?.cancel() }
                        return nil
                    }
                    let end = min(offset + limit, raw.count)
                    defer { offset = end }
                    return raw.subdata(in: offset..<end)
                })
        }
        do {
            try await operation.value
            XCTFail("Accepted cancelled staging")
        } catch is CancellationError {}
        try confirmNoStageFiles(directory)
    }

    func testManagedOriginalFLACIssuedRangesRequireAllDistinctBytes() throws {
        var ledger = try FLACStage.IssuedRanges(length: 100_000)
        try ledger.include(50_001..<100_000)
        try ledger.include(0..<50_000)
        try ledger.include(0..<50_000)
        XCTAssertFalse(ledger.complete)
        try ledger.include(49_999..<50_002)
        XCTAssertTrue(ledger.complete)
        for invalid in [0..<0, -1..<4, 0..<65_537, 99_999..<100_001, Int.min..<Int.max] {
            XCTAssertThrowsError(try ledger.include(invalid))
        }
        XCTAssertThrowsError(try FLACStage.IssuedRanges(length: 0))
        XCTAssertThrowsError(try FLACStage.IssuedRanges(length: 4_194_305))
        var fragments = try FLACStage.IssuedRanges(length: 512)
        for i in 0..<128 { try fragments.include((i * 2)..<(i * 2 + 1)) }
        XCTAssertThrowsError(try fragments.include(256..<257))
        XCTAssertFalse(fragments.complete)
    }

    func testManagedOriginalFLACUnboundBytesCannotReachConsumer() async throws {
        let library = flacStageLibrary()
        let owner = library.catalogAccountIdentity
        let (root, directory) = try stagingRoot(owner)
        let raw = tinyFLAC
        var offset = 0
        do {
            try await FLACStage.withVerifiedResources(
                owner: owner, root: root, packetsPerSegment: 1, expectedSHA256: Data(count: 32),
                isCurrent: { true },
                snapshot: {
                    try await library.managedOriginalSnapshot(for: self.proposalTrack, phase: $0)
                },
                pull: { limit in
                    guard offset < raw.count else { return nil }
                    let end = min(offset + limit, raw.count)
                    defer { offset = end }
                    return raw.subdata(in: offset..<end)
                }, consume: { _ in XCTFail("Issued unbound resources") })
            XCTFail("Accepted invalid digest")
        } catch Binding.Failure.substituted {}
        try confirmNoStageFiles(directory)
    }

    func testManagedOriginalFLACHandoffRequiresCompleteOutputAboveReserve() throws {
        let reserve = UInt64(FoundationDownloadTransport.storageReserve)
        let required = 8_192
        let exact = reserve + UInt64(required)
        XCTAssertEqual(
            try FLACStage.capacityAboveReserve(
                blocks: exact / 4_096, blockSize: 4_096, required: required),
            Int64(required))
        for free in [reserve, exact - 1] {
            XCTAssertThrowsError(
                try FLACStage.capacityAboveReserve(blocks: free, blockSize: 1, required: required)
            ) { XCTAssertEqual($0 as? FoundationDownloadError, .storage) }
        }
    }

    func testManagedOriginalFLACHandoffRejectsUnrepresentableCapacity() throws {
        for size: UInt64 in [0, 1, 2] {
            XCTAssertThrowsError(
                try FLACStage.capacityAboveReserve(blocks: .max, blockSize: size, required: 1)
            ) { XCTAssertEqual($0 as? FoundationDownloadError, .storage) }
        }
        XCTAssertThrowsError(
            try FLACStage.capacityAboveReserve(blocks: 1_000_000, blockSize: 4_096, required: -1))
    }

    func testManagedOriginalFLACIngestRejectsMalformedChunksBeforePackaging() async throws {
        let library = flacStageLibrary()
        let owner = library.catalogAccountIdentity
        let (root, directory) = try stagingRoot(owner)
        let raw = tinyFLAC
        let cases: [([Data], Binding.Failure)] = [
            ([], .truncated), ([Data(raw.dropLast())], .truncated),
            ([raw, Data()], .stalled), ([raw, Data([1])], .oversized),
            ([Data(count: raw.count + 2)], .oversized),
        ]
        for (chunks, expected) in cases {
            var snapshots = 0
            var read = chunks.makeIterator()
            do {
                try await FLACStage.withIngestedResources(
                    owner: owner, root: root, packetsPerSegment: 1, isCurrent: { true },
                    snapshot: {
                        snapshots += 1
                        return try await library.managedOriginalSnapshot(
                            for: self.proposalTrack, phase: $0)
                    },
                    next: { limit in
                        XCTAssertTrue((1...65_536).contains(limit))
                        return read.next()
                    },
                    consume: { _ in XCTFail("Exposed malformed input") })
                XCTFail("Accepted malformed input")
            } catch let error as Binding.Failure {
                XCTAssertEqual(error, expected)
            }
            XCTAssertEqual(snapshots, 1)
            try confirmNoStageFiles(directory)
        }
    }

    func testManagedOriginalFLACIngestRequiresEligibleCurrentOwnerBeforeRead() async throws {
        for wrongOwner in [true, false] {
            let library = flacStageLibrary(depth: wrongOwner ? 16 : 24)
            let owner = wrongOwner ? "other" : library.catalogAccountIdentity
            let (root, directory) = try stagingRoot(owner)
            do {
                try await FLACStage.withIngestedResources(
                    owner: owner, root: root, packetsPerSegment: 1, isCurrent: { true },
                    snapshot: {
                        try await library.managedOriginalSnapshot(
                            for: self.proposalTrack, phase: $0)
                    },
                    next: { _ in
                        XCTFail("Read before authorization")
                        return nil
                    },
                    consume: { _ in XCTFail("Exposed ineligible source") })
                XCTFail("Accepted ineligible source")
            } catch Binding.Failure.unauthorized {
                XCTAssertTrue(wrongOwner)
            } catch FLACStage.Failure.candidate {
                XCTAssertFalse(wrongOwner)
            }
            try confirmNoStageFiles(directory)
        }
    }

    func testManagedOriginalFLACIngestRejectsReplayedAndChangedSourceBeforePackaging() async throws
    {
        let library = flacStageLibrary()
        let owner = library.catalogAccountIdentity
        let (root, directory) = try stagingRoot(owner)
        for replay in [true, false] {
            let replacement = flacStageLibrary(rate: 44_100)
            var receipt: Binding.Snapshot?
            var snapshots = 0
            var pending: Data? = tinyFLAC
            do {
                try await FLACStage.withIngestedResources(
                    owner: owner, root: root, packetsPerSegment: 1, isCurrent: { true },
                    snapshot: { phase in
                        snapshots += 1
                        if let receipt, replay { return receipt }
                        let active = snapshots == 1 ? library : replacement
                        let current = try await active.managedOriginalSnapshot(
                            for: self.proposalTrack, phase: phase)
                        receipt = current
                        return current
                    },
                    next: { _ in
                        defer { pending = nil }
                        return pending
                    },
                    consume: { _ in XCTFail("Exposed changed source") })
                XCTFail("Accepted changed source")
            } catch let error as Binding.Failure {
                XCTAssertEqual(error, replay ? .stale : .changed)
            }
            XCTAssertEqual(snapshots, 2)
            try confirmNoStageFiles(directory)
        }
    }

    func testManagedOriginalFLACIngestCancellationAndRetirementAtEOF() async throws {
        let library = flacStageLibrary()
        let owner = library.catalogAccountIdentity
        let (root, directory) = try stagingRoot(owner)
        let raw = tinyFLAC
        let track = proposalTrack
        for retire in [false, true] {
            let current = OSAllocatedUnfairLock(initialState: true)
            let operation = Task {
                var pending: Data? = raw
                try await FLACStage.withIngestedResources(
                    owner: owner, root: root, packetsPerSegment: 1,
                    isCurrent: { current.withLock { $0 } },
                    snapshot: { try await library.managedOriginalSnapshot(for: track, phase: $0) },
                    next: { limit in
                        if let bytes = pending {
                            pending = nil
                            return bytes
                        }
                        XCTAssertEqual(limit, 1)
                        await Task.yield()
                        if retire {
                            current.withLock { $0 = false }
                        } else {
                            withUnsafeCurrentTask { $0?.cancel() }
                        }
                        return nil
                    },
                    consume: { _ in XCTFail("Exposed cancelled source") })
            }
            do {
                try await operation.value
                XCTFail("Accepted cancelled source")
            } catch is CancellationError {
                XCTAssertFalse(retire)
            } catch FoundationDownloadError.cancelled {
                XCTAssertTrue(retire)
            }
            try confirmNoStageFiles(directory)
        }
    }

    func testManagedOriginalFLACResponseRequiresExactURLStatusAndLength() throws {
        let url = base.appendingPathComponent("Items/fixture/Download")
        func check(_ code: Int, _ headers: [String: String], at location: URL? = nil) throws {
            let response = try XCTUnwrap(
                HTTPURLResponse(
                    url: location ?? url, statusCode: code, httpVersion: "HTTP/1.1",
                    headerFields: headers))
            try FoundationDownloadTransport.checkManagedOriginalResponse(
                response, url: url, expected: 57)
        }
        let valid = ["Content-Length": "57"]
        try check(200, valid)
        try check(200, ["Content-Length": "57", "Content-Encoding": "identity"])
        for code in [201, 204, 206, 301, 302, 304, 307, 308, 400, 401, 403, 404, 500] {
            XCTAssertThrowsError(try check(code, valid)) {
                let reason: FoundationDownloadError =
                    [401, 403].contains(code) ? .permission : .response
                XCTAssertEqual($0 as? FoundationDownloadError, reason)
            }
        }
        for unexpected in [
            url.appendingPathComponent("other"), URL(string: url.absoluteString + "?")!,
            URL(string: "https://different.invalid/Items/fixture/Download")!,
        ] {
            XCTAssertThrowsError(try check(200, valid, at: unexpected))
        }
        for length in ["", "0", "-1", "056", "56", "58", "57, 57", "9223372036854775808"] {
            XCTAssertThrowsError(try check(200, ["Content-Length": length]))
        }
        XCTAssertThrowsError(try check(200, [:]))
        for (key, value) in [
            ("Content-Encoding", "gzip"), ("Content-Range", "bytes 0-56/57"),
            ("Transfer-Encoding", "chunked"),
        ] {
            XCTAssertThrowsError(try check(200, ["Content-Length": "57", key: value]))
        }
    }

    private var preflightFLAC: String {
        copyMetadata.replacingOccurrences(of: "M4A", with: "FLAC")
            .replacingOccurrences(of: "ALAC", with: "FLAC")
            .replacingOccurrences(of: #""BitDepth":24"#, with: #""BitDepth":16"#)
    }

    @MainActor
    private func assessmentManager(_ library: FoundationJellyfinLibrary) throws
        -> FoundationDownloads
    {
        let (root, _) = try stagingRoot(library.catalogAccountIdentity)
        return FoundationDownloads(
            scope: library.catalogAccountIdentity, library: library, root: root,
            transfer: { _, _, _, _ in XCTFail("Unexpected ordinary transfer") },
            monitorConnectivity: false, systemManagedDownloads: { true },
            nativeTransfer: { _, _, _, _ in
                XCTFail("Unexpected converted transfer")
                throw FoundationDownloadError.response
            })
    }

    private func conversionMP3Metadata(bytes: Int, container: String = "mp3") -> String {
        """
        {"Id":"\(proposalTrack.id)","Type":"Audio","CanDownload":true,"RunTimeTicks":10448980,
        "MediaSources":[{"Id":"fixture-source","Protocol":"File","Container":"\(container)",
        "Size":\(bytes),"RunTimeTicks":10448980,"MediaStreams":[
        {"Type":"Audio","Index":0,"Codec":"mp3","BitRate":128000,"SampleRate":44100,
        "Channels":2}]}]}
        """
    }

    func testOriginalConversionRoutesKeepFLACAndRejectUnsupportedPrecision() async throws {
        typealias Packaging = Binding.Candidate.Packaging
        let mp3 = conversionMP3Metadata(bytes: 8192)
        let pcm = copyMetadata.replacingOccurrences(of: "M4A", with: "wav")
            .replacingOccurrences(of: "ALAC", with: "pcm_s16le")
            .replacingOccurrences(of: "950000", with: "1536000")
            .replacingOccurrences(of: "BitDepth\":24", with: "BitDepth\":16")
        let alac = copyMetadata.replacingOccurrences(of: "BitDepth\":24", with: "BitDepth\":16")
        let aac = copyMetadata.replacingOccurrences(of: "ALAC", with: "aac")
            .replacingOccurrences(of: #""BitDepth":24"#, with: #""Profile":"LC""#)
        let cases: [(String, Packaging?)] = [
            (preflightFLAC, .directFLAC), (pcm, .exactPCM), (alac, .exactPCM),
            (aac, .decodedStereo), (copyMetadata, nil), (mp3, .decodedStereo),
            (conversionMP3Metadata(bytes: 8192, container: "Audio/MPEG"), .decodedStereo),
            (conversionMP3Metadata(bytes: 8192, container: "mpga"), .decodedStereo),
            (conversionMP3Metadata(bytes: 64 * 1024 * 1024 + 1), nil),
            (mp3.replacingOccurrences(of: "44100", with: "32000"), nil),
            (mp3.replacingOccurrences(of: "10448980", with: "6000000000"), .decodedStereo),
            (aac.replacingOccurrences(of: "LC", with: "HE-AAC"), nil),
        ]
        for (metadata, expected) in cases {
            let library = proposalLibrary(policy: copyPolicy, metadata: metadata)
            let decision = try await library.managedOriginalEligibility(for: proposalTrack)
            guard case .candidate(let candidate) = decision else {
                return XCTFail("Unexpected metadata rejection: \(decision)")
            }
            XCTAssertEqual(candidate.packaging, expected, metadata)
        }
    }

    #if DEBUG
        @MainActor
        private final class AutomaticFixture {
            var revision: UInt = 0
            var quality = FoundationDownloadQuality.original
            var managed = true
            var paths: [String] = []
            var commits: [String] = []
            var intents: [FoundationDownloads.OriginalIntent] = []
            var directory: URL?
            var onRead: (() -> Void)?
            var commit = true
            let stillMissing = OSAllocatedUnfairLock(initialState: true)
            var withdrawnReceipt: URL?
            func record(_ path: String) {
                paths.append(path)
                onRead?()
            }
        }

        private var secondAutomaticTrack: FoundationItem {
            FoundationItem(
                id: "00000000000000000000000000000003", title: "Second", subtitle: "",
                kind: .track, duration: 180)
        }

        @MainActor
        private func automaticManager(
            _ fixture: AutomaticFixture, unsupported: Bool = false,
            paused: Bool? = nil, excluded: Bool = false, denied: Bool = false,
            otherWorker: Bool = false, unexpanded: Bool = false, withdrawn: Bool = false,
            shared: Bool = false
        ) throws -> FoundationDownloads {
            let session = proposalLibrary().session
            let policy =
                denied
                ? copyPolicy.replacingOccurrences(
                    of: #""EnableContentDownloading":true"#,
                    with: #""EnableContentDownloading":false"#)
                : copyPolicy
            let first = proposalTrack.id
            let second = secondAutomaticTrack.id
            let source = unsupported ? copyMetadata : preflightFLAC
            let other = preflightFLAC.replacingOccurrences(of: first, with: second)
            let library = FoundationJellyfinLibrary(session: session) { request in
                let url = try XCTUnwrap(request.url)
                await fixture.record(url.path)
                let json: String
                switch url.path {
                case "/jellyfin/Users/" + session.userID:
                    json = """
                        {"Id":"\(session.userID)","Policy":{
                        "AuthenticationProviderId":"fixture-auth","PasswordResetProviderId":"fixture-reset",\(policy)}}
                        """
                case "/jellyfin/Items/" + first: json = source
                case "/jellyfin/Items/" + second: json = other
                default:
                    XCTFail("Only policy and item metadata may be read")
                    throw FoundationDownloadError.response
                }
                return (
                    Data(json.utf8),
                    HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            let (root, directory) = try stagingRoot(library.catalogAccountIdentity)
            fixture.directory = directory
            let stillMissing = fixture.stillMissing
            if paused != nil || otherWorker {
                var saved = FoundationDownloadManifest()
                if let paused {
                    saved.owners = [
                        .init(
                            id: "track:" + first, item: .init(proposalTrack),
                            tracks: unexpanded ? [] : [.init(proposalTrack)], paused: paused,
                            expanded: !unexpanded,
                            requestedQuality: .original, systemManaged: true)
                    ]
                }
                if otherWorker {
                    saved.owners.append(
                        .init(
                            id: "track:" + second, item: .init(secondAutomaticTrack),
                            tracks: [.init(secondAutomaticTrack)], paused: false, expanded: true,
                            requestedQuality: .original, systemManaged: true))
                }
                if excluded { saved.excludedTrackIDs = [first] }
                try FoundationDownloadStorage.prepare(directory)
                if withdrawn {
                    typealias File = FoundationDownloadManifest.File
                    let scope = directory.lastPathComponent
                    let sessionID =
                        "dev.novoluxor.velacanto.offline." + scope + "." + UUID().uuidString
                    let store = FoundationNativeAllocationStore(
                        directory: directory, sessionIdentifier: sessionID, trackID: first)
                    let url = directory.appendingPathComponent("removed.movpkg", isDirectory: true)
                    let package = FoundationNativeDownloadPackage(
                        nativeURL: url, bookmark: Data([1]), sessionIdentifier: sessionID,
                        namespaceBookmark: Data([2]))
                    let receipt = FoundationNativeAllocationStore.Receipt(
                        scope: scope, sessionIdentifier: sessionID, taskIdentifier: 7,
                        trackID: first,
                        nativeURL: url, phase: .allocated,
                        namespaceBookmark: package.namespaceBookmark,
                        package: package, creationVersion: 1, completionAttempted: true)
                    try JSONEncoder().encode(receipt).write(to: store.receiptURL)
                    let timeline = File.Original.Timeline(frames: 96_017, rate: 48_000, channels: 2)
                    let proof = try File.Original(
                        timeline: timeline, name: "removed.movpkg", bytes: 1024,
                        receipt: receipt, deliveryV1: Data(repeating: 1, count: 32))
                    let file = File(
                        name: "removed.movpkg", bytes: 1024, digest: "", nativePackage: package,
                        nativeRendition: .init(
                            requestedQuality: .original, declaredAudioCodec: "flac",
                            container: "hls",
                            duration: timeline.duration), original: proof)
                    saved.files[first] = file
                    try saved.withdraw(first, file: file, directory: directory)
                    saved.excludedTrackIDs = [first, second]
                    fixture.withdrawnReceipt = store.receiptURL
                    if shared {
                        let playlist = FoundationItem(
                            id: second, title: "Fixture", subtitle: "", kind: .playlist,
                            duration: nil, primaryImageTag: nil)
                        saved.owners.append(
                            .init(
                                id: "playlist:" + second, item: .init(playlist),
                                tracks: [.init(proposalTrack)], paused: true, expanded: true))
                    }
                }
                try FoundationDownloadStorage.save(saved, directory: directory)
            }
            let manager = FoundationDownloads(
                scope: library.catalogAccountIdentity, library: library, root: root,
                transfer: { _, _, _, _ in XCTFail("Unexpected ordinary transfer") },
                monitorConnectivity: false, requestedQuality: { fixture.quality },
                systemManagedDownloads: { fixture.managed },
                downloadOptionsRevision: { fixture.revision },
                nativeTransfer: { _, _, _, _ in
                    XCTFail("Unexpected native transfer")
                    throw FoundationDownloadError.response
                },
                nativeResolution: { package, scope in
                    if withdrawn {
                        return stillMissing.withLock { $0 } ? .provenMissing : .unverifiable
                    }
                    return package.resolution(scope: scope)
                })
            manager.isolatedOriginalCommit = { checked in
                fixture.intents.append(checked.intent)
                fixture.commits.append(checked.intent.ownerID)
                return fixture.commit
            }
            manager.updateConnectivity(isAllowed: true)
            return manager
        }

        @MainActor
        private func waitForAutomatic(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(condition())
        }

        @MainActor
        func testOriginalFailureDetailsKeepTheCauseWithoutServerText() throws {
            let secret = NSError(
                domain: "private", code: 9,
                userInfo: [
                    NSLocalizedDescriptionKey: "private song and server text"
                ])
            let cases: [(Error, FoundationDownloadError)] = [
                (FoundationDownloadError.permission, .permission),
                (FoundationDownloadError.cleanup, .originalProblem(.receipt)),
                (Binding.Failure.changed, .originalProblem(.changed)),
                (Binding.Failure.unauthorized, .originalProblem(.metadata)),
                (FLACStage.Failure.duration, .originalProblem(.timing)),
                (FLACStage.PCMFailure.mismatch, .originalProblem(.verification)),
                (FoundationDownloadError.originalProblem(.size), .originalProblem(.size)),
                (secret, .originalProblem(.processing)),
            ]
            for (error, expected) in cases {
                let result = FoundationDownloads.originalFailure(error)
                XCTAssertEqual(result, expected)
                XCTAssertFalse(result.localizedDescription.contains("private"))
            }
            XCTAssertEqual(
                FLACStage.conversionError(FLACStage.Failure.duration, codec: "aac"),
                .originalProblem(.timing))
            XCTAssertEqual(
                FLACStage.conversionError(secret, codec: "mp3"),
                .originalProblem(.encoding))
        }

        @MainActor
        func testOriginalFailureDetailsSeparateFreshRefusalsAndCommitFailure() async throws {
            for scenario in 0..<3 {
                let fixture = AutomaticFixture()
                fixture.commit = false
                let manager = try automaticManager(
                    fixture, unsupported: scenario == 0, denied: scenario == 1)
                defer { manager.invalidate() }
                manager.downloadAgain(proposalTrack)
                try await waitForAutomatic { manager.optionsRequest != nil }
                let choice = try XCTUnwrap(manager.optionsRequest)
                let expected: [FoundationDownloadError] = [
                    .unsupportedManagedOriginalSource, .permission, .originalProblem(.admission),
                ]
                XCTAssertEqual(choice.issue, expected[scenario])
                XCTAssertTrue(choice.hasOneTimeAlternatives)
                XCTAssertTrue(manager.owners.isEmpty)
                XCTAssertEqual(fixture.commits.count, scenario == 2 ? 1 : 0)
            }
        }

        @MainActor
        func testOriginalFailureDetailsExplicitAgainPreservesPausedIdentityAndExclusions()
            async throws
        {
            for excluded in [true, false] {
                let fixture = AutomaticFixture()
                let manager = try automaticManager(fixture, paused: true, excluded: excluded)
                defer { manager.invalidate() }
                let owner = try XCTUnwrap(manager.owners.first)
                manager.downloadAgain(proposalTrack)
                try await waitForAutomatic { manager.pendingOriginals.isEmpty }
                if excluded {
                    XCTAssertEqual(manager.optionsRequest?.issue, .originalProblem(.excluded))
                    XCTAssertTrue(fixture.paths.isEmpty)
                    XCTAssertTrue(fixture.intents.isEmpty)
                } else {
                    XCTAssertNil(manager.optionsRequest)
                    let intent = try XCTUnwrap(fixture.intents.first)
                    XCTAssertTrue(intent.isRetry)
                    XCTAssertEqual(intent.ownerIdentity, owner.reconciliationIdentity)
                    XCTAssertEqual(fixture.paths.count, 2)
                }
                let saved = try FoundationDownloadStorage.load(
                    directory: XCTUnwrap(fixture.directory))
                XCTAssertEqual(saved.excludedTrackIDs?.contains(proposalTrack.id) == true, excluded)
                XCTAssertEqual(
                    manager.owners.first?.reconciliationIdentity, owner.reconciliationIdentity)
            }
        }

        @MainActor
        func testRemovedOriginalRequiresDownloadAgainAndFreshMetadata() async throws {
            let fixture = AutomaticFixture()
            let manager = try automaticManager(fixture, paused: false, withdrawn: true)
            defer { manager.invalidate() }
            let owner = try XCTUnwrap(manager.owners.first)
            XCTAssertTrue(manager.canDownloadRemovedOriginal(proposalTrack))
            XCTAssertFalse(manager.canDownloadRemovedOriginal(secondAutomaticTrack))
            XCTAssertTrue(manager.hasDownloadedData(for: proposalTrack))
            XCTAssertFalse(manager.isReady(proposalTrack))
            XCTAssertTrue(fixture.paths.isEmpty)
            let directory = try XCTUnwrap(fixture.directory)
            let before = try FoundationDownloadStorage.load(directory: directory)
            let receipt = try XCTUnwrap(fixture.withdrawnReceipt)
            let bytes = try Data(contentsOf: receipt)
            manager.retry(ownerID: owner.id)
            let blocked = try XCTUnwrap(manager.optionsRequest)
            XCTAssertTrue(blocked.requiresNewRequest)
            manager.dismissDownloadOptions(requestID: blocked.id)
            XCTAssertTrue(fixture.paths.isEmpty)
            manager.downloadAgain(proposalTrack)
            manager.downloadAgain(proposalTrack)
            XCTAssertEqual(manager.pendingOriginals.count, 1)
            let token = try XCTUnwrap(manager.pendingOriginals.first?.id)
            try await waitForAutomatic { manager.pendingOriginals.isEmpty }
            XCTAssertNil(manager.optionsRequest)
            XCTAssertEqual(fixture.paths.count, 2)
            XCTAssertEqual(fixture.commits, [owner.id])
            let intent = try XCTUnwrap(fixture.intents.first)
            XCTAssertFalse(intent.isRetry)
            XCTAssertEqual(intent.ownerIdentity, token)
            XCTAssertNotEqual(intent.ownerIdentity, owner.reconciliationIdentity)
            // The isolated observer has no permit. Only a real commit can change ownership.
            let after = try FoundationDownloadStorage.load(directory: directory)
            XCTAssertEqual(before.removedOriginals, after.removedOriginals)
            XCTAssertEqual(before.excludedTrackIDs, after.excludedTrackIDs)
            XCTAssertEqual(try Data(contentsOf: receipt), bytes)
        }

        @MainActor
        func testRemovedOriginalRefusesStaleProofAndOtherOwners() async throws {
            for mode in ["shared", "unknown", "late", "damaged", "cancelled", "changed"] {
                let fixture = AutomaticFixture()
                let manager = try automaticManager(
                    fixture, paused: false, withdrawn: true, shared: mode == "shared")
                defer { manager.invalidate() }
                let directory = try XCTUnwrap(fixture.directory)
                let receipt = try XCTUnwrap(fixture.withdrawnReceipt)
                if mode == "damaged" { try Data([0]).write(to: receipt, options: .atomic) }
                let bytes = try Data(contentsOf: receipt)
                let before = try FoundationDownloadStorage.load(directory: directory)
                XCTAssertEqual(manager.canDownloadRemovedOriginal(proposalTrack), mode != "shared")
                if mode == "unknown" { fixture.stillMissing.withLock { $0 = false } }
                if mode == "late" {
                    fixture.onRead = { [weak fixture] in
                        fixture?.stillMissing.withLock { $0 = false }
                    }
                }
                manager.downloadAgain(proposalTrack)
                if mode == "cancelled" { manager.leaveOriginalForeground() }
                if mode == "changed" { fixture.revision += 1 }
                try await waitForAutomatic { manager.pendingOriginals.isEmpty }
                XCTAssertEqual(fixture.paths.count, mode == "late" ? 2 : 0, mode)
                XCTAssertTrue(fixture.commits.isEmpty, mode)
                XCTAssertFalse(manager.isReady(proposalTrack))
                let after = try FoundationDownloadStorage.load(directory: directory)
                XCTAssertEqual(before.removedOriginals, after.removedOriginals)
                XCTAssertEqual(before.excludedTrackIDs, after.excludedTrackIDs)
                XCTAssertEqual(try Data(contentsOf: receipt), bytes)
            }
        }

        @MainActor
        func testFreshOriginalTapWithOtherWorkerKeepsFirstAdmissionIndependent() async throws {
            let fixture = AutomaticFixture()
            let manager = try automaticManager(fixture, otherWorker: true)
            defer { manager.invalidate() }
            XCTAssertFalse(manager.hasDownloadedData(for: proposalTrack))
            manager.downloadAgain(proposalTrack)
            XCTAssertNil(manager.optionsRequest)
            XCTAssertEqual(manager.pendingOriginals.first?.request.item.id, proposalTrack.id)
            try await waitForAutomatic {
                manager.pendingOriginals.isEmpty && manager.owners.last?.state == .failed
            }
            XCTAssertEqual(fixture.commits, ["track:" + proposalTrack.id])
            XCTAssertEqual(fixture.paths.count, 2)
            XCTAssertNil(manager.optionsRequest)
        }

        @MainActor
        func testFreshOriginalTapAfterSongRemovalCannotInheritStaleSheet() async throws {
            let fixture = AutomaticFixture()
            let manager = try automaticManager(fixture, paused: true)
            defer { manager.invalidate() }
            let owner = try XCTUnwrap(manager.owners.first)
            fixture.managed = false
            manager.retry(ownerID: owner.id)
            let old = try XCTUnwrap(manager.optionsRequest)
            XCTAssertEqual(old.item.id, proposalTrack.id)
            manager.removeTrack(proposalTrack)
            XCTAssertNil(manager.optionsRequest)
            fixture.managed = true
            fixture.commit = false
            manager.downloadAgain(secondAutomaticTrack)
            try await waitForAutomatic { manager.optionsRequest != nil }
            manager.dismissDownloadOptions(requestID: old.id)
            let latest = try XCTUnwrap(manager.optionsRequest)
            XCTAssertEqual(latest.item.id, secondAutomaticTrack.id)
            XCTAssertEqual(latest.issue, .originalProblem(.admission))
            XCTAssertNil(latest.previousOriginalFailure)
            XCTAssertEqual(fixture.commits, ["track:" + secondAutomaticTrack.id])
        }

        @MainActor
        func testOriginalRetryOnlyIsolatesPinnedRetirementForAnotherTrack() async throws {
            for same in [true, false] {
                let fixture = AutomaticFixture()
                let manager = try automaticManager(fixture, paused: true)
                defer { manager.invalidate() }
                let owner = try XCTUnwrap(manager.owners.first)
                let directory = try XCTUnwrap(fixture.directory)
                let scope = directory.lastPathComponent
                let id = "dev.novoluxor.velacanto.offline." + scope + "." + UUID().uuidString
                let track = same ? proposalTrack.id : secondAutomaticTrack.id
                let store = FoundationNativeAllocationStore(
                    directory: directory, sessionIdentifier: id, trackID: track)
                let url = directory.appendingPathComponent("fixture.movpkg", isDirectory: true)
                let package = FoundationNativeDownloadPackage(
                    nativeURL: url, bookmark: Data([1]), sessionIdentifier: id,
                    namespaceBookmark: Data([2]))
                let receipt = FoundationNativeAllocationStore.Receipt(
                    scope: scope, sessionIdentifier: id, taskIdentifier: 7, trackID: track,
                    nativeURL: url, phase: .allocated, namespaceBookmark: package.namespaceBookmark,
                    package: package, retired: true, creationVersion: 1, completionAttempted: true,
                    unpublishedOriginal: true)
                let bytes = try JSONEncoder().encode(receipt)
                try bytes.write(to: store.receiptURL, options: .atomic)
                let (_, pin) = try FoundationScopedAccountRemoval.snapshotRetired(store)
                let saved = try FoundationDownloadStorage.load(directory: directory)
                for mode in ["cold", "live", "replaced"] {
                    if mode == "replaced" {
                        try bytes.write(to: store.receiptURL, options: .atomic)
                    }
                    let clear = await FoundationScopedAccountRemoval.retryInventoryIsClear(
                        directory: directory, expected: saved, ownerID: owner.id,
                        trackID: proposalTrack.id, retiredPins: mode == "cold" ? [:] : [id: pin])
                    XCTAssertEqual(clear, !same && mode == "live", mode)
                    XCTAssertEqual(try Data(contentsOf: store.receiptURL), bytes)
                    XCTAssertFalse(FoundationScopedAccountRemoval.hasDrainMarker(store))
                }
            }
        }

        @MainActor
        func testOriginalRetryWaitsForOtherWorkerAndRechecksAfterItStops() async throws {
            for cancel in [false, true] {
                let fixture = AutomaticFixture()
                let manager = try automaticManager(fixture, paused: true, otherWorker: true)
                defer { manager.invalidate() }
                let owner = try XCTUnwrap(manager.owners.first)
                manager.retry(ownerID: owner.id)
                let pending = try XCTUnwrap(manager.pendingOriginals.first)
                XCTAssertNil(manager.optionsRequest)
                XCTAssertTrue(fixture.paths.isEmpty)
                if cancel { manager.cancelOriginalCheck(pending.id) }
                try await waitForAutomatic {
                    manager.pendingOriginals.isEmpty && manager.owners.last?.state == .failed
                }
                XCTAssertEqual(fixture.commits, cancel ? [] : [owner.id])
                XCTAssertEqual(fixture.paths.count, cancel ? 0 : 2)
                XCTAssertEqual(
                    manager.owners.first?.reconciliationIdentity, owner.reconciliationIdentity)
                XCTAssertNil(manager.optionsRequest)
            }
        }

        @MainActor
        func testOriginalRetryBlockedMessagesDistinguishCauseAndPreservePriorFailure() throws {
            let reasons: [FoundationDownloadError.OriginalProblem] = [
                .leased, .active, .inventory, .settling, .previousSession, .otherSession,
                .removing, .receipt,
            ]
            let messages = reasons.map { $0.message }
            XCTAssertEqual(Set(messages).count, reasons.count)
            let first = FoundationDownloadError.originalProblem(.offlineDuration)
            let request = FoundationDownloads.OptionsRequest(
                item: proposalTrack, initial: .init(quality: .original, systemManaged: true),
                action: .preferencesOnly, ownerIdentity: UUID(),
                issue: .originalProblem(.previousSession),
                previousOriginalFailure: first)
            XCTAssertEqual(request.previousOriginalFailure, first)
            XCTAssertEqual(request.issue, .originalProblem(.previousSession))
            XCTAssertTrue(request.requiresNewRequest)
        }

        @MainActor
        func testOriginalRetryAllowsProvenRetiredReservationButRejectsAmbiguity() async throws {
            for variant in [
                "retired", "active", "creating", "terminal", "foreign", "legacy", "late",
            ] {
                let fixture = AutomaticFixture()
                let manager = try automaticManager(fixture, paused: true)
                defer { manager.invalidate() }
                let owner = try XCTUnwrap(manager.owners.first)
                let directory = try XCTUnwrap(fixture.directory)
                let id =
                    "dev.novoluxor.velacanto.offline." + directory.lastPathComponent
                    + "." + UUID().uuidString
                let store = FoundationNativeAllocationStore(
                    directory: directory, sessionIdentifier: id, trackID: proposalTrack.id)
                try store.reserve()
                switch variant {
                case "active": break
                case "creating": try store.beginCreating()
                case "terminal":
                    try store.beginCreating()
                    try store.bindCreatedTask(taskIdentifier: 1)
                    try store.recordTerminalNoAllocation(taskIdentifier: 1)
                    try store.retire()
                default:
                    try store.retire()
                }
                if variant == "foreign" || variant == "legacy" {
                    var object = try XCTUnwrap(
                        JSONSerialization.jsonObject(with: Data(contentsOf: store.receiptURL))
                            as? [String: Any])
                    if variant == "foreign" {
                        object["scope"] = String(repeating: "x", count: 64)
                    } else {
                        object.removeValue(forKey: "creationVersion")
                    }
                    try JSONSerialization.data(withJSONObject: object).write(
                        to: store.receiptURL, options: .atomic)
                }
                if variant == "late" {
                    fixture.onRead = {
                        do {
                            try Data("ambiguous".utf8).write(to: store.receiptURL, options: .atomic)
                        } catch { XCTFail("Fixture write failed") }
                    }
                }
                let before = try Data(contentsOf: store.receiptURL)
                manager.retry(ownerID: owner.id)
                try await waitForAutomatic { manager.pendingOriginals.isEmpty }
                XCTAssertEqual(
                    fixture.paths.count, ["retired", "late"].contains(variant) ? 2 : 0, variant)
                XCTAssertEqual(fixture.commits, variant == "retired" ? [owner.id] : [], variant)
                XCTAssertEqual(
                    manager.owners.first?.reconciliationIdentity, owner.reconciliationIdentity)
                XCTAssertEqual(
                    try Data(contentsOf: store.receiptURL),
                    variant == "late" ? Data("ambiguous".utf8) : before)
                if variant != "retired" {
                    XCTAssertEqual(
                        manager.optionsRequest?.issue, .originalProblem(.receipt), variant)
                }
            }
        }

        @MainActor
        func testOriginalRetryNeedsExactLiveFinalityForTerminalNoAllocation() async throws {
            let fixture = AutomaticFixture()
            let manager = try automaticManager(fixture, paused: true)
            defer { manager.invalidate() }
            let owner = try XCTUnwrap(manager.owners.first)
            let directory = try XCTUnwrap(fixture.directory)
            let id =
                "dev.novoluxor.velacanto.offline." + directory.lastPathComponent
                + "." + UUID().uuidString
            let store = FoundationNativeAllocationStore(
                directory: directory, sessionIdentifier: id, trackID: proposalTrack.id)
            try store.reserve()
            try store.beginCreating()
            try store.bindCreatedTask(taskIdentifier: 7)
            try store.recordTerminalNoAllocation(taskIdentifier: 7)
            let saved = try FoundationDownloadStorage.load(directory: directory)
            for retired in [false, true] {
                if retired { try store.retire() }
                let before = try Data(contentsOf: store.receiptURL)
                for authority in [id, id + "-unknown"] {
                    let result = await FoundationScopedAccountRemoval.retryInventoryIsClear(
                        directory: directory, expected: saved, ownerID: owner.id,
                        trackID: proposalTrack.id, finalizedTerminals: [authority])
                    XCTAssertEqual(result, retired && authority == id)
                }
                XCTAssertEqual(try Data(contentsOf: store.receiptURL), before)
            }
        }

        @MainActor
        func testOriginalRetryRequiresExplicitActionRechecksAndPreservesOwner() async throws {
            for initiallyPaused in [true, false] {
                let fixture = AutomaticFixture()
                let manager = try automaticManager(fixture, paused: initiallyPaused)
                defer { manager.invalidate() }
                if !initiallyPaused {
                    try await waitForAutomatic { manager.owners.first?.state == .failed }
                }
                let owner = try XCTUnwrap(manager.owners.first)
                XCTAssertTrue(fixture.paths.isEmpty)
                XCTAssertTrue(manager.pendingOriginals.isEmpty)
                // A generic download on an existing owner cannot silently retry it.
                manager.download(proposalTrack)
                let choice = try XCTUnwrap(manager.optionsRequest)
                XCTAssertTrue(choice.requiresNewRequest)
                manager.dismissDownloadOptions(requestID: choice.id)
                XCTAssertTrue(fixture.commits.isEmpty)
                manager.retry(ownerID: owner.id)
                manager.retry(ownerID: owner.id)
                XCTAssertEqual(manager.pendingOriginals.count, 1)
                XCTAssertNil(manager.optionsRequest)
                try await waitForAutomatic { manager.pendingOriginals.isEmpty }
                XCTAssertEqual(fixture.paths.count, 2)
                let intent = try XCTUnwrap(fixture.intents.first)
                XCTAssertTrue(intent.isRetry)
                XCTAssertNotEqual(intent.requestID, owner.reconciliationIdentity)
                XCTAssertEqual(intent.ownerIdentity, owner.reconciliationIdentity)
                XCTAssertEqual(fixture.commits, [owner.id])
                XCTAssertEqual(manager.owners.count, 1)
                XCTAssertEqual(
                    manager.owners.first?.reconciliationIdentity, owner.reconciliationIdentity)
                // The synthetic observer never grants a delivery or changes persistence.
                let saved = try FoundationDownloadStorage.load(
                    directory: XCTUnwrap(fixture.directory))
                XCTAssertEqual(saved.owners.first?.paused, true)
                XCTAssertTrue(saved.files.isEmpty)
            }
        }

        @MainActor
        func testOriginalRetryNeverClearsExclusionsOrUsesChangedSettings() async throws {
            for excluded in [true, false] {
                let fixture = AutomaticFixture()
                let manager = try automaticManager(fixture, paused: true, excluded: excluded)
                defer { manager.invalidate() }
                let owner = try XCTUnwrap(manager.owners.first)
                if !excluded { fixture.managed = false }
                manager.retry(ownerID: owner.id)
                XCTAssertTrue(manager.pendingOriginals.isEmpty)
                XCTAssertTrue(fixture.paths.isEmpty)
                XCTAssertTrue(fixture.commits.isEmpty)
                XCTAssertTrue(try XCTUnwrap(manager.optionsRequest).requiresNewRequest)
                let saved = try FoundationDownloadStorage.load(
                    directory: XCTUnwrap(fixture.directory))
                XCTAssertEqual(saved.excludedTrackIDs?.contains(proposalTrack.id) == true, excluded)
                XCTAssertEqual(saved.owners.first?.paused, true)
            }
        }

        @MainActor
        func testOriginalRetryRejectsUnknownReceiptBeforeAndAfterAssessment() async throws {
            for late in [false, true] {
                let fixture = AutomaticFixture()
                let manager = try automaticManager(fixture, paused: true)
                defer { manager.invalidate() }
                let owner = try XCTUnwrap(manager.owners.first)
                let url = try XCTUnwrap(fixture.directory)
                    .appendingPathComponent("native-receipt-unknown.json")
                let corrupt = { try Data("invalid".utf8).write(to: url, options: .atomic) }
                if late {
                    fixture.onRead = {
                        do { try corrupt() } catch { XCTFail("Fixture write failed") }
                    }
                } else {
                    try corrupt()
                }
                manager.retry(ownerID: owner.id)
                try await waitForAutomatic { manager.pendingOriginals.isEmpty }
                XCTAssertEqual(fixture.paths.count, late ? 2 : 0)
                XCTAssertTrue(fixture.commits.isEmpty)
                XCTAssertEqual(manager.owners.first?.state, .cancelled)
                XCTAssertTrue(try XCTUnwrap(manager.optionsRequest).requiresNewRequest)
                XCTAssertEqual(try Data(contentsOf: url), Data("invalid".utf8))
            }
        }

        @MainActor
        func testOriginalRetryAbandonsDeniedChangedOrCancelledRequests() async throws {
            for change in 0..<4 {
                let fixture = AutomaticFixture()
                let manager = try automaticManager(fixture, paused: true, denied: change == 0)
                defer { manager.invalidate() }
                let owner = try XCTUnwrap(manager.owners.first)
                fixture.onRead = { [weak fixture, weak manager] in
                    switch change {
                    case 1: manager?.cancel(ownerID: owner.id)
                    case 2: fixture?.revision += 1
                    case 3: manager?.remove(ownerID: owner.id)
                    default: break
                    }
                }
                manager.retry(ownerID: owner.id)
                try await waitForAutomatic { manager.pendingOriginals.isEmpty }
                XCTAssertEqual(fixture.paths.count, 1)
                XCTAssertTrue(fixture.commits.isEmpty)
                if change == 0 {
                    XCTAssertTrue(try XCTUnwrap(manager.optionsRequest).requiresNewRequest)
                }
                if change == 3 { XCTAssertTrue(manager.owners.isEmpty) }
            }
        }

        @MainActor
        func testAutomaticOriginalExplicitSongsCoalesceAndKeepFIFOWithoutSheets() async throws {
            let fixture = AutomaticFixture()
            let manager = try automaticManager(fixture)
            defer { manager.invalidate() }
            manager.refreshPresentation()
            XCTAssertTrue(fixture.paths.isEmpty)
            manager.download(proposalTrack)
            manager.downloadAgain(proposalTrack)
            manager.downloadAgain(secondAutomaticTrack)
            manager.download(secondAutomaticTrack)
            XCTAssertEqual(manager.pendingOriginals.count, 2)
            XCTAssertNil(manager.optionsRequest)
            try await waitForAutomatic { manager.pendingOriginals.isEmpty }
            XCTAssertEqual(
                fixture.commits, ["track:" + proposalTrack.id, "track:" + secondAutomaticTrack.id])
            XCTAssertEqual(fixture.paths.count, 4)
            XCTAssertNil(manager.optionsRequest)
            XCTAssertTrue(manager.owners.isEmpty)
            XCTAssertFalse(manager.hasPendingNativeCleanup)
        }

        @MainActor
        func testAutomaticOriginalUnsupportedAndFailedCommitContinueAfterDismissal() async throws {
            for unsupported in [true, false] {
                let fixture = AutomaticFixture()
                fixture.commit = false
                let manager = try automaticManager(fixture, unsupported: unsupported)
                defer { manager.invalidate() }
                manager.download(proposalTrack)
                manager.downloadAgain(secondAutomaticTrack)
                try await waitForAutomatic { manager.optionsRequest != nil }
                let request = try XCTUnwrap(manager.optionsRequest)
                XCTAssertEqual(request.item.id, proposalTrack.id)
                XCTAssertEqual(fixture.commits.count, unsupported ? 0 : 1)
                XCTAssertEqual(manager.pendingOriginals.count, 1)
                fixture.commit = true
                manager.dismissDownloadOptions(requestID: request.id)
                try await waitForAutomatic { manager.pendingOriginals.isEmpty }
                XCTAssertEqual(fixture.commits.last, "track:" + secondAutomaticTrack.id)
                XCTAssertNil(manager.optionsRequest)
                XCTAssertTrue(manager.owners.isEmpty)
            }
        }

        @MainActor
        func testOriginalAdmissionInterruptionOnlyKeepsUntouchedChoices() async throws {
            for transition in ["active", "background", "revised", "cancelled"] {
                let fixture = AutomaticFixture()
                let manager = try automaticManager(fixture, otherWorker: true)
                defer { manager.invalidate() }
                manager.downloadAgain(proposalTrack)
                let pending = try XCTUnwrap(manager.pendingOriginals.first)
                manager.leaveOriginalForeground(temporaryInterruption: true)
                try await waitForAutomatic { manager.owners.last?.state == .failed }
                XCTAssertEqual(manager.pendingOriginals.first?.id, pending.id)
                XCTAssertTrue(fixture.paths.isEmpty)
                XCTAssertTrue(fixture.commits.isEmpty)
                switch transition {
                case "background": manager.leaveOriginalForeground()
                case "revised": fixture.revision += 1
                case "cancelled": manager.cancelOriginalCheck(pending.id)
                default: break
                }
                manager.resumeOriginalAdmission()
                manager.resumeOriginalAdmission()
                try await waitForAutomatic { manager.pendingOriginals.isEmpty }
                XCTAssertEqual(fixture.paths.count, transition == "active" ? 2 : 0)
                XCTAssertEqual(fixture.commits.count, transition == "active" ? 1 : 0)
                XCTAssertNil(manager.interruptedOriginalOwner)
            }
        }

        @MainActor
        func testOriginalAdmissionInterruptionNeverRestartsActiveAssessment() async throws {
            let fixture = AutomaticFixture()
            let manager = try automaticManager(fixture)
            defer { manager.invalidate() }
            fixture.onRead = { [weak manager] in
                manager?.leaveOriginalForeground(temporaryInterruption: true)
            }
            manager.downloadAgain(proposalTrack)
            try await waitForAutomatic {
                !fixture.paths.isEmpty && manager.pendingOriginals.isEmpty
            }
            manager.resumeOriginalAdmission()
            XCTAssertTrue(manager.pendingOriginals.isEmpty)
            XCTAssertNil(manager.interruptedOriginalOwner)
            XCTAssertTrue(fixture.commits.isEmpty)
            XCTAssertEqual(fixture.paths.count, 1)
        }

        @MainActor
        func testOriginalAdmissionInterruptedUnexpandedOwnerRequiresExplicitRetry() async throws {
            let fixture = AutomaticFixture()
            let manager = try automaticManager(fixture, paused: false, unexpanded: true)
            defer { manager.invalidate() }
            let owner = try XCTUnwrap(manager.owners.first)
            manager.leaveOriginalForeground(temporaryInterruption: true)
            // Exercise the same one-way cancellation after identity matching,
            // without creating a grant, an audio task or a native session.
            manager.interruptOriginal(ownerID: owner.id, identity: UUID())
            XCTAssertNotEqual(manager.owners.first?.state, .cancelled)
            manager.interruptOriginal(ownerID: owner.id, identity: owner.reconciliationIdentity)
            XCTAssertNil(manager.interruptedOriginalOwner)
            let saved = try FoundationDownloadStorage.load(directory: XCTUnwrap(fixture.directory))
            let paused = try XCTUnwrap(saved.owners.first)
            XCTAssertTrue(paused.paused)
            XCTAssertFalse(paused.expanded)
            XCTAssertTrue(paused.tracks.isEmpty)
            XCTAssertTrue(saved.nativePendingSessions?.isEmpty ?? true)
            manager.leaveOriginalForeground()
            manager.resumeOriginalAdmission()
            XCTAssertEqual(
                manager.interruptedOriginalOwner?.reconciliationIdentity,
                owner.reconciliationIdentity)
            manager.dismissOriginalInterruption(UUID())
            XCTAssertNotNil(manager.interruptedOriginalOwner)
            manager.dismissOriginalInterruption(owner.reconciliationIdentity)
            manager.resumeOriginalAdmission()
            XCTAssertNil(manager.interruptedOriginalOwner)
            XCTAssertTrue(manager.pendingOriginals.isEmpty)
            XCTAssertTrue(fixture.paths.isEmpty)
            XCTAssertTrue(fixture.commits.isEmpty)
            manager.retry(ownerID: owner.id)
            try await waitForAutomatic { manager.pendingOriginals.isEmpty }
            XCTAssertEqual(fixture.commits, [owner.id])
            XCTAssertEqual(fixture.intents.first?.ownerIdentity, owner.reconciliationIdentity)
            XCTAssertEqual(fixture.paths.count, 2)
        }

        @MainActor
        func testAutomaticOriginalDefersPlaybackAndCancelsOnForegroundExit() async throws {
            let fixture = AutomaticFixture()
            let manager = try automaticManager(fixture)
            defer { manager.invalidate() }
            manager.setPlaybackProtected(true)
            manager.downloadAgain(proposalTrack)
            manager.download(secondAutomaticTrack)
            let queued = try XCTUnwrap(manager.pendingOriginals.first)
            manager.cancelOriginalCheck(queued.id)
            XCTAssertEqual(manager.pendingOriginals.count, 1)
            XCTAssertTrue(fixture.paths.isEmpty)
            fixture.onRead = { [weak manager] in manager?.leaveOriginalForeground() }
            manager.setPlaybackProtected(false)
            try await waitForAutomatic {
                manager.pendingOriginals.isEmpty && !fixture.paths.isEmpty
            }
            XCTAssertEqual(fixture.paths.count, 1)
            XCTAssertNil(manager.optionsRequest)
            XCTAssertTrue(fixture.commits.isEmpty)
        }

        @MainActor
        func testAutomaticOriginalRejectsChangedDefaultsAndRetiredRequest() async throws {
            for change in 0..<4 {
                let fixture = AutomaticFixture()
                let manager = try automaticManager(fixture)
                defer { manager.invalidate() }
                fixture.onRead = { [weak fixture, weak manager] in
                    switch change {
                    case 0: fixture?.quality = .aac320
                    case 1: fixture?.managed = false
                    case 2: fixture?.revision += 1
                    default: _ = manager?.beginAccountHandoff()
                    }
                }
                manager.download(proposalTrack)
                try await waitForAutomatic { manager.pendingOriginals.isEmpty }
                XCTAssertEqual(fixture.paths.count, 1)
                XCTAssertTrue(fixture.commits.isEmpty)
                XCTAssertNil(manager.optionsRequest)
                XCTAssertTrue(manager.owners.isEmpty)
            }
        }

        @MainActor
        func testAutomaticOriginalSkipsCollectionsAndDoesNotReplacePendingChoice() async throws {
            let fixture = AutomaticFixture()
            let manager = try automaticManager(fixture)
            defer { manager.invalidate() }
            let album = FoundationItem(
                id: proposalTrack.id, title: "Album", subtitle: "",
                kind: .album, duration: nil)
            manager.downloadAgain(album)
            let request = try XCTUnwrap(manager.optionsRequest)
            manager.download(proposalTrack)
            XCTAssertEqual(manager.optionsRequest?.id, request.id)
            XCTAssertTrue(fixture.paths.isEmpty)
            manager.dismissDownloadOptions(requestID: request.id)
            try await waitForAutomatic { manager.pendingOriginals.isEmpty }
            XCTAssertEqual(fixture.commits, ["track:" + proposalTrack.id])
            XCTAssertNil(manager.optionsRequest)
        }
    #endif

    @MainActor
    func testOriginalConversionMP3AssessmentHasNoAutomaticGrant() async throws {
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let library = proposalLibrary(
            policy: copyPolicy, metadata: conversionMP3Metadata(bytes: 8192),
            observe: { path in events.withLock { $0.append(path) } })
        let manager = try assessmentManager(library)
        defer { manager.invalidate() }
        manager.updateConnectivity(isAllowed: true)
        manager.download(proposalTrack)
        let request = try XCTUnwrap(manager.optionsRequest)
        XCTAssertTrue(events.withLock { $0.isEmpty })
        let assessed = try await manager.assessPendingOriginal(requestID: request.id)
        XCTAssertEqual(assessed.snapshot.packaging, .decodedStereo)
        XCTAssertTrue(manager.canConfirmNewOriginal(assessed))
        XCTAssertEqual(events.withLock { $0.count }, 2)
        XCTAssertTrue(manager.owners.isEmpty)
        manager.setPlaybackProtected(true)
        XCTAssertFalse(manager.canConfirmNewOriginal(assessed))
        manager.leaveOriginalForeground()
        XCTAssertNil(manager.optionsRequest)
        XCTAssertTrue(manager.owners.isEmpty)
    }

    func testOriginalConversionMP3ThroughVerifiedPackageAndLateRecheck() async throws {
        try await checkOriginalMP3Package(estimated: false)
    }

    func testOriginalConversionEstimatedMP3ThroughVerifiedPackageAndLateRecheck() async throws {
        try await checkOriginalMP3Package(estimated: true)
    }

    private func checkOriginalMP3Package(estimated: Bool) async throws {
        let data = try FoundationOriginalEncoderTests.syntheticMP3()
        var metadata = conversionMP3Metadata(bytes: data.count)
        if estimated { metadata = metadata.replacingOccurrences(of: "10448980", with: "12980000") }
        let library = proposalLibrary(policy: copyPolicy, metadata: metadata)
        let changed = proposalLibrary(
            policy: copyPolicy,
            metadata: metadata.replacingOccurrences(
                of: "fixture-source", with: "other-source"))
        let owner = library.catalogAccountIdentity
        let (root, directory) = try stagingRoot(owner)
        for replace in [false, true] {
            var offset = 0
            var snapshots = 0
            var consumed = false
            do {
                try await FLACStage.withIngestedResources(
                    owner: owner, root: root, packetsPerSegment: 4, isCurrent: { true },
                    snapshot: { phase in
                        snapshots += 1
                        let live = replace && snapshots == 3 ? changed : library
                        return try await live.managedOriginalSnapshot(
                            for: self.proposalTrack, phase: phase)
                    },
                    next: { limit in
                        guard offset < data.count else { return nil }
                        let end = min(data.count, offset + min(limit, 8191))
                        defer { offset = end }
                        return data.subdata(in: offset..<end)
                    },
                    consume: { resources in
                        consumed = true
                        XCTAssertFalse(replace)
                        XCTAssertEqual(resources.timeline.rate, 44_100)
                        XCTAssertEqual(resources.timeline.frames, 44_100)
                        XCTAssertEqual(resources.timeline.channels, 2)
                        func read(_ name: String) throws -> Data {
                            let size = try resources.info(name).length
                            var result = Data()
                            for i in stride(from: 0, to: size, by: 65_536) {
                                result.append(
                                    try resources.read(name, range: i..<min(i + 65_536, size)))
                            }
                            return result
                        }
                        _ = try read("master.m3u8")
                        _ = try read("init.mp4")
                        let playlist = String(decoding: try read("finite.m3u8"), as: UTF8.self)
                        let parts = playlist.split(separator: "\n").filter { $0.hasSuffix(".m4s") }
                        XCTAssertGreaterThan(parts.count, 1)
                        for part in parts { _ = try read(String(part)) }
                    })
                XCTAssertFalse(replace)
            } catch Binding.Failure.changed {
                XCTAssertTrue(replace)
            }
            XCTAssertEqual(offset, data.count)
            XCTAssertEqual(snapshots, 3)
            XCTAssertEqual(consumed, !replace)
            try confirmNoStageFiles(directory)
        }
    }

    func testOriginalConversionRefusesWrongBytesAndCleansAnonymousFiles() async throws {
        let library = proposalLibrary(
            policy: copyPolicy, metadata: conversionMP3Metadata(bytes: 8192))
        let owner = library.catalogAccountIdentity
        let (root, directory) = try stagingRoot(owner)
        var sent = false
        do {
            try await FLACStage.withIngestedResources(
                owner: owner, root: root, packetsPerSegment: 4, isCurrent: { true },
                snapshot: { phase in
                    try await library.managedOriginalSnapshot(for: self.proposalTrack, phase: phase)
                },
                next: { _ in
                    guard !sent else { return nil }
                    sent = true
                    return Data(count: 8192)
                }, consume: { _ in XCTFail("Exposed invalid MP3 bytes") })
            XCTFail("Invalid source accepted")
        } catch FoundationDownloadError.unsupportedManagedOriginalSource {}
        XCTAssertTrue(sent)
        try confirmNoStageFiles(directory)
    }

    func testOriginalConversionReceiptSeparatesOriginalFromDerivative() throws {
        let a = Data(SHA256.hash(data: Data([1])))
        let b = Data(SHA256.hash(data: Data([2])))
        let key = try FLACStage.convertedPresentationDigest(original: a, derivative: b)
        XCTAssertNotEqual(key, b)
        XCTAssertNotEqual(
            key, try FLACStage.convertedPresentationDigest(original: b, derivative: b))
        XCTAssertNotEqual(
            key, try FLACStage.convertedPresentationDigest(original: a, derivative: a))
        XCTAssertThrowsError(
            try FLACStage.convertedPresentationDigest(original: Data(), derivative: b))
    }

    @MainActor
    func testNewOriginalConfirmationNeverStartsTransferAndExpiresOnForegroundLoss() async throws {
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let manager = try assessmentManager(
            proposalLibrary(
                policy: copyPolicy, metadata: preflightFLAC,
                observe: { path in events.withLock { $0.append(path) } }))
        defer { manager.invalidate() }
        manager.updateConnectivity(isAllowed: true)
        manager.download(proposalTrack)
        let request = try XCTUnwrap(manager.optionsRequest)
        XCTAssertTrue(events.withLock { $0.isEmpty })
        let checked = try await manager.assessPendingOriginal(requestID: request.id)
        XCTAssertTrue(manager.canConfirmNewOriginal(checked))
        XCTAssertFalse(
            manager.resolveDownloadOptions(requestID: request.id, options: request.initial) { _ in
                XCTFail("Ordinary Save must reject a package")
                return true
            })
        XCTAssertFalse(
            manager.resolveOriginalAlternative(requestID: request.id, options: request.initial))
        XCTAssertTrue(manager.owners.isEmpty)
        XCTAssertFalse(manager.hasPendingNativeCleanup)
        manager.leaveOriginalForeground()
        XCTAssertFalse(manager.canConfirmNewOriginal(checked))
        XCTAssertNil(manager.optionsRequest)
        manager.download(proposalTrack)
        XCTAssertFalse(manager.canConfirmNewOriginal(checked))
        XCTAssertNotEqual(manager.optionsRequest?.id, request.id)
        XCTAssertEqual(events.withLock { $0.count }, 2)
        XCTAssertTrue(manager.owners.isEmpty)
    }

    @MainActor
    func testNewOriginalConfirmationExpiresOnPlaybackReplacementOrAccountHandoff() async throws {
        let manager = try assessmentManager(
            proposalLibrary(policy: copyPolicy, metadata: preflightFLAC))
        defer { manager.invalidate() }
        manager.updateConnectivity(isAllowed: true)
        manager.download(proposalTrack)
        let id = try XCTUnwrap(manager.optionsRequest?.id)
        let old = try await manager.assessPendingOriginal(requestID: id)
        let next = try await manager.assessPendingOriginal(requestID: id)
        XCTAssertFalse(manager.canConfirmNewOriginal(old))
        XCTAssertTrue(manager.canConfirmNewOriginal(next))
        manager.setPlaybackProtected(true)
        manager.setPlaybackProtected(false)
        XCTAssertFalse(manager.canConfirmNewOriginal(next))
        let checked = try await manager.assessPendingOriginal(requestID: id)
        XCTAssertTrue(manager.canConfirmNewOriginal(checked))
        _ = try XCTUnwrap(manager.beginAccountHandoff())
        XCTAssertFalse(manager.canConfirmNewOriginal(checked))
        XCTAssertNil(manager.optionsRequest)
        XCTAssertTrue(manager.owners.isEmpty)
    }

    @MainActor
    func testNewOriginalConfirmationRejectsFreshMetadataForRetainedOwner() async throws {
        let library = proposalLibrary(policy: copyPolicy, metadata: preflightFLAC)
        let (root, directory) = try stagingRoot(library.catalogAccountIdentity)
        let selected = proposalTrack
        var saved = FoundationDownloadManifest()
        saved.owners = [
            .init(
                id: selected.kind.rawValue + ":" + selected.id, item: .init(selected),
                tracks: [.init(selected)], paused: true, expanded: true,
                requestedQuality: .original, systemManaged: true)
        ]
        saved.excludedTrackIDs = [selected.id]
        try FoundationDownloadStorage.prepare(directory)
        try FoundationDownloadStorage.save(saved, directory: directory)
        let manager = FoundationDownloads(
            scope: library.catalogAccountIdentity, library: library, root: root,
            transfer: { _, _, _, _ in XCTFail("Unexpected file transfer") },
            monitorConnectivity: false, systemManagedDownloads: { true },
            nativeTransfer: { _, _, _, _ in
                XCTFail("Unexpected AAC transfer")
                throw FoundationDownloadError.response
            })
        defer { manager.invalidate() }
        manager.updateConnectivity(isAllowed: true)
        let owner = try XCTUnwrap(manager.owners.first)
        manager.downloadAgain(selected)
        let id = try XCTUnwrap(manager.optionsRequest?.id)
        let checked = try await manager.assessPendingOriginal(requestID: id)
        XCTAssertTrue(manager.isCurrentOriginalAssessment(checked))
        XCTAssertFalse(manager.canConfirmNewOriginal(checked))
        manager.leaveOriginalForeground()
        XCTAssertEqual(manager.optionsRequest?.id, id)
        XCTAssertEqual(manager.owners.first?.reconciliationIdentity, owner.reconciliationIdentity)
        XCTAssertEqual(
            try FoundationDownloadStorage.load(directory: directory).excludedTrackIDs, [selected.id]
        )
    }

    @MainActor
    func testManagedOriginalAssessmentExplicitOnlyAndLatestPendingTrackWins() async throws {
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let library = proposalLibrary(
            policy: copyPolicy, metadata: preflightFLAC,
            observe: { path in events.withLock { $0.append(path) } })
        let manager = try assessmentManager(library)
        defer { manager.invalidate() }
        manager.download(proposalTrack)
        let stale = try XCTUnwrap(manager.optionsRequest?.id)
        manager.download(proposalTrack)
        let id = try XCTUnwrap(manager.optionsRequest?.id)
        func reject(_ token: UUID) async {
            do {
                _ = try await manager.assessPendingOriginal(requestID: token)
                XCTFail("Unexpected assessment")
            } catch {
                XCTAssertEqual(error as? FoundationDownloadError, .cancelled)
            }
        }
        await reject(id)
        manager.updateConnectivity(isAllowed: true)
        await reject(stale)
        manager.setPlaybackProtected(true)
        await reject(id)
        manager.setPlaybackProtected(false)
        manager.refreshPresentation()
        XCTAssertTrue(events.withLock { $0.isEmpty })
        let first = try await manager.assessPendingOriginal(requestID: id)
        XCTAssertTrue(manager.isCurrentOriginalAssessment(first))
        let second = try await manager.assessPendingOriginal(requestID: id)
        XCTAssertFalse(manager.isCurrentOriginalAssessment(first))
        XCTAssertTrue(manager.isCurrentOriginalAssessment(second))
        XCTAssertEqual(events.withLock { $0.count }, 4)
        manager.setPlaybackProtected(true)
        manager.setPlaybackProtected(false)
        XCTAssertFalse(manager.isCurrentOriginalAssessment(second))
        manager.dismissDownloadOptions(requestID: id)
        await reject(id)
        manager.download(
            FoundationItem(
                id: proposalTrack.id, title: "List", subtitle: "", kind: .playlist, duration: nil))
        let collection = try XCTUnwrap(manager.optionsRequest?.id)
        await reject(collection)
        XCTAssertNotNil(manager.pendingOriginalIntent(requestID: collection))
        XCTAssertEqual(events.withLock { $0.count }, 4)
        XCTAssertTrue(manager.owners.isEmpty)
        XCTAssertFalse(manager.hasPendingNativeCleanup)
    }

    @MainActor
    func testManagedOriginalAssessmentUnsupportedKeepsRequestAndNoOwner() async throws {
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let manager = try assessmentManager(
            proposalLibrary(
                policy: copyPolicy, metadata: copyMetadata,
                observe: { path in events.withLock { $0.append(path) } }))
        defer { manager.invalidate() }
        manager.updateConnectivity(isAllowed: true)
        manager.download(proposalTrack)
        let id = try XCTUnwrap(manager.optionsRequest?.id)
        do {
            _ = try await manager.assessPendingOriginal(requestID: id)
            XCTFail("Unsupported source")
        } catch {
            XCTAssertEqual(error as? FoundationDownloadError, .unsupportedManagedOriginalSource)
        }
        XCTAssertEqual(manager.optionsRequest?.id, id)
        XCTAssertTrue(manager.owners.isEmpty)
        XCTAssertFalse(manager.hasPendingNativeCleanup)
        XCTAssertEqual(events.withLock { $0.count }, 2)
    }

    @MainActor
    func testManagedOriginalAssessmentRechecksBetweenPolicyAndItem() async throws {
        @MainActor final class State {
            weak var manager: FoundationDownloads?
        }
        let state = State()
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let session = proposalLibrary().session
        let policy = """
            {"Id":"\(session.userID)","Policy":{
              "AuthenticationProviderId":"fixture-auth",
              "PasswordResetProviderId":"fixture-reset",\(copyPolicy)}}
            """
        let library = FoundationJellyfinLibrary(session: session) { request in
            let url = try XCTUnwrap(request.url)
            events.withLock { $0.append(url.path) }
            await MainActor.run { state.manager?.setPlaybackProtected(true) }
            return (
                Data(policy.utf8),
                HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let manager = try assessmentManager(library)
        state.manager = manager
        defer { manager.invalidate() }
        manager.updateConnectivity(isAllowed: true)
        manager.download(proposalTrack)
        let id = try XCTUnwrap(manager.optionsRequest?.id)
        do {
            _ = try await manager.assessPendingOriginal(requestID: id)
            XCTFail("Playback superseded assessment")
        } catch {
            XCTAssertEqual(error as? FoundationDownloadError, .cancelled)
        }
        XCTAssertEqual(events.withLock { $0 }, ["/jellyfin/Users/" + session.userID])
        XCTAssertEqual(manager.optionsRequest?.id, id)
        XCTAssertTrue(manager.owners.isEmpty)
        XCTAssertFalse(manager.hasPendingNativeCleanup)
    }

    @MainActor
    func testManagedOriginalAssessmentBindsSameSizeRevisionsBeforeBodyAdmission() async throws {
        func tagged(_ item: String, _ source: String) -> String {
            preflightFLAC.replacingOccurrences(
                of: #""Type":"Audio","CanDownload""#,
                with: #""Type":"Audio","Etag":"\#(item)","CanDownload""#
            ).replacingOccurrences(
                of: #""Id":"fixture-source""#,
                with: #""Id":"fixture-source","ETag":"\#(source)""#)
        }
        let original = tagged("one", "two")
        let manager = try assessmentManager(proposalLibrary(policy: copyPolicy, metadata: original))
        defer { manager.invalidate() }
        manager.updateConnectivity(isAllowed: true)
        manager.download(proposalTrack)
        let id = try XCTUnwrap(manager.optionsRequest?.id)
        let result = try await manager.assessPendingOriginal(requestID: id)
        for metadata in [
            original, tagged("xyz", "two"), tagged("one", "xyz"),
            original.replacingOccurrences(of: "fixture-source", with: "fixture-second"),
        ] {
            let events = OSAllocatedUnfairLock(initialState: [String]())
            let library = proposalLibrary(
                policy: copyPolicy, metadata: metadata,
                observe: { path in events.withLock { $0.append(path) } })
            let (root, directory) = try stagingRoot(library.catalogAccountIdentity)
            do {
                try await library.withManagedFLACResources(
                    for: proposalTrack, owner: library.catalogAccountIdentity, root: root,
                    allowsCellular: false, packetsPerSegment: 7, assessed: result.snapshot,
                    isCurrent: { true },
                    admitTransfer: {
                        events.withLock { $0.append("admission") }
                        return false
                    }, consume: { @Sendable _ in XCTFail("No authorized media") })
                XCTFail("Unexpected delivery")
            } catch {
                if metadata == original {
                    XCTAssertEqual(error as? FoundationDownloadError, .cancelled)
                } else {
                    XCTAssertEqual(error as? Binding.Failure, .changed)
                }
            }
            XCTAssertEqual(events.withLock { $0.count }, metadata == original ? 3 : 2)
            try confirmNoStageFiles(directory)
        }
        XCTAssertTrue(manager.owners.isEmpty)
        XCTAssertFalse(manager.hasPendingNativeCleanup)
        XCTAssertTrue(manager.isCurrentOriginalAssessment(result))
        manager.invalidate()
        XCTAssertFalse(manager.isCurrentOriginalAssessment(result))
    }

    func testManagedOriginalFLACPreflightPreservesRefusalsAndExactFormatEnvelope() async throws {
        typealias Eligibility = FoundationJellyfinLibrary.ManagedOriginalEligibility
        for refusal: Eligibility.Refusal in [
            .scope, .account, .downloading, .itemPermission, .remuxing, .audioMetadata, .format,
        ] {
            XCTAssertEqual(try Eligibility.unavailable(refusal).flacPreflight(), .refused(refusal))
        }
        for rate in [44_100, 48_000] {
            let result = try await flacStageLibrary(rate: rate).managedOriginalEligibility(
                for: proposalTrack)
            guard case .candidate(let candidate) = result else {
                return XCTFail("Missing supported candidate")
            }
            XCTAssertEqual(try result.flacPreflight(), .requiresVerification(candidate))
        }
        let mp3 = copyMetadata.replacingOccurrences(of: "M4A", with: "MP3")
            .replacingOccurrences(of: "ALAC", with: "MP3")
            .replacingOccurrences(of: "950000", with: "192000")
        for metadata in [
            mp3, copyMetadata,
            preflightFLAC.replacingOccurrences(of: "48000", with: "96000"),
            preflightFLAC.replacingOccurrences(of: #""Channels":2"#, with: #""Channels":1"#),
            preflightFLAC.replacingOccurrences(of: #""BitDepth":16"#, with: #""BitDepth":24"#),
            preflightFLAC.replacingOccurrences(of: "25000000", with: "536870913"),
        ] {
            let result = try await proposalLibrary(policy: copyPolicy, metadata: metadata)
                .managedOriginalEligibility(for: proposalTrack)
            guard case .candidate = result else { return XCTFail("Lost generic copy candidate") }
            XCTAssertEqual(try result.flacPreflight(), .unsupportedSource)
        }
    }

    func testManagedOriginalFLACPreflightConsumesOneDecisionBeforeMediaAdmission() async throws {
        let missing = preflightFLAC.replacingOccurrences(
            of: #""BitDepth":16"#, with: #""BitDepth":null"#)
        let denied = copyMetadata.replacingOccurrences(
            of: #""CanDownload":true"#, with: #""CanDownload":false"#)
        let policy = "/jellyfin/Users/" + flacStageLibrary().session.userID
        let exact = "/jellyfin/Items/" + proposalTrack.id
        let noDownload = copyPolicy.replacingOccurrences(
            of: #""EnableContentDownloading":true"#, with: #""EnableContentDownloading":false"#)
        let unknown = copyPolicy.replacingOccurrences(
            of: #""EnableContentDownloading":true"#, with: #""EnableContentDownloading":null"#)
        let unknownItem = copyMetadata.replacingOccurrences(
            of: #""CanDownload":true"#, with: #""CanDownload":null"#)
        enum Outcome { case refused, denied, unsupported, admitted }
        let cases: [(String, String, Outcome)] = [
            ("", copyMetadata, .refused), (copyPolicy, denied, .denied),
            (noDownload, copyMetadata, .denied), (unknown, copyMetadata, .refused),
            (copyPolicy, unknownItem, .refused),
            (copyPolicy, missing, .refused), (copyPolicy, copyMetadata, .unsupported),
            (copyPolicy, preflightFLAC, .admitted),
        ]
        for (rights, metadata, expected) in cases {
            let events = OSAllocatedUnfairLock(initialState: [String]())
            let library = proposalLibrary(
                policy: rights, metadata: metadata,
                observe: { path in events.withLock { $0.append(path) } })
            let owner = library.catalogAccountIdentity
            let (root, directory) = try stagingRoot(owner)
            do {
                try await library.withManagedFLACResources(
                    for: proposalTrack, owner: owner, root: root, allowsCellular: false,
                    packetsPerSegment: 7, isCurrent: { true },
                    admitTransfer: {
                        events.withLock { $0.append("admission") }
                        return false
                    },
                    consume: { _ in XCTFail("No media authorized") })
                XCTFail("Unexpected delivery")
            } catch {
                switch expected {
                case .refused:
                    XCTAssertEqual(error as? Binding.Failure, .unauthorized)
                case .denied:
                    XCTAssertEqual(error as? FoundationDownloadError, .permission)
                case .unsupported:
                    XCTAssertEqual(
                        error as? FoundationDownloadError, .unsupportedManagedOriginalSource)
                    XCTAssertTrue(error.localizedDescription.contains("Original quality"))
                    XCTAssertTrue(error.localizedDescription.contains("AAC quality if available"))
                case .admitted:
                    XCTAssertEqual(error as? FoundationDownloadError, .cancelled)
                }
            }
            var paths = rights != copyPolicy ? [policy] : [policy, exact]
            if expected == .admitted { paths.append("admission") }
            XCTAssertEqual(events.withLock { $0 }, paths)
            try confirmNoStageFiles(directory)
        }
    }

    func testManagedOriginalFLACPreflightRechecksPolicyAndIdentityBeforeFormat() async throws {
        let events = OSAllocatedUnfairLock(initialState: [String]())
        func snapshot(
            _ rights: String, _ metadata: String, after previous: Binding.Snapshot?
        ) async throws -> Binding.Snapshot {
            let library = proposalLibrary(
                policy: rights, metadata: metadata,
                observe: { path in events.withLock { $0.append(path) } })
            let (receipt, _) = try await Binding.preflight(owner: library.catalogAccountIdentity) {
                phase in
                try await library.managedFLACSnapshot(
                    for: self.proposalTrack, phase: phase, allowsCellular: false,
                    rechecking: previous)
            }
            return receipt
        }
        let first = try await snapshot(copyPolicy, preflightFLAC, after: nil)
        _ = try await snapshot(copyPolicy, preflightFLAC, after: first)
        do {
            _ = try await snapshot(copyPolicy, copyMetadata, after: first)
            XCTFail("Changed source cannot become a new format decision")
        } catch Binding.Failure.changed {}
        do {
            _ = try await snapshot(#""IsDisabled":true"#, copyMetadata, after: first)
            XCTFail("Revoked permission cannot become a format decision")
        } catch Binding.Failure.unauthorized {}
        let policy = "/jellyfin/Users/" + flacStageLibrary().session.userID
        let exact = "/jellyfin/Items/" + proposalTrack.id
        XCTAssertEqual(
            events.withLock { $0 }, [policy, exact, policy, exact, policy, exact, policy])
    }

    func testManagedOriginalFLACWrongOwnerNeverStartsAdmission() async throws {
        let library = flacStageLibrary()
        do {
            try await library.withManagedFLACResources(
                for: proposalTrack, owner: "other", allowsCellular: false, packetsPerSegment: 7,
                isCurrent: { true },
                admitTransfer: {
                    XCTFail("Admitted a different account")
                    return false
                },
                consume: { _ in XCTFail("Exposed a different account") })
            XCTFail("Accepted a different account")
        } catch Binding.Failure.unauthorized {}
    }

    #if DEBUG
        @MainActor
        func testManagedOriginalFLACWorkerRestoredIntentHasNoDeliveryGrant() async throws {
            let library = FoundationJellyfinLibrary(session: flacStageLibrary().session) {
                request in
                // Any incidental catalog preparation is offline in this test.
                guard let url = request.url, url.host == "example.invalid",
                    let response = HTTPURLResponse(
                        url: url, statusCode: 503, httpVersion: nil, headerFields: nil)
                else { throw FoundationLibraryError.unavailable }
                return (Data(), response)
            }
            let owner = library.catalogAccountIdentity
            let (root, directory) = try stagingRoot(owner)
            let track = proposalTrack
            var persisted = FoundationDownloadManifest()
            persisted.owners = [
                .init(
                    id: "track:" + track.id, item: .init(track), tracks: [.init(track)],
                    paused: false, expanded: true, systemManaged: true)
            ]
            try FoundationDownloadStorage.save(persisted, directory: directory)
            let manager = FoundationDownloads(
                scope: owner, library: library, root: root,
                transfer: { _, _, _, _ in XCTFail("Unexpected ordinary transfer") },
                monitorConnectivity: false,
                nativeTransfer: { _, _, _, _ in
                    XCTFail("Unexpected converted transfer")
                    throw FoundationDownloadError.response
                })
            manager.updateConnectivity(isConnected: true, usesWiFi: true)
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !manager.downloadWorkSettledForTesting && ContinuousClock.now < deadline {
                await Task.yield()
            }
            XCTAssertTrue(manager.downloadWorkSettledForTesting)
            XCTAssertFalse(manager.isReady(track))
            XCTAssertTrue(manager.owners.first?.state == .failed)
            await manager.retireOwnedFixtureTasksForTesting()
            let saved = try FoundationDownloadStorage.load(directory: directory)
            XCTAssertTrue(saved.files.isEmpty)
            XCTAssertTrue(saved.nativePendingSessions?.isEmpty ?? true)
            XCTAssertEqual(saved.owners.first?.paused, true)
        }
    #endif

    @MainActor
    func testManagedOriginalFLACColdProofRefusesOrphanMarker() async throws {
        let (root, directory) = try stagingRoot("orphan")
        let scope = directory.lastPathComponent
        let store = FoundationNativeAllocationStore(
            directory: directory,
            sessionIdentifier: "dev.novoluxor.velacanto.offline." + scope + "." + UUID().uuidString)
        try FoundationDownloadStorage.save(FoundationDownloadManifest(), directory: directory)
        let marker = directory.appendingPathComponent(
            FoundationScopedAccountRemoval.drainPrefix + store.receiptURL.lastPathComponent)
        try Data(count: 32).write(to: marker)
        let outcome = await FoundationScopedAccountRemoval.removeNoFactoryAsync(
            root: root, scope: scope)
        XCTAssertFalse(outcome.removed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    private var bindingLibrary: FoundationJellyfinLibrary {
        proposalLibrary(
            policy: copyPolicy,
            metadata: copyMetadata.replacingOccurrences(of: "25000000", with: "3"))
    }

    private func bindingCheck(
        initial: FoundationJellyfinLibrary? = nil, final: FoundationJellyfinLibrary? = nil,
        replay: Bool = false,
        parts: [Data] = [Data("abc".utf8)], digest: Data? = nil,
        consume: (Binding.Candidate, @escaping Binding.Pull) throws -> Void = { _, read in
            while try read(64) != nil {}
        }
    ) async throws {
        let initial = initial ?? bindingLibrary
        var previous: Binding.Snapshot?
        var chunks = parts[...]
        try await Binding.verify(
            expectedSHA256: digest ?? Data(SHA256.hash(data: Data("abc".utf8))),
            snapshot: { phase in
                if replay, let previous { return previous }
                let library = previous == nil ? initial : (final ?? initial)
                let current = try await library.managedOriginalSnapshot(
                    for: self.proposalTrack, phase: phase)
                previous = current
                return current
            },
            pull: { _ in chunks.popFirst() }, consume: consume)
    }

    private func expectBindingFailure(
        _ reason: Binding.Failure, _ operation: () async throws -> Void
    ) async throws {
        do {
            try await operation()
            XCTFail("Expected \(reason)")
        } catch let failure as Binding.Failure {
            XCTAssertEqual(failure, reason)
        }
    }

    func testManagedOriginalLocalBindingChecksFullSourceAndRevokesReader() async throws {
        var escaped: Binding.Pull?
        try await bindingCheck(parts: [Data("a".utf8), Data("bc".utf8)]) { candidate, read in
            XCTAssertEqual(candidate.sourceID, "fixture-source")
            XCTAssertEqual(candidate.sourceBytes, 3)
            XCTAssertEqual(try read(1), Data("a".utf8))
            XCTAssertEqual(try read(2), Data("bc".utf8))
            XCTAssertNil(try read(1))
            escaped = read
        }
        let saved = try XCTUnwrap(escaped)
        XCTAssertThrowsError(try saved(1)) { error in
            XCTAssertEqual(error as? Binding.Failure, .invalidRead)
        }
    }

    func testManagedOriginalLocalBindingRejectsStaleRevokedOrChangedScope() async throws {
        try await expectBindingFailure(.stale) { try await self.bindingCheck(replay: true) }
        let revoked = proposalLibrary(policy: "", metadata: copyMetadata)
        try await expectBindingFailure(.unauthorized) {
            try await self.bindingCheck(initial: revoked) { _, _ in
                XCTFail("Denied policy must not expose the byte reader")
            }
        }
        try await expectBindingFailure(.unauthorized) {
            try await self.bindingCheck(final: revoked)
        }
        let switched = bindingLibrary.scoped(to: "other-library")
        try await expectBindingFailure(.changed) { try await self.bindingCheck(final: switched) }
        let metadata = copyMetadata.replacingOccurrences(of: "25000000", with: "3")
        let otherAccount = proposalLibrary(
            policy: copyPolicy, metadata: metadata,
            server: URL(string: "https://other.invalid/jellyfin")!)
        try await expectBindingFailure(.changed) {
            try await self.bindingCheck(final: otherAccount)
        }
        for (field, replacement) in [
            ("fixture-source", "different-source"), ("48000", "44100"),
            (#""Index":1"#, #""Index":2"#),
        ] {
            let changed = proposalLibrary(
                policy: copyPolicy,
                metadata: metadata.replacingOccurrences(of: field, with: replacement))
            try await expectBindingFailure(.changed) {
                try await self.bindingCheck(final: changed)
            }
        }
    }

    func testManagedOriginalLocalBindingChecksBothRevisionTagsAtSameSize() async throws {
        func tagged(_ item: String, _ source: String) -> FoundationJellyfinLibrary {
            let metadata = copyMetadata.replacingOccurrences(of: "25000000", with: "3")
                .replacingOccurrences(
                    of: #""Type":"Audio","CanDownload""#,
                    with: #""Type":"Audio","Etag":"\#(item)","CanDownload""#
                )
                .replacingOccurrences(
                    of: #""Id":"fixture-source""#,
                    with: #""Id":"fixture-source","ETag":"\#(source)""#)
            return proposalLibrary(policy: copyPolicy, metadata: metadata)
        }
        let initial = tagged("one", "two")
        try await bindingCheck(initial: initial)
        for final in [tagged("xxx", "two"), tagged("one", "yyy"), bindingLibrary] {
            try await expectBindingFailure(.changed) {
                try await self.bindingCheck(initial: initial, final: final)
            }
        }
    }

    func testManagedOriginalLocalBindingRejectsSwallowedReentrantRead() async throws {
        var nested: Binding.Pull?
        let library = bindingLibrary
        try await expectBindingFailure(.invalidRead) {
            try await Binding.verify(
                expectedSHA256: Data(SHA256.hash(data: Data("abc".utf8))),
                snapshot: {
                    try await library.managedOriginalSnapshot(for: self.proposalTrack, phase: $0)
                },
                pull: { _ in
                    _ = try? nested?(1)
                    return Data("abc".utf8)
                },
                consume: { _, read in
                    nested = read
                    _ = try read(3)
                })
        }
        let saved = try XCTUnwrap(nested)
        XCTAssertThrowsError(try saved(1))
    }

    func testManagedOriginalLocalBindingRejectsMalformedAndSubstitutedInput() async throws {
        let cases: [(Binding.Failure, [Data])] = [
            (.truncated, []), (.truncated, [Data("ab".utf8)]),
            (.oversized, [Data("abcd".utf8)]),
            (.oversized, [Data("abc".utf8), Data([1])]),
            (.stalled, [Data()]), (.substituted, [Data("acb".utf8)]),
        ]
        for (failure, parts) in cases {
            try await expectBindingFailure(failure) { try await self.bindingCheck(parts: parts) }
        }
        try await expectBindingFailure(.invalidDigest) {
            try await self.bindingCheck(digest: Data())
        }
        try await expectBindingFailure(.invalidRead) {
            try await self.bindingCheck { _, read in _ = try read(0) }
        }
        try await expectBindingFailure(.oversized) {
            try await self.bindingCheck { _, read in _ = try read(2) }
        }
        try await expectBindingFailure(.incomplete) {
            try await self.bindingCheck { _, read in _ = try read(3) }
        }
        try await expectBindingFailure(.incomplete) {
            try await self.bindingCheck { _, read in _ = try? read(0) }
        }
    }

    func testManagedOriginalLocalBindingCancellationWithholdsOutput() async throws {
        let library = bindingLibrary
        let item = proposalTrack
        let task = Task.detached {
            try await Binding.verify(
                expectedSHA256: Data(SHA256.hash(data: Data("abc".utf8))),
                snapshot: { try await library.managedOriginalSnapshot(for: item, phase: $0) },
                pull: { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return Data("abc".utf8)
                },
                consume: { _, read in _ = try read(3) })
        }
        do {
            try await task.value
            XCTFail("Cancelled input must never return a result")
        } catch is CancellationError {}
    }

    func testManagedOriginalBindsExactSourceWithoutCreatingTransfer() async throws {
        let library = proposalLibrary(policy: copyPolicy, metadata: copyMetadata)
        let result = try await library.managedOriginalEligibility(for: proposalTrack)
        XCTAssertEqual(
            result,
            .candidate(
                .init(
                    itemID: proposalTrack.id, sourceID: "fixture-source", streamIndex: 1,
                    durationTicks: 1_800_000_000, sourceBytes: 25_000_000, container: "m4a",
                    codec: "alac", bitRate: 950_000, sampleRate: 48_000, channels: 2,
                    bitDepth: 24, profile: nil, itemRevision: nil, sourceRevision: nil)))
        do {
            _ = try await library.nativeDownloadProposal(
                for: proposalTrack, quality: .original, allowsCellular: false)
            XCTFail("Metadata alone must never create a managed Original proposal")
        } catch {
            XCTAssertEqual(error as? FoundationDownloadError, .originalSystemManagementUnavailable)
        }
        guard
            case .original(let file) = try await library.downloadPreparation(
                for: proposalTrack, quality: .original)
        else { return XCTFail("Original-file intent must not convert") }
        XCTAssertEqual(file.fileExtension, "m4a")
        XCTAssertEqual(file.expectedBytes, 25_000_000)
    }

    func testManagedOriginalRejectsPolicyAndSourceAmbiguity() async throws {
        typealias Refusal = FoundationJellyfinLibrary.ManagedOriginalEligibility.Refusal
        let policyCases: [(String, Refusal)] = [
            ("IsDisabled", .account), ("EnableMediaPlayback", .playback),
            ("EnableContentDownloading", .downloading), ("EnablePlaybackRemuxing", .remuxing),
            ("EnableAudioPlaybackTranscoding", .negotiation),
        ]
        for (key, reason) in policyCases {
            let field = "\"\(key)\":" + (key == "IsDisabled" ? "false" : "true")
            let policy = copyPolicy.replacingOccurrences(of: field, with: "\"\(key)\":null")
            let result = try await proposalLibrary(policy: policy, metadata: copyMetadata)
                .managedOriginalEligibility(for: proposalTrack)
            XCTAssertEqual(result, .unavailable(reason))
        }
        let denied = try await proposalLibrary(userID: "other", policy: copyPolicy)
            .managedOriginalEligibility(for: proposalTrack)
        XCTAssertEqual(denied, .unavailable(.account))
        let changes: [(String, String, Refusal)] = [
            (proposalTrack.id, "other", .item),
            (#""CanDownload":true"#, #""CanDownload":null"#, .itemPermission),
            (#""MediaSources":["#, #""MediaSources":[{},"#, .sourceCount),
            ("fixture-source", "bad/source", .sourceIdentity),
            (#""Protocol":"File""#, #""Protocol":"File","IsRemote":true"#, .sourceType),
            (#""Index":1"#, #""Index":1,"IsExternal":true"#, .audioStream),
            (#""MediaStreams":["#, #""MediaStreams":[{"Type":"Audio"},"#, .audioStream),
            (#""Size":25000000"#, #""Size":0"#, .size),
            ("1800000000", "0", .duration),
            ("M4A", "mp3", .format),
            (#""BitDepth":24"#, #""BitDepth":null"#, .audioMetadata),
            ("ALAC", "AAC", .audioMetadata),
        ]
        for (before, after, reason) in changes {
            let metadata = copyMetadata.replacingOccurrences(of: before, with: after)
            let result = try await proposalLibrary(policy: copyPolicy, metadata: metadata)
                .managedOriginalEligibility(for: proposalTrack)
            XCTAssertEqual(result, .unavailable(reason), before)
        }
    }

    func testManagedOriginalRechecksPolicyBeforeEveryExactRead() async throws {
        actor Script {
            private(set) var paths: [String] = []
            func record(_ path: String) -> Int {
                paths.append(path)
                return paths.count
            }
        }
        let script = Script()
        let session = FoundationSession(
            serverURL: base, accessToken: "fixture-token",
            userID: "00000000000000000000000000000002", deviceID: "fixture-device")
        let account = "/jellyfin/Users/" + session.userID
        let track = "/jellyfin/Items/" + proposalTrack.id
        let metadata = copyMetadata
        let policy = copyPolicy
        let library = FoundationJellyfinLibrary(session: session) { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
            let path = try XCTUnwrap(request.url?.path)
            let count = await script.record(path)
            let json: String
            if path == account {
                let permissions = count == 1 ? policy : #""IsDisabled":true"#
                json = """
                    {"Id":"\(session.userID)","Policy":{
                      "AuthenticationProviderId":"fixture-auth",
                      "PasswordResetProviderId":"fixture-reset",\(permissions)}}
                    """
            } else {
                XCTAssertEqual(path, track)
                XCTAssertEqual(request.url?.query, "userId=" + session.userID)
                json = metadata
            }
            return (
                Data(json.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let scopedOut = try await library.scoped(to: nil, available: false)
            .managedOriginalEligibility(for: proposalTrack)
        XCTAssertEqual(scopedOut, .unavailable(.scope))
        guard case .candidate = try await library.managedOriginalEligibility(for: proposalTrack)
        else { return XCTFail("Expected one eligible source") }
        let revoked = try await library.managedOriginalEligibility(for: proposalTrack)
        XCTAssertEqual(revoked, .unavailable(.account))
        let paths = await script.paths
        XCTAssertEqual(paths, [account, track, account])
    }

    private var nativeMetadata: String {
        """
        {"Id":"00000000000000000000000000000001","Type":"Audio","CanDownload":true,
         "RunTimeTicks":1800000000,"MediaSources":[{
          "Id":"00000000000000000000000000000003","Protocol":"File","RunTimeTicks":1800000000,
          "MediaStreams":[{"Type":"Audio","Codec":"opus","Index":0}]}]}
        """
    }

    private func nativeProposal(_ quality: FoundationDownloadQuality = .aac320) async throws
        -> FoundationNativeDownloadProposal
    {
        let converted = try await proposalLibrary(metadata: nativeMetadata)
            .convertedDownloadProposal(
                for: proposalTrack, quality: quality)
        var relative = URLComponents()
        relative.path = "/Audio/\(proposalTrack.id)/master.m3u8"
        relative.queryItems = try converted.plan.nativeQueryItems(deviceID: "fixture-device")
        var request = converted.request
        var tokenFree = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        tokenFree.path = tokenFree.path.replacingOccurrences(
            of: "/stream.m4a", with: "/master.m3u8")
        tokenFree.queryItems = relative.queryItems
        request.url = tokenFree.url
        let native = try FoundationJellyfinLibrary.hlsURL(
            relative.string!, itemID: proposalTrack.id, sourceID: converted.plan.sourceID,
            serverSession: converted.plan.sessionID.uuidString, base: base,
            token: "fixture-token", deviceID: "fixture-device")
        return .init(
            request: request, authenticatedMasterURL: native, expectedToken: "fixture-token",
            expectedDeviceID: "fixture-device", cleanupRequest: converted.cleanupRequest,
            plan: converted.plan, title: "Fixture", artwork: nil)
    }

    #if DEBUG
        func testNativeCaptureDiagnosticsContainOnlyFixedStageShapeAndWriteCodes() throws {
            let secret = "private-callback-secret"
            let base = try XCTUnwrap(URL(string: "file:///tmp/\(secret)/"))
            let based = try XCTUnwrap(URL(string: "asset.movpkg", relativeTo: base))
            XCTAssertNotNil(based.baseURL)
            let error = NSError(
                domain: NSCocoaErrorDomain, code: 513,
                userInfo: [
                    NSLocalizedDescriptionKey: secret, NSFilePathErrorKey: "/tmp/\(secret)",
                    NSURLErrorFailingURLErrorKey: based,
                    NSUnderlyingErrorKey: NSError(
                        domain: NSPOSIXErrorDomain, code: 13,
                        userInfo: [NSLocalizedDescriptionKey: secret]),
                ])
            for stage in FoundationNativeDownloadErrorFields.CaptureStage.allCases {
                let event = FoundationNativeDownloadErrorFields.capture(
                    stage: stage, location: based, writeError: error)
                XCTAssertEqual(
                    event,
                    "download.native stage=allocation.capture substage=\(stage.rawValue) outcome=failed fileURL=1 basePresent=1 plain=0 domain=Cocoa code=513 underlyingDomain=POSIX underlyingCode=13"
                )
                XCTAssertFalse(event.contains(secret))
                XCTAssertFalse(event.contains("file:"))
                XCTAssertFalse(event.contains("movpkg"))
            }
            let unknown = NSError(
                domain: secret, code: 987654, userInfo: [NSLocalizedDescriptionKey: secret])
            XCTAssertEqual(
                FoundationNativeDownloadErrorFields.persistence(
                    stage: .beginResuming, error: unknown),
                "download.native stage=allocation.persistence substage=beginResuming domain=other code=0 underlyingDomain=other underlyingCode=0"
            )
            XCTAssertEqual(
                FoundationNativeDownloadErrorFields.terminal(
                    taskMatches: false, observedAllocation: true, cleanupFailed: true),
                "download.native stage=allocation.terminal taskMatches=0 observedAllocation=1 cleanupFailed=1"
            )
            let unbased = based.absoluteURL
            XCTAssertEqual(
                FoundationNativeDownloadErrorFields.capture(
                    stage: .allocatedWrite, location: unbased),
                "download.native stage=allocation.capture substage=allocatedWrite outcome=failed fileURL=1 basePresent=0 plain=1"
            )
        }

        func testNativeDiagnosticErrorsExposeOnlyRecognizedScalarCodes() {
            let secret = "https://private.invalid/Audio/private?ApiKey=private-token"
            let nested = NSError(domain: NSOSStatusErrorDomain, code: -123456)
            let underlying = NSError(
                domain: "AVFoundationErrorDomain", code: -11800,
                userInfo: [
                    NSUnderlyingErrorKey: nested, NSLocalizedDescriptionKey: secret,
                    NSURLErrorFailingURLErrorKey: URL(string: secret)!,
                ])
            let error = NSError(
                domain: NSURLErrorDomain, code: -1005,
                userInfo: [NSUnderlyingErrorKey: underlying, NSLocalizedDescriptionKey: secret])
            let fields = FoundationNativeDownloadErrorFields.scalars(error)
            XCTAssertEqual(
                fields,
                "domain=URL code=-1005 underlyingDomain=AVFoundation underlyingCode=-11800")
            XCTAssertFalse(fields.contains("private"))
            XCTAssertFalse(fields.contains("-123456"))
            let unknown = NSError(
                domain: secret, code: 987654,
                userInfo: [NSUnderlyingErrorKey: NSError(domain: secret, code: 654321)])
            XCTAssertEqual(
                FoundationNativeDownloadErrorFields.scalars(unknown),
                "domain=other code=0 underlyingDomain=other underlyingCode=0")
            XCTAssertEqual(
                FoundationNativeDownloadErrorFields.scalars(nested),
                "domain=OSStatus code=-123456 underlyingDomain=other underlyingCode=0")
        }
    #endif

    func testNativeHLSUsesTokenFreeModernPreflightAndExactLocalMediaAuthentication() async throws {
        for quality in [FoundationDownloadQuality.aac320, .aac192, .aac128] {
            let proposal = try await nativeProposal(quality)
            XCTAssertNil(proposal.request.value(forHTTPHeaderField: "X-Emby-Token"))
            XCTAssertTrue(
                proposal.request.value(forHTTPHeaderField: "Authorization")?.hasPrefix(
                    "MediaBrowser ") == true)
            XCTAssertTrue(
                proposal.request.value(forHTTPHeaderField: "Authorization")?.contains(
                    "Token=\"fixture-token\"") == true)
            XCTAssertFalse(proposal.request.url!.absoluteString.contains("fixture-token"))
            let native = try proposal.validatedNativeMasterURL()
            let components = try XCTUnwrap(
                URLComponents(url: native, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.path, "/jellyfin/Audio/\(proposalTrack.id)/master.m3u8")
            XCTAssertEqual(
                components.queryItems?.filter { $0.name == "ApiKey" },
                [.init(name: "ApiKey", value: "fixture-token")])
            XCTAssertEqual(
                components.queryItems?.filter { $0.name != "ApiKey" },
                try proposal.plan.nativeQueryItems(deviceID: "fixture-device"))
            // Preflight trusts only token-free same-origin references. The credential
            // URL is locally generated for the native task, never taken from a playlist.
            XCTAssertNoThrow(
                try FoundationNativeDownloadTransport.safeResource(
                    "main.m3u8?SegmentContainer=mp4", relativeTo: proposal.request.url!))
            for reference in [
                "main.m3u8?ApiKey=fixture-token", "https://foreign.invalid/main.m3u8",
            ] {
                XCTAssertThrowsError(
                    try FoundationNativeDownloadTransport.safeResource(
                        reference, relativeTo: proposal.request.url!))
            }
        }
    }

    func testNativeMediaAuthenticationRejectsOriginPathCredentialAndPlanDrift() async throws {
        let proposal = try await nativeProposal()
        func modified(_ change: (inout URLComponents) -> Void) throws -> URL {
            var components = try XCTUnwrap(
                URLComponents(
                    url: proposal.authenticatedMasterURL, resolvingAgainstBaseURL: false))
            change(&components)
            return try XCTUnwrap(components.url)
        }
        func validate(_ url: URL, request: URLRequest? = nil) throws {
            let changed = FoundationNativeDownloadProposal(
                request: request ?? proposal.request, authenticatedMasterURL: url,
                expectedToken: proposal.expectedToken, expectedDeviceID: proposal.expectedDeviceID,
                cleanupRequest: proposal.cleanupRequest, plan: proposal.plan, title: "Fixture",
                artwork: nil)
            _ = try changed.validatedNativeMasterURL()
        }
        let invalid = try [
            modified { $0.host = "foreign.invalid" },
            modified { $0.scheme = "http" },
            modified { $0.percentEncodedPath = "/Audio/other/master.m3u8" },
            modified { $0.queryItems?.append(.init(name: "ApiKey", value: "fixture-token")) },
            modified { $0.queryItems?.append(.init(name: "api_key", value: "fixture-token")) },
            modified { $0.queryItems?.append(.init(name: "Authorization", value: "untrusted")) },
            modified {
                $0.queryItems = $0.queryItems?.map {
                    $0.name == "ApiKey" ? .init(name: "ApiKey", value: "other") : $0
                }
            },
            modified { $0.queryItems = $0.queryItems?.filter { $0.name != "ApiKey" } },
        ]
        for url in invalid { XCTAssertThrowsError(try validate(url)) }
        var legacy = proposal.request
        legacy.setValue(nil, forHTTPHeaderField: "Authorization")
        legacy.setValue("fixture-token", forHTTPHeaderField: "X-Emby-Token")
        XCTAssertThrowsError(try validate(proposal.authenticatedMasterURL, request: legacy))
        var wrongHeader = proposal.request
        wrongHeader.setValue("MediaBrowser Token=\"other\"", forHTTPHeaderField: "Authorization")
        XCTAssertThrowsError(try validate(proposal.authenticatedMasterURL, request: wrongHeader))
        var credentialed = proposal.request
        var source = try XCTUnwrap(
            URLComponents(url: credentialed.url!, resolvingAgainstBaseURL: false))
        source.queryItems?.append(.init(name: "ApiKey", value: "server-supplied"))
        credentialed.url = source.url
        XCTAssertThrowsError(try validate(proposal.authenticatedMasterURL, request: credentialed))
        // Even matching drift in both URLs cannot change the authorized conversion plan.
        for key in ["AudioBitRate", "PlaySessionId", "MediaSourceId", "DeviceId"] {
            let changed = try modified { components in
                components.queryItems = components.queryItems?.map {
                    $0.name == key ? .init(name: key, value: "changed") : $0
                }
            }
            var request = proposal.request
            var clean = try XCTUnwrap(URLComponents(url: changed, resolvingAgainstBaseURL: false))
            clean.queryItems?.removeAll { $0.name == "ApiKey" }
            request.url = clean.url
            XCTAssertThrowsError(try validate(changed, request: request))
        }
    }

    #if os(iOS)
        func testActualNativeProposalRetainsConvertedModernHeaderAndProxyBase() async throws {
            let proposal = try await proposalLibrary(metadata: nativeMetadata)
                .nativeDownloadProposal(
                    for: proposalTrack, quality: .aac320, allowsCellular: false)
            XCTAssertNil(proposal.request.value(forHTTPHeaderField: "X-Emby-Token"))
            XCTAssertTrue(
                proposal.request.value(forHTTPHeaderField: "Authorization")?.contains(
                    "Token=\"fixture-token\"") == true)
            XCTAssertFalse(proposal.request.url!.absoluteString.contains("fixture-token"))
            XCTAssertEqual(try proposal.validatedNativeMasterURL(), proposal.authenticatedMasterURL)
            XCTAssertEqual(
                proposal.request.url?.path, "/jellyfin/Audio/\(proposalTrack.id)/master.m3u8")
        }
    #endif

    private func convertedFixture() throws -> (root: URL, temporary: URL, destination: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (
            root, root.appendingPathComponent("received.m4a"),
            root.appendingPathComponent("stage.m4a")
        )
    }

    private static func rendition() -> FoundationConvertedDownloadRendition {
        .init(container: "m4a", codec: "aac", sampleRate: 48_000, channels: 2, duration: 180)
    }

    func testConvertedTransferUsesCeilingRatherThanOriginalSizeAndRecordsActualRendition()
        async throws
    {
        let proposal = try await proposalLibrary().convertedDownloadProposal(
            for: proposalTrack, quality: .aac128)
        let fixture = try convertedFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let bytes = Data(repeating: 7, count: 64)
        try bytes.write(to: fixture.temporary)
        let cleanup = ConvertedDownloadCleanupRecorder()
        let verified = try await FoundationConvertedDownload.transfer(
            proposal: proposal, to: fixture.destination, allowsCellular: false,
            progress: { _, total in XCTAssertNil(total) },
            load: { request, cellular, budget, progress in
                XCTAssertFalse(cellular)
                XCTAssertFalse(request.allowsCellularAccess)
                XCTAssertEqual(budget.maximumBytes, proposal.plan.maximumBytes)
                XCTAssertGreaterThan(budget.maximumBytes, Int64(bytes.count))
                progress(64, 64)
                return (
                    fixture.temporary,
                    HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: nil,
                        headerFields: ["Content-Length": "64"])!
                )
            }, inspect: { _, _ in Self.rendition() },
            cleanup: { request in
                await cleanup.record(request)
                return true
            })
        XCTAssertEqual(verified.bytes, 64)
        XCTAssertEqual(verified.rendition, Self.rendition())
        XCTAssertEqual(verified.digest, try FoundationDownloadStorage.digest(fixture.destination))
        let calls = await cleanup.requests
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.url, proposal.cleanupRequest.url)
        let record = FoundationDownloadManifest.File(
            name: "verified.m4a", bytes: verified.bytes, digest: verified.digest,
            convertedRendition: verified.rendition)
        let restored = try JSONDecoder().decode(
            FoundationDownloadManifest.File.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(restored.convertedRendition, verified.rendition)
    }

    func testConvertedFailureAndCleanupFailureNeverLeaveStagedFiles() async throws {
        let proposal = try await proposalLibrary().convertedDownloadProposal(
            for: proposalTrack, quality: .aac128)
        for mode in 0..<4 {
            let fixture = try convertedFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            try Data(repeating: 0, count: 64).write(to: fixture.temporary)
            let cleanup = ConvertedDownloadCleanupRecorder()
            do {
                _ = try await FoundationConvertedDownload.transfer(
                    proposal: proposal, to: fixture.destination, allowsCellular: false,
                    progress: { _, _ in },
                    load: { request, _, _, _ in
                        if mode == 0 { throw URLError(.networkConnectionLost) }
                        return (
                            fixture.temporary,
                            HTTPURLResponse(
                                url: request.url!, statusCode: mode == 1 ? 302 : 200,
                                httpVersion: nil, headerFields: nil)!
                        )
                    },
                    inspect: { _, _ in
                        if mode == 2 { throw FoundationDownloadError.incomplete }
                        return Self.rendition()
                    },
                    cleanup: { request in
                        await cleanup.record(request)
                        return mode != 3
                    })
                XCTFail("Unverified conversion must not be returned for publication")
            } catch {
                XCTAssertEqual(
                    error as? FoundationDownloadError,
                    mode == 0
                        ? .network
                        : mode == 1 ? .response : mode == 2 ? .incomplete : .conversionCleanup)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.path))
            if mode != 0 {
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.temporary.path))
            }
            let calls = await cleanup.requests
            XCTAssertEqual(calls.count, 1)
        }
    }

    func testConvertedCancellationAwaitsOwnedCleanupAndDeletesStagedFile() async throws {
        let proposal = try await proposalLibrary().convertedDownloadProposal(
            for: proposalTrack, quality: .aac128)
        let fixture = try convertedFixture()
        var safeToRemove = true
        defer { if safeToRemove { try? FileManager.default.removeItem(at: fixture.root) } }
        try Data(repeating: 0, count: 64).write(to: fixture.temporary)
        let inspected = expectation(description: "Inspector reached")
        let cleanup = ConvertedDownloadCleanupRecorder()
        let task = Task {
            try await FoundationConvertedDownload.transfer(
                proposal: proposal, to: fixture.destination, allowsCellular: false,
                progress: { _, _ in },
                load: { request, _, _, _ in
                    (
                        fixture.temporary,
                        HTTPURLResponse(
                            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    )
                },
                inspect: { _, _ in
                    inspected.fulfill()
                    try await Task.sleep(for: .seconds(30))
                    return Self.rendition()
                },
                cleanup: { request in
                    XCTAssertFalse(Task.isCancelled)
                    await cleanup.record(request)
                    return true
                })
        }
        let entered = await XCTWaiter.fulfillment(of: [inspected], timeout: 3)
        task.cancel()
        let finished = XCTestExpectation(description: "cancelled transfer returned")
        let observer = Task {
            let result = await task.result
            finished.fulfill()
            return result
        }
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            safeToRemove = false
            observer.cancel()
            XCTFail("Cancelled transfer did not return within 5 seconds; fixture retained")
            return
        }
        XCTAssertEqual(entered, .completed)
        switch await observer.value {
        case .success: XCTFail("Cancelled transfer must not return ready bytes")
        case .failure(let error):
            XCTAssertEqual(error as? FoundationDownloadError, .cancelled)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.path))
        let calls = await cleanup.requests
        XCTAssertEqual(calls.count, 1)
    }

    func testConvertedOversizeAndSymlinkNeverReachInspection() async throws {
        let proposal = try await proposalLibrary().convertedDownloadProposal(
            for: proposalTrack, quality: .aac128)
        for symlink in [false, true] {
            let fixture = try convertedFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let backing = fixture.root.appendingPathComponent("backing")
            if symlink {
                try Data([1, 2, 3]).write(to: backing)
                try FileManager.default.createSymbolicLink(
                    at: fixture.temporary, withDestinationURL: backing)
            } else {
                XCTAssertTrue(
                    FileManager.default.createFile(atPath: fixture.temporary.path, contents: nil))
                let handle = try FileHandle(forWritingTo: fixture.temporary)
                try handle.truncate(atOffset: UInt64(proposal.plan.maximumBytes + 1))
                try handle.close()
            }
            let cleanup = ConvertedDownloadCleanupRecorder()
            do {
                _ = try await FoundationConvertedDownload.transfer(
                    proposal: proposal, to: fixture.destination, allowsCellular: false,
                    progress: { _, _ in },
                    load: { request, _, _, _ in
                        (
                            fixture.temporary,
                            HTTPURLResponse(
                                url: request.url!, statusCode: 200, httpVersion: nil,
                                headerFields: nil)!
                        )
                    },
                    inspect: { _, _ in
                        XCTFail("Unverified file must not reach inspection")
                        return Self.rendition()
                    },
                    cleanup: { request in
                        await cleanup.record(request)
                        return true
                    })
                XCTFail("Oversize/symlink output cannot be published")
            } catch { XCTAssertEqual(error as? FoundationDownloadError, .incomplete) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.temporary.path))
            if symlink { XCTAssertEqual(try Data(contentsOf: backing), Data([1, 2, 3])) }
            let calls = await cleanup.requests
            XCTAssertEqual(calls.count, 1)
        }
    }

    func testLegacyFileRecordWithoutRenditionRemainsOriginal() throws {
        let data = Data("{\"name\":\"existing.m4a\",\"bytes\":64,\"digest\":\"fixture\"}".utf8)
        let file = try JSONDecoder().decode(FoundationDownloadManifest.File.self, from: data)
        XCTAssertNil(file.convertedRendition)
        XCTAssertEqual(file.name, "existing.m4a")
    }

    func testConvertedDotPathAndWrongSessionCleanupFailBeforeTransfer() async throws {
        let good = try await proposalLibrary().convertedDownloadProposal(
            for: proposalTrack, quality: .aac128)
        let fixture = try convertedFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        for itemID in [".", "..", "not-a-jellyfin-id"] {
            XCTAssertFalse(
                good.plan.accepts(
                    good.request, base: base, itemID: itemID, deviceID: "fixture-device"))
        }
        var cleanup = good.cleanupRequest
        cleanup.url = URL(
            string:
                "https://example.invalid/jellyfin/Videos/ActiveEncodings?deviceId=fixture-device&playSessionId=other"
        )!
        let bad = FoundationDownloadConversionProposal(
            request: good.request, cleanupRequest: cleanup, plan: good.plan,
            base: good.base, itemID: good.itemID, deviceID: good.deviceID)
        do {
            _ = try await FoundationConvertedDownload.transfer(
                proposal: bad, to: fixture.destination, allowsCellular: false,
                progress: { _, _ in },
                load: { _, _, _, _ in
                    XCTFail("Invalid cleanup ownership must fail before network work")
                    throw FoundationDownloadError.network
                },
                inspect: { _, _ in
                    XCTFail("No file may be inspected")
                    return Self.rendition()
                },
                cleanup: { _ in
                    XCTFail("Invalid cleanup must never be sent")
                    return true
                })
            XCTFail("Wrong-session cleanup must fail")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .response) }
    }

    private func writeAAC(_ url: URL) throws {
        let file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000,
            ])
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000))
        buffer.frameLength = 48_000
        if let channels = buffer.floatChannelData {
            for channel in 0..<2 { channels[channel].initialize(repeating: 0, count: 48_000) }
        }
        try file.write(from: buffer)
    }

    func testNativeInspectorReadsAACToEOFAndRejectsTruncatedOrWrongFormatFile() async throws {
        let fixture = try convertedFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try writeAAC(fixture.temporary)
        let plan = try FoundationDownloadConversionPlan(
            quality: .aac128, duration: 1, sourceID: "fixture-source", audioStreamIndex: 0)
        let actual = try await FoundationConvertedDownload.inspectFile(fixture.temporary, plan)
        XCTAssertEqual(actual.codec, "aac")
        XCTAssertEqual(actual.sampleRate, 48_000)
        XCTAssertEqual(actual.channels, 2)
        XCTAssertEqual(actual.duration, 1, accuracy: 0.1)
        let original = try Data(contentsOf: fixture.temporary)
        try original.prefix(original.count / 2).write(to: fixture.destination)
        do {
            _ = try await FoundationConvertedDownload.inspectFile(fixture.destination, plan)
            XCTFail("Truncated data must not validate even if a prefix is playable")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .incomplete) }
        try Data("RIFF synthetic not MPEG4".utf8).write(to: fixture.destination)
        do {
            _ = try await FoundationConvertedDownload.inspectFile(fixture.destination, plan)
            XCTFail("A renamed file is not an AAC/M4A rendition")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .incomplete) }
    }

    func testNativeInspectorStillRejectsCompleteAACWithShorterThanExpectedDuration() async throws {
        let fixture = try convertedFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try writeAAC(fixture.temporary)
        let longer = try FoundationDownloadConversionPlan(
            quality: .aac128, duration: 2, sourceID: "fixture-source", audioStreamIndex: 0)
        do {
            _ = try await FoundationConvertedDownload.inspectFile(fixture.temporary, longer)
            XCTFail("Reader EOF and valid AAC cannot substitute for complete expected duration")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .incomplete) }
    }

    func testNativeHLSValidationRecordsRequestedQualityAndDeclarationWithoutFileMeasurements()
        async throws
    {
        let fixture = try convertedFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        for quality in [FoundationDownloadQuality.aac128, .aac192, .aac320] {
            let plan = try FoundationDownloadConversionPlan(
                quality: quality, duration: 1, sourceID: "fixture-source", audioStreamIndex: 0)
            let rendition = try await FoundationConvertedDownload.inspectNativePackage(
                fixture.root, plan: plan,
                load: { asset in
                    XCTAssertEqual(asset.url, fixture.root)
                    return .init(
                        completeOffline: true, duration: 1,
                        variants: [
                            .init(
                                declaredAudioFormats: [kAudioFormatMPEG4AAC], declaresVideo: false)
                        ])
                })
            XCTAssertEqual(rendition.requestedQuality, quality)
            XCTAssertEqual(rendition.declaredAudioCodec, "aac")
            XCTAssertEqual(rendition.container, "hls")
            let file = FoundationDownloadManifest.File(
                name: "synthetic.movpkg", bytes: 1, digest: "",
                nativePackage: .init(
                    nativeURL: fixture.root, bookmark: Data([1]), sessionIdentifier: "synthetic"),
                nativeRendition: rendition)
            let encoded = try JSONEncoder().encode(file)
            let decoded = try JSONDecoder().decode(
                FoundationDownloadManifest.File.self, from: encoded)
            XCTAssertEqual(decoded.nativeRendition, rendition)
            XCTAssertNil(decoded.convertedRendition)
            let json = String(decoding: encoded, as: UTF8.self)
            XCTAssertFalse(json.contains("sampleRate"))
            XCTAssertFalse(json.contains("channels"))
            let legacy = FoundationDownloadManifest.File(
                name: "legacy.flac", bytes: 1, digest: "legacy")
            XCTAssertNil(
                try JSONDecoder().decode(
                    FoundationDownloadManifest.File.self, from: JSONEncoder().encode(legacy)
                ).nativeRendition)
        }
    }

    func testNativeHLSValidationRejectsIncompleteOrAmbiguousDeclaredRendition() async throws {
        let fixture = try convertedFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        typealias Snapshot = FoundationConvertedDownload.NativePackageSnapshot
        typealias Variant = FoundationConvertedDownload.NativeVariant
        let audio = Variant(declaredAudioFormats: [kAudioFormatMPEG4AAC], declaresVideo: false)
        let plan = try FoundationDownloadConversionPlan(
            quality: .aac320, duration: 1, sourceID: "fixture-source", audioStreamIndex: 0)
        let invalid: [Snapshot] = [
            .init(completeOffline: false, duration: 1, variants: [audio]),
            .init(completeOffline: true, duration: 2, variants: [audio]),
            .init(completeOffline: true, duration: .nan, variants: [audio]),
            .init(completeOffline: true, duration: 1, variants: []),
            .init(completeOffline: true, duration: 1, variants: [audio, audio]),
            .init(
                completeOffline: true, duration: 1,
                variants: [.init(declaredAudioFormats: [kAudioFormatMPEG4AAC], declaresVideo: true)]
            ),
            .init(
                completeOffline: true, duration: 1,
                variants: [
                    .init(declaredAudioFormats: [kAudioFormatMPEGLayer3], declaresVideo: false)
                ]),
            .init(
                completeOffline: true, duration: 1,
                variants: [.init(declaredAudioFormats: [], declaresVideo: false)]),
        ]
        for snapshot in invalid {
            do {
                _ = try await FoundationConvertedDownload.inspectNativePackage(
                    fixture.root, plan: plan, load: { _ in snapshot })
                XCTFail("Invalid native evidence was accepted")
            } catch { XCTAssertEqual(error as? FoundationDownloadError, .incomplete) }
        }
    }

    func testNativeHLSValidationPreservesCancellationAndFailsClosedOnMetadataError() async throws {
        let fixture = try convertedFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let plan = try FoundationDownloadConversionPlan(
            quality: .aac192, duration: 1, sourceID: "fixture-source", audioStreamIndex: 0)
        do {
            _ = try await FoundationConvertedDownload.inspectNativePackage(
                fixture.root, plan: plan, load: { _ in throw CancellationError() })
            XCTFail("Cancellation returned verified metadata")
        } catch { XCTAssertTrue(error is CancellationError) }
        do {
            _ = try await FoundationConvertedDownload.inspectNativePackage(
                fixture.root, plan: plan,
                load: { _ in throw NSError(domain: AVFoundationErrorDomain, code: -11800) })
            XCTFail("Unavailable native metadata was accepted")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .incomplete) }
    }

    func testFreshAuthorizedProposalIsHeaderAuthenticatedAndDoesNotStartTransfer() async throws {
        let proposal = try await proposalLibrary().convertedDownloadProposal(
            for: proposalTrack, quality: .aac128)
        XCTAssertTrue(
            proposal.plan.accepts(
                proposal.request, base: base, itemID: proposalTrack.id, deviceID: "fixture-device"))
        XCTAssertTrue(
            proposal.request.value(forHTTPHeaderField: "Authorization")?.contains("fixture-token")
                == true)
        XCTAssertFalse(proposal.request.url!.absoluteString.contains("fixture-token"))
        XCTAssertEqual(proposal.plan.duration, 180)
        XCTAssertEqual(proposal.plan.quality, .aac128)
        XCTAssertEqual(proposal.cleanupRequest.httpMethod, "DELETE")
        XCTAssertEqual(proposal.cleanupRequest.url?.path, "/jellyfin/Videos/ActiveEncodings")
        XCTAssertEqual(
            URLComponents(url: proposal.cleanupRequest.url!, resolvingAgainstBaseURL: false)?
                .queryItems,
            [
                URLQueryItem(name: "deviceId", value: "fixture-device"),
                URLQueryItem(name: "playSessionId", value: proposal.plan.sessionID.uuidString),
            ])
        XCTAssertEqual(
            proposal.cleanupRequest.value(forHTTPHeaderField: "Authorization"),
            proposal.request.value(forHTTPHeaderField: "Authorization"))
        // The fixture rejects any endpoint except the fresh user and item metadata reads.
        // Original transport still rejects the proposed query before network/file work.
    }

    func testUnknownDeniedAndMismatchedAccountPoliciesCannotProposeConversion() async {
        let valid: [String: Bool] = [
            "IsDisabled": false, "EnableMediaPlayback": true,
            "EnableContentDownloading": true, "EnableAudioPlaybackTranscoding": true,
        ]
        var policies = [""]
        for key in valid.keys {
            var denied = valid
            denied[key] = !(valid[key]!)
            var missing = valid
            missing[key] = nil
            for policy in [denied, missing] {
                policies.append(
                    policy.sorted { $0.key < $1.key }.map { "\"\($0.key)\":\($0.value)" }
                        .joined(separator: ","))
            }
        }
        for policy in policies {
            do {
                _ = try await proposalLibrary(policy: policy).convertedDownloadProposal(
                    for: proposalTrack, quality: .aac192)
                XCTFail("Unknown or denied permissions must remain unavailable")
            } catch { XCTAssertEqual(error as? FoundationDownloadError, .permission) }
        }
        do {
            _ = try await proposalLibrary(userID: "other").convertedDownloadProposal(
                for: proposalTrack, quality: .aac192)
            XCTFail("A different account policy must not authorize this transfer")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .permission) }
    }

    func testUnknownDeniedAndMismatchedItemCannotProposeConversion() async {
        for metadata in [
            "{\"Id\":\"other\",\"Type\":\"Audio\",\"CanDownload\":true}",
            "{\"Id\":\"00000000000000000000000000000001\",\"Type\":\"Audio\"}",
            "{\"Id\":\"00000000000000000000000000000001\",\"Type\":\"Audio\",\"CanDownload\":false}",
        ] {
            do {
                _ = try await proposalLibrary(metadata: metadata).convertedDownloadProposal(
                    for: proposalTrack, quality: .aac192)
                XCTFail("Current item permission and identity are mandatory")
            } catch { XCTAssertEqual(error as? FoundationDownloadError, .permission) }
        }
    }

    private func plan(_ quality: FoundationDownloadQuality = .aac192) throws
        -> FoundationDownloadConversionPlan
    {
        try FoundationDownloadConversionPlan(
            quality: quality, duration: 180, sourceID: "fixture-source", audioStreamIndex: 0)
    }

    private func request(_ plan: FoundationDownloadConversionPlan) throws -> URLRequest {
        var components = URLComponents(
            url: base.appendingPathComponent("Audio/00000000000000000000000000000001/stream.m4a"),
            resolvingAgainstBaseURL: false)!
        components.queryItems = try plan.queryItems(deviceID: "fixture-device")
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        return request
    }

    func testPresetsAreIndependentAndConversionHasFiniteBitrateBudget() throws {
        XCTAssertNil(FoundationDownloadQuality.original.aacBitrate)
        for (quality, bitrate) in [
            (FoundationDownloadQuality.aac320, 320_000), (.aac192, 192_000), (.aac128, 128_000),
        ] {
            let plan = try plan(quality)
            XCTAssertEqual(quality.aacBitrate, bitrate)
            XCTAssertGreaterThan(plan.maximumBytes, Int64(180 * bitrate / 8))
            let budget = try plan.receiveBudget(availableBytes: plan.maximumBytes + 1)
            XCTAssertEqual(budget.maximumBytes, plan.maximumBytes)
            XCTAssertNoThrow(try budget.check(received: plan.maximumBytes, announced: -1))
            XCTAssertThrowsError(try budget.check(received: plan.maximumBytes + 1, announced: -1))
            XCTAssertThrowsError(try plan.receiveBudget(availableBytes: plan.maximumBytes - 1))
        }
    }

    func testConversionRejectsInvalidDurationIdentityAndOriginal() {
        for duration in [0, -1, Double.nan, Double.infinity, Double.greatestFiniteMagnitude] {
            XCTAssertThrowsError(
                try FoundationDownloadConversionPlan(
                    quality: .aac128, duration: duration, sourceID: "source", audioStreamIndex: 0))
        }
        for (quality, source, index) in [
            (FoundationDownloadQuality.original, "source", 0), (.aac128, "", 0),
            (.aac128, "../source", 0), (.aac128, "source", -1),
        ] {
            XCTAssertThrowsError(
                try FoundationDownloadConversionPlan(
                    quality: quality, duration: 180, sourceID: source, audioStreamIndex: index))
        }
    }

    func testConvertedRequestRejectsUnknownDuplicateMissingAndChangedParameters() throws {
        let plan = try plan()
        let original = try request(plan)
        XCTAssertTrue(
            plan.accepts(
                original, base: base, itemID: "00000000000000000000000000000001",
                deviceID: "fixture-device"))
        let components = URLComponents(url: original.url!, resolvingAgainstBaseURL: false)!
        let validItems = components.queryItems!
        for index in validItems.indices {
            var mutations = [[URLQueryItem]]()
            var missing = validItems
            missing.remove(at: index)
            mutations.append(missing)
            var changed = validItems
            changed[index].value = "invalid"
            mutations.append(changed)
            mutations.append(validItems + [validItems[index]])
            mutations.append(
                validItems + [
                    URLQueryItem(
                        name: validItems[index].name.lowercased(), value: validItems[index].value)
                ])
            for items in mutations {
                var changed = components
                changed.queryItems = items
                var request = original
                request.url = changed.url
                XCTAssertFalse(
                    plan.accepts(
                        request, base: base, itemID: "00000000000000000000000000000001",
                        deviceID: "fixture-device"))
            }
        }
        for extra in ["ApiKey", "api_key", "Token", "Params", "LiveStreamId", "Container"] {
            var changed = components
            changed.queryItems = validItems + [URLQueryItem(name: extra, value: "fixture")]
            var request = original
            request.url = changed.url
            XCTAssertFalse(
                plan.accepts(
                    request, base: base, itemID: "00000000000000000000000000000001",
                    deviceID: "fixture-device"))
        }
    }

    func testConvertedRequestRejectsOriginPathSessionAndBodyDrift() throws {
        let plan = try plan()
        let original = try request(plan)
        for key in ["scheme", "host", "path", "fragment", "user", "port"] {
            var components = URLComponents(url: original.url!, resolvingAgainstBaseURL: false)!
            switch key {
            case "scheme": components.scheme = "http"
            case "host": components.host = "elsewhere.invalid"
            case "path": components.path = "/Audio/other/stream.m4a"
            case "fragment": components.fragment = "fragment"
            case "user": components.user = "user"
            default: components.port = 444
            }
            var request = original
            request.url = components.url
            XCTAssertFalse(
                plan.accepts(
                    request, base: base, itemID: "00000000000000000000000000000001",
                    deviceID: "fixture-device"))
        }
        XCTAssertFalse(
            try self.plan().accepts(
                original, base: base, itemID: "00000000000000000000000000000001",
                deviceID: "fixture-device"))
        var body = original
        body.httpBody = Data([1])
        XCTAssertFalse(
            plan.accepts(
                body, base: base, itemID: "00000000000000000000000000000001",
                deviceID: "fixture-device"))
    }

    func testPlayablePrefixAndWrongAudioFormatAreInsufficient() throws {
        let plan = try plan()
        XCTAssertTrue(
            plan.acceptsOutput(
                codec: "aac", container: "m4a", sampleRate: 48_000, channels: 2, assetDuration: 180,
                firstPacketTime: 0, finalPacketEnd: 180, reachedEOF: true))
        for (codec, rate, channels, duration, start, end, eof) in [
            ("alac", 48_000.0, 2, 180.0, 0.0, 180.0, true),
            ("aac", 44_100, 2, 180, 0, 180, true), ("aac", 48_000, 6, 180, 0, 180, true),
            ("aac", 48_000, 2, 90, 0, 90, true), ("aac", 48_000, 2, 180, 0, 90, true),
            ("aac", 48_000, 2, 180, 5, 180, true), ("aac", 48_000, 2, 180, 0, 180, false),
            ("aac", 48_000, 2, .nan, 0, 180, true),
        ] {
            XCTAssertFalse(
                plan.acceptsOutput(
                    codec: codec, container: "m4a", sampleRate: rate, channels: channels,
                    assetDuration: duration, firstPacketTime: start, finalPacketEnd: end,
                    reachedEOF: eof))
        }
    }

    func testExistingManifestWithoutQualityMeansOriginalAndNewIntentRoundTrips() throws {
        let item = FoundationStoredDownloadItem(
            FoundationItem(id: "track", title: "Fixture", subtitle: "", kind: .track, duration: 1))
        var owner = FoundationDownloadManifest.Owner(
            id: "track:track", item: item, tracks: [item], paused: false, expanded: true)
        let legacy = try JSONEncoder().encode(owner)
        XCTAssertNil(
            try JSONDecoder().decode(FoundationDownloadManifest.Owner.self, from: legacy)
                .requestedQuality)
        owner.requestedQuality = .aac128
        let encoded = try JSONEncoder().encode(owner)
        XCTAssertEqual(
            try JSONDecoder().decode(FoundationDownloadManifest.Owner.self, from: encoded)
                .requestedQuality, .aac128)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("PlaySessionId"))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("Authorization"))
    }
}

private actor ConvertedDownloadCleanupRecorder {
    private(set) var requests: [URLRequest] = []

    func record(_ request: URLRequest) { requests.append(request) }
}

private struct DownloadFileFixture: Sendable {
    let root: URL
    let temporary: URL
    let destination: URL
    let source: FoundationDownloadSource

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        temporary = root.appendingPathComponent("transfer.tmp")
        destination = root.appendingPathComponent("staging.m4a")
        try Data([1, 2, 3, 4]).write(to: temporary)
        source = FoundationDownloadSource(
            request: URLRequest(url: URL(string: "https://example.invalid/original")!),
            fileExtension: "m4a", expectedBytes: 4)
    }

    func response(status: Int = 200, url: URL? = nil, length: Int = 4) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url ?? source.request.url!, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Length": String(length)])!
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

final class FoundationOriginalEncoderTests: XCTestCase {
    private typealias Stage = FoundationManagedOriginalFLAC

    private func fixture(
        _ codec: AudioFormatID, rate: Int, depth: Int = 16, fullScale: Bool = false
    ) throws -> Data {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(
            codec == kAudioFormatLinearPCM ? "source.wav" : "source.m4a")
        var settings: [String: Any] = [
            AVFormatIDKey: codec, AVNumberOfChannelsKey: 2, AVSampleRateKey: Double(rate),
        ]
        if codec == kAudioFormatLinearPCM {
            settings[AVLinearPCMBitDepthKey] = depth
            settings[AVLinearPCMIsFloatKey] = false
            settings[AVLinearPCMIsBigEndianKey] = false
        }
        if codec == kAudioFormatAppleLossless { settings[AVEncoderBitDepthHintKey] = depth }
        let file = try AVAudioFile(
            forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false
        )
        let pcm = try XCTUnwrap(
            AVAudioPCMBuffer(
                pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate)))
        pcm.frameLength = pcm.frameCapacity
        let data = try XCTUnwrap(pcm.floatChannelData)
        for i in 0..<rate {
            if fullScale {
                // Full-scale square waves expose ringing after lossy encoding.
                data[0][i] = (i % 48) < 24 ? 1 : -1
                data[1][i] = (i % 96) < 48 ? -1 : 1
            } else {
                data[0][i] = Float((i % 89) - 44) / 256
                data[1][i] = Float((i % 151) - 75) / 256
            }
        }
        try file.write(from: pcm)
        file.close()
        return try Data(contentsOf: url)
    }

    private func encode(
        _ data: Data, _ codec: String, _ container: String, _ rate: Int,
        ticks: Int = 10_000_000
    ) throws {
        let result = try Stage.encodeOriginal(
            data, codec: codec, container: container, rate: rate, durationTicks: ticks, check: {})
        XCTAssertEqual(result.frames, rate)
        XCTAssertTrue(result.flac.starts(with: "fLaC".utf8))
        XCTAssertGreaterThan(result.flac.count, 42)
    }

    func testLossyReferenceLimitsPeaksWithoutChangingGain() throws {
        for peak: Float in [1, 1.125, 2] {
            XCTAssertEqual(try Stage.referenceSample(peak, lossy: true), Int16.max)
            XCTAssertEqual(try Stage.referenceSample(-peak, lossy: true), Int16.min)
        }
        XCTAssertEqual(try Stage.referenceSample(0.25, lossy: true), 8192)
        XCTAssertEqual(try Stage.referenceSample(-0.75, lossy: true), -24576)
        XCTAssertEqual(try Stage.referenceSample(2.5 / 32768, lossy: true), 2)
        XCTAssertEqual(try Stage.referenceSample(-3.5 / 32768, lossy: true), -4)
    }

    func testLossyReferenceRejectsInvalidPeaksAndKeepsLosslessExact() throws {
        for invalid: Float in [.nan, .infinity, -.infinity, 2.01, -2.01] {
            XCTAssertThrowsError(try Stage.referenceSample(invalid, lossy: true))
            XCTAssertThrowsError(try Stage.referenceSample(invalid, lossy: false))
        }
        for inexact: Float in [1, 1.125, -1.125, 0.5 / 32768] {
            XCTAssertThrowsError(try Stage.referenceSample(inexact, lossy: false))
        }
        for value in [Int16.min, -1, 0, 1, Int16.max] {
            XCTAssertEqual(try Stage.referenceSample(Float(value) / 32768, lossy: false), value)
        }
    }

    func testLosslessPackageFullScaleAAC() throws {
        let source = try fixture(kAudioFormatMPEG4AAC, rate: 48000, fullScale: true)
        try encode(source, "aac", "m4a", 48000)
    }

    static func syntheticMP3() throws -> Data {
        // Synthetic one-second stereo waveform encoded with LAME, including a Xing gapless header.
        let data = try XCTUnwrap(
            Data(
                base64Encoded: """
                    SUQzBAAAAAAAIlRTU0UAAAAOAAADTGF2ZjYxLjcuMTAwAAAAAAAAAAAAAAD/+1AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
                    AAAAAAAAAABYaW5nAAAADwAAACgAABUiACIiJycsLCwxMTY2Njs7QEBARkZMTExRUVdXV11dY2NjaWlwcHB2dnx8fIKCiIiI
                    kJCWlpacnKKioqiorq6utLS7u7vAwMbGxszM0tLS2Njd3d3i4ufn5+zs8fHx9vb7+/v//wAAAABMYXZjNjEuMTkAAAAAAAAA
                    AAAAAAAkBXwAAAAAAAAVImouTDQAAAAAAAAAAAAAAAAAAAAA//ugRAAHcAAAf4AAAAgAAA/wAAABAGwNJKAMQCASAiTgAKRE
                    IoQQwGEgCDhMQUAABXHCBaGgYgAAEIBbDcdKbJFCy7Awh8IDIBqvMQHz6kxBTUUzLjk5LjWqqqqqqqqqqnAwAABKhJSA16Rc
                    LQAAYnpPgWDNFw9h3CAKGRIkwL+kGcIdQAAvRTh+BjGoONDyeKB1TEFNRdRwAAAERiCFB24l3WAh2AAAAAAEEQXaCwQuN5QZ
                    JQmE6smFAARQoxTiXeXCogAAI3ifTgM8CZMcAYFsE/OsQ6qxDLAAAAAAAFHg+CcWbIRMBMUAAAAABNEQEcoC8AoHkPFdD5PU
                    TM7IDMgwuEKFZxI2ATThTmBjPxPgzAJoxADMW8ChgWxNwWoAAEAvBjA9R0IZwCrgLmwAAAAAFy0SgRdoKBEI29GlNFBZFEhL
                    6uBOWBQHwYwSCHpx+AXkhkQO+jA2kBdaHF5zYQu4wN/wgPTBa0AAFYLdIERamwUI4K3jhbWAAAAAAAQE11Uz+l7goRoQ1VRo
                    FS6FS23gnZhfhZeWY9jYqS4rvSFTgAAJiBgaAhpYgUhyeRAGw9OR2A/c9dINDAAAAAAAEoCuApREOaT2azJCVwAAAAAANAi5
                    SpWHABYXG0EN490U3EtZq+wfvGkQWwG0ISSZUtjN9wqEhGlQDTxBGcYC85cRdi53/Dx+ivkP//sQRO4PcDsDyCgYMAwIwIk4
                    ADgRAMwPIgDgIGAnAyUgDCBM3AAAAAAALkOFmAHAWGhLIGOW3YCXsAAAAAByWvLpQeckEiARCTBOnoLKdp1Pbcgf+qpA7BkA
                    iRVngq39PdAVGaAAYhj/+xBE9ocwTgLMoDh4Cg1gyaQALwEBFAs2gb4gKEaDZ3gHhCQMMA8dMREGRPIXHXeuR/G3sBi14Q/s
                    AAAAAAA2AxDOAosBHJIo2MjtwFPeAAAAADlNdd5iLlAgYVGt0mUwsWY7jpfVK//7EET9hzBaBE+gMBAYFeDZ3gcMEwEUEUvA
                    tEBgVYOoOBeIJOA/2q8SSGSA5YGOSxRvwP+CzcAJhWMABTdAVOMDecuIuxc7/tpPgYGq4D78AAAAAABcjkWEgeTgqdyHLjYn
                    tkKbMAAA//sQRP+HcHUEU/BqSBoYgPoeGekXAVgRRcFBIGhPA2j4F7AdAAAOgOZamEzkAkLmMWKCs8B0ugeWhPBHdoxoeRYR
                    gQOILTfQLo2N64CovgAC6Cj7sgbmIlDKHkLNqnWEfwXue4GV4C//+xBE/odwagRTIS14Dhrg+j4zDxUBkBFPxDXgKFWD6bg8
                    ICTsAAAAAAAlIYywjBl4EFMxjjq/sBT5oAAAAATocJlCYqIGyEPK0HuYZMkkdL6pXwD7tE0KmWE4DnAXSfTq/jhL3wADxP/7
                    EET7hzB1BNMhmEgeG0D6ThsMBwGgE1XH4YIoYoPqOJwwJLLbgmm6AqUYa66ARdgA5PCB/nwN0A/dAAAAAAA0RvZFOB+4J0uR
                    IG/GCXvAAAAAAQ0I0S0OZQiFAwCrigjMA2TBNJ7Y//sgRPWHcI4EVPGPeAgbIPpuJw8FAbQRWce14ihXg+p4nDAklyB3811Y
                    2I6YK7i0o5wgA384U9+AA8KyE9wsh4xggyp1CzapwIGAvc9x+ir4Df0AAAAAACEhpMoJ4K9yJTaEMFX84TGcAAAAAE6HCP4D
                    6zCahDytETO8SIwjRfVK6f/7IET8BzCgBNXx73gaG+D6fmIPIQHQFVnHteIoaQOquLfgBYb+oSWvBkpXPqcDbgMJDefbhU34
                    ACKKNSF3RALscLF0Ai7FTu+DDeNgdfAO/gAAAAAAQAJ/g4yj3RIi1wCCAvp/UFR3AAAAADEVdLVL1MFM5ETGPExGYBsmCJsn
                    XxL/+xBE/ocwoQVVcZB4GhzA+o5jDyNB7BVXx8HgaGODqtDH4AfgDv1SBVqCHg/OAiDjHoNB/T8cJi/AAN0ZDc09HjGCDrH4
                    RXZ2sSHAjc9x+irwDf8AAAAAAGfDI9FVIouLYc4EBILbnf/7IETzhzCmBVXx8MAKHGDqrjMMB0IcGVfIYSJgaYQq+MwwJW4O
                    l6AAAAAEKFhOIYqFAYQB2HkZ6LGpMDVdVrfBe/1KiQ+iwsulXT0aWCBMN3Powl64AAkQMs7BzthRinXHLKKCLHfsIFfPuXrw
                    P/4AAAAAAA9IECoI4RGRIj5EBh//+yBE9AcwowVV8fB4Chwg+s497xNB1BFVzEXgaGqEKvmMMI2fcBK7oAAAAAsVK5+WTOqW
                    uLuK1ERGQBaXRbk7CJcA/vKZF5dFRJFDEuEykEwoT9uExXgANxVQeNYB4xhA7B+EJbE1iPwM1rGJxdAP7wAAAAAALcJLpF0m
                    Rwt8y0VQ//sgRPYHMJwEVnHweIodIPquPw8jQfAVW8xB4ihsBKs5jDBUIT+0ExnAAAAADElLWTJcqxGwaK64QOZIwcRRBKdM
                    tbxB/8u5InIgGUU4LKYqDZdaP2gS9eAA0pWd4Fg5hhY5OH0JDEAHlsYR8PQt1Az/AAAAAABlysNpCaU44KpAFv/7IET3BzCn
                    BVbx8XiKHED63j3vE0IQGVfH4YCgZwQruPwklTP8YT/XBzrQAAAABFEOElyJSbUIEAgFBkLG4DSlEJmzNPEGfzJkWOoMFIvE
                    m20EzLeCH/ahDTwAAnoJAowhCLA6DMTuInsTAYWBnF6h+irgDf4AAAAAAHnQAZkAifv/+yBE+AcwsQZV8fhgmB3g+t5jDyNC
                    KBlXx8XgYGuEq3j8MCTA4a1Awy3qx/9oDnWgAAAACKQkFtlIzzTQUcoKhe0sXFQCrRWq4A3/RYVGyQhNHiYbXF3u+GG+xwl5
                    8AA3h7s8R3boOrHKw+iYxBp8XCD8NsTq4B7+AAAAAABmI4LZ//sgRPaHMLMGVnMPYJgcYRq+PewVAkAZWcxhgKBrBKr4/DCU
                    UgPVwLhrCLvd8IT+kCDvQAAAABH0SE8rFp1pwOIUGFmLQE1KBY5aZp8C7+RtIYbLFE+dINsgZW/Y4/9gKqvAAN0ezP0dG7kC
                    iVFIj2y9NRtAm7XJKuBO7wAAAAAAXP/7IET1hzCrBldyD0iYHUD6zmGPQUIgGVnMYEJgbASreYWZRKg1ssIEj1lgXqB0wy9u
                    AhL4AAAAAMompjDNaEHJL1owjR2RhoXg5TMtQ54B/cX9BqFhOgzbgGpKoM8WN8kFNOgACPAkUgUchnjkMNgQZHwGZuMI+jR1
                    0Q7/AAAAAAD/+yBE9QcwqwZW8fgYKB4BGt5h7DMCIBlbzGEiYGmEq3mGGQxrKw2yVBMvqVrrDSiKX0wMVYAAAAAFvRKTmquc
                    0WEEUKLIQNIE1KCyVpmnjDv5iKYWI7Aon1IFzgYKKy/EB3nQAFKSUC2xwUfVQIYIYYG77NIEDq1rJOQM/QAAAAAA//sgRPSH
                    MLQGVfMPSRgdoQquYwwVQjgZVcy8xiBtBKr4/LCMXSl1ZEaCvPRWIMBhIbz8kITOAAAAABYgySuERXELZRHTYFhsDDQvAqmZ
                    aq5g3+RpD7AhKUW6sx1woJDdPtwqK4ABlSqL0MLeglOSRm0BDBCnS4cXpdGq8g/+AAAAAP/7METyhzC7BlVzGHiYHKEKrmFp
                    QUIwGVnH4SDgawSrePwkJABUCH0A7lEuhxFdgcJC+nZIO26AAAAAGSUxtDbFUCuEoK0Wg/CNpEolzCq4A/9SAQPRKMmt0DES
                    LXY7gGn04VNcAASkZS+Zj1khiV0wjey9bj2B12uW8C//AAAAAAAuwMtQTSKWaPDK3IjE/Y7ICUvAAAAAAsQzS//7IET+BzC6
                    BlXzGDA4HUEKrmMMMUI4GVfMYSDgaAQr+PwkJVCwamTJRLQJB20qwsLw0poafBf/hHQNFQRxK11RRuYUJH5+MGRfgAE+GSbA
                    p68FOVG0IUQlYEyOFjOl1n3wX/4AAAAAAE5hEPRYKXoqpHN1EDD3fshDbgAAAAAWEZz/+yBE/IcwrgZW8xgwmB2hKr4/DBUC
                    KBlZzEngYGcEKvj8sI3HEW2oFDxWCtBoE8I2kSqXMlXgX9xBgqYH0JzQmyGjBn3AZV+AAX0ol8zHxKhCqSsIwrXXC+Qddrll
                    8A/vAAAAAAAtwtsMIZIxkbPkJ7ICGqwAAAAAyiJK8JhoZEhK//sgRPwHMKsGVvMYMJgdYQqOYwwVQhgZW8xhImBqBCr5jKxd
                    JGASOtMTg9l+TNPmH/pOhMciBKMHEgnNE69P0oU9YAAK8GKmCzXg1yxeUoMMkDI2GMfLKuQP/QAAAAAAQomrgkQZGBLlIhbH
                    T2yEJlgAAAABwkeMwDmvwaumaoWJAf/7IET8BzCwBlXzD2EIHYEKvj8MFUIYGVvH4YCgZ4QreYetBYALykKDFSfkP/UsPBVg
                    DwKrArySHWryP6wXF4AASkXYjIPRfCiLCpUg2ycITUZRerXjD/wAAAAAAD8ABMGkUN4GDVw19/wPegIS7AAAAAB+CyQYlRvx
                    oiXShAkNgY3/+yBE+4cwsQZW8fhgmBwg+s4+LxFCNBlXx+Bg4GSEK3j8JF0JiHBtPCH9q+SDIggTvCRk4V78T/MGTuAAF+Ha
                    IkEuSKylU9KOCXozaFLhkV5ZwA3LAAAAAABSlQsJQZmPs/GOOruwELlgAAAAA+hNZgsNtBY6SKhYkBgBRrkwGuSr//sgRPwH
                    MLQGVvHwwAgcwPquPwwVQhwZW8hhImBqBKt4/CyMQPcs/SBLCIC9wZq4h3V/nDJvAAC+kyGSCGTIO4JYngQ5NySo1BTLKtBt
                    uwAAAAAAL6MJYTgVb4lKmnVrIB0sAAAAABIYzdGhm4cgvUjAiOysHC8K0kOgnZpJCaDERP/7IET7hzCxBlZzGEgoHMD6vj8P
                    A0HIEV3HteAoZYQruPwkXfyZbLnC+xQy7wAAlClJFTIZoJN6GsYgVxegi9Xg/AAAIaaXKoLPYMVSu5CGsAAAAABEfAjJ2SBj
                    wjIqwLBKCBpFEQ8aIZYBkCoKIEVxijIdkhtYAABJHouhc9JKZFz/+xBE/QcwlgVX8e14Ghwg+p4/DxVB+BVbx+EgqGID6rj8
                    MI2XAhSnH6jUFF3VxAywAAAAAABkXYE4LjOLFblM2Qp8AAAAAASGOurA66FC6moBx1bygSSngZuQ2w0/VgAuBBQ8LYBeSP/7
                    IETzBzClBVZx8XgaHCEKnj8LFQIUFVnHweIoZAPq+PwwjXVwAANMl4LXqJEovy0ZMtwcSOGatRXwfAAAJCMwBPGFDCMAeGCU
                    kAAAAABOci8UUvLip5g6iPArLpwWowmQKDKghoaVCOIzHDLwAAIrFRqUzh7RgVQQIj6bKpAYAAD/+yBE9IcwrgVVcZDAChug
                    +o4vDAdB6BVXx73gaGiD6vj4YAUAAAAAOE4DvCayCt/HuAApMIOMD4APg8BByVkwRRaAFQBEIVBKi1VKzTBdSAAFOcJkM0O9
                    xBZSAMP0X3CXAAAAAAAAYLBhASGm2uDcf4ABhaoH+Jqa4/E4TM/cQFgC//sgRPYHMJsFVHHweBocYPp+Lw8HQdAVU8fB4Chj
                    g6q4+LyFDB0IKi8bwADMlyFCBJI5DoBTOkxBTUUzLjk5LjWqqqqqqqqqqqqqqqqqqqqqqqqqqgYAAABwaIPJ5xMLQABT46AB
                    EQttlRcgmCSF2sEIkDowtZpw2kxBTUUzLjk5Lv/7IET5BzCaBFRx8HgKGqD6XhsMBwGsEVXGNwAoWwOquMekJTWqqqqqqqqq
                    qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqQAAFyYk1wBgAAAWJq/1DWoO1TEFNRTMuOTkuNVVVVVVVVVVVVVVV
                    VVVVVVVVVVVVVVVVVVX/+xBE/wcwaATVoewJDBpg+l4bDwMBgBFRxLWAaF8D6njMPExVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
                    VVVVVVVVVVVVVVVMQU1FMy45OS41VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVf/7EET7BzCMBVPxMGAYGgD6bhsPBwGUEU/H
                    tYIoXoPp+Mw8VFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
                    VVVVVVVV//sQRPUHMGgEVSEwSB4YANoOBwwHQWgRR8REYGhOg2o4l7BNVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
                    VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVX/+xBE9QcweQRQ8M8YGBLgydQEzwFBRA07xMXgKEsDqPhn
                    sExVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVf/7
                    EET3hzB9BE/wbcAIEIDZ1ABPAQDYC0CAqWA4PANnEBekTFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
                    VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//sQRO+HcEgDy8AQiAgNIMmUACwBAKgNKKBCACAggiSgBOBFVVVVVVVV
                    VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVX/+xBE5o9wNQNJ
                    KA94CAeAmTgALxEAKAMoAAAAIAgAJMAAAARVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
                    VVVVVVVVVVVVVVVVVVVVVVVVVVVVVf/7EGTdj/AAAH+AAAAIAAAP8AAAAQAAAaQAAAAgAAA0gAAABFVVVVVVVVVVVVVVVVVV
                    VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
                    """, options: .ignoreUnknownCharacters))
        return data
    }

    func testOriginalMetadataClockPreservesSampleTiming() {
        // 180 s plus 17 frames, expressed using 100 ns, µs or ms precision.
        let frames = 180 * 44_100 + 17
        for ticks in [1_800_003_855, 1_800_003_850, 1_800_000_000] {
            XCTAssertTrue(Stage.matchesMetadataClock(ticks, frames: frames, rate: 44_100))
        }
        for ticks in [1_800_003_854, 1_800_003_856, 1_800_003_860, 1_800_010_000] {
            XCTAssertFalse(Stage.matchesMetadataClock(ticks, frames: frames, rate: 44_100))
        }
        // 19 additional frames give 430.839… µs, truncated to 430 or rounded to 431.
        let more = 180 * 44_100 + 19
        for ticks in [1_800_004_300, 1_800_004_310] {
            XCTAssertTrue(Stage.matchesMetadataClock(ticks, frames: more, rate: 44_100))
        }
        XCTAssertFalse(Stage.matchesMetadataClock(1_800_004_320, frames: more, rate: 44_100))
    }

    func testOriginalAACPacketClockAccountsForPrimingAndRemainder() throws {
        // 48,000 valid + 2,112 encoder delay + 64 padding = 49 full AAC packets.
        let data = try fixture(kAudioFormatMPEG4AAC, rate: 48_000)
        try encode(data, "aac", "m4a", 48_000, ticks: 10_453_333)
        XCTAssertThrowsError(try encode(data, "aac", "m4a", 48_000, ticks: 20_000_000)) {
            XCTAssertEqual(Stage.conversionError($0, codec: "aac"), .originalProblem(.sourceClock))
        }
        XCTAssertThrowsError(try encode(Data(data.prefix(data.count / 2)), "aac", "m4a", 48_000))
    }

    private func encodeBound(
        _ data: Data, codec: String, container: String, rate: Int, ticks: Int = 13_000_000
    ) throws -> (flac: Data, frames: Int) {
        let input = try Stage.StagedOriginal(
            data, bytes: data.count, digest: Data(SHA256.hash(data: data)))
        return try Stage.encodeOriginal(
            input, codec: codec, container: container, rate: rate, durationTicks: ticks, check: {})
    }

    func testBoundOriginalWholeMP3OverridesOnlyCatalogEstimate() throws {
        let input = try Self.syntheticMP3()
        let digest = Data(SHA256.hash(data: input))
        XCTAssertThrowsError(
            try Stage.StagedOriginal(input, bytes: input.count + 1, digest: digest))
        var changed = input
        changed[changed.count - 1] ^= 1
        XCTAssertThrowsError(try Stage.StagedOriginal(changed, bytes: input.count, digest: digest))
        let exact = try encodeBound(
            input, codec: "mp3", container: "mp3", rate: 44_100, ticks: 10_000_000)
        for ticks in [8_900_000, 12_300_000] {
            let result = try encodeBound(
                input, codec: "mp3", container: "mp3", rate: 44_100, ticks: ticks)
            XCTAssertEqual(result.frames, 44_100)
            XCTAssertEqual(result.flac, exact.flac)
            XCTAssertThrowsError(try encode(input, "mp3", "mp3", 44_100, ticks: ticks))
        }
        // Remove this synthetic fixture's ID3 and Xing frames. The remaining
        // 40 variable-size audio packets have no gapless edit list.
        let raw = Data(input.dropFirst(44 + 208))
        let result = try encodeBound(raw, codec: "mp3", container: "mp3", rate: 44_100)
        XCTAssertEqual(result.frames, 40 * 1_152)
    }

    func testBoundOriginalRejectsBrokenOrUnsupportedMP3Coverage() throws {
        let input = try Self.syntheticMP3()
        var stale = input
        let xing = try XCTUnwrap(stale.range(of: Data("Xing".utf8)))
        stale[xing.lowerBound + 11] ^= 1
        var malformed = input
        malformed[6] = 0x7f
        var unsupported = input
        unsupported[44 + 208 + 1] = 0xfa
        for bad in [
            stale, malformed, unsupported, Data(input.dropLast()), Data(input.dropLast(104)),
            input + Data([1, 2, 3]),
        ] {
            XCTAssertThrowsError(try encodeBound(bad, codec: "mp3", container: "mp3", rate: 44_100))
        }
    }

    func testBoundOriginalAACAndPCMNeedExactPacketBytes() throws {
        let aac = try fixture(kAudioFormatMPEG4AAC, rate: 48_000)
        let pcm = try fixture(kAudioFormatLinearPCM, rate: 48_000)
        for (data, codec, container) in [(aac, "aac", "m4a"), (pcm, "pcm_s16le", "wav")] {
            let result = try encodeBound(data, codec: codec, container: container, rate: 48_000)
            XCTAssertEqual(result.frames, 48_000)
            for bad in [Data(data.dropLast(4)), data + Data([1, 2, 3, 4])] {
                XCTAssertThrowsError(
                    try encodeBound(bad, codec: codec, container: container, rate: 48_000))
            }
        }
    }

    func testLosslessPackageMP3Gapless() throws {
        let data = try Self.syntheticMP3()
        try encode(data, "mp3", "mp3", 44100)
        try encode(data, "mp3", "mp3", 44100, ticks: 10_448_980)
        XCTAssertThrowsError(try encode(data, "mp3", "mp3", 44100, ticks: 20_000_000))
    }

    func testLosslessPackageAAC() throws {
        try encode(fixture(kAudioFormatMPEG4AAC, rate: 48000), "aac", "m4a", 48000)
    }

    func testLosslessPackageALAC() throws {
        try encode(fixture(kAudioFormatAppleLossless, rate: 44100), "alac", "m4a", 44100)
    }

    func testLosslessPackagePCMAndRejections() throws {
        let pcm = try fixture(kAudioFormatLinearPCM, rate: 48000)
        try encode(pcm, "pcm_s16le", "wav", 48000)
        XCTAssertThrowsError(try encode(pcm, "pcm_s16le", "wav", 44100))
        XCTAssertThrowsError(try encode(pcm, "mp3", "mp3", 48000))
        let deep = try fixture(kAudioFormatLinearPCM, rate: 48000, depth: 24)
        XCTAssertThrowsError(try encode(deep, "pcm_s16le", "wav", 48000))
        XCTAssertThrowsError(
            try Stage.encodeOriginal(
                pcm, codec: "pcm_s16le", container: "wav", rate: 48000,
                durationTicks: 10_000_000, check: { throw CancellationError() })
        ) { XCTAssertTrue($0 is CancellationError) }
    }
}

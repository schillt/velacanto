import AVFoundation
import Foundation
import XCTest

@testable import VelacantoFoundation

// Kept self-contained so the shipping HLS path can run in a focused Release harness.
final class FoundationHLSProductionTests: XCTestCase {
    // Deliberately outside DEBUG: the shipping entry point must negotiate HLS,
    // regardless of the old comparison preference retained by an upgraded install.
    func testProductionPlaybackIgnoresLegacyDeliverySelectionAndNegotiatesHLS() async throws {
        let key = "foundationDeliveryComparison"
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        let cases = ["directPreferred", "hlsAAC", "hlsMP3Copy", "unknown"].flatMap { legacy in
            ["mp3", "opus"].flatMap { codec in
                FoundationStreamingQuality.allCases.map { (legacy, codec, $0) }
            }
        }
        for (legacy, codec, quality) in cases {
            UserDefaults.standard.set(legacy, forKey: key)
            let recorder = HLSProductionRecorder()
            let admission = FoundationNetworkAdmission(limit: 2)
            let held = try await admission.acquire()
            let copy = codec == "mp3" && quality == .original
            let outputCodec = copy ? "mp3" : "aac"
            let bitrate = copy ? 50_000_000 : (quality.aacBitrate ?? 320_000)
            // Jellyfin's audio StreamInfo leaves AudioStreamIndex unset in ToUrl.
            let returnedIndex = quality == .original ? "&AudioStreamIndex=0" : ""
            let itemID = self.itemID
            let deviceID = session.deviceID
            let audio = """
                {"Type":"Audio","Codec":"\(codec)","Index":0,"BitRate":256000,
                "SampleRate":44100,"Channels":2}
                """
            let library = FoundationJellyfinLibrary(
                session: session, streamingQuality: { quality },
                load: { request in
                    await recorder.append(request)
                    if request.url?.path.hasSuffix("/Items/\(itemID)") == true {
                        return (
                            Data(
                                """
                                {"Id":"\(itemID)","Type":"Audio","MediaSources":[{"Id":"source-a",
                                "Protocol":"File","MediaStreams":[\(audio)]}]}
                                """.utf8), Self.response(request)
                        )
                    }
                    if request.httpMethod == "GET" {
                        return (
                            Data(
                                """
                                #EXTM3U
                                #EXT-X-STREAM-INF:BANDWIDTH=50000000
                                main.m3u8?MediaSourceId=source-a&PlaySessionId=session-a&DeviceId=\(deviceID)&AudioCodec=copy&SegmentContainer=ts&AudioBitrate=50000000&AudioStreamIndex=0
                                """.utf8), Self.response(request)
                        )
                    }
                    return (
                        Data(
                            """
                            {"PlaySessionId":"session-a","MediaSources":[{"Id":"source-a",
                            "MediaStreams":[\(audio)],"SupportsTranscoding":true,"TranscodingSubProtocol":"hls",
                            "TranscodingUrl":"/audio/\(itemID)/master.m3u8?MediaSourceId=source-a&PlaySessionId=session-a&DeviceId=\(deviceID)&AudioCodec=\(outputCodec)&SegmentContainer=ts&AudioBitrate=\(bitrate)\(returnedIndex)"}]}
                            """.utf8), Self.response(request)
                    )
                }, networkAdmission: admission)
            let item = FoundationItem(
                id: itemID, title: "Synthetic", subtitle: "", kind: .track, duration: nil)
            let preparation = Task { try await library.playbackResource(for: item) }
            // Register before the first observation can throw or be cancelled.
            // These resources represent injected negotiation, not real server jobs;
            // do not route synthetic release through the production cleanup transport.
            addTeardownBlock { @MainActor in
                preparation.cancel()
                await admission.release(held)
                let returned = XCTestExpectation(description: "HLS preparation cleanup returned")
                let observer = Task {
                    _ = await preparation.result
                    returned.fulfill()
                }
                guard await XCTWaiter.fulfillment(of: [returned], timeout: 5) == .completed else {
                    observer.cancel()
                    XCTFail("HLS preparation cleanup did not return within 5 seconds")
                    return
                }
            }
            let requiredRequests = copy ? 3 : 2
            let requestDeadline = ContinuousClock.now.advanced(by: .seconds(1))
            while await recorder.requests.count < requiredRequests,
                ContinuousClock.now < requestDeadline
            {
                try await Task.sleep(for: .milliseconds(10))
            }
            let progressed = await recorder.requests.count >= requiredRequests
            await admission.release(held)
            let finished = XCTestExpectation(description: "HLS preparation returned")
            let observer = Task {
                let result = await preparation.result
                finished.fulfill()
                return result
            }
            guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
                preparation.cancel()
                observer.cancel()
                XCTFail("HLS preparation did not return within 5 seconds")
                return
            }
            let resource = try await observer.value.get()
            XCTAssertTrue(progressed, "Audio preparation must not await optional admission")
            XCTAssertEqual(resource.source.delivery, copy ? .hlsCopy : .hlsAAC)
            if quality != .original {
                let indices = URLComponents(url: resource.url, resolvingAgainstBaseURL: false)?
                    .queryItems?.filter { $0.name.lowercased() == "audiostreamindex" }
                XCTAssertEqual(indices?.count, 1)
                XCTAssertEqual(indices?.first?.value, "0")
            }
            XCTAssertTrue(resource.url.path.hasSuffix(copy ? "/main.m3u8" : "/master.m3u8"))
            let requests = await recorder.requests
            XCTAssertEqual(
                requests.map(\.httpMethod), copy ? ["GET", "POST", "GET"] : ["GET", "POST"])
            XCTAssertEqual(
                requests.map(\.networkServiceType),
                Array(repeating: .responsiveData, count: requiredRequests))
            let body = try XCTUnwrap(requests.first(where: { $0.httpMethod == "POST" })?.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(json["AllowAudioStreamCopy"] as? Bool, copy)
            XCTAssertEqual(json["MaxStreamingBitrate"] as? Int, bitrate)
            let profile = try XCTUnwrap(json["DeviceProfile"] as? [String: Any])
            XCTAssertEqual(profile["MaxStreamingBitrate"] as? Int, bitrate)
            XCTAssertEqual(profile["MusicStreamingTranscodingBitrate"] as? Int, bitrate)
            let transcodes = try XCTUnwrap(profile["TranscodingProfiles"] as? [[String: Any]])
            XCTAssertEqual(transcodes.first?["AudioCodec"] as? String, outputCodec)
            XCTAssertEqual(transcodes.first?["Protocol"] as? String, "hls")
            XCTAssertEqual(json["MediaSourceId"] as? String, "source-a")
            XCTAssertEqual(json["AudioStreamIndex"] as? Int, 0)
            XCTAssertEqual(json["EnableDirectPlay"] as? Bool, false)
            XCTAssertEqual(json["EnableDirectStream"] as? Bool, false)
            XCTAssertEqual(json["EnableTranscoding"] as? Bool, true)
            XCTAssertFalse(requests.contains { $0.url?.path.hasSuffix("/universal") == true })
            // No native player or real server job exists in this fixture. Other tests
            // exercise lease release with the DEBUG cleanup transport injection.
        }
    }

    func testCatalogGETKeepsDefaultNetworkServiceEvenWithPlaybackIntent() async throws {
        let recorder = HLSProductionRecorder()
        let library = FoundationJellyfinLibrary(
            session: session,
            load: { request in
                await recorder.append(request)
                return (
                    Data(#"{"Items":[],"TotalRecordCount":0,"StartIndex":0}"#.utf8),
                    Self.response(request)
                )
            })
        let playlistID = itemID
        _ = try await FoundationRequestIntent.$isPlayback.withValue(true) {
            try await library.playlistTracks(playlistID: playlistID, startIndex: 0)
        }
        let requests = await recorder.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
        XCTAssertEqual(requests.map(\.networkServiceType), [.default])
    }

    #if DEBUG && !FOUNDATION_ISOLATED_TEST_HOST
        func testNegotiationHintDoesNotCarryIntoExactSessionCleanup() async throws {
            let recorder = HLSProductionRecorder()
            let itemID = self.itemID
            let deviceID = session.deviceID
            let library = FoundationJellyfinLibrary(
                session: session,
                load: { request in
                    await recorder.append(request)
                    let result = """
                        {"PlaySessionId":"session-a","MediaSources":[{"Id":"source-a",
                        "SupportsTranscoding":true,"TranscodingSubProtocol":"hls",
                        "TranscodingUrl":"/audio/\(itemID)/master.m3u8?MediaSourceId=source-a&PlaySessionId=session-a&DeviceId=\(deviceID)&AudioBitrate=192000"}]}
                        """
                    return (Data(result.utf8), Self.response(request))
                })
            let cleanup: FoundationJellyfinLibrary.Load = { request in
                await recorder.append(request)
                return (Data(), Self.response(request))
            }
            let item = FoundationItem(
                id: itemID, title: "Synthetic", subtitle: "", kind: .track, duration: nil)
            let resource = try await FoundationJellyfinLibrary.$hlsCleanupLoad.withValue(cleanup) {
                try await FoundationJellyfinLibrary.$hlsOriginalPreferred.withValue(false) {
                    try await library.playbackResource(for: item)
                }
            }
            await resource.release()
            await resource.release()
            for _ in 0..<100 {
                if await recorder.requests.count >= 2 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let requests = await recorder.requests
            XCTAssertEqual(requests.map(\.httpMethod), ["POST", "DELETE"])
            XCTAssertEqual(requests.map(\.networkServiceType), [.responsiveData, .default])
            XCTAssertEqual(requests.last?.url?.path, "/proxy/jellyfin/Videos/ActiveEncodings")
        }
    #endif

    func testQualityIsSampledOnceAndChangesOnlyTheNextResourceIncludingScopedCopies() async throws {
        let state = HLSQualitySnapshot()
        let recorder = HLSProductionRecorder()
        let itemID = itemID
        let deviceID = session.deviceID
        let audio = """
            {"Type":"Audio","Codec":"mp3","Index":0,"BitRate":256000,"SampleRate":44100,"Channels":2}
            """
        let library = FoundationJellyfinLibrary(
            session: session, streamingQuality: { await state.snapshot() },
            load: { request in
                await recorder.append(request)
                if request.httpMethod == "GET" {
                    // A settings change after preparation starts cannot alter its snapshot.
                    await state.change(to: .aac192)
                    return (
                        Data(
                            """
                            {"Id":"\(itemID)","Type":"Audio","MediaSources":[{"Id":"source-a",
                            "Protocol":"File","MediaStreams":[\(audio)]}]}
                            """.utf8), Self.response(request)
                    )
                }
                let body = try XCTUnwrap(request.httpBody)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                let cap = try XCTUnwrap(json["MaxStreamingBitrate"] as? Int)
                return (
                    Data(
                        """
                        {"PlaySessionId":"session-a","MediaSources":[{"Id":"source-a",
                        "MediaStreams":[\(audio)],"SupportsTranscoding":true,"TranscodingSubProtocol":"hls",
                        "TranscodingUrl":"/audio/\(itemID)/master.m3u8?MediaSourceId=source-a&PlaySessionId=session-a&DeviceId=\(deviceID)&AudioCodec=aac&SegmentContainer=ts&AudioBitrate=\(cap)&AudioStreamIndex=0"}]}
                        """.utf8), Self.response(request)
                )
            })
        let item = FoundationItem(
            id: itemID, title: "Synthetic", subtitle: "", kind: .track, duration: nil)
        let first = try await library.playbackResource(for: item)
        let requestsBeforeNext = await recorder.requests.count
        XCTAssertEqual(requestsBeforeNext, 2)
        let second = try await library.scoped(to: "library-a").playbackResource(for: item)
        let samples = await state.samples
        XCTAssertEqual(samples, 2)
        XCTAssertTrue(first.url.absoluteString.contains("AudioBitrate=128000"))
        XCTAssertTrue(second.url.absoluteString.contains("AudioBitrate=192000"))
    }

    func testFixedAACNormalizesOnlyMissingIndexFromKnownAudioSelection() throws {
        let raw =
            "/audio/\(itemID)/master.m3u8?AudioCodec=aac&SegmentContainer=ts&AudioBitrate=128000"
        let normalized = try FoundationJellyfinLibrary.validateFixedAACURL(
            raw, cap: 128_000, audioIndex: 3)
        let query = try XCTUnwrap(URLComponents(string: normalized)?.queryItems)
        XCTAssertEqual(query.filter { $0.name.lowercased() == "audiostreamindex" }.count, 1)
        XCTAssertEqual(query.first { $0.name == "AudioStreamIndex" }?.value, "3")
        XCTAssertThrowsError(
            try FoundationJellyfinLibrary.validateFixedAACURL(raw, cap: 128_000, audioIndex: nil))
        XCTAssertThrowsError(
            try FoundationJellyfinLibrary.validateFixedAACURL(raw, cap: 128_000, audioIndex: -1))
        XCTAssertThrowsError(
            try FoundationJellyfinLibrary.validateFixedAACURL(
                raw + "&AudioStreamIndex=0", cap: 128_000, audioIndex: 3))
    }

    func testAutoPathChangeAffectsOnlyTheNextResourceIncludingScopedCopies() async throws {
        for codec in ["mp3", "opus"] {
            let state = HLSAutoPathSnapshot()
            let recorder = HLSProductionRecorder()
            let itemID = itemID
            let deviceID = session.deviceID
            let audio = """
                {"Type":"Audio","Codec":"\(codec)","Index":0,"BitRate":256000,"SampleRate":44100,"Channels":2}
                """
            let library = FoundationJellyfinLibrary(
                session: session, streamingQuality: { await state.snapshot() },
                load: { request in
                    await recorder.append(request)
                    if request.url?.path.hasSuffix("/Items/\(itemID)") == true {
                        // A path change after preparation starts cannot alter its snapshot.
                        await state.constrainPath()
                        return (
                            Data(
                                """
                                {"Id":"\(itemID)","Type":"Audio","MediaSources":[{"Id":"source-a",
                                "Protocol":"File","MediaStreams":[\(audio)]}]}
                                """.utf8), Self.response(request)
                        )
                    }
                    if request.httpMethod == "GET" {
                        return (
                            Data(
                                """
                                #EXTM3U
                                #EXT-X-STREAM-INF:BANDWIDTH=50000000
                                main.m3u8?MediaSourceId=source-a&PlaySessionId=session-a&DeviceId=\(deviceID)&AudioCodec=copy&SegmentContainer=ts&AudioBitrate=50000000&AudioStreamIndex=0
                                """.utf8), Self.response(request)
                        )
                    }
                    let body = try XCTUnwrap(request.httpBody)
                    let json = try XCTUnwrap(
                        JSONSerialization.jsonObject(with: body) as? [String: Any])
                    let cap = try XCTUnwrap(json["MaxStreamingBitrate"] as? Int)
                    let copy = json["AllowAudioStreamCopy"] as? Bool == true
                    let outputCodec = copy ? codec : "aac"
                    return (
                        Data(
                            """
                            {"PlaySessionId":"session-a","MediaSources":[{"Id":"source-a",
                            "MediaStreams":[\(audio)],"SupportsTranscoding":true,"TranscodingSubProtocol":"hls",
                            "TranscodingUrl":"/audio/\(itemID)/master.m3u8?MediaSourceId=source-a&PlaySessionId=session-a&DeviceId=\(deviceID)&AudioCodec=\(outputCodec)&SegmentContainer=ts&AudioBitrate=\(cap)&AudioStreamIndex=0"}]}
                            """.utf8), Self.response(request)
                    )
                })
            let item = FoundationItem(
                id: itemID, title: "Synthetic", subtitle: "", kind: .track, duration: nil)
            let first = try await library.playbackResource(for: item)
            let requestsBeforeNext = await recorder.requests.count
            let copy = codec == "mp3"
            XCTAssertEqual(requestsBeforeNext, copy ? 3 : 2)
            XCTAssertEqual(first.source.delivery, copy ? .hlsCopy : .hlsAAC)
            XCTAssertTrue(
                first.url.absoluteString.contains(copy ? "AudioCodec=copy" : "AudioCodec=aac"))
            XCTAssertTrue(
                first.url.absoluteString.contains(
                    copy ? "AudioBitrate=50000000" : "AudioBitrate=320000"))
            let second = try await library.scoped(to: "library-a").playbackResource(for: item)
            let samples = await state.samples
            XCTAssertEqual(samples, 2)
            XCTAssertEqual(second.source.delivery, .hlsAAC)
            XCTAssertTrue(second.url.absoluteString.contains("AudioBitrate=128000"))
        }
    }

    #if os(macOS)
        @MainActor
        func testMacPersistedProfilesPrepareOriginalCompatibleAudio() async throws {
            let name = "FoundationMacStreamingProfiles.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let preferences = FoundationPlaybackPreferences(defaults: defaults)
            let itemID = itemID
            let deviceID = session.deviceID
            let provider = preferences.macStreamingQualityProvider()
            for quality in [FoundationStreamingQuality.auto, .aac128] {
                preferences.setStreamingWiFiQuality(quality)
                preferences.setStreamingCellularQuality(quality)
                let current = await provider()
                XCTAssertEqual(current, .original)
                let library = FoundationJellyfinLibrary(
                    session: session,
                    streamingQuality: provider,
                    load: { request in
                        if request.url?.path.hasSuffix("/Items/\(itemID)") == true {
                            return (
                                Data(
                                    """
                                    {"Id":"\(itemID)","Type":"Audio","MediaSources":[{"Id":"source-a",
                                    "Protocol":"File","MediaStreams":[{"Type":"Audio","Codec":"mp3",
                                    "Index":0,"BitRate":256000,"SampleRate":44100,"Channels":2}]}]}
                                    """.utf8), Self.response(request)
                            )
                        }
                        if request.httpMethod == "GET" {
                            return (
                                Data(
                                    """
                                    #EXTM3U
                                    #EXT-X-STREAM-INF:BANDWIDTH=50000000
                                    main.m3u8?MediaSourceId=source-a&PlaySessionId=session-a&DeviceId=\(deviceID)&AudioCodec=copy&SegmentContainer=ts&AudioBitrate=50000000&AudioStreamIndex=0
                                    """.utf8), Self.response(request)
                            )
                        }
                        let body = try XCTUnwrap(request.httpBody)
                        let json = try XCTUnwrap(
                            JSONSerialization.jsonObject(with: body) as? [String: Any])
                        XCTAssertEqual(json["AllowAudioStreamCopy"] as? Bool, true)
                        XCTAssertEqual(json["MaxStreamingBitrate"] as? Int, 50_000_000)
                        return (
                            Data(
                                """
                                {"PlaySessionId":"session-a","MediaSources":[{"Id":"source-a",
                                "MediaStreams":[{"Type":"Audio","Codec":"mp3","Index":0,"BitRate":256000,
                                "SampleRate":44100,"Channels":2}],
                                "SupportsTranscoding":true,"TranscodingSubProtocol":"hls",
                                "TranscodingUrl":"/audio/\(itemID)/master.m3u8?MediaSourceId=source-a&PlaySessionId=session-a&DeviceId=\(deviceID)&AudioCodec=mp3&SegmentContainer=ts&AudioBitrate=50000000&AudioStreamIndex=0"}]}
                                """.utf8), Self.response(request)
                        )
                    })
                let item = FoundationItem(
                    id: itemID, title: "Synthetic", subtitle: "", kind: .track, duration: nil)
                let resource = try await library.playbackResource(for: item)
                XCTAssertEqual(resource.source.delivery, .hlsCopy)
            }
        }
    #endif

    func testFixedPolicyRejectsMissingUnsupportedAndUnsafeServerDecisionsWithoutFallback()
        async throws
    {
        for quality in FoundationStreamingQuality.allCases where quality != .original {
            let cap = try XCTUnwrap(quality.aacBitrate)
            let valid = "AudioCodec=aac&SegmentContainer=ts&AudioBitrate=\(cap)&AudioStreamIndex=0"
            let invalidQueries = [
                valid.replacingOccurrences(of: "AudioCodec=aac", with: "AudioCodec=copy"),
                valid.replacingOccurrences(of: "AudioCodec=aac", with: "AudioCodec=opus"),
                valid.replacingOccurrences(
                    of: "AudioBitrate=\(cap)", with: "AudioBitrate=\(cap + 1)"),
                valid.replacingOccurrences(of: "AudioBitrate=\(cap)", with: "AudioBitrate=0"),
                valid.replacingOccurrences(of: "AudioBitrate=\(cap)&", with: ""),
                valid + "&audiobitrate=128000",
                valid.replacingOccurrences(of: "AudioStreamIndex=0", with: "AudioStreamIndex=1"),
                valid.replacingOccurrences(of: "AudioStreamIndex=0", with: "AudioStreamIndex=-1"),
                valid.replacingOccurrences(of: "AudioStreamIndex=0", with: "AudioStreamIndex="),
                valid + "&audiostreamindex=0",
                valid.replacingOccurrences(of: "SegmentContainer=ts", with: "SegmentContainer=mp4"),
            ]
            for query in invalidQueries {
                XCTAssertThrowsError(
                    try FoundationJellyfinLibrary.validateFixedAACURL(
                        "/audio/\(itemID)/master.m3u8?\(query)", cap: cap, audioIndex: 0))
            }
            for flag in ["AllowAudioStreamCopy", "EnableAutoStreamCopy", "Static"] {
                for suffix in ["", "&\(flag)=false", "&\(flag)=FALSE"] {
                    XCTAssertNoThrow(
                        try FoundationJellyfinLibrary.validateFixedAACURL(
                            "/audio/\(itemID)/master.m3u8?\(valid)\(suffix)", cap: cap,
                            audioIndex: 0))
                }
                for suffix in [
                    "&\(flag)=true", "&\(flag)=1", "&\(flag)=", "&\(flag)",
                    "&\(flag)=false&\(flag.lowercased())=false",
                    "&\(flag)=false&\(flag.lowercased())=true",
                ] {
                    XCTAssertThrowsError(
                        try FoundationJellyfinLibrary.validateFixedAACURL(
                            "/audio/\(itemID)/master.m3u8?\(valid)\(suffix)", cap: cap,
                            audioIndex: 0))
                }
            }
            let responses = [
                "{}",
                "{\"ErrorCode\":\"NotAllowed\"}",
                "{\"PlaySessionId\":\"session-a\",\"MediaSources\":[]}",
            ]
            for response in responses {
                let recorder = HLSProductionRecorder()
                let itemID = itemID
                let library = FoundationJellyfinLibrary(
                    session: session, streamingQuality: { quality },
                    load: { request in
                        await recorder.append(request)
                        let body =
                            request.httpMethod == "GET"
                            ? """
                            {"Id":"\(itemID)","Type":"Audio","MediaSources":[{"Id":"source-a",
                            "Protocol":"File","MediaStreams":[{"Type":"Audio","Codec":"mp3",
                            "Index":0,"BitRate":256000,"SampleRate":44100,"Channels":2}]}]}
                            """ : response
                        return (Data(body.utf8), Self.response(request))
                    })
                do {
                    _ = try await library.playbackResource(
                        for: FoundationItem(
                            id: itemID, title: "Synthetic", subtitle: "", kind: .track,
                            duration: nil))
                    XCTFail("Denied HLS must fail explicitly")
                } catch {}
                let requests = await recorder.requests
                XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST"])
                XCTAssertFalse(requests.contains { $0.url?.path.hasSuffix("/universal") == true })
            }
        }
    }

    func testOriginalMP3WithoutStreamMetadataUsesStaticSourceOutsideBrowseAdmission() async throws {
        for suffix in ["", ",\"MediaStreams\":[]"] {
            let recorder = HLSProductionRecorder()
            let admission = FoundationNetworkAdmission(limit: 2)
            let ordinary = try await admission.acquire()
            let protected = try await FoundationRequestIntent.$isPlayback.withValue(true) {
                try await admission.acquire()
            }
            let data = incompleteMP3Metadata(sourceSuffix: suffix)
            let library = FoundationJellyfinLibrary(
                session: session, streamingQuality: { .original },
                load: { request in
                    await recorder.append(request)
                    return (data, Self.response(request))
                }, networkAdmission: admission)
            let item = FoundationItem(
                id: itemID, title: "Synthetic", subtitle: "", kind: .track, duration: nil)
            let finished = XCTestExpectation(description: "Incomplete MP3 preparation returned")
            let preparation = Task {
                defer { finished.fulfill() }
                return try await library.scoped(to: "library-a").playbackResource(for: item)
            }
            addTeardownBlock { @MainActor in
                preparation.cancel()
                await admission.retire()
            }
            guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
                preparation.cancel()
                await admission.retire()
                XCTFail("Original preparation must not wait behind optional reads")
                return
            }
            let resource = try await preparation.value
            await admission.release(ordinary)
            await admission.release(protected)
            XCTAssertEqual(resource.source.delivery, .directOriginal)
            XCTAssertEqual(resource.source.mediaSourceID, "source-a")
            XCTAssertNil(resource.source.serverSessionID)
            XCTAssertEqual(resource.url.path, "/proxy/jellyfin/Audio/\(itemID)/stream")
            let query = try XCTUnwrap(
                URLComponents(url: resource.url, resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertEqual(Set(query.map(\.name)), Set(["static", "mediaSourceId", "ApiKey"]))
            XCTAssertEqual(query.count, 3)
            XCTAssertEqual(query.first { $0.name == "static" }?.value, "true")
            XCTAssertEqual(query.first { $0.name == "mediaSourceId" }?.value, "source-a")
            XCTAssertEqual(query.first { $0.name == "ApiKey" }?.value, session.accessToken)
            await resource.release()
            let requests = await recorder.requests
            XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
            XCTAssertTrue(requests[0].url?.path.hasSuffix("/Items/\(itemID)") == true)
        }
    }

    func testIncompleteMP3DoesNotOverrideFixedQualityOrUnsafeMetadata() async throws {
        for quality in FoundationStreamingQuality.allCases where quality != .original {
            try await assertIncompleteMP3Rejected(
                data: incompleteMP3Metadata(), quality: quality)
        }
        for suffix in [
            ",\"IsRemote\":true", ",\"IsInfiniteStream\":true",
            ",\"RequiresOpening\":true", ",\"RequiresClosing\":true",
            ",\"RequiredHttpHeaders\":{\"X-Synthetic\":\"value\"}",
            ",\"Type\":\"Placeholder\"", ",\"Type\":\"Grouping\"",
            ",\"MediaStreams\":[{\"Type\":\"Video\",\"Index\":0}]",
        ] {
            try await assertIncompleteMP3Rejected(
                data: incompleteMP3Metadata(sourceSuffix: suffix))
        }
        for source in [
            #"{"Id":"source-a","Protocol":"Http","Container":"mp3"}"#,
            #"{"Id":"source-a","Protocol":"File","Container":"flac"}"#,
            #"{"Id":"source-a","Protocol":"File"}"#,
            #"{"Id":"","Protocol":"File","Container":"mp3"}"#,
            #"{"Id":"source\u0000a","Protocol":"File","Container":"mp3"}"#,
            "{\"Id\":\"\(String(repeating: "a", count: 257))\",\"Protocol\":\"File\",\"Container\":\"mp3\"}",
        ] {
            try await assertIncompleteMP3Rejected(data: incompleteMP3Metadata(source: source))
        }
        try await assertIncompleteMP3Rejected(
            data: incompleteMP3Metadata(
                source:
                    #"{"Id":"source-a","Protocol":"File","Container":"mp3"},{"Id":"source-b","Protocol":"File","Container":"mp3"}"#
            ))
        // A nonempty top-level stream list must not be silently discarded when a
        // source explicitly supplies a different empty list.
        try await assertIncompleteMP3Rejected(
            data: incompleteMP3Metadata(
                sourceSuffix: ",\"MediaStreams\":[]",
                topLevel: #", "MediaStreams":[{"Type":"Audio","Index":0,"Codec":"mp3"}]"#))
    }

    func testStaticOriginalURLKeepsOpaqueSourceInOneQueryAndRejectsAnotherAccount() async throws {
        let recorder = HLSProductionRecorder()
        let sourceID = "source-a&ApiKey=untrusted"
        let data = incompleteMP3Metadata(
            source: "{\"Id\":\"\(sourceID)\",\"Protocol\":\"File\",\"Container\":\"MP3\"}")
        let library = FoundationJellyfinLibrary(
            session: session, streamingQuality: { .original },
            load: { request in
                await recorder.append(request)
                return (data, Self.response(request))
            })
        let item = FoundationItem(
            id: itemID, title: "Synthetic", subtitle: "", kind: .track, duration: nil)
        let resource = try await library.playbackResource(for: item)
        let query = try XCTUnwrap(
            URLComponents(url: resource.url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.count, 3)
        XCTAssertEqual(query.filter { $0.name == "ApiKey" }.map(\.value), [session.accessToken])
        XCTAssertEqual(query.first { $0.name == "mediaSourceId" }?.value, sourceID)
        XCTAssertEqual(resource.url.scheme, session.serverURL.scheme)
        XCTAssertEqual(resource.url.host, session.serverURL.host)
        var foreign = item
        foreign.catalogSource = try .jellyfin(scope: String(repeating: "a", count: 64))
        do {
            _ = try await library.playbackResource(for: foreign)
            XCTFail("Another account cannot publish a static source")
        } catch { XCTAssertEqual(error as? FoundationLibraryError, .unavailable) }
        let count = await recorder.requests.count
        XCTAssertEqual(count, 1, "Account rejection must precede transport")
    }

    func testCancelledIncompleteMP3MetadataCannotPublishStaticSource() async throws {
        let gate = IncompleteMP3MetadataGate()
        let recorder = HLSProductionRecorder()
        let data = incompleteMP3Metadata()
        let library = FoundationJellyfinLibrary(
            session: session, streamingQuality: { .original },
            load: { request in
                await recorder.append(request)
                await gate.hold()
                return (data, Self.response(request))
            })
        let item = FoundationItem(
            id: itemID, title: "Synthetic", subtitle: "", kind: .track, duration: nil)
        let finished = XCTestExpectation(description: "Cancelled metadata returned")
        let preparation = Task {
            defer { finished.fulfill() }
            return try await library.playbackResource(for: item)
        }
        addTeardownBlock { @MainActor in
            preparation.cancel()
            await gate.release()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await gate.entered), ContinuousClock.now < deadline { await Task.yield() }
        guard await gate.entered else {
            preparation.cancel()
            await gate.release()
            XCTFail("Metadata transport did not enter")
            return
        }
        preparation.cancel()
        await gate.release()
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            XCTFail("Cancelled metadata preparation did not retire")
            return
        }
        do {
            _ = try await preparation.value
            XCTFail("Cancelled preparation must not publish a URL")
        } catch { XCTAssertEqual(FoundationLibraryError.category(error), .cancelled) }
        let requests = await recorder.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }

    func testStaticOriginalReportingUsesDirectPlayAndExistingOccurrenceIdentity() async throws {
        let recorder = HLSProductionRecorder()
        let library = FoundationJellyfinLibrary(session: session) { request in
            await recorder.append(request)
            return (Data(), Self.response(request))
        }
        let occurrence = UUID()
        let source = FoundationPlaybackSource(delivery: .directOriginal, mediaSourceID: "source-a")
        for kind in [FoundationPlaybackReport.Kind.start, .progress, .stop] {
            try await library.reportPlayback(
                .init(
                    kind: kind, occurrenceID: occurrence, itemID: itemID, position: 12.5,
                    paused: kind == .stop, source: source))
        }
        let requests = await recorder.requests
        XCTAssertEqual(requests.count, 3)
        for (index, request) in requests.enumerated() {
            let body = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(json["MediaSourceId"] as? String, "source-a")
            XCTAssertEqual(json["PlaySessionId"] as? String, occurrence.uuidString)
            XCTAssertEqual(json["PositionTicks"] as? Int, 125_000_000)
            if index < 2 { XCTAssertEqual(json["PlayMethod"] as? String, "DirectPlay") }
            XCTAssertFalse(String(decoding: body, as: UTF8.self).contains(session.accessToken))
        }
    }

    private func assertIncompleteMP3Rejected(
        data: Data, quality: FoundationStreamingQuality = .original
    ) async throws {
        let recorder = HLSProductionRecorder()
        let library = FoundationJellyfinLibrary(
            session: session, streamingQuality: { quality },
            load: { request in
                await recorder.append(request)
                return (data, Self.response(request))
            })
        do {
            _ = try await library.playbackResource(
                for: FoundationItem(
                    id: itemID, title: "Synthetic", subtitle: "", kind: .track, duration: nil))
            XCTFail("Unsafe or fixed-quality preparation must not use static Original")
        } catch {
            XCTAssertTrue(
                [.unavailable, .invalidResponse].contains(FoundationLibraryError.category(error)))
        }
        let requests = await recorder.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }

    private func incompleteMP3Metadata(
        source: String? = nil, sourceSuffix: String = "", topLevel: String = ""
    ) -> Data {
        let source =
            source
            ?? "{\"Id\":\"source-a\",\"Protocol\":\"File\",\"Container\":\"mp3\"\(sourceSuffix)}"
        return Data(
            "{\"Id\":\"\(itemID)\",\"Type\":\"Audio\",\"MediaSources\":[\(source)]\(topLevel)}".utf8
        )
    }

    private let itemID = "00000000000000000000000000000001"
    private var session: FoundationSession {
        FoundationSession(
            serverURL: URL(string: "https://example.invalid/proxy/jellyfin/")!,
            accessToken: "synthetic-token", userID: "00000000000000000000000000000002",
            deviceID: "00000000-0000-0000-0000-000000000003")
    }
    private static func response(_ request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    }
}

private actor HLSProductionRecorder {
    private(set) var requests: [URLRequest] = []
    func append(_ request: URLRequest) { requests.append(request) }
}

private actor IncompleteMP3MetadataGate {
    private(set) var entered = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func hold() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor HLSQualitySnapshot {
    private var quality = FoundationStreamingQuality.aac128
    private(set) var samples = 0
    func snapshot() -> FoundationStreamingQuality {
        samples += 1
        return quality
    }
    func change(to quality: FoundationStreamingQuality) { self.quality = quality }
}

private actor HLSAutoPathSnapshot {
    private var path = FoundationStreamingPath(isAvailable: true, usesWiFiOrWired: true)
    private(set) var samples = 0
    func snapshot() -> FoundationStreamingQuality {
        samples += 1
        return FoundationStreamingQuality.auto.resolved(for: path)
    }
    func constrainPath() { path.isConstrained = true }
}

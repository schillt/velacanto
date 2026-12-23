#if DEBUG
    import Foundation
    import XCTest

    @testable import VelacantoFoundation

    /// Pure synthetic transport/private journal coverage; no normal-host media negotiation.
    final class FoundationLoadTimingTests: XCTestCase {
        func testExplicitGenreReadPurposeIsCarriedByExistingTimingWithoutRequestValues()
            async throws
        {
            let (journal, directory) = try Self.privateTimingJournal()
            defer { try? FileManager.default.removeItem(at: directory) }
            let library = Self.purposeLibrary { request in try Self.purposeResponse(request) }
            for purpose in [
                FoundationLoadTiming.Purpose.primaryGenreCensus, .primaryGenreSongs,
                .primaryGenreCollections,
            ] {
                let timing = FoundationLoadTiming(.catalog, journal: journal)
                try await FoundationLoadTiming.$current.withValue(timing) {
                    switch purpose {
                    case .primaryGenreCensus:
                        _ = try await library.primaryGenreMetadataPage(startIndex: 0)
                    case .primaryGenreSongs:
                        _ = try await library.primaryGenreSongs(ids: [Self.purposeItemID])
                    case .primaryGenreCollections:
                        _ = try await library.primaryGenreCollections(
                            ids: [Self.purposeItemID], kind: .album)
                    default: XCTFail("Only the three concrete genre owners belong in this test")
                    }
                }
            }
            let lines = Self.timingFields(journal)
            XCTAssertEqual(
                lines.count, 12, "Each read keeps exactly its four existing timing writes")
            for (index, purpose) in [
                FoundationLoadTiming.Purpose.primaryGenreCensus, .primaryGenreSongs,
                .primaryGenreCollections,
            ].enumerated() {
                let group = Array(lines.dropFirst(index * 4).prefix(4))
                XCTAssertEqual(Set(group.compactMap { $0["purpose"] }), [purpose.rawValue])
                XCTAssertEqual(
                    group.compactMap { $0["stage"] },
                    ["requestStarted", "responseReceived", "decodeStarted", "decodeFinished"])
                XCTAssertEqual(Set(group.compactMap { $0["operation"] }).count, 1)
            }
            XCTAssertNil(FoundationLoadTiming.requestPurpose)
            Self.assertTimingPrivacy(journal)
        }

        func testConcurrentExplicitGenreReadPurposesCannotLeakAcrossTasks() async throws {
            let (firstJournal, firstDirectory) = try Self.privateTimingJournal()
            let (secondJournal, secondDirectory) = try Self.privateTimingJournal()
            defer {
                try? FileManager.default.removeItem(at: firstDirectory)
                try? FileManager.default.removeItem(at: secondDirectory)
            }
            let probe = TimingPurposeProbe()
            let library = Self.purposeLibrary { request in
                let before = FoundationLoadTiming.requestPurpose
                try await probe.enter(before)
                XCTAssertEqual(FoundationLoadTiming.requestPurpose, before)
                return try Self.purposeResponse(request)
            }
            let firstTiming = FoundationLoadTiming(.catalog, journal: firstJournal)
            let secondTiming = FoundationLoadTiming(.catalog, journal: secondJournal)
            async let first = FoundationLoadTiming.$current.withValue(firstTiming) {
                try await library.primaryGenreSongs(ids: [Self.purposeItemID])
            }
            async let second = FoundationLoadTiming.$current.withValue(secondTiming) {
                try await library.primaryGenreCollections(ids: [Self.purposeItemID], kind: .album)
            }
            _ = try await (first, second)
            let observed = await probe.purposes
            XCTAssertEqual(
                observed.compactMap { $0?.rawValue }.sorted(),
                ["primaryGenreCollections", "primaryGenreSongs"])
            XCTAssertNil(FoundationLoadTiming.requestPurpose)
            _ = try await FoundationLoadTiming.$current.withValue(firstTiming) {
                try await library.songs(startIndex: 0)
            }
            let afterOrdinaryRead = await probe.purposes
            XCTAssertEqual(afterOrdinaryRead.count, 3)
            XCTAssertNil(afterOrdinaryRead.last!)
            let firstFields = Self.timingFields(firstJournal)
            XCTAssertEqual(firstFields.count, 8)
            XCTAssertEqual(
                firstFields.prefix(4).compactMap { $0["purpose"] },
                Array(repeating: "primaryGenreSongs", count: 4))
            XCTAssertEqual(
                firstFields.suffix(4).compactMap { $0["purpose"] },
                Array(repeating: "songs", count: 4))
            XCTAssertEqual(Set(firstFields.compactMap { $0["operation"] }).count, 1)
            let secondFields = Self.timingFields(secondJournal)
            XCTAssertEqual(secondFields.count, 4)
            XCTAssertEqual(
                secondFields.compactMap { $0["purpose"] },
                Array(repeating: "primaryGenreCollections", count: 4))
            Self.assertTimingPrivacy(firstJournal)
            Self.assertTimingPrivacy(secondJournal)
        }

        func testCatalogTimingFallbackIsFiniteAndDoesNotExposeQueriesOrIdentities() async throws {
            let (journal, directory) = try Self.privateTimingJournal()
            defer { try? FileManager.default.removeItem(at: directory) }
            let library = Self.purposeLibrary { request in try Self.purposeResponse(request) }
            for search in [true, false] {
                let timing = FoundationLoadTiming(.catalog, journal: journal)
                try await FoundationLoadTiming.$current.withValue(timing) {
                    if search {
                        _ = try await library.search(
                            query: "private-query-canary", kind: .track, startIndex: 0, limit: 50)
                    } else {
                        _ = try await library.profile()
                    }
                }
            }
            let lines = Self.timingFields(journal)
            XCTAssertEqual(lines.count, 8)
            XCTAssertEqual(Set(lines.compactMap { $0["purpose"] }), ["search", "other"])
            XCTAssertEqual(FoundationLoadTiming.Purpose.allCases.count, 20)
            XCTAssertNil(FoundationLoadTiming.Purpose(rawValue: "private-query-canary"))
            Self.assertTimingPrivacy(journal)
        }

        private static let purposeItemID = "00000000000000000000000000001234"
        private static func purposeLibrary(load: @escaping FoundationJellyfinLibrary.Load)
            -> FoundationJellyfinLibrary
        {
            FoundationJellyfinLibrary(
                session: .init(
                    serverURL: URL(
                        string: "https://private-host-canary.invalid/private-path-canary")!,
                    accessToken: "private-token-canary", userID: "00000000000000000000000000005678",
                    deviceID: "private-device-canary"), load: load)
        }
        private static func purposeResponse(_ request: URLRequest) throws -> (Data, URLResponse) {
            let url = try XCTUnwrap(request.url)
            let object: [String: Any]
            if url.path.hasSuffix("/Users/Me") {
                object = ["Id": "00000000000000000000000000005678", "Name": "private-name-canary"]
            } else {
                let album =
                    URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .contains(where: { $0.name == "includeItemTypes" && $0.value == "MusicAlbum" })
                    == true
                object = [
                    "Items": [
                        [
                            "Id": purposeItemID, "Name": "private-name-canary",
                            "Type": album ? "MusicAlbum" : "Audio", "Genres": [], "GenreItems": [],
                        ]
                    ], "TotalRecordCount": 1, "StartIndex": 0,
                ]
            }
            return (
                try JSONSerialization.data(withJSONObject: object),
                try XCTUnwrap(
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            )
        }
        private static func privateTimingJournal() throws -> (FoundationJournal, URL) {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString, isDirectory: true)
            try FoundationDownloadStorage.prepare(directory)
            let file = directory.appendingPathComponent("private-timing.log")
            try Data().write(to: file, options: .atomic)
            try FoundationDownloadStorage.protect(file)
            return (FoundationJournal(file: file), directory)
        }
        private static func timingFields(_ journal: FoundationJournal) -> [[String: String]] {
            journal.snapshot().split(separator: "\n").map { line in
                Dictionary(
                    uniqueKeysWithValues: line.split(separator: " ").compactMap { field in
                        let pair = field.split(separator: "=", maxSplits: 1)
                        return pair.count == 2 ? (String(pair[0]), String(pair[1])) : nil
                    })
            }
        }
        private static func assertTimingPrivacy(
            _ journal: FoundationJournal, file: StaticString = #filePath, line: UInt = #line
        ) {
            let text = journal.snapshot()
            for canary in [
                "private-query-canary", "private-host-canary", "private-path-canary",
                "private-token-canary", "private-device-canary", "private-name-canary",
                purposeItemID, "00000000000000000000000000005678", "https://",
            ] {
                XCTAssertFalse(
                    text.contains(canary), "Private input appeared in timing output", file: file,
                    line: line)
            }
            let keys: Set<String> = [
                "time", "category", "operation", "stage", "elapsedMs", "origin", "page", "owner",
                "purpose",
            ]
            let purposes = Set(FoundationLoadTiming.Purpose.allCases.map(\.rawValue))
            for values in timingFields(journal) {
                XCTAssertEqual(Set(values.keys), keys, file: file, line: line)
                XCTAssertTrue(purposes.contains(values["purpose"] ?? ""), file: file, line: line)
                XCTAssertEqual(values["category"], "catalog", file: file, line: line)
            }
        }
        private actor TimingPurposeProbe {
            private(set) var purposes: [FoundationLoadTiming.Purpose?] = []
            func enter(_ purpose: FoundationLoadTiming.Purpose?) async throws {
                purposes.append(purpose)
                let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                while purposes.count < 2, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                guard purposes.count >= 2 else { throw FoundationLibraryError.network }
            }
        }
    }
#endif

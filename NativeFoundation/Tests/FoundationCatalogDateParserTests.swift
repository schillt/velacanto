#if DEBUG
    import Foundation
    import JellyfinAPI
    import XCTest

    @testable import VelacantoFoundation

    final class FoundationCatalogDateParserTests: XCTestCase {
        func testSDKFortyCaseDateMatrixPreservesExactValuesAndRawFailures() throws {
            var cases = 0
            for count in [0, 50, 200] {
                for fields in [0, 1, 3] {
                    for format in [Format.plain, .fractional7, .offset, .mixed] {
                        let data = try Self.payload(count: count, fields: fields, format: format)
                        let parser = FoundationCatalogDateParser()
                        let actual = Self.outcome(parser.makeDecoder(), data: data)
                        let expected = Self.outcome(Self.legacyDecoder(), data: data)
                        XCTAssertEqual(actual, expected, "n\(count)-d\(fields)-\(format)")
                        guard case .decoded = actual else {
                            XCTFail("Valid SDK matrix response unexpectedly failed")
                            continue
                        }
                        let expectedCount =
                            count == 0 || fields == 0
                            ? 0
                            : format == .fractional7 || format == .offset ? 1 : 2
                        XCTAssertEqual(parser.formatterCreationCount, expectedCount)
                        cases += 1
                    }
                }
            }
            for fields in [1, 3] {
                for format in [Format.invalidString, .invalidNumber] {
                    let data = try Self.payload(count: 1, fields: fields, format: format)
                    let parser = FoundationCatalogDateParser()
                    XCTAssertEqual(
                        Self.outcome(parser.makeDecoder(), data: data),
                        Self.outcome(Self.legacyDecoder(), data: data))
                    XCTAssertEqual(parser.formatterCreationCount, format == .invalidNumber ? 0 : 2)
                    cases += 1
                }
            }
            XCTAssertEqual(cases, 40)
        }

        func testLazyAllocationAndMixedFallbackNeverCreateMoreThanTwoFormatters() throws {
            struct Dates: Decodable { let dates: [Date] }
            let empty = FoundationCatalogDateParser()
            _ = try empty.makeDecoder().decode(Dates.self, from: Data(#"{"dates":[]}"#.utf8))
            XCTAssertEqual(empty.formatterCreationCount, 0)
            let numeric = FoundationCatalogDateParser()
            XCTAssertThrowsError(
                try numeric.makeDecoder().decode(Dates.self, from: Data(#"{"dates":[123]}"#.utf8)))
            XCTAssertEqual(numeric.formatterCreationCount, 0)
            let null = FoundationCatalogDateParser()
            XCTAssertThrowsError(
                try null.makeDecoder().decode(Dates.self, from: Data(#"{"dates":[null]}"#.utf8)))
            XCTAssertEqual(null.formatterCreationCount, 0)
            let parser = FoundationCatalogDateParser()
            let values = (0..<600).map {
                $0.isMultiple(of: 2) ? "2026-01-01T00:00:00.1234567Z" : "2026-01-01T00:00:00Z"
            }
            let data = try JSONSerialization.data(withJSONObject: ["dates": values])
            let result = try parser.makeDecoder().decode(Dates.self, from: data)
            XCTAssertEqual(result.dates.count, 600)
            XCTAssertEqual(parser.formatterCreationCount, 2)
        }

        func testActualSendKeepsInvalidDateCategoryAndNeverRetriesTransport() async throws {
            for format in [Format.invalidString, .invalidNumber] {
                let data = try Self.payload(count: 1, fields: 1, format: format)
                let counter = RequestCount()
                let library = Self.library(account: 1) { request in
                    await counter.increment()
                    return try Self.response(data, request: request)
                }
                do {
                    _ = try await library.primaryGenreMetadataPage(startIndex: 0)
                    XCTFail("Invalid catalog Date must retain the existing failure")
                } catch { XCTAssertEqual(error as? FoundationLibraryError, .invalidResponse) }
                let count = await counter.count
                XCTAssertEqual(count, 1)
                let active = await library.networkAdmission.activeCount
                XCTAssertEqual(active, 0)
            }
        }

        func testConcurrentAccountDecodesKeepTheirOwnResponseDatesAndAdmission() async throws {
            let identities = try await withThrowingTaskGroup(of: String.self) { group in
                for account in 1...12 {
                    let stamp = String(format: "2026-01-01T00:00:%02d.1234567Z", account)
                    let data = try Self.payload(
                        count: 2, fields: 3, format: .fractional7, date: stamp)
                    let reference = try Self.legacyDecoder().decode(
                        BaseItemDtoQueryResult.self, from: data)
                    let expected = try XCTUnwrap(reference.items?.first?.dateCreated)
                    group.addTask {
                        let counter = RequestCount()
                        let library = Self.library(account: account) { request in
                            let user = URLComponents(
                                url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?
                                .queryItems?.first(where: { $0.name == "userId" })?.value
                            XCTAssertEqual(user, Self.identity(account))
                            await counter.increment()
                            return try Self.response(data, request: request)
                        }
                        let page = try await library.primaryGenreMetadataPage(startIndex: 0)
                        XCTAssertEqual(page.songs.count, 2)
                        XCTAssertEqual(
                            page.songs.map { $0.content?.dateAdded }, [expected, expected])
                        let count = await counter.count
                        XCTAssertEqual(count, 1)
                        let active = await library.networkAdmission.activeCount
                        XCTAssertEqual(active, 0)
                        return library.catalogAccountIdentity
                    }
                }
                var identities: [String] = []
                for try await value in group { identities.append(value) }
                return identities
            }
            XCTAssertEqual(identities.count, 12)
            XCTAssertEqual(Set(identities).count, 12)
        }

        private enum Format { case plain, fractional7, offset, mixed, invalidString, invalidNumber }
        private struct Signature: Equatable {
            let ids: [String?]
            let dates: [Date?]
            let total: Int?
            init(_ result: BaseItemDtoQueryResult) {
                ids = (result.items ?? []).map(\.id)
                dates = (result.items ?? []).flatMap {
                    [$0.dateCreated, $0.premiereDate, $0.userData?.lastPlayedDate]
                }
                total = result.totalRecordCount
            }
        }
        private enum Outcome: Equatable {
            case decoded(Signature)
            case invalidResponse, typeMismatch, valueNotFound, keyNotFound, dataCorrupted, other
        }
        private static func outcome(_ decoder: JSONDecoder, data: Data) -> Outcome {
            do {
                return .decoded(
                    Signature(try decoder.decode(BaseItemDtoQueryResult.self, from: data)))
            } catch FoundationLibraryError.invalidResponse {
                return .invalidResponse
            } catch DecodingError.typeMismatch { return .typeMismatch } catch DecodingError
                .valueNotFound
            { return .valueNotFound } catch DecodingError.keyNotFound {
                return .keyNotFound
            } catch DecodingError.dataCorrupted { return .dataCorrupted } catch { return .other }
        }
        // Frozen pre-repair strategy is a semantic reference, never used in the app.
        private static func legacyDecoder() -> JSONDecoder {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .custom { value in
                let text = try value.singleValueContainer().decode(String.self)
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = formatter.date(from: text) { return date }
                formatter.formatOptions = [.withInternetDateTime]
                guard let date = formatter.date(from: text) else {
                    throw FoundationLibraryError.invalidResponse
                }
                return date
            }
            return decoder
        }
        private static func payload(count: Int, fields: Int, format: Format, date: String? = nil)
            throws -> Data
        {
            let dates = [
                "2026-01-01T00:00:00Z", "2026-01-01T00:00:00.1234567Z",
                "2026-01-01T01:00:00.1234567+01:00",
            ]
            let items: [[String: Any]] = (0..<count).map { index in
                let stamp: Any
                switch format {
                case .plain: stamp = dates[0]
                case .fractional7: stamp = date ?? dates[1]
                case .offset: stamp = dates[2]
                case .mixed: stamp = dates[index % dates.count]
                case .invalidString: stamp = "not-a-date"
                case .invalidNumber: stamp = 123
                }
                let id = identity(1_000 + index)
                var user: [String: Any] = ["Key": id, "PlayCount": 1]
                var item: [String: Any] = [
                    "Id": id, "Name": "Synthetic Song", "Type": "Audio",
                    "AlbumId": identity(100), "Album": "Synthetic Album",
                    "Genres": ["Synthetic Genre"],
                    "GenreItems": [["Id": identity(500), "Name": "Synthetic Genre"]],
                ]
                if fields >= 1 { item["DateCreated"] = stamp }
                if fields == 3 {
                    item["PremiereDate"] = stamp
                    user["LastPlayedDate"] = stamp
                }
                item["UserData"] = user
                return item
            }
            let data = try JSONSerialization.data(
                withJSONObject: ["Items": items, "StartIndex": 0, "TotalRecordCount": count],
                options: [.sortedKeys])
            guard data.count <= 1_048_576 else { throw FoundationLibraryError.invalidResponse }
            return data
        }
        private static func identity(_ value: Int) -> String { String(format: "%032x", value) }
        private static func library(account: Int, load: @escaping FoundationJellyfinLibrary.Load)
            -> FoundationJellyfinLibrary
        {
            .init(
                session: .init(
                    serverURL: URL(string: "https://synthetic.invalid")!,
                    accessToken: "synthetic-token",
                    userID: identity(account), deviceID: "synthetic-device"), load: load)
        }
        private static func response(_ data: Data, request: URLRequest) throws -> (
            Data, URLResponse
        ) {
            let url = try XCTUnwrap(request.url)
            return (
                data,
                try XCTUnwrap(
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            )
        }
        private actor RequestCount {
            private(set) var count = 0
            func increment() { count += 1 }
        }
    }
#endif

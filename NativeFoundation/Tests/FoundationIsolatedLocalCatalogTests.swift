#if DEBUG && FOUNDATION_ISOLATED_TEST_HOST && os(macOS)
    import Foundation
    import XCTest

    @testable import VelacantoFoundation

    final class FoundationIsolatedLocalCatalogTests: XCTestCase {
        private struct Fixture {
            let base: URL
            let folder: URL
            let context: FoundationLocalCatalogProofContext

            init() throws {
                base = FileManager.default.temporaryDirectory.appendingPathComponent(
                    UUID().uuidString)
                try FileManager.default.createDirectory(
                    at: base, withIntermediateDirectories: false)
                let id = UUID()
                folder = base.appendingPathComponent("VelaCanto-LocalCatalog-" + id.uuidString)
                context = try XCTUnwrap(
                    FoundationLocalCatalogProofContext.admitted(
                        arguments: [
                            "-foundationTesting", FoundationLocalCatalogProofContext.argument,
                        ],
                        environment: [
                            "FOUNDATION_UI_RUN_ID": id.uuidString,
                            FoundationLocalCatalogProofContext.folderEnvironment: folder.path,
                        ], bundle: "com.chameleonenterprise.velacanto.isolationtesting",
                        support: base.appendingPathComponent("app-support")))
            }

            func remove() { try? FileManager.default.removeItem(at: base) }
        }

        func testLocalProofAdmissionRejectsOrdinaryAppsAndUnownedFolderShape() throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let arguments = ["-foundationTesting", FoundationLocalCatalogProofContext.argument]
            let environment = [
                "FOUNDATION_UI_RUN_ID": fixture.context.runID.uuidString,
                FoundationLocalCatalogProofContext.folderEnvironment: fixture.folder.path,
            ]
            for bundle in [
                nil, "com.chameleonenterprise.velacanto",
                "com.chameleonenterprise.velacanto.uitesting",
            ] {
                XCTAssertNil(
                    FoundationLocalCatalogProofContext.admitted(
                        arguments: arguments, environment: environment, bundle: bundle))
            }
            for flags in [[], [arguments[0]], [arguments[1]]] {
                XCTAssertNil(
                    FoundationLocalCatalogProofContext.admitted(
                        arguments: flags, environment: environment,
                        bundle: "com.chameleonenterprise.velacanto.isolationtesting"))
            }
            for invalid in [
                [:], ["FOUNDATION_UI_RUN_ID": "../unsafe"],
                [
                    "FOUNDATION_UI_RUN_ID": fixture.context.runID.uuidString,
                    FoundationLocalCatalogProofContext.folderEnvironment: "/unowned-folder",
                ],
            ] {
                XCTAssertNil(
                    FoundationLocalCatalogProofContext.admitted(
                        arguments: arguments, environment: invalid,
                        bundle: "com.chameleonenterprise.velacanto.isolationtesting"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.context.root.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.folder.path))
        }

        func testLocalProofOwnedStorageRestoresAcrossRelaunchAndClosedRunCannotReopen() throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let context = fixture.context
            try context.prepare()
            let sentinel = context.root.appendingPathComponent("private-sentinel")
            let bytes = Data([1, 2, 3])
            try bytes.write(to: sentinel, options: [.atomic, .completeFileProtection])
            // A new context represents relaunch. It validates rather than replaces evidence.
            let relaunched = FoundationLocalCatalogProofContext(
                runID: context.runID, root: context.root, expectedFolder: context.expectedFolder)
            try relaunched.prepare()
            XCTAssertEqual(try Data(contentsOf: sentinel), bytes)
            let unrelated = fixture.base.appendingPathComponent("unrelated")
            try bytes.write(to: unrelated)
            try relaunched.removeOwnedData()
            XCTAssertFalse(FileManager.default.fileExists(atPath: context.root.path))
            XCTAssertEqual(try Data(contentsOf: unrelated), bytes)
            XCTAssertThrowsError(try context.prepare()) { error in
                guard case FoundationLocalCatalogProofContext.Failure.completedRun = error else {
                    return XCTFail("Completed run must stay closed")
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: context.root.path))
        }

        func testLocalProofMarkersRejectWrongFolderAndUnsafeCleanup() throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let context = fixture.context
            try context.prepare()
            let marker = context.root.appendingPathComponent(
                FoundationLocalCatalogProofContext.markerName)
            let wrong = Data(UUID().uuidString.utf8)
            try wrong.write(to: marker, options: [.atomic, .completeFileProtection])
            XCTAssertThrowsError(try context.prepare())
            XCTAssertThrowsError(try context.removeOwnedData())
            XCTAssertEqual(try Data(contentsOf: marker), wrong)
            try FileManager.default.createDirectory(
                at: fixture.folder, withIntermediateDirectories: false)
            let externalMarker = fixture.folder.appendingPathComponent(
                FoundationLocalCatalogProofContext.markerName)
            let owned = Data(context.runID.uuidString.utf8)
            try owned.write(to: externalMarker)
            try context.verifySelectedFolder(fixture.folder)
            XCTAssertThrowsError(try context.verifySelectedFolder(fixture.base))
            try FileManager.default.removeItem(at: externalMarker)
            try FileManager.default.createSymbolicLink(
                at: externalMarker, withDestinationURL: marker)
            XCTAssertThrowsError(try context.verifySelectedFolder(fixture.folder))
            XCTAssertEqual(try Data(contentsOf: marker), wrong)
        }

        func testLocalProofNativeWorkRetirementRejectsLateAndOverBudgetAdmissions() throws {
            let events = FoundationLocalCatalogProofEvents()
            let token = try events.begin(.refresh)
            XCTAssertThrowsError(try events.begin(.bookmark))
            XCTAssertFalse(events.retireIfIdle())
            events.grant(token)
            events.finish(UUID())
            XCTAssertTrue(events.snapshot().active)
            events.finish(token)
            let next = try events.begin(.bookmark)
            events.finish(token)
            XCTAssertTrue(events.snapshot().active)
            events.finish(next)
            XCTAssertTrue(events.retireIfIdle())
            XCTAssertThrowsError(try events.begin(.refresh))
            events.grant(token)
            XCTAssertEqual(events.snapshot().grants, 1)
            XCTAssertFalse(events.snapshot().active)
            XCTAssertTrue(events.snapshot().retired)

            let bounded = FoundationLocalCatalogProofEvents()
            for _ in 0..<32 {
                let admitted = try bounded.begin(.refresh)
                bounded.finish(admitted)
            }
            XCTAssertThrowsError(try bounded.begin(.refresh))
            XCTAssertFalse(bounded.snapshot().active)
        }
    }
#endif

import Foundation
import ImageIO
import QuartzCore
import SwiftUI
import XCTest

@testable import VelacantoFoundation

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

@MainActor
final class FoundationDownloadsTests: XCTestCase {
    private let rootRetention = DownloadFixtureRootRetention()
    // Keep exact owners alive so a receipt cannot be inherited by a reused object ID.
    private var clearedFixtureOwners: [FoundationDownloads] = []

    private func clearFixtureOwner(_ manager: FoundationDownloads) async -> Bool {
        if clearedFixtureOwners.contains(where: { $0 === manager }) { return true }
        guard await manager.clearAccount() else { return false }
        clearedFixtureOwners.append(manager)
        return true
    }

    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let retention = rootRetention
        addTeardownBlock {
            guard !(await retention.isRetained) else { return }
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func item(_ id: String, kind: FoundationItem.Kind = .track) -> FoundationItem {
        FoundationItem(id: id, title: "Synthetic", subtitle: "Fixture", kind: kind, duration: 1)
    }

    private func waitUntil(
        timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "Download state did not settle before the deadline")
    }

    private func waitUntilAsync(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let settled = await condition()
        XCTAssertTrue(settled, "Download work did not settle before the deadline")
    }

    private struct FixtureWorkTimeout: Error, CustomStringConvertible {
        let description: String
    }

    private func waitForFixtureWork(
        _ name: String, manager: FoundationDownloads,
        work: @escaping @MainActor () async -> Void
    ) async throws {
        let finished = XCTestExpectation(description: name)
        let task = Task {
            await work()
            finished.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            manager.invalidate()
            task.cancel()
            await rootRetention.retain()
            throw FixtureWorkTimeout(
                description: "\(name) did not finish within 5 seconds; fixture retained")
        }
    }

    private func artworkData(width: Int = 1024, height: Int = 512) throws -> Data {
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.4, green: 0.2, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func artworkTrack(_ id: String, tag: String = "first") -> FoundationItem {
        var track = item(id)
        track.album = .init(id: "album", title: "Synthetic album", primaryImageTag: tag)
        return track
    }

    private func drainDownloadFixture(
        _ manager: FoundationDownloads, gate: DownloadGate,
        expectsProtectedReceiptRetention: Bool = false
    ) async throws {
        await gate.resume()
        if expectsProtectedReceiptRetention { await rootRetention.retain() }
        try await waitForFixtureWork("download fixture owner drain", manager: manager) {
            let cleared = await self.clearFixtureOwner(manager)
            if expectsProtectedReceiptRetention {
                XCTAssertFalse(cleared, "Ambiguous native receipt must refuse cleanup")
                return
            }
            guard cleared else {
                await self.rootRetention.retain()
                XCTFail("Download fixture owner refused cleanup; fixture retained")
                return
            }
        }
    }

    private func waitForExternalFixtureTask<Value: Sendable>(
        _ task: Task<Value, Never>, name: String
    ) async throws {
        let finished = XCTestExpectation(description: name)
        let observer = Task {
            _ = await task.value
            finished.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            task.cancel()
            observer.cancel()
            await rootRetention.retain()
            throw FixtureWorkTimeout(
                description: "\(name) did not finish within 5 seconds; fixture retained")
        }
    }

    private var transfer: FoundationDownloads.Transfer {
        { _, destination, _, progress in
            try Data("synthetic audio".utf8).write(to: destination)
            progress(15, 15)
        }
    }

    /// These fixtures inspect captured intent without executing an acquisition.
    /// Explicit injection models their supported fake native backend on Mac too.
    private var intentOnlyNativeTransfer: FoundationDownloads.NativeTransfer {
        { _, _, _, _ in
            XCTFail("Intent-only fixture must not acquire a native asset")
            throw FoundationDownloadError.response
        }
    }

    func testDownloadQualityPreferenceDefaultsPersistsAndRejectsUnknownValues() throws {
        let name = "DownloadQuality-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        XCTAssertEqual(preferences.downloadQuality, .original)
        for quality in FoundationDownloadQuality.allCases {
            preferences.setDownloadQuality(quality)
            XCTAssertEqual(
                FoundationPlaybackPreferences(defaults: defaults).downloadQuality, quality)
        }
        defaults.set("future-value", forKey: FoundationPlaybackPreferences.downloadQualityKey)
        preferences.refresh()
        XCTAssertEqual(preferences.downloadQuality, .original)
        XCTAssertTrue(preferences.allowsCellularStreaming)
    }

    func testSystemManagementPreferenceDefaultsOffAndSnapshotsOnlyNewOwners() throws {
        let name = "SystemDownloadManagement-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        XCTAssertFalse(preferences.systemManagedDownloads)
        let downloadRoot = try root()
        let library = DownloadsLibrary(tracks: [item("one"), item("two")])
        let downloads = FoundationDownloads(
            scope: "management-intent", library: library, root: downloadRoot,
            transfer: transfer, monitorConnectivity: false,
            requestedQuality: { preferences.downloadQuality },
            systemManagedDownloads: { preferences.systemManagedDownloads },
            nativeTransfer: intentOnlyNativeTransfer)
        downloads.download(item("one"))
        preferences.setDownloadQuality(.aac192)
        preferences.setSystemManagedDownloads(true)
        downloads.download(item("two"))
        XCTAssertEqual(downloads.owners.map(\.systemManaged), [false, true])
        preferences.setSystemManagedDownloads(false)
        downloads.retry(ownerID: "track:two")
        XCTAssertEqual(downloads.owners.map(\.systemManaged), [false, true])
        let persisted = try FoundationDownloadStorage.load(
            directory: FoundationDownloadStorage.directory(
                scope: "management-intent", root: downloadRoot))
        XCTAssertNil(persisted.owners[0].systemManaged)
        XCTAssertEqual(persisted.owners[1].systemManaged, true)
        XCTAssertFalse(FoundationPlaybackPreferences(defaults: defaults).systemManagedDownloads)
        downloads.invalidate()
    }

    func testOriginalSettingsConflictAtLaunchKeepsOrdinaryDownloadBytesUnchanged() async throws {
        let name = "OriginalLaunch-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("original", forKey: FoundationPlaybackPreferences.downloadQualityKey)
        defaults.set(true, forKey: FoundationPlaybackPreferences.systemManagedDownloadsKey)
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        XCTAssertEqual(preferences.downloadQuality, .original)
        XCTAssertTrue(preferences.systemManagedDownloads)
        XCTAssertTrue(
            defaults.bool(forKey: FoundationPlaybackPreferences.systemManagedDownloadsKey))
        let bytes = Data("original source bytes - never AAC converted".utf8)
        let track = item("original-conflict")
        let manager = FoundationDownloads(
            scope: "original-conflict", library: DownloadsLibrary(tracks: [track]),
            root: try root(),
            transfer: { source, destination, _, _ in
                XCTAssertEqual(source.fileExtension, "mp3")
                XCTAssertEqual(source.request.url?.path, "/original")
                try bytes.write(to: destination)
            }, monitorConnectivity: false,
            convertedTransfer: { _, _, _, _ in
                XCTFail("Original must not enter AAC conversion")
                throw FoundationDownloadError.response
            }, requestedQuality: { preferences.downloadQuality },
            systemManagedDownloads: { preferences.systemManagedDownloads },
            nativeTransfer: { _, _, _, _ in
                XCTFail("Original must not enter native HLS")
                throw FoundationDownloadError.response
            })
        defer { manager.invalidate() }
        XCTAssertNil(manager.optionsRequest, "Bootstrap must not present a choice")
        manager.download(track)
        XCTAssertTrue(manager.owners.isEmpty)
        let request = try XCTUnwrap(manager.optionsRequest)
        XCTAssertTrue(
            manager.resolveDownloadOptions(
                requestID: request.id, options: .init(quality: .original, systemManaged: false)
            ) { preferences.applyDownloadOptions($0, systemManagementAvailable: true) })
        manager.updateConnectivity(isAllowed: true)
        try await waitUntil { manager.isReady(track) }
        let resource = try await manager.playbackResource(for: track, allowsRemoteFallback: false)
        XCTAssertEqual(try Data(contentsOf: resource.url), bytes)
        await resource.release()
        XCTAssertEqual(manager.owners.first?.requestedQuality, .original)
        XCTAssertEqual(manager.owners.first?.systemManaged, false)
    }

    func testExternalOriginalPreferenceRefreshRequiresChoiceBeforeNewOriginalAdmission() throws {
        let name = "OriginalRefresh-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        preferences.setDownloadQuality(.aac192)
        preferences.setSystemManagedDownloads(true)
        let track = item("external-original")
        let manager = FoundationDownloads(
            scope: "external-original", library: DownloadsLibrary(tracks: [track]),
            root: try root(),
            transfer: transfer, monitorConnectivity: false,
            requestedQuality: { preferences.downloadQuality },
            systemManagedDownloads: { preferences.systemManagedDownloads },
            nativeTransfer: intentOnlyNativeTransfer)
        defer { manager.invalidate() }
        defaults.set("original", forKey: FoundationPlaybackPreferences.downloadQualityKey)
        defaults.set(true, forKey: FoundationPlaybackPreferences.systemManagedDownloadsKey)
        preferences.refresh()
        XCTAssertEqual(preferences.downloadQuality, .original)
        XCTAssertTrue(preferences.systemManagedDownloads)
        XCTAssertNil(manager.optionsRequest)
        manager.download(track)
        XCTAssertTrue(manager.owners.isEmpty)
        let request = try XCTUnwrap(manager.optionsRequest)
        manager.dismissDownloadOptions(requestID: request.id)
        XCTAssertTrue(preferences.systemManagedDownloads, "Cancel preserves the unresolved intent")
        XCTAssertTrue(
            defaults.bool(forKey: FoundationPlaybackPreferences.systemManagedDownloadsKey))
        manager.download(track)
        let replacement = try XCTUnwrap(manager.optionsRequest)
        XCTAssertNotEqual(replacement.id, request.id)
        XCTAssertFalse(
            manager.resolveDownloadOptions(
                requestID: request.id, options: .init(quality: .aac320, systemManaged: true)
            ) { _ in
                XCTFail("Cancelled request cannot change preferences")
                return true
            })
        XCTAssertTrue(
            manager.resolveDownloadOptions(
                requestID: replacement.id, options: .init(quality: .aac192, systemManaged: true)
            ) { preferences.applyDownloadOptions($0, systemManagementAvailable: true) })
        XCTAssertEqual(manager.owners.first?.requestedQuality, .aac192)
        XCTAssertEqual(manager.owners.first?.systemManaged, true)
        XCTAssertNil(manager.optionsRequest)
        XCTAssertEqual(FoundationPlaybackPreferences(defaults: defaults).downloadQuality, .aac192)
        XCTAssertTrue(FoundationPlaybackPreferences(defaults: defaults).systemManagedDownloads)
    }

    func testExternalUnsupportedOptionsDoNotRerouteExistingValidRetryOrReacquisition() throws {
        let name = "ExistingDownloadOptions-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        XCTAssertTrue(
            preferences.applyDownloadOptions(
                .init(quality: .aac128, systemManaged: true), systemManagementAvailable: true))
        let track = item("captured-valid-options")
        let manager = FoundationDownloads(
            scope: "captured-options", library: DownloadsLibrary(tracks: [track]), root: try root(),
            transfer: transfer, monitorConnectivity: false,
            requestedQuality: { preferences.downloadQuality },
            systemManagedDownloads: { preferences.systemManagedDownloads },
            nativeTransfer: intentOnlyNativeTransfer)
        defer { manager.invalidate() }
        manager.download(track)
        defaults.set("original", forKey: FoundationPlaybackPreferences.downloadQualityKey)
        preferences.refresh()
        XCTAssertTrue(preferences.systemManagedDownloads)
        manager.retry(ownerID: "track:" + track.id)
        manager.downloadAgain(track)
        XCTAssertNil(manager.optionsRequest)
        XCTAssertEqual(manager.owners.count, 1)
        XCTAssertEqual(manager.owners.first?.requestedQuality, .aac128)
        XCTAssertEqual(manager.owners.first?.systemManaged, true)
        XCTAssertEqual(preferences.downloadQuality, .original)
        XCTAssertTrue(preferences.systemManagedDownloads)
    }

    func testOriginalPreferenceSettersPreserveExistingRequestedQualityAndRoute() throws {
        let name = "OriginalSetters-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        preferences.setSystemManagedDownloads(true)
        XCTAssertEqual(preferences.downloadQuality, .original)
        XCTAssertFalse(preferences.systemManagedDownloads)
        preferences.setDownloadQuality(.aac128)
        preferences.setSystemManagedDownloads(true)
        let track = item("prior-aac-intent")
        let manager = FoundationDownloads(
            scope: "prior-aac-intent", library: DownloadsLibrary(tracks: [track]), root: try root(),
            transfer: transfer, monitorConnectivity: false,
            requestedQuality: { preferences.downloadQuality },
            systemManagedDownloads: { preferences.systemManagedDownloads },
            nativeTransfer: intentOnlyNativeTransfer)
        defer { manager.invalidate() }
        manager.download(track)
        preferences.setDownloadQuality(.original)
        XCTAssertFalse(preferences.systemManagedDownloads)
        XCTAssertFalse(
            defaults.bool(forKey: FoundationPlaybackPreferences.systemManagedDownloadsKey))
        manager.retry(ownerID: "track:" + track.id)
        XCTAssertEqual(manager.owners.first?.requestedQuality, .aac128)
        XCTAssertEqual(manager.owners.first?.systemManaged, true)
    }

    func testHistoricalNativeOriginalRequiresExplicitNewRequestRatherThanRetryReroute() async throws
    {
        let name = "OriginalHistorical-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        let track = item("historical-original")
        let storageRoot = try root()
        let directory = FoundationDownloadStorage.directory(
            scope: "historical-original", root: storageRoot)
        var manifest = FoundationDownloadManifest()
        manifest.owners = [
            .init(
                id: "track:" + track.id, item: .init(track), tracks: [.init(track)], paused: false,
                expanded: true, requestedQuality: .original, systemManaged: true)
        ]
        try FoundationDownloadStorage.prepare(directory)
        try FoundationDownloadStorage.save(manifest, directory: directory)
        let manager = FoundationDownloads(
            scope: "historical-original", library: DownloadsLibrary(tracks: [track]),
            root: storageRoot,
            transfer: transfer, monitorConnectivity: false,
            requestedQuality: { preferences.downloadQuality },
            systemManagedDownloads: { preferences.systemManagedDownloads },
            nativeTransfer: { _, _, _, _ in
                XCTFail("Historical Original must not enter HLS")
                throw FoundationDownloadError.response
            })
        defer { manager.invalidate() }
        manager.updateConnectivity(isAllowed: true)
        try await waitUntil { manager.owners.first?.state == .failed }
        manager.retry(ownerID: "track:" + track.id)
        try await waitUntil { manager.owners.first?.state == .failed }
        XCTAssertEqual(manager.owners.first?.requestedQuality, .original)
        XCTAssertEqual(manager.owners.first?.systemManaged, true)
        XCTAssertFalse(manager.isReady(track))
        XCTAssertEqual(
            manager.errorMessage,
            FoundationDownloadError.originalSystemManagementUnavailable.errorDescription)
        let request = try XCTUnwrap(manager.optionsRequest)
        XCTAssertTrue(request.requiresNewRequest)
        XCTAssertTrue(
            manager.resolveDownloadOptions(
                requestID: request.id, options: .init(quality: .original, systemManaged: false)
            ) { preferences.applyDownloadOptions($0, systemManagementAvailable: true) })
        XCTAssertEqual(manager.owners.first?.requestedQuality, .original)
        XCTAssertEqual(
            manager.owners.first?.systemManaged, true, "Saving never reroutes a legacy owner")
        XCTAssertFalse(manager.isReady(track))
        manager.retry(ownerID: "track:" + track.id)
        XCTAssertNotNil(manager.optionsRequest)
        manager.remove(ownerID: "track:" + track.id)
        XCTAssertNil(manager.optionsRequest)
        manager.download(track)
        try await waitUntil { manager.isReady(track) }
        XCTAssertEqual(manager.owners.first?.requestedQuality, .original)
        XCTAssertEqual(manager.owners.first?.systemManaged, false)
    }

    func testSystemManagedOriginalRejectsWithoutProgressiveOrNativeFallback() async throws {
        let track = item("original-no-substitution")
        let library = DownloadsLibrary(tracks: [track])
        let storageRoot = try root()
        let downloads = FoundationDownloads(
            scope: "native-original", library: library, root: storageRoot,
            transfer: { _, _, _, _ in XCTFail("No progressive fallback") },
            monitorConnectivity: false,
            convertedTransfer: { _, _, _, _ in
                XCTFail("No AAC fallback")
                throw FoundationDownloadError.response
            }, systemManagedDownloads: { true },
            nativeTransfer: { _, _, _, _ in
                XCTFail("Original must not enter the HLS transport")
                throw FoundationDownloadError.response
            })
        defer { downloads.invalidate() }
        downloads.download(track)
        downloads.updateConnectivity(isConnected: true, usesWiFi: true)
        XCTAssertTrue(downloads.owners.isEmpty)
        XCTAssertNotNil(downloads.optionsRequest)
        XCTAssertFalse(downloads.isReady(track))
        let sources = await library.downloadSourceIDs
        XCTAssertTrue(sources.isEmpty)
        let persisted = try FoundationDownloadStorage.load(
            directory: FoundationDownloadStorage.directory(
                scope: "native-original", root: storageRoot))
        XCTAssertTrue(persisted.owners.isEmpty)
        XCTAssertNotNil(downloads.errorMessage)
    }

    func testDownloadOptionsUnsupportedDraftAndUnavailablePlatformNeverWritePreferences() throws {
        let name = "DownloadOptionsDraft-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        var draft = FoundationDownloadOptions(quality: .original, systemManaged: true)
        XCTAssertFalse(preferences.applyDownloadOptions(draft, systemManagementAvailable: true))
        XCTAssertNil(defaults.object(forKey: FoundationPlaybackPreferences.downloadQualityKey))
        XCTAssertNil(
            defaults.object(forKey: FoundationPlaybackPreferences.systemManagedDownloadsKey))
        draft.quality = .aac128
        XCTAssertFalse(preferences.applyDownloadOptions(draft, systemManagementAvailable: false))
        XCTAssertEqual(preferences.downloadQuality, .original)
        XCTAssertFalse(preferences.systemManagedDownloads)
        for quality in FoundationDownloadQuality.allCases {
            XCTAssertTrue(
                preferences.applyDownloadOptions(
                    .init(quality: quality, systemManaged: false), systemManagementAvailable: false)
            )
            XCTAssertEqual(
                FoundationPlaybackPreferences(defaults: defaults).downloadQuality, quality)
            XCTAssertFalse(FoundationPlaybackPreferences(defaults: defaults).systemManagedDownloads)
        }
    }

    private var intentTrack: FoundationItem { item("00000000000000000000000000000001") }

    private func intentLibrary(user: String = "00000000000000000000000000000002")
        -> FoundationJellyfinLibrary
    {
        FoundationJellyfinLibrary(
            session: FoundationSession(
                serverURL: URL(string: "https://example.invalid/jellyfin")!,
                accessToken: "fixture-token", userID: user, deviceID: "fixture-device")
        ) { _ in
            XCTFail("Inspecting a pending choice must not request metadata or media")
            throw FoundationLibraryError.unavailable
        }
    }

    private func intentManager(_ library: FoundationJellyfinLibrary, scope: String? = nil)
        throws -> FoundationDownloads
    {
        FoundationDownloads(
            scope: scope ?? library.catalogAccountIdentity, library: library, root: try root(),
            transfer: { _, _, _, _ in XCTFail("Unexpected file transfer") },
            monitorConnectivity: false, systemManagedDownloads: { true },
            nativeTransfer: intentOnlyNativeTransfer)
    }

    private func restoredAgainManager(
        _ selected: FoundationItem, managed: Bool = true
    ) throws -> (FoundationDownloads, URL) {
        let storage = try root()
        let library = intentLibrary()
        let directory = FoundationDownloadStorage.directory(
            scope: library.catalogAccountIdentity, root: storage)
        var saved = FoundationDownloadManifest()
        saved.owners = [
            .init(
                id: selected.kind.rawValue + ":" + selected.id, item: .init(selected),
                tracks: [.init(intentTrack)], paused: true, expanded: true,
                requestedQuality: .original, systemManaged: managed)
        ]
        saved.excludedTrackIDs = [intentTrack.id]
        try FoundationDownloadStorage.prepare(directory)
        try FoundationDownloadStorage.save(saved, directory: directory)
        let manager = FoundationDownloads(
            scope: library.catalogAccountIdentity, library: library, root: storage,
            transfer: { _, _, _, _ in XCTFail("Unexpected file transfer") },
            monitorConnectivity: false, nativeTransfer: intentOnlyNativeTransfer)
        return (manager, directory)
    }

    func testOriginalReviewPreferenceCannotAuthorizeTransferOrAffectOrdinaryFiles() throws {
        let suite = "Review-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = FoundationPlaybackPreferences(defaults: defaults)
        let draft = FoundationDownloadOptions(quality: .original, systemManaged: true)
        XCTAssertFalse(draft.isSupported(systemManagementAvailable: true))
        XCTAssertFalse(prefs.applyDownloadOptions(draft, systemManagementAvailable: true))
        XCTAssertFalse(
            prefs.applyDownloadOptions(
                draft, systemManagementAvailable: false, allowManagedOriginal: true))
        XCTAssertFalse(prefs.systemManagedDownloads)
        XCTAssertTrue(
            prefs.applyDownloadOptions(
                draft, systemManagementAvailable: true, allowManagedOriginal: true))
        let restored = FoundationPlaybackPreferences(defaults: defaults)
        XCTAssertTrue(restored.systemManagedDownloads)
        XCTAssertEqual(restored.downloadQuality, .original)
        let track = item("ordinary")
        let manager = FoundationDownloads(
            scope: suite, library: DownloadsLibrary(tracks: [track]), root: try root(),
            transfer: transfer, monitorConnectivity: false,
            requestedQuality: { restored.downloadQuality },
            systemManagedDownloads: { restored.systemManagedDownloads },
            nativeTransfer: intentOnlyNativeTransfer)
        defer { manager.invalidate() }
        manager.download(track)
        let request = try XCTUnwrap(manager.optionsRequest)
        XCTAssertTrue(request.canAssessSong)
        XCTAssertTrue(manager.owners.isEmpty)
        manager.dismissDownloadOptions(requestID: request.id)
        XCTAssertTrue(
            restored.applyDownloadOptions(
                .init(quality: .original, systemManaged: false), systemManagementAvailable: true))
        manager.download(track)
        XCTAssertNil(manager.optionsRequest)
        XCTAssertEqual(manager.owners.first?.requestedQuality, .original)
        XCTAssertEqual(manager.owners.first?.systemManaged, false)
    }

    func testOriginalReviewExplicitAlternativesArePerRequestAndNeverImplicitForCollections() throws
    {
        for kind in [FoundationItem.Kind.track, .album, .playlist] {
            for choice in [
                FoundationDownloadOptions(quality: .original, systemManaged: false),
                FoundationDownloadOptions(quality: .aac192, systemManaged: true),
            ] {
                let selected = item("choice", kind: kind)
                let manager = FoundationDownloads(
                    scope: "review", library: DownloadsLibrary(tracks: [item("track")]),
                    root: try root(), transfer: transfer, monitorConnectivity: false,
                    systemManagedDownloads: { true }, nativeTransfer: intentOnlyNativeTransfer)
                defer { manager.invalidate() }
                manager.download(selected)
                let stale = try XCTUnwrap(manager.optionsRequest)
                manager.dismissDownloadOptions(requestID: stale.id)
                manager.download(selected)
                let request = try XCTUnwrap(manager.optionsRequest)
                XCTAssertEqual(request.canAssessSong, kind == .track)
                XCTAssertTrue(request.hasOneTimeAlternatives)
                XCTAssertFalse(
                    manager.resolveOriginalAlternative(requestID: stale.id, options: choice))
                XCTAssertFalse(
                    manager.resolveOriginalAlternative(
                        requestID: request.id, options: request.initial))
                XCTAssertTrue(manager.owners.isEmpty)
                XCTAssertTrue(
                    manager.resolveOriginalAlternative(requestID: request.id, options: choice))
                XCTAssertNil(manager.optionsRequest)
                XCTAssertEqual(manager.owners.first?.requestedQuality, choice.quality)
                XCTAssertEqual(manager.owners.first?.systemManaged, choice.systemManaged)
                manager.download(item("next"))
                XCTAssertEqual(manager.optionsRequest?.initial, request.initial)
                XCTAssertEqual(manager.owners.count, 1)
            }
        }
    }

    func testOriginalReviewNeverReplacesRetainedOwnerWithAnAlternative() throws {
        let (manager, _) = try restoredAgainManager(intentTrack)
        defer { manager.invalidate() }
        let owner = try XCTUnwrap(manager.owners.first)
        manager.retry(ownerID: owner.id)
        let retry = try XCTUnwrap(manager.optionsRequest)
        XCTAssertFalse(retry.canAssessSong)
        XCTAssertFalse(retry.hasOneTimeAlternatives)
        manager.downloadAgain(intentTrack)
        let request = try XCTUnwrap(manager.optionsRequest)
        XCTAssertTrue(request.canAssessSong)
        XCTAssertFalse(request.hasOneTimeAlternatives)
        XCTAssertFalse(
            manager.resolveOriginalAlternative(
                requestID: request.id, options: .init(quality: .original, systemManaged: false)))
        XCTAssertEqual(manager.owners.first?.reconciliationIdentity, owner.reconciliationIdentity)
        XCTAssertNotNil(manager.pendingOriginalIntent(requestID: request.id))
    }

    func testExistingOriginalAgainRequiresFreshChoiceAndSavePreservesExclusion() throws {
        for kind in [FoundationItem.Kind.track, .album, .playlist] {
            let selected = item(intentTrack.id, kind: kind)
            let (manager, directory) = try restoredAgainManager(selected)
            defer { manager.invalidate() }
            let owner = try XCTUnwrap(manager.owners.first)
            manager.retry(ownerID: owner.id)
            let retry = try XCTUnwrap(manager.optionsRequest)
            XCTAssertNil(manager.pendingOriginalIntent(requestID: retry.id))
            manager.downloadAgain(selected)
            let request = try XCTUnwrap(manager.optionsRequest)
            XCTAssertTrue(request.requiresNewRequest)
            let intent = try XCTUnwrap(manager.pendingOriginalIntent(requestID: request.id))
            XCTAssertEqual(intent.ownerID, owner.id)
            XCTAssertEqual(intent.requestID, request.id)
            XCTAssertFalse(intent.matches(owner, library: intentLibrary()))
            var replacement = owner
            replacement.reconciliationIdentity = request.id
            XCTAssertTrue(intent.matches(replacement, library: intentLibrary()))
            XCTAssertTrue(
                manager.resolveDownloadOptions(
                    requestID: request.id, options: .init(quality: .original, systemManaged: false)
                ) { _ in true })
            XCTAssertNil(manager.pendingOriginalIntent(requestID: request.id))
            XCTAssertEqual(manager.owners.count, 1)
            XCTAssertEqual(
                manager.owners.first?.reconciliationIdentity, owner.reconciliationIdentity)
            let saved = try FoundationDownloadStorage.load(directory: directory)
            XCTAssertEqual(saved.excludedTrackIDs, [intentTrack.id])
            XCTAssertEqual(saved.owners.first?.paused, true)
            XCTAssertEqual(saved.owners.first?.systemManaged, true)
        }
    }

    func testExistingOriginalAgainExpiresOnCancellationRemovalAndHandoff() throws {
        let selected = item("00000000000000000000000000000003", kind: .playlist)
        let (manager, directory) = try restoredAgainManager(selected)
        defer { manager.invalidate() }
        let owner = try XCTUnwrap(manager.owners.first)
        func fresh() throws -> UUID {
            manager.downloadAgain(selected)
            let id = try XCTUnwrap(manager.optionsRequest?.id)
            XCTAssertNotNil(manager.pendingOriginalIntent(requestID: id))
            return id
        }
        let cancelled = try fresh()
        manager.cancel(ownerID: owner.id)
        XCTAssertNil(manager.pendingOriginalIntent(requestID: cancelled))
        let removed = try fresh()
        manager.removeSelected(ownerIDs: [], trackIDs: [intentTrack.id])
        XCTAssertNil(manager.pendingOriginalIntent(requestID: removed))
        let old = try fresh()
        let pending = try fresh()
        XCTAssertNil(manager.pendingOriginalIntent(requestID: old))
        let token = try XCTUnwrap(manager.beginAccountHandoff())
        XCTAssertNil(manager.pendingOriginalIntent(requestID: pending))
        XCTAssertTrue(manager.cancelAccountHandoff(token))
        let stale = try fresh()
        manager.remove(ownerID: owner.id)
        XCTAssertNil(manager.pendingOriginalIntent(requestID: stale))
        XCTAssertEqual(
            try FoundationDownloadStorage.load(directory: directory).excludedTrackIDs,
            [intentTrack.id])
    }

    func testExistingOriginalAgainSaveFailureRollsBackSharedEnqueueIdentity() throws {
        // Exercise the shared retained-owner enqueue path without inventing an Original permit.
        let (manager, directory) = try restoredAgainManager(intentTrack, managed: false)
        defer { manager.invalidate() }
        let owner = try XCTUnwrap(manager.owners.first)
        let target = directory.appendingPathComponent("manifest.json")
        let saved = try Data(contentsOf: target)
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        manager.downloadAgain(intentTrack)
        XCTAssertNotNil(manager.errorMessage)
        XCTAssertEqual(manager.owners.first?.reconciliationIdentity, owner.reconciliationIdentity)
        XCTAssertEqual(manager.owners.first?.state, owner.state)
        try FileManager.default.removeItem(at: target)
        try saved.write(to: target)
        manager.downloadAgain(intentTrack)
        XCTAssertNotEqual(
            manager.owners.first?.reconciliationIdentity, owner.reconciliationIdentity)
        XCTAssertEqual(manager.owners.count, 1)
        let updated = try FoundationDownloadStorage.load(directory: directory)
        XCTAssertEqual(updated.owners.first?.paused, false)
        XCTAssertFalse(updated.excludedTrackIDs?.contains(intentTrack.id) == true)
    }

    func testOriginalIntentBindsExactRequestOwnerAndCatalogWithoutAdmission() throws {
        let library = intentLibrary()
        let manager = try intentManager(library)
        defer { manager.invalidate() }
        for kind in [FoundationItem.Kind.track, .album, .playlist] {
            let selected = item(intentTrack.id, kind: kind)
            manager.download(selected)
            let request = try XCTUnwrap(manager.optionsRequest)
            let intent = try XCTUnwrap(manager.pendingOriginalIntent(requestID: request.id))
            XCTAssertEqual(intent.requestID, request.id)
            XCTAssertEqual(intent.ownerID, kind.rawValue + ":" + selected.id)
            XCTAssertEqual(intent.account, library.catalogAccountIdentity)
            XCTAssertEqual(intent.catalog, library.catalogScopeID)
            XCTAssertTrue(manager.owners.isEmpty)
            XCTAssertFalse(manager.hasPendingNativeCleanup)
            XCTAssertFalse(
                manager.resolveDownloadOptions(requestID: request.id, options: request.initial) {
                    _ in
                    XCTFail("A request snapshot is never an Original permit")
                    return true
                })
            var owner = FoundationDownloadOwner(
                id: intent.ownerID, reconciliationIdentity: intent.requestID, item: selected,
                tracks: [], state: .queued, requestedQuality: .original, systemManaged: true)
            XCTAssertTrue(intent.matches(owner, library: library))
            XCTAssertFalse(intent.matches(owner, library: library.scoped(to: "other")))
            XCTAssertFalse(
                intent.matches(
                    owner, library: intentLibrary(user: "00000000000000000000000000000003")))
            owner.requestedQuality = .aac192
            XCTAssertFalse(intent.matches(owner, library: library))
            owner.requestedQuality = .original
            owner.systemManaged = false
            XCTAssertFalse(intent.matches(owner, library: library))
            owner.systemManaged = true
            owner.item = item("00000000000000000000000000000004", kind: kind)
            XCTAssertFalse(intent.matches(owner, library: library))
            owner.item = selected
            owner.reconciliationIdentity = UUID()
            XCTAssertFalse(intent.matches(owner, library: library))
            manager.dismissDownloadOptions(requestID: request.id)
            XCTAssertNil(manager.pendingOriginalIntent(requestID: request.id))
        }
    }

    func testOriginalIntentExpiresOnReplacementRemovalOrFileSelection() throws {
        let manager = try intentManager(intentLibrary())
        defer { manager.invalidate() }
        let track = intentTrack
        manager.download(track)
        let first = try XCTUnwrap(manager.optionsRequest)
        manager.downloadAgain(track)
        let second = try XCTUnwrap(manager.optionsRequest)
        XCTAssertNil(manager.pendingOriginalIntent(requestID: first.id))
        XCTAssertNotNil(manager.pendingOriginalIntent(requestID: second.id))
        manager.removeSelected(ownerIDs: [], trackIDs: [track.id])
        XCTAssertNil(manager.pendingOriginalIntent(requestID: second.id))
        manager.download(track)
        let excluded = try XCTUnwrap(manager.optionsRequest)
        XCTAssertNil(manager.pendingOriginalIntent(requestID: excluded.id))
        manager.downloadAgain(track)
        let fresh = try XCTUnwrap(manager.optionsRequest)
        XCTAssertNotNil(manager.pendingOriginalIntent(requestID: fresh.id))
        XCTAssertTrue(
            manager.resolveDownloadOptions(
                requestID: fresh.id, options: .init(quality: .original, systemManaged: false)
            ) { _ in
                XCTAssertNil(manager.pendingOriginalIntent(requestID: fresh.id))
                return true
            })
        XCTAssertNil(manager.pendingOriginalIntent(requestID: fresh.id))
        XCTAssertEqual(manager.owners.first?.systemManaged, false)
        XCTAssertNotEqual(manager.owners.first?.reconciliationIdentity, fresh.id)
    }

    func testOriginalIntentRejectsForeignSourcesUnavailableScopeAndHandoff() throws {
        let library = intentLibrary()
        let wrong = try intentManager(library, scope: "foreign")
        let unavailable = try intentManager(library.scoped(to: nil, available: false))
        let manager = try intentManager(library)
        defer {
            wrong.invalidate()
            unavailable.invalidate()
            manager.invalidate()
        }
        for rejected in [wrong, unavailable] {
            rejected.download(intentTrack)
            let pending = try XCTUnwrap(rejected.optionsRequest)
            XCTAssertNil(rejected.pendingOriginalIntent(requestID: pending.id))
        }
        var foreign = intentTrack
        foreign.catalogSource = .local(sourceID: UUID())
        manager.download(foreign)
        let rejected = try XCTUnwrap(manager.optionsRequest)
        XCTAssertNil(manager.pendingOriginalIntent(requestID: rejected.id))
        manager.download(intentTrack)
        let request = try XCTUnwrap(manager.optionsRequest)
        XCTAssertNotNil(manager.pendingOriginalIntent(requestID: request.id))
        let token = try XCTUnwrap(manager.beginAccountHandoff())
        XCTAssertNil(manager.pendingOriginalIntent(requestID: request.id))
        XCTAssertTrue(manager.rebindSameAccountLibrary(library.scoped(to: "changed"), token: token))
        XCTAssertTrue(manager.commitSameAccountRebind(token))
        XCTAssertNil(manager.pendingOriginalIntent(requestID: request.id))
        manager.download(intentTrack)
        let fresh = try XCTUnwrap(manager.optionsRequest)
        XCTAssertEqual(
            manager.pendingOriginalIntent(requestID: fresh.id)?.catalog,
            library.scoped(to: "changed").catalogScopeID)
        manager.invalidate()
        XCTAssertNil(manager.pendingOriginalIntent(requestID: fresh.id))
    }

    func testOriginalIntentRestoredCollectionCannotClearExclusionsOrExpand() async throws {
        let track = intentTrack
        let playlist = item("00000000000000000000000000000003", kind: .playlist)
        let storage = try root()
        let directory = FoundationDownloadStorage.directory(scope: "cold", root: storage)
        let ownerID = "playlist:" + playlist.id
        var manifest = FoundationDownloadManifest()
        manifest.owners = [
            .init(
                id: ownerID, item: .init(playlist), tracks: [], paused: false, expanded: false,
                reacquiresExcludedTracks: true, systemManaged: true)
        ]
        manifest.excludedTrackIDs = [track.id]
        try FoundationDownloadStorage.prepare(directory)
        try FoundationDownloadStorage.save(manifest, directory: directory)
        let library = DownloadsLibrary(tracks: [track])
        let manager = FoundationDownloads(
            scope: "cold", library: library, root: storage,
            transfer: { _, _, _, _ in XCTFail("Restored a file grant") },
            monitorConnectivity: false, nativeTransfer: intentOnlyNativeTransfer)
        defer { manager.invalidate() }
        manager.updateConnectivity(isAllowed: true)
        try await waitUntil { manager.owners.first?.state == .failed }
        let offsets = await library.playlistOffsets
        XCTAssertTrue(offsets.isEmpty)
        let saved = try FoundationDownloadStorage.load(directory: directory)
        XCTAssertEqual(saved.excludedTrackIDs, [track.id])
        XCTAssertEqual(saved.owners.first?.expanded, false)
        XCTAssertTrue(saved.files.isEmpty)
        XCTAssertFalse(manager.hasPendingNativeCleanup)
        manager.retry(ownerID: ownerID)
        let retry = try XCTUnwrap(manager.optionsRequest)
        XCTAssertTrue(retry.requiresNewRequest)
        XCTAssertNil(manager.pendingOriginalIntent(requestID: retry.id))
    }

    private final class ChoiceState {
        var options = FoundationDownloadOptions(quality: .original, systemManaged: true)
        var visible = true
    }

    private func choiceManager(
        _ state: ChoiceState, tracks: [FoundationItem], scope: String = "choice",
        storage: URL? = nil
    ) throws -> FoundationDownloads {
        let directory = try storage ?? root()
        return FoundationDownloads(
            scope: scope, library: DownloadsLibrary(tracks: tracks), root: directory,
            transfer: transfer, monitorConnectivity: false,
            requestedQuality: { state.options.quality },
            systemManagedDownloads: { state.options.systemManaged },
            nativeTransfer: intentOnlyNativeTransfer,
            projectTracks: { items, _ in state.visible ? items : [] })
    }

    func testPendingChoiceDoesNotRetryOwnerAddedWhileChoosing() throws {
        let track = item("superseded-choice")
        let state = ChoiceState()
        let manager = try choiceManager(state, tracks: [track])
        defer { manager.invalidate() }
        manager.downloadAgain(track)
        let request = try XCTUnwrap(manager.optionsRequest)
        state.options = .init(quality: .aac128, systemManaged: false)
        manager.download(track)
        let owner = try XCTUnwrap(manager.owners.first)
        manager.cancel(ownerID: owner.id)
        XCTAssertFalse(
            manager.resolveDownloadOptions(
                requestID: request.id, options: .init(quality: .original, systemManaged: false)
            ) { _ in
                XCTFail("Stale choice must not reach preference writer")
                return true
            })
        XCTAssertNil(manager.optionsRequest)
        XCTAssertEqual(manager.owners.first?.state, .cancelled)
        XCTAssertEqual(manager.owners.first?.reconciliationIdentity, owner.reconciliationIdentity)
        XCTAssertEqual(manager.owners.first?.requestedQuality, .aac128)
    }

    func testPendingChoicePinsSelectionAcrossPublishedDefaultChanges() throws {
        for again in [false, true] {
            let track = item("pinned-choice")
            let state = ChoiceState()
            let manager = try choiceManager(state, tracks: [track])
            defer { manager.invalidate() }
            if again { manager.downloadAgain(track) } else { manager.download(track) }
            let request = try XCTUnwrap(manager.optionsRequest)
            let selected = FoundationDownloadOptions(quality: .aac192, systemManaged: true)
            XCTAssertTrue(
                manager.resolveDownloadOptions(requestID: request.id, options: selected) { pair in
                    XCTAssertEqual(pair, selected)
                    state.options = .init(quality: .original, systemManaged: false)
                    manager.download(track)
                    manager.downloadAgain(track)
                    XCTAssertTrue(manager.owners.isEmpty)
                    return true
                })
            XCTAssertEqual(manager.owners.count, 1)
            XCTAssertEqual(manager.owners.first?.requestedQuality, selected.quality)
            XCTAssertEqual(manager.owners.first?.systemManaged, selected.systemManaged)
            XCTAssertNil(manager.optionsRequest)
        }
    }

    func testPendingChoiceReentrantSavePreservesReplacementRequest() throws {
        let first = item("pending-first")
        let second = item("pending-second")
        let manager = try choiceManager(ChoiceState(), tracks: [first, second])
        defer { manager.invalidate() }
        manager.download(first)
        let request = try XCTUnwrap(manager.optionsRequest)
        let selected = FoundationDownloadOptions(quality: .original, systemManaged: false)
        XCTAssertFalse(
            manager.resolveDownloadOptions(requestID: request.id, options: selected) { pair in
                XCTAssertFalse(
                    manager.resolveDownloadOptions(requestID: request.id, options: pair) { _ in
                        XCTFail("Request is already being resolved")
                        return true
                    })
                manager.download(second)
                return true
            })
        XCTAssertEqual(manager.optionsRequest?.item.id, second.id)
        XCTAssertTrue(manager.owners.isEmpty)
    }

    func testPendingChoiceRechecksProjectionDismissalAndAccountAfterWrite() throws {
        let track = item("choice-account")
        let state = ChoiceState()
        let manager = try choiceManager(state, tracks: [track])
        defer { manager.invalidate() }
        let pair = FoundationDownloadOptions(quality: .original, systemManaged: false)
        manager.download(track)
        let request = try XCTUnwrap(manager.optionsRequest)
        state.visible = false
        XCTAssertFalse(
            manager.resolveDownloadOptions(requestID: request.id, options: pair) { _ in
                XCTFail("Hidden track is no longer eligible")
                return true
            })
        XCTAssertNil(manager.optionsRequest)
        state.visible = true
        manager.download(track)
        let projected = try XCTUnwrap(manager.optionsRequest)
        XCTAssertFalse(
            manager.resolveDownloadOptions(requestID: projected.id, options: pair) { _ in
                state.visible = false
                return true
            })
        XCTAssertNil(manager.optionsRequest)
        state.visible = true
        manager.download(track)
        let dismissed = try XCTUnwrap(manager.optionsRequest)
        XCTAssertFalse(
            manager.resolveDownloadOptions(requestID: dismissed.id, options: pair) { _ in
                manager.dismissDownloadOptions(requestID: dismissed.id)
                return true
            })
        manager.download(track)
        let retired = try XCTUnwrap(manager.optionsRequest)
        XCTAssertFalse(
            manager.resolveDownloadOptions(requestID: retired.id, options: pair) { _ in
                XCTAssertNotNil(manager.beginAccountHandoff())
                return true
            })
        XCTAssertNil(manager.optionsRequest)
        XCTAssertTrue(manager.owners.isEmpty)
    }

    func testPendingChoiceCannotClearNewerRepeatedOrUnknownMemberRemoval() throws {
        let track = item("choice-removed")
        let storage = try root()
        let manager = try choiceManager(ChoiceState(), tracks: [track], storage: storage)
        defer { manager.invalidate() }
        let directory = FoundationDownloadStorage.directory(scope: "choice", root: storage)
        let pair = FoundationDownloadOptions(quality: .original, systemManaged: false)
        manager.removeSelected(ownerIDs: [], trackIDs: [track.id])
        manager.downloadAgain(track)
        let repeated = try XCTUnwrap(manager.optionsRequest)
        XCTAssertFalse(
            manager.resolveDownloadOptions(requestID: repeated.id, options: pair) { _ in
                manager.removeSelected(ownerIDs: [], trackIDs: [track.id])
                return true
            })
        manager.downloadAgain(item("choice-list", kind: .playlist))
        let collection = try XCTUnwrap(manager.optionsRequest)
        manager.removeSelected(ownerIDs: [], trackIDs: [track.id])
        XCTAssertFalse(
            manager.resolveDownloadOptions(requestID: collection.id, options: pair) { _ in
                XCTFail("New removal supersedes unknown membership")
                return true
            })
        manager.downloadAgain(track)
        let fresh = try XCTUnwrap(manager.optionsRequest)
        manager.removeSelected(ownerIDs: [], trackIDs: ["other"])
        XCTAssertEqual(manager.optionsRequest?.id, fresh.id)
        XCTAssertTrue(manager.owners.isEmpty)
        XCTAssertEqual(
            try FoundationDownloadStorage.load(directory: directory).excludedTrackIDs,
            [track.id, "other"])
    }

    func testPendingChoiceRequiresSameLegacyOwnerAfterBulkRemoval() throws {
        let storage = try root()
        let track = item("legacy-choice")
        let directory = FoundationDownloadStorage.directory(scope: "legacy", root: storage)
        var manifest = FoundationDownloadManifest()
        manifest.owners = [
            .init(
                id: "track:" + track.id, item: .init(track), tracks: [.init(track)], paused: true,
                expanded: true, requestedQuality: .original, systemManaged: true)
        ]
        try FoundationDownloadStorage.prepare(directory)
        try FoundationDownloadStorage.save(manifest, directory: directory)
        let manager = try choiceManager(
            ChoiceState(), tracks: [track], scope: "legacy", storage: storage)
        defer { manager.invalidate() }
        let id = try XCTUnwrap(manager.owners.first?.id)
        manager.retry(ownerID: id)
        let request = try XCTUnwrap(manager.optionsRequest)
        XCTAssertTrue(request.requiresNewRequest)
        manager.removeSelected(ownerIDs: [id], trackIDs: [])
        XCTAssertFalse(
            manager.resolveDownloadOptions(
                requestID: request.id, options: .init(quality: .original, systemManaged: false)
            ) { _ in
                XCTFail("Removed owner must not write new preferences")
                return true
            })
        XCTAssertNil(manager.optionsRequest)
        XCTAssertTrue(manager.owners.isEmpty)
    }

    func testDownloadAgainConflictPreservesExclusionUntilExplicitResolution() throws {
        let name = "DownloadAgainOptions-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("original", forKey: FoundationPlaybackPreferences.downloadQualityKey)
        defaults.set(true, forKey: FoundationPlaybackPreferences.systemManagedDownloadsKey)
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        let track = item("excluded-choice")
        let storageRoot = try root()
        let directory = FoundationDownloadStorage.directory(
            scope: "again-choice", root: storageRoot)
        var manifest = FoundationDownloadManifest()
        manifest.excludedTrackIDs = [track.id]
        try FoundationDownloadStorage.prepare(directory)
        try FoundationDownloadStorage.save(manifest, directory: directory)
        let manager = FoundationDownloads(
            scope: "again-choice", library: DownloadsLibrary(tracks: [track]), root: storageRoot,
            transfer: transfer, monitorConnectivity: false,
            requestedQuality: { preferences.downloadQuality },
            systemManagedDownloads: { preferences.systemManagedDownloads })
        defer { manager.invalidate() }
        manager.downloadAgain(track)
        XCTAssertTrue(manager.owners.isEmpty)
        XCTAssertEqual(
            try FoundationDownloadStorage.load(directory: directory).excludedTrackIDs, [track.id])
        let request = try XCTUnwrap(manager.optionsRequest)
        XCTAssertTrue(
            manager.resolveDownloadOptions(
                requestID: request.id, options: .init(quality: .original, systemManaged: false)
            ) { preferences.applyDownloadOptions($0, systemManagementAvailable: true) })
        XCTAssertEqual(manager.owners.first?.requestedQuality, .original)
        XCTAssertEqual(manager.owners.first?.systemManaged, false)
        XCTAssertFalse(
            try FoundationDownloadStorage.load(directory: directory).excludedTrackIDs?.contains(
                track.id) ?? false)
    }

    func testDownloadOptionsCancelReacquisitionAndRetiredAccountCannotResumeOrWrite() throws {
        let name = "DownloadOptionsAccount-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("original", forKey: FoundationPlaybackPreferences.downloadQualityKey)
        defaults.set(true, forKey: FoundationPlaybackPreferences.systemManagedDownloadsKey)
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        let track = item("blocked-again")
        let manager = FoundationDownloads(
            scope: "options-retired", library: DownloadsLibrary(tracks: [track]), root: try root(),
            transfer: transfer, monitorConnectivity: false,
            requestedQuality: { preferences.downloadQuality },
            systemManagedDownloads: { preferences.systemManagedDownloads })
        defer { manager.invalidate() }
        manager.downloadAgain(track)
        XCTAssertTrue(manager.owners.isEmpty)
        let cancelled = try XCTUnwrap(manager.optionsRequest)
        manager.dismissDownloadOptions(requestID: cancelled.id)
        XCTAssertTrue(preferences.systemManagedDownloads)
        manager.downloadAgain(track)
        let request = try XCTUnwrap(manager.optionsRequest)
        manager.dismissDownloadOptions(requestID: cancelled.id)
        XCTAssertEqual(
            manager.optionsRequest?.id, request.id, "Stale dismissal preserves new choice")
        XCTAssertFalse(
            manager.resolveDownloadOptions(
                requestID: request.id, options: .init(quality: .original, systemManaged: true)
            ) { _ in
                XCTFail("Unsupported pair cannot reach the writer")
                return true
            })
        let token = try XCTUnwrap(manager.beginAccountHandoff())
        XCTAssertNil(manager.optionsRequest)
        XCTAssertFalse(
            manager.resolveDownloadOptions(
                requestID: request.id, options: .init(quality: .original, systemManaged: false)
            ) { _ in
                XCTFail("Retiring account cannot change app preferences")
                return true
            })
        XCTAssertTrue(manager.accountHandoffIsCurrent(token))
        manager.invalidate()
        XCTAssertFalse(
            manager.resolveDownloadOptions(
                requestID: request.id, options: .init(quality: .aac320, systemManaged: true)
            ) { _ in
                XCTFail("Stale account cannot change app preferences")
                return true
            })
        XCTAssertTrue(preferences.systemManagedDownloads)
        XCTAssertTrue(manager.owners.isEmpty)
    }

    #if os(macOS)
        func testMacExternalAACSystemStorageRequiresExplicitFileChoiceBeforeAdmission() async throws
        {
            let name = "MacDownloadOptions-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            defaults.set("aac192", forKey: FoundationPlaybackPreferences.downloadQualityKey)
            defaults.set(true, forKey: FoundationPlaybackPreferences.systemManagedDownloadsKey)
            let preferences = FoundationPlaybackPreferences(defaults: defaults)
            let track = item("mac-aac-choice")
            let library = DownloadsLibrary(tracks: [track])
            let storageRoot = try root()
            let scope = "mac-aac-choice"
            let manager = FoundationDownloads(
                scope: scope, library: library, root: storageRoot,
                transfer: { _, _, _, _ in XCTFail("No file fallback before consent") },
                monitorConnectivity: false,
                convertedTransfer: { _, _, _, _ in
                    XCTFail("No AAC file conversion before consent")
                    throw FoundationDownloadError.response
                }, requestedQuality: { preferences.downloadQuality },
                systemManagedDownloads: { preferences.systemManagedDownloads })
            defer { manager.invalidate() }
            manager.updateConnectivity(isAllowed: true)
            manager.download(track)
            XCTAssertTrue(manager.owners.isEmpty)
            let request = try XCTUnwrap(manager.optionsRequest)
            XCTAssertEqual(request.initial, .init(quality: .aac192, systemManaged: true))
            let nativeReads = await library.nativeProposalIDs
            let sourceReads = await library.downloadSourceIDs
            XCTAssertTrue(nativeReads.isEmpty)
            XCTAssertTrue(sourceReads.isEmpty)
            let directory = FoundationDownloadStorage.directory(scope: scope, root: storageRoot)
            XCTAssertTrue(try FoundationDownloadStorage.load(directory: directory).owners.isEmpty)
            manager.dismissDownloadOptions(requestID: request.id)
            XCTAssertEqual(preferences.downloadQuality, .aac192)
            XCTAssertTrue(preferences.systemManagedDownloads)
            manager.downloadAgain(track)
            XCTAssertTrue(manager.owners.isEmpty)
            let retryChoice = try XCTUnwrap(manager.optionsRequest)
            XCTAssertFalse(
                manager.resolveDownloadOptions(
                    requestID: retryChoice.id, options: .init(quality: .aac192, systemManaged: true)
                ) { _ in
                    XCTFail("Unavailable Mac native route cannot reach preference writer")
                    return true
                })
            manager.updateConnectivity(isAllowed: false)
            XCTAssertTrue(
                manager.resolveDownloadOptions(
                    requestID: retryChoice.id,
                    options: .init(quality: .aac192, systemManaged: false)
                ) { preferences.applyDownloadOptions($0, systemManagementAvailable: false) })
            XCTAssertEqual(manager.owners.first?.requestedQuality, .aac192)
            XCTAssertEqual(manager.owners.first?.systemManaged, false)
            XCTAssertEqual(preferences.downloadQuality, .aac192)
            XCTAssertFalse(preferences.systemManagedDownloads)
            XCTAssertNil(manager.optionsRequest)

            let legacyScope = "mac-aac-legacy-choice"
            let legacyDirectory = FoundationDownloadStorage.directory(
                scope: legacyScope, root: storageRoot)
            var manifest = FoundationDownloadManifest()
            manifest.owners = [
                .init(
                    id: "track:" + track.id, item: .init(track), tracks: [.init(track)],
                    paused: true, expanded: true, requestedQuality: .aac128, systemManaged: true)
            ]
            try FoundationDownloadStorage.prepare(legacyDirectory)
            try FoundationDownloadStorage.save(manifest, directory: legacyDirectory)
            let legacy = FoundationDownloads(
                scope: legacyScope, library: library, root: storageRoot,
                transfer: transfer, monitorConnectivity: false)
            defer { legacy.invalidate() }
            legacy.retry(ownerID: "track:" + track.id)
            XCTAssertTrue(try XCTUnwrap(legacy.optionsRequest).requiresNewRequest)
            XCTAssertEqual(legacy.owners.first?.requestedQuality, .aac128)
            XCTAssertEqual(legacy.owners.first?.systemManaged, true)
        }
    #endif

    #if os(macOS)
        /// Opt-in mounted-volume test. The coordinator creates only a disposable 128 MiB
        /// APFS image; no phone or host filesystem is filled and no error is injected.
        func testActualAPFSOutOfSpacePreservesDownloadsAndRecoversAfterFreeingSpace() async throws {
            let environment = ProcessInfo.processInfo.environment
            guard let path = environment["VELACANTO_PRESSURE_VOLUME"],
                let token = environment["VELACANTO_PRESSURE_TOKEN"],
                let volumeID = environment["VELACANTO_PRESSURE_UUID"]
            else {
                throw XCTSkip(
                    "Run explicitly with scripts/run-storage-pressure-test.py; requires an isolated APFS image"
                )
            }
            guard
                Bundle.main.bundleIdentifier == "com.chameleonenterprise.velacanto.isolationtesting"
            else {
                XCTFail("Pressure test requires the disposable isolation host")
                return
            }
            let volume = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
            let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
            guard
                volume.pathComponents.starts(
                    with: home.appendingPathComponent("tmp").resolvingSymlinksInPath()
                        .pathComponents),
                volume.lastPathComponent == "volume",
                try String(
                    contentsOf: volume.appendingPathComponent("fixture-token"), encoding: .utf8)
                    == token
            else {
                XCTFail("Unrecognized pressure fixture mount")
                return
            }
            let first = try ActualStoragePressureFixture.snapshot(volume)
            let parent = try ActualStoragePressureFixture.snapshot(
                volume.deletingLastPathComponent())
            guard first.capacity <= 128 * 1_024 * 1_024, first.capacity > 0,
                first.device != parent.device, first.apfs,
                parent.available >= 2 * 1_024 * 1_024 * 1_024,
                try volume.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString?
                    .lowercased() == volumeID.lowercased()
            else {
                XCTFail("Pressure fixture is not the bounded isolated APFS volume")
                return
            }
            let storageRoot = volume.appendingPathComponent("downloads")
            let scope = "actual-filesystem-pressure"
            let directory = FoundationDownloadStorage.directory(scope: scope, root: storageRoot)
            try FoundationDownloadStorage.prepare(directory)
            let retained = item("retained")
            let incoming = item("incoming")
            let retainedURL = directory.appendingPathComponent("retained.mp3")
            let retainedBytes = Data("verified retained audio".utf8)
            try retainedBytes.write(to: retainedURL)
            try FoundationDownloadStorage.protect(retainedURL)
            let stored = FoundationStoredDownloadItem(retained)
            var manifest = FoundationDownloadManifest()
            manifest.owners = [
                .init(
                    id: "track:" + retained.id, item: stored, tracks: [stored], paused: true,
                    expanded: true)
            ]
            manifest.files[retained.id] = .init(
                name: retainedURL.lastPathComponent, bytes: Int64(retainedBytes.count),
                digest: try FoundationDownloadStorage.digest(retainedURL))
            try FoundationDownloadStorage.save(manifest, directory: directory)
            let gate = DownloadGate()
            let attempts = NativeDownloadVerificationFixture()
            let failure = ActualStoragePressureFixture.WriteEvidence()
            let manager = FoundationDownloads(
                scope: scope, library: DownloadsLibrary(tracks: [retained, incoming]),
                root: storageRoot,
                transfer: { _, target, _, _ in
                    attempts.recordVerification()
                    if attempts.verifications == 1 { await gate.wait() }
                    do {
                        try Data(repeating: 0x7b, count: 2 * 1_024 * 1_024).write(to: target)
                    } catch {
                        failure.record(error)
                        throw error
                    }
                }, monitorConnectivity: false)
            let filler = volume.appendingPathComponent("pressure-filler")
            addTeardownBlock { @MainActor in
                try? FileManager.default.removeItem(at: filler)
                await gate.resume()
                manager.invalidate()
                try await self.waitForFixtureWork("actual pressure owner", manager: manager) {
                    await manager.retireOwnedFixtureTasksForTesting()
                }
            }
            try await waitUntil { !manager.isLoading }
            XCTAssertTrue(manager.isReady(retained))
            manager.updateConnectivity(isAllowed: true)
            manager.download(incoming)
            guard await gate.waitForStart() else {
                XCTFail("Local transfer did not reach pressure gate")
                return
            }
            let savedBefore = try Data(
                contentsOf: directory.appendingPathComponent("manifest.json"))
            let fill = try await Task.detached(priority: .utility) {
                try ActualStoragePressureFixture.fill(filler)
            }.value
            XCTAssertEqual(
                fill.errno, ENOSPC, "Require real kernel ENOSPC, not a synthetic failure")
            XCTAssertLessThanOrEqual(fill.bytes, 128 * 1_024 * 1_024)
            var attempted = try FoundationDownloadStorage.load(directory: directory)
            attempted.excludedTrackIDs = ["must-not-publish"]
            do {
                try FoundationDownloadStorage.save(attempted, directory: directory)
                XCTFail("Production atomic manifest writer must fail on the exhausted volume")
            } catch {
                XCTAssertTrue(ActualStoragePressureFixture.isOutOfSpace(error))
            }
            XCTAssertEqual(
                try Data(contentsOf: directory.appendingPathComponent("manifest.json")), savedBefore
            )
            await gate.resume()
            try await waitUntil {
                manager.owners.first(where: { $0.id == "track:" + incoming.id })?.state == .failed
            }
            XCTAssertTrue(failure.outOfSpace)
            XCTAssertFalse(manager.isReady(incoming))
            XCTAssertNotNil(manager.errorMessage)
            XCTAssertTrue(manager.isReady(retained))
            XCTAssertEqual(try Data(contentsOf: retainedURL), retainedBytes)
            XCTAssertNil(
                try FoundationDownloadStorage.load(directory: directory).files[incoming.id])
            let exhausted = try ActualStoragePressureFixture.snapshot(volume)
            try FileManager.default.removeItem(at: filler)
            let recovered = try ActualStoragePressureFixture.snapshot(volume)
            XCTAssertGreaterThan(recovered.available, exhausted.available)
            manager.retry(ownerID: "track:" + incoming.id)
            try await waitUntil { manager.isReady(incoming) }
            XCTAssertTrue(manager.isReady(retained))
            XCTAssertEqual(attempts.verifications, 2)
            XCTAssertEqual(try Data(contentsOf: retainedURL), retainedBytes)
            let final = try FoundationDownloadStorage.load(directory: directory)
            XCTAssertNotNil(final.files[incoming.id])
            XCTAssertEqual(final.files[retained.id]?.digest, manifest.files[retained.id]?.digest)
            XCTAssertEqual(final.files[retained.id]?.name, manifest.files[retained.id]?.name)
            XCTAssertEqual(final.files[retained.id]?.bytes, manifest.files[retained.id]?.bytes)
            let report: [String: Any] = [
                "platform": "macOS-isolated-APFS", "physicalIOSPressure": false,
                "capacityBytes": first.capacity, "initialAvailableBytes": first.available,
                "fillerBytes": fill.bytes, "fillerErrno": fill.errno,
                "fillerMilliseconds": fill.milliseconds,
                "exhaustedAvailableBytes": exhausted.available,
                "recoveredAvailableBytes": recovered.available,
                "transferOutOfSpace": failure.outOfSpace,
                "attempts": attempts.verifications,
            ]
            let attachment = XCTAttachment(
                data: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
                uniformTypeIdentifier: "public.json")
            attachment.name = "Actual isolated filesystem pressure metrics"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    #endif

    #if os(iOS)
        /// Coordinator-only opt-in on the designated disposable physical iPhone.
        /// The open, unlinked filler is automatically reclaimed if this process dies.
        func testPhysicalIOSGlobalStoragePressureAwaitingCoordinatorRelease() async throws {
            #if targetEnvironment(simulator)
                throw XCTSkip("Real device global-pressure check; never run on Simulator")
            #else
                let environment = ProcessInfo.processInfo.environment
                guard let mode = environment["VELACANTO_PHYSICAL_PRESSURE_MODE"] else {
                    throw XCTSkip("Explicit spare-device controller is required")
                }
                guard
                    Bundle.main.bundleIdentifier
                        == "com.chameleonenterprise.velacanto.isolationtesting",
                    PhysicalIOSStoragePressure.machine() == "iPhone14,4",
                    ["measure", "fill"].contains(mode)
                else {
                    XCTFail("Physical pressure host/device fence failed")
                    return
                }
                let initial = try PhysicalIOSStoragePressure.snapshot()
                guard initial.capacity > 0, initial.capacity <= 128 * 1_024 * 1_024 * 1_024 else {
                    XCTFail("Unexpected device capacity")
                    return
                }
                PhysicalIOSStoragePressure.report(stage: "measured", snapshot: initial)
                if mode == "measure" { return }
                guard
                    environment["VELACANTO_DISPOSABLE_DEVICE_PRESSURE"] == "explicitly-authorized",
                    let token = environment["VELACANTO_PHYSICAL_PRESSURE_TOKEN"],
                    UUID(uuidString: token) != nil,
                    let requestedCeiling = UInt64(
                        environment["VELACANTO_PHYSICAL_PRESSURE_CEILING"] ?? ""),
                    requestedCeiling > 0, requestedCeiling <= initial.capacity
                else {
                    XCTFail("Missing explicit bounded physical pressure authorization")
                    return
                }
                // The first bounded run reclaimed 1.2288 GB and statfs moved in
                // 409.6 MB steps. Calibrate this resource workload once at admission;
                // never expand the budget while filling or exceed the controller cap.
                let ceiling = min(
                    requestedCeiling,
                    min(initial.capacity, initial.available + 2 * 1_024 * 1_024 * 1_024))
                PhysicalIOSStoragePressure.report(
                    stage: "admitted", snapshot: initial,
                    writeCeilingBytes: ceiling, requestedCeilingBytes: requestedCeiling)
                let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(
                    "VelaCantoPhysicalPressure-" + token)
                guard !FileManager.default.fileExists(atPath: fixture.path) else {
                    XCTFail("Refuse existing pressure fixture")
                    return
                }
                try FileManager.default.createDirectory(
                    at: fixture, withIntermediateDirectories: false)
                defer { try? FileManager.default.removeItem(at: fixture) }
                let control = fixture.appendingPathComponent("control")
                try FileManager.default.createDirectory(
                    at: control, withIntermediateDirectories: false)
                let reserve = fixture.appendingPathComponent("reserve")
                try Data(repeating: 0x7c, count: 256 * 1_024).write(to: reserve)
                let filler = fixture.appendingPathComponent("filler")
                let descriptor = filler.path.withCString {
                    open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
                }
                guard descriptor >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                var descriptorOpen = true
                defer { if descriptorOpen { close(descriptor) } }
                guard filler.path.withCString({ unlink($0) }) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                let task = Task.detached(priority: .utility) {
                    try PhysicalIOSStoragePressure.fill(descriptor, ceiling: ceiling)
                }
                let filled = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
                guard filled.code == ENOSPC else {
                    XCTFail("Pressure requires an actual kernel ENOSPC")
                    return
                }
                // Only this preallocated fixture reserve is freed; report the resulting
                // actual free bytes rather than claiming the volume is still exactly full.
                try FileManager.default.removeItem(at: reserve)
                let pressured = try PhysicalIOSStoragePressure.snapshot()
                PhysicalIOSStoragePressure.report(
                    stage: "ready", snapshot: pressured,
                    bytes: filled.bytes, error: filled.code, milliseconds: filled.milliseconds)
                let release = control.appendingPathComponent("release")
                let deadline = ContinuousClock.now.advanced(by: .seconds(180))
                while true {
                    try Task.checkCancellation()
                    if (try? String(contentsOf: release, encoding: .utf8)) == token { break }
                    guard ContinuousClock.now < deadline else {
                        XCTFail("Coordinator release deadline exceeded; closing anonymous filler")
                        return
                    }
                    // Bounded external-controller acknowledgement. Foregrounding the
                    // isolation host resumes this task if the OS suspended it.
                    try await Task.sleep(for: .milliseconds(250))
                }
                close(descriptor)
                descriptorOpen = false
                var recovered = try PhysicalIOSStoragePressure.snapshot()
                let recoveryDeadline = ContinuousClock.now.advanced(by: .seconds(10))
                while recovered.available <= pressured.available,
                    ContinuousClock.now < recoveryDeadline
                {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .milliseconds(250))
                    recovered = try PhysicalIOSStoragePressure.snapshot()
                }
                XCTAssertGreaterThan(recovered.available, pressured.available)
                PhysicalIOSStoragePressure.report(
                    stage: "released", snapshot: recovered,
                    bytes: filled.bytes, error: filled.code, milliseconds: filled.milliseconds)
            #endif
        }
    #endif

    func testNativeOutOfSpaceFailurePersistsPausedIntentWithoutFalseReady() async throws {
        // Inject an error; this does not fill storage or exercise an AVAssetDownloadTask.
        let storageRoot = try root()
        let scope = "synthetic-native-space-failure"
        let track = item("native-space-failure")
        let library = DownloadsLibrary(tracks: [track])
        let manager = FoundationDownloads(
            scope: scope, library: library, root: storageRoot,
            transfer: { _, _, _, _ in XCTFail("Native failure must not fall back to Original") },
            monitorConnectivity: false,
            convertedTransfer: { _, _, _, _ in
                XCTFail("Native failure must not fall back to converted file transport")
                throw FoundationDownloadError.response
            },
            requestedQuality: { .aac192 }, systemManagedDownloads: { true },
            nativeTransfer: { proposal, _, _, progress in
                XCTAssertEqual(proposal.plan.quality, .aac192)
                progress(1024, nil)
                throw CocoaError(.fileWriteOutOfSpace)
            })
        defer { manager.invalidate() }
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        try await waitUntil { manager.owners.first?.state == .failed }
        guard manager.owners.first?.state == .failed else { return }
        XCTAssertFalse(manager.isReady(track))
        XCTAssertNil(manager.owners.first?.activeTrackProgress)
        XCTAssertEqual(
            manager.errorMessage,
            "The download could not finish. Check connectivity and available storage, then retry.")
        let directory = FoundationDownloadStorage.directory(scope: scope, root: storageRoot)
        let saved = try FoundationDownloadStorage.load(directory: directory)
        XCTAssertNil(saved.files[track.id])
        XCTAssertEqual(saved.owners.first?.requestedQuality, .aac192)
        XCTAssertEqual(saved.owners.first?.systemManaged, true)
        XCTAssertEqual(saved.owners.first?.paused, true)
        XCTAssertTrue(saved.nativePendingSessions?.isEmpty ?? true)
        manager.invalidate()

        let restored = FoundationDownloads(
            scope: scope, library: library, root: storageRoot,
            transfer: { _, _, _, _ in throw FoundationDownloadError.response },
            monitorConnectivity: false, requestedQuality: { .aac320 },
            nativeTransfer: { _, _, _, _ in throw FoundationDownloadError.response })
        defer { restored.invalidate() }
        try await waitUntil { !restored.isLoading }
        guard !restored.isLoading else { return }
        restored.updateConnectivity(isAllowed: true)
        // This checks the restored state now; it does not prove future non-reacquisition.
        XCTAssertFalse(restored.isReady(track))
        XCTAssertEqual(restored.owners.first?.state, .cancelled)
        XCTAssertEqual(restored.owners.first?.requestedQuality, .aac192)
        XCTAssertEqual(restored.owners.first?.systemManaged, true)
    }

    func testPrivateReceiptBindingRejectsCopiedContentAtWrongResource() throws {
        let directory = try root()
        try FoundationDownloadStorage.prepare(directory)
        let identifier =
            "dev.novoluxor.velacanto.offline." + directory.lastPathComponent + "."
            + UUID().uuidString
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: identifier)
        try store.reserve(taskIdentifier: 1)
        let copiedDirectory = try root()
        let copied = copiedDirectory.appendingPathComponent(store.receiptURL.lastPathComponent)
        try FileManager.default.copyItem(at: store.receiptURL, to: copied)
        XCTAssertEqual(try Data(contentsOf: copied), try Data(contentsOf: store.receiptURL))
        let identity = FoundationManagedPackageMetadata.comparison(
            try FoundationManagedPackageMetadata.resources(store.receiptURL),
            try FoundationManagedPackageMetadata.resources(copied))
        XCTAssertEqual(identity.file, .different)
        XCTAssertThrowsError(
            try FoundationNativeAllocationStore.existingReceipt(at: copied, directory: directory))
        let linkedDirectory = try root()
        let linked = linkedDirectory.appendingPathComponent(store.receiptURL.lastPathComponent)
        try FileManager.default.linkItem(at: store.receiptURL, to: linked)
        let linkedIdentity = FoundationManagedPackageMetadata.comparison(
            try FoundationManagedPackageMetadata.resources(store.receiptURL),
            try FoundationManagedPackageMetadata.resources(linked))
        XCTAssertEqual(linkedIdentity.file, .equal)
        XCTAssertEqual(linkedIdentity.volume, .equal)
        XCTAssertThrowsError(
            try FoundationNativeAllocationStore.existingReceipt(at: linked, directory: directory))
        let wrongName = directory.appendingPathComponent("native-receipt-wrong-hash.json")
        try FileManager.default.copyItem(at: store.receiptURL, to: wrongName)
        XCTAssertEqual(try Data(contentsOf: wrongName), try Data(contentsOf: store.receiptURL))
        XCTAssertThrowsError(
            try FoundationNativeAllocationStore.existingReceipt(at: wrongName, directory: directory)
        )
        XCTAssertNoThrow(
            try FoundationNativeAllocationStore.existingReceipt(
                at: store.receiptURL, directory: directory))
        // Rejected copies must not retire the owned receipt.
        XCTAssertNil(try store.load().retired)
    }

    func testQuarantineThenSuccessfulRemoveAllAllowsSameIDNewDownload() async throws {
        try await checkQuarantineRemovalAndNewAcquisition(holdingOtherLease: false)
    }

    func testQuarantineRemovalPreservesLeaseAndClearsOnlyProvedRetiredResource() async throws {
        try await checkQuarantineRemovalAndNewAcquisition(holdingOtherLease: true)
    }

    private func checkQuarantineRemovalAndNewAcquisition(holdingOtherLease: Bool) async throws {
        let storageRoot = try root()
        let scope = "remove-all-quarantine"
        let directory = FoundationDownloadStorage.directory(scope: scope, root: storageRoot)
        try FoundationDownloadStorage.prepare(directory)
        let track = item("same-id")
        let playing = item("leased-other-id")
        let oldFileURL = directory.appendingPathComponent("leased.mp3")
        let bytes = Data("synthetic retained audio".utf8)
        try bytes.write(to: oldFileURL)
        try FoundationDownloadStorage.protect(oldFileURL)
        var manifest = FoundationDownloadManifest()
        manifest.owners = [track, playing].map { item in
            .init(
                id: "track:" + item.id, item: FoundationStoredDownloadItem(item),
                tracks: [FoundationStoredDownloadItem(item)], paused: false, expanded: true)
        }
        manifest.files[playing.id] = .init(
            name: "leased.mp3", bytes: Int64(bytes.count),
            digest: try FoundationDownloadStorage.digest(oldFileURL))
        manifest.files[track.id] = .init(
            name: "native.movpkg", bytes: 1, digest: "",
            nativePackage:
                .init(
                    nativeURL: directory.appendingPathComponent("issued.movpkg"),
                    bookmark: Data("unverified identity".utf8), sessionIdentifier: "synthetic"))
        try FoundationDownloadStorage.save(manifest, directory: directory)
        let resolution = NativeDownloadVerificationFixture()
        let transfers = NativeDownloadVerificationFixture()
        let manager = FoundationDownloads(
            scope: scope, library: DownloadsLibrary(tracks: [track, playing]), root: storageRoot,
            transfer: { _, destination, _, progress in
                transfers.recordVerification()
                try bytes.write(to: destination)
                progress(Int64(bytes.count), Int64(bytes.count))
            }, monitorConnectivity: false,
            nativeResolution: { _, _ in resolution.available ? .provenMissing : .unverifiable },
            verifyInventoryFiles: { files, _ in files.filter { $0.value.nativePackage == nil } })
        try await waitUntil { !manager.isLoading }
        XCTAssertFalse(manager.isReady(track))
        var lease: FoundationPlaybackResource?
        if holdingOtherLease {
            lease = try await manager.playbackResource(for: playing, allowsRemoteFallback: false)
        }
        let failedRemoval = await manager.removeAll()
        XCTAssertFalse(failedRemoval)
        XCTAssertNotNil(try FoundationDownloadStorage.load(directory: directory).files[track.id])
        XCTAssertFalse(
            try FoundationDownloadStorage.load(directory: directory).excludedTrackIDs?.contains(
                track.id) == true)
        XCTAssertEqual(transfers.verifications, 0)
        if holdingOtherLease {
            XCTAssertTrue(FileManager.default.fileExists(atPath: oldFileURL.path))
            manager.download(track)
            manager.updateConnectivity(isAllowed: true)
            try await waitUntil {
                manager.owners.first(where: { $0.item.id == track.id })?.state == .failed
            }
            // Failed cleanup must retain the quarantine.
            XCTAssertEqual(transfers.verifications, 0)
        }
        // Fixture now supplies affirmative proof of prior allocation absence.
        resolution.makeAvailable()
        let removed = await manager.removeAll()
        XCTAssertTrue(removed)
        XCTAssertNil(try FoundationDownloadStorage.load(directory: directory).files[track.id])
        if holdingOtherLease {
            XCTAssertTrue(FileManager.default.fileExists(atPath: oldFileURL.path))
        }
        manager.download(track)
        manager.updateConnectivity(isAllowed: true)
        try await waitUntil { manager.isReady(track) }
        // Prove a fresh acquisition, rather than a stale ready flag/file.
        XCTAssertEqual(transfers.verifications, 1)
        let saved = try FoundationDownloadStorage.load(directory: directory)
        XCTAssertNil(saved.files[track.id]?.nativePackage)
        XCTAssertFalse(saved.excludedTrackIDs?.contains(track.id) == true)
        if let lease {
            await lease.release()
            XCTAssertFalse(FileManager.default.fileExists(atPath: oldFileURL.path))
            XCTAssertTrue(manager.isReady(track))
        }
        manager.invalidate()
    }

    private enum RemovalRecoveryFailure: Sendable { case none, verification, publication }

    private func removalFailureFixture(
        failure: RemovalRecoveryFailure = .none, pendingNative: Bool = true,
        recoveryGate: DownloadGate? = nil
    ) async throws -> (
        manager: FoundationDownloads, directory: URL, storageRoot: URL,
        good: FoundationItem, unknown: FoundationItem, file: URL,
        store: FoundationNativeAllocationStore, checks: NativeDownloadVerificationFixture,
        transfers: NativeDownloadVerificationFixture, retirements: NativeDownloadVerificationFixture
    ) {
        let storageRoot = try root()
        let scope = "remove-failure"
        let directory = FoundationDownloadStorage.directory(scope: scope, root: storageRoot)
        try FoundationDownloadStorage.prepare(directory)
        let good = item("verified-survivor")
        let unknown = item("unknown-native")
        let bytes = Data([1, 2, 3])
        let file = directory.appendingPathComponent("verified.mp3")
        try bytes.write(to: file)
        try FoundationDownloadStorage.protect(file)
        let store = FoundationNativeAllocationStore(
            directory: directory,
            sessionIdentifier: "dev.novoluxor.velacanto.offline." + directory.lastPathComponent
                + "." + UUID().uuidString,
            trackID: unknown.id)
        if pendingNative {
            try store.reserve(taskIdentifier: 1)
            try store.beginResuming(taskIdentifier: 1)
        }
        var manifest = FoundationDownloadManifest()
        manifest.owners = [good, unknown].map {
            .init(
                id: "track:" + $0.id, item: FoundationStoredDownloadItem($0),
                tracks: [FoundationStoredDownloadItem($0)], paused: $0.id == unknown.id,
                expanded: true)
        }
        manifest.files[good.id] = .init(
            name: file.lastPathComponent, bytes: 3,
            digest: try FoundationDownloadStorage.digest(file))
        manifest.nativePendingSessions = pendingNative ? [store.sessionIdentifier] : nil
        try FoundationDownloadStorage.save(manifest, directory: directory)
        let checks = NativeDownloadVerificationFixture()
        let transfers = NativeDownloadVerificationFixture()
        let retirements = NativeDownloadVerificationFixture()
        let manager = FoundationDownloads(
            scope: scope, library: DownloadsLibrary(tracks: [good, unknown]), root: storageRoot,
            transfer: { _, destination, _, _ in
                transfers.recordVerification()
                try bytes.write(to: destination)
            },
            monitorConnectivity: false,
            nativeRetirement: { _, _ in
                retirements.recordVerification()
                return []
            },
            verifyInventoryFiles: { files, directory in
                checks.recordVerification()
                if checks.verifications == 3, let recoveryGate { await recoveryGate.wait() }
                if checks.verifications > 2 {
                    switch failure {
                    case .verification: throw CocoaError(.fileReadNoPermission)
                    case .publication:
                        if !files.isEmpty {
                            let manifest = directory.appendingPathComponent("manifest.json")
                            try FileManager.default.removeItem(at: manifest)
                            try FileManager.default.createDirectory(
                                at: manifest, withIntermediateDirectories: false)
                        }
                    case .none: break
                    }
                }
                return try await FoundationDownloadStorage.verifiedFiles(
                    files, directory: directory)
            })
        try await waitUntil { !manager.isLoading }
        XCTAssertTrue(manager.isReady(good))
        XCTAssertFalse(manager.isReady(unknown))
        return (
            manager, directory, storageRoot, good, unknown, file, store, checks, transfers,
            retirements
        )
    }

    func testFailedRemoveAllReverifiesUnrelatedFileAndPersistsPausedIntentAcrossRelaunch()
        async throws
    {
        let fixture = try await removalFailureFixture()
        let receipt = try Data(contentsOf: fixture.store.receiptURL)
        let removed = await fixture.manager.removeAll()
        XCTAssertFalse(removed)
        XCTAssertTrue(fixture.manager.isReady(fixture.good))
        XCTAssertFalse(fixture.manager.isReady(fixture.unknown))
        // One files/artwork pass before and after failure.
        XCTAssertEqual(fixture.checks.verifications, 4)
        XCTAssertEqual(try Data(contentsOf: fixture.store.receiptURL), receipt)
        let saved = try FoundationDownloadStorage.load(directory: fixture.directory)
        XCTAssertTrue(saved.owners.allSatisfy(\.paused))
        XCTAssertTrue(
            saved.nativePendingSessions?.contains(fixture.store.sessionIdentifier) == true)
        fixture.manager.updateConnectivity(isAllowed: true)
        await Task.yield()
        XCTAssertEqual(fixture.transfers.verifications, 0)
        fixture.manager.invalidate()
        let relaunched = FoundationDownloads(
            scope: "remove-failure",
            library: DownloadsLibrary(tracks: [fixture.good, fixture.unknown]),
            root: fixture.storageRoot,
            transfer: { _, _, _, _ in XCTFail("Removal intent silently reacquired music") },
            monitorConnectivity: false, nativeRetirement: { _, _ in [] })
        try await waitUntil { !relaunched.isLoading }
        relaunched.updateConnectivity(isAllowed: true)
        await Task.yield()
        XCTAssertTrue(relaunched.isReady(fixture.good))
        XCTAssertTrue(relaunched.owners.allSatisfy { $0.state == .cancelled })
        relaunched.invalidate()
    }

    func testFailedRemoveAllDoesNotReenableBeforeRecoveryVerificationAndPublication() async throws {
        for failure in [RemovalRecoveryFailure.verification, .publication] {
            let fixture = try await removalFailureFixture(failure: failure)
            let before = try Data(contentsOf: fixture.store.receiptURL)
            let removed = await fixture.manager.removeAll()
            XCTAssertFalse(removed)
            XCTAssertFalse(fixture.manager.isReady(fixture.good))
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.file.path))
            XCTAssertEqual(try Data(contentsOf: fixture.store.receiptURL), before)
            let oldOwners = fixture.manager.owners.map(\.id)
            fixture.manager.download(item("must-not-start"))
            fixture.manager.updateConnectivity(isAllowed: true)
            await Task.yield()
            XCTAssertEqual(fixture.manager.owners.map(\.id), oldOwners)
            XCTAssertEqual(fixture.transfers.verifications, 0)
            fixture.manager.invalidate()
        }
    }

    func testLeasedRemoveAllReportsPendingNativeFailureAndPreservesLeaseUntilRelease() async throws
    {
        let fixture = try await removalFailureFixture()
        let receipt = try Data(contentsOf: fixture.store.receiptURL)
        let lease = try await fixture.manager.playbackResource(
            for: fixture.good, allowsRemoteFallback: false)
        let removed = await fixture.manager.removeAll()
        XCTAssertFalse(removed)
        XCTAssertNotNil(fixture.manager.errorMessage)
        XCTAssertTrue(fixture.manager.owners.isEmpty)
        XCTAssertFalse(fixture.manager.isReady(fixture.good))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lease.url.path))
        XCTAssertEqual(try Data(contentsOf: fixture.store.receiptURL), receipt)
        await lease.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: lease.url.path))
        XCTAssertEqual(try Data(contentsOf: fixture.store.receiptURL), receipt)
        XCTAssertTrue(
            try FoundationDownloadStorage.load(directory: fixture.directory).nativePendingSessions?
                .contains(fixture.store.sessionIdentifier) == true)
        fixture.manager.invalidate()
    }

    func testLeaseReleasedDuringRemovalRecoveryDeletesOnlyVerifiedPendingFileAfterPublication()
        async throws
    {
        let gate = DownloadGate()
        let fixture = try await removalFailureFixture(recoveryGate: gate)
        let receipt = try Data(contentsOf: fixture.store.receiptURL)
        let lease = try await fixture.manager.playbackResource(
            for: fixture.good, allowsRemoteFallback: false)
        let removal = Task { await fixture.manager.removeAll() }
        guard await gate.waitForStart() else {
            removal.cancel()
            await gate.resume()
            await lease.release()
            do {
                try await waitForExternalFixtureTask(removal, name: "abandoned removal")
                try await drainDownloadFixture(
                    fixture.manager, gate: gate, expectsProtectedReceiptRetention: true)
            } catch { XCTFail("Download fixture cleanup did not drain: \(error)") }
            XCTFail("Download fixture gate did not enter within 3 seconds")
            return
        }
        addTeardownBlock { @MainActor in
            removal.cancel()
            await gate.resume()
            await lease.release()
            try await self.waitForExternalFixtureTask(removal, name: "removal teardown")
            try await self.drainDownloadFixture(
                fixture.manager, gate: gate, expectsProtectedReceiptRetention: true)
        }
        XCTAssertTrue(fixture.manager.isLoading)
        await lease.release()
        // The loading guard defers cleanup until verification/publication completes.
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.file.path))
        XCTAssertEqual(try Data(contentsOf: fixture.store.receiptURL), receipt)
        await gate.resume()
        try await waitForFixtureWork(
            "held testLeaseReleasedDuringRemovalRecoveryDeletesOnlyVerifiedPendingFileAfterPublication completion",
            manager: fixture.manager
        ) {
            _ = await removal.value
        }
        let removed = await removal.value
        XCTAssertFalse(removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.file.path))
        let saved = try FoundationDownloadStorage.load(directory: fixture.directory)
        XCTAssertNil(saved.files[fixture.good.id])
        XCTAssertTrue(
            saved.nativePendingSessions?.contains(fixture.store.sessionIdentifier) == true)
        XCTAssertEqual(try Data(contentsOf: fixture.store.receiptURL), receipt)
        XCTAssertEqual(fixture.transfers.verifications, 0)
        XCTAssertEqual(fixture.checks.verifications, 4)
        XCTAssertFalse(fixture.manager.isReady(fixture.good))
        fixture.manager.invalidate()
    }

    func testHealthyLeasedRemoveAllStillSucceedsAndDeletesOnlyAfterRelease() async throws {
        let fixture = try await removalFailureFixture(pendingNative: false)
        let lease = try await fixture.manager.playbackResource(
            for: fixture.good, allowsRemoteFallback: false)
        let removed = await fixture.manager.removeAll()
        XCTAssertTrue(removed)
        XCTAssertTrue(fixture.manager.owners.isEmpty)
        XCTAssertNil(fixture.manager.errorMessage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: lease.url.path))
        XCTAssertEqual(fixture.checks.verifications, 2)
        XCTAssertFalse(fixture.manager.isReady(fixture.good))
        await lease.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: lease.url.path))
        fixture.manager.invalidate()
    }

    func testRemoveAllPauseSaveFailureAbortsBeforeDestructionOrRecovery() async throws {
        let fixture = try await removalFailureFixture()
        let manifest = fixture.directory.appendingPathComponent("manifest.json")
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        let receipt = try Data(contentsOf: fixture.store.receiptURL)
        let retirementsBefore = fixture.retirements.verifications
        let removed = await fixture.manager.removeAll()
        XCTAssertFalse(removed)
        XCTAssertEqual(fixture.retirements.verifications, retirementsBefore)
        XCTAssertEqual(fixture.checks.verifications, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.file.path))
        XCTAssertEqual(try Data(contentsOf: fixture.store.receiptURL), receipt)
        XCTAssertTrue(fixture.manager.isReady(fixture.good))
        fixture.manager.updateConnectivity(isAllowed: true)
        await Task.yield()
        XCTAssertEqual(fixture.transfers.verifications, 0)
        fixture.manager.invalidate()
    }

    func testRemoveAllWithUnreadableManifestCannotEnableStorageThroughFailureRecovery() async throws
    {
        let storageRoot = try root()
        let directory = FoundationDownloadStorage.directory(
            scope: "unreadable-removal", root: storageRoot)
        try FoundationDownloadStorage.prepare(directory)
        let manifest = directory.appendingPathComponent("manifest.json")
        let corrupt = Data("not a manifest".utf8)
        try corrupt.write(to: manifest)
        let store = FoundationNativeAllocationStore(
            directory: directory,
            sessionIdentifier: "dev.novoluxor.velacanto.offline." + directory.lastPathComponent
                + "." + UUID().uuidString)
        try store.reserve(taskIdentifier: 1)
        try store.beginResuming(taskIdentifier: 1)
        let manager = FoundationDownloads(
            scope: "unreadable-removal", library: DownloadsLibrary(tracks: []), root: storageRoot,
            monitorConnectivity: false,
            verifyInventoryFiles: { _, _ in
                XCTFail("Unreadable account entered usable recovery")
                return [:]
            })
        let removed = await manager.removeAll()
        XCTAssertFalse(removed)
        manager.download(item("blocked"))
        XCTAssertTrue(manager.owners.isEmpty)
        XCTAssertEqual(try Data(contentsOf: manifest), corrupt)
        XCTAssertNil(try store.load().retired)
        manager.invalidate()
    }

    func testPartialNativeRemovalReconcilesMissingAndUnverifiableWithoutStaleReady() async throws {
        let storageRoot = try root()
        let scope = "partial-native-removal"
        let directory = FoundationDownloadStorage.directory(scope: scope, root: storageRoot)
        try FoundationDownloadStorage.prepare(directory)
        let tracks = [item("native-a"), item("native-b"), item("private-survivor")]
        var manifest = FoundationDownloadManifest()
        manifest.owners = tracks.map {
            .init(
                id: "track:" + $0.id, item: FoundationStoredDownloadItem($0),
                tracks: [FoundationStoredDownloadItem($0)], paused: false, expanded: true)
        }
        for track in tracks {
            let native = track.id.hasPrefix("native-")
            let url = directory.appendingPathComponent(track.id + (native ? ".movpkg" : ".mp3"))
            if native {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            } else {
                try Data([1, 2, 3]).write(to: url)
            }
            manifest.files[track.id] = .init(
                name: url.lastPathComponent, bytes: 3,
                digest: native ? "" : try FoundationDownloadStorage.digest(url),
                nativePackage: native
                    ? .init(
                        nativeURL: url, bookmark: Data("synthetic proof".utf8),
                        sessionIdentifier: track.id) : nil)
        }
        try FoundationDownloadStorage.save(manifest, directory: directory)
        let checks = NativeDownloadVerificationFixture()
        let nativeChecks = NativeDownloadVerificationFixture()
        let manager = FoundationDownloads(
            scope: scope, library: DownloadsLibrary(tracks: tracks), root: storageRoot,
            transfer: { _, _, _, _ in XCTFail("Failed removal reacquired music") },
            monitorConnectivity: false,
            nativeResolution: { package, _ in
                if !FileManager.default.fileExists(atPath: package.nativeURL.path) {
                    return .provenMissing
                }
                nativeChecks.recordVerification()
                return nativeChecks.verifications == 1
                    ? .available(package.nativeURL) : .unverifiable
            },
            verifyInventoryFiles: { files, _ in
                checks.recordVerification()
                return checks.verifications <= 2
                    ? files : files.filter { $0.value.nativePackage == nil }
            })
        try await waitUntil { !manager.isLoading }
        XCTAssertTrue(tracks.allSatisfy { manager.isReady($0) })
        let removed = await manager.removeAll()
        XCTAssertFalse(removed)
        XCTAssertTrue(manager.isReady(tracks[2]))
        XCTAssertFalse(manager.isReady(tracks[0]))
        XCTAssertFalse(manager.isReady(tracks[1]))
        let saved = try FoundationDownloadStorage.load(directory: directory)
        XCTAssertEqual(saved.files.values.filter { $0.nativePackage != nil }.count, 1)
        XCTAssertEqual(saved.excludedTrackIDs?.count, 1)
        XCTAssertTrue(saved.owners.allSatisfy(\.paused))
        manager.invalidate()
    }

    func testNativeProtectionStrengthensOnlyExplicitNoneWithSameCompletedProof() throws {
        let f = try NativeProtectionFixture()
        defer { f.remove() }
        let saved = f.package.bookmark
        f.classes[f.rootIdentity] = "NSFileProtectionNone"
        try f.strengthen()
        XCTAssertEqual(f.writes, [f.rootIdentity, f.leafIdentity])
        XCTAssertEqual(
            f.classes[f.leafIdentity], "NSFileProtectionCompleteUntilFirstUserAuthentication")
        XCTAssertEqual(f.package.bookmark, saved)
        XCTAssertEqual(try Data(contentsOf: f.leaf), Data([1, 2, 3]))
        XCTAssertGreaterThan(f.resolutions, 2)
    }

    func testNativeProtectionPreservesCompleteAndClassCWithoutSetter() throws {
        for protection in [
            "NSFileProtectionComplete", "NSFileProtectionCompleteUntilFirstUserAuthentication",
        ] {
            let f = try NativeProtectionFixture()
            defer { f.remove() }
            f.classes[f.leafIdentity] = protection
            // Directory B is preserved; regular-file policy is not extended to directories.
            f.classes[f.rootIdentity] = "NSFileProtectionCompleteUnlessOpen"
            try f.strengthen()
            XCTAssertTrue(f.writes.isEmpty)
            XCTAssertEqual(f.classes[f.leafIdentity], protection)
            XCTAssertEqual(f.classes[f.rootIdentity], "NSFileProtectionCompleteUnlessOpen")
        }
    }

    func testNativeProtectionNeverDowngradesOtherRegularClasses() throws {
        for protection in [
            "NSFileProtectionCompleteUnlessOpen", "NSFileProtectionCompleteWhenUserInactive",
            "unrecognized", "missing",
        ] {
            let f = try NativeProtectionFixture()
            defer { f.remove() }
            f.classes[f.leafIdentity] = protection == "missing" ? nil : protection
            XCTAssertThrowsError(try f.strengthen()) {
                XCTAssertEqual($0 as? FoundationDownloadError, .nativeProtection)
            }
            XCTAssertTrue(f.writes.isEmpty)
        }
    }

    func testNativeProtectionRejectsSymlinkAndReplacementBeforeOutsideWrite() throws {
        let f = try NativeProtectionFixture()
        defer { f.remove() }
        try FileManager.default.removeItem(at: f.leaf)
        try FileManager.default.createSymbolicLink(at: f.leaf, withDestinationURL: f.outside)
        XCTAssertThrowsError(try f.strengthen())
        XCTAssertTrue(f.writes.isEmpty)
        XCTAssertEqual(try Data(contentsOf: f.outside), Data([9]))
        let replacement = try NativeProtectionFixture()
        defer { replacement.remove() }
        replacement.replaceBeforeWrite = true
        XCTAssertThrowsError(try replacement.strengthen())
        XCTAssertTrue(replacement.writes.isEmpty)
    }

    func testNativeProtectionRejectsIgnoredSetterAndPartialFailure() throws {
        for mode in [NativeProtectionFixture.Failure.ignored, .throwAfterWrite, .generation] {
            let f = try NativeProtectionFixture()
            defer { f.remove() }
            f.failure = mode
            let saved = f.package.bookmark
            XCTAssertThrowsError(try f.strengthen())
            XCTAssertEqual(f.writes.count, 1)
            XCTAssertEqual(f.package.bookmark, saved)
            XCTAssertEqual(try Data(contentsOf: f.leaf), Data([1, 2, 3]))
        }
    }

    func testNativeProtectionCancellationAfterPartialMutationCannotReturnSuccess() async throws {
        let f = try NativeProtectionFixture()
        defer { f.remove() }
        f.failure = .cancel
        let operation = Task { try f.strengthen() }
        do {
            try await operation.value
            XCTFail("Cancelled metadata pass succeeded")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(f.writes.count, 1)
        XCTAssertEqual(
            f.classes[f.leafIdentity], "NSFileProtectionCompleteUntilFirstUserAuthentication")
    }

    func testNativeProtectionRechecksChangedClassWithUnchangedResourceIdentity() throws {
        for changed in [
            "NSFileProtectionComplete", "NSFileProtectionCompleteUntilFirstUserAuthentication",
            "NSFileProtectionCompleteUnlessOpen",
        ] {
            let f = try NativeProtectionFixture()
            defer { f.remove() }
            f.classAtMutationGate = changed
            if changed == "NSFileProtectionCompleteUnlessOpen" {
                XCTAssertThrowsError(try f.strengthen()) {
                    XCTAssertEqual($0 as? FoundationDownloadError, .nativeProtection)
                }
            } else {
                try f.strengthen()
            }
            XCTAssertTrue(f.writes.isEmpty)
            XCTAssertEqual(f.classes[f.leafIdentity], changed)
            XCTAssertEqual(f.leafReads, changed == "NSFileProtectionCompleteUnlessOpen" ? 2 : 3)
        }
    }

    func testNativeProtectionAcceptsCompleteFreshReadbackWithoutRefreshingProof() throws {
        let f = try NativeProtectionFixture()
        defer { f.remove() }
        let proof = f.package.bookmark
        f.failure = .completeReadback
        try f.strengthen()
        XCTAssertEqual(f.writes, [f.leafIdentity])
        XCTAssertEqual(f.classes[f.leafIdentity], "NSFileProtectionComplete")
        XCTAssertEqual(f.package.bookmark, proof)
    }

    func testNativeProtectionChecksChangedAncestorBeforeFirstDescendantRead() throws {
        let f = try NativeProtectionFixture()
        defer { f.remove() }
        f.replaceRootAtResolution = 4  // The first descendant's proof gate.
        XCTAssertThrowsError(try f.strengthen())
        XCTAssertEqual(f.resolutions, 4)
        XCTAssertEqual(f.leafReads, 0)
        XCTAssertTrue(f.writes.isEmpty)
    }

    func testNativeProtectionTraversesRawAliasOnlyAfterSameResourceBinding() throws {
        let f = try NativeProtectionFixture(aliased: true)
        defer { f.remove() }
        XCTAssertNotEqual(f.root.path, f.rootIdentity)
        let proof = f.package.bookmark
        try f.strengthen()
        XCTAssertEqual(f.writes, [f.leafIdentity])
        XCTAssertEqual(
            f.classes[f.leafIdentity], "NSFileProtectionCompleteUntilFirstUserAuthentication")
        // Retain the raw authority, not the traversal address.
        XCTAssertEqual(f.package.nativeURL, f.root)
        XCTAssertEqual(f.package.bookmark, proof)
        XCTAssertGreaterThan(f.leafReads, 0)
    }

    func testNativeProtectionRejectsCanonicalAddressIdentityMismatchBeforeTargetRead() throws {
        let f = try NativeProtectionFixture(aliased: true)
        defer { f.remove() }
        XCTAssertNotEqual(f.root.path, f.rootIdentity)
        f.mismatchCanonicalRoot = true
        XCTAssertThrowsError(try f.strengthen()) {
            XCTAssertEqual($0 as? FoundationDownloadError, .nativeProtection)
        }
        XCTAssertEqual(f.leafReads, 0)
        XCTAssertTrue(f.writes.isEmpty)
    }

    func testNativeProtectionPartialFailureNeverPublishesManagerReady() async throws {
        let f = try NativeProtectionFixture()
        defer { f.remove() }
        f.failure = .ignored
        let track = item("protection-failure")
        let storageRoot = try root()
        let scope = "protection-failure"
        let manager = FoundationDownloads(
            scope: scope, library: DownloadsLibrary(tracks: [track]), root: storageRoot,
            monitorConnectivity: false, requestedQuality: { .aac192 },
            systemManagedDownloads: { true },
            nativeTransfer: { _, _, _, _ in
                try f.strengthen()
                XCTFail("Ignored protection setter returned success")
                return .init(name: "never-ready.movpkg", bytes: 1, digest: "")
            })
        defer { manager.invalidate() }
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        try await waitUntil { manager.owners.first?.state == .failed }
        XCTAssertEqual(f.writes.count, 1)
        XCTAssertFalse(manager.isReady(track))
        let saved = try FoundationDownloadStorage.load(
            directory: FoundationDownloadStorage.directory(scope: scope, root: storageRoot))
        XCTAssertNil(saved.files[track.id])
        XCTAssertEqual(saved.owners.first?.paused, true)
    }

    func testIncompleteNativeHLSValidationCannotPublishReady() async throws {
        let track = item("incomplete-native-rendition")
        let storageRoot = try root()
        let scope = "native-rendition-failure"
        let manager = FoundationDownloads(
            scope: scope, library: DownloadsLibrary(tracks: [track]), root: storageRoot,
            monitorConnectivity: false, requestedQuality: { .aac320 },
            systemManagedDownloads: { true },
            nativeTransfer: { proposal, _, _, _ in
                _ = try await FoundationConvertedDownload.inspectNativePackage(
                    storageRoot, plan: proposal.plan,
                    load: { _ in .init(completeOffline: false, duration: 1, variants: []) })
                XCTFail("Incomplete HLS validation returned success")
                return .init(name: "never-ready.movpkg", bytes: 1, digest: "")
            })
        defer { manager.invalidate() }
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        try await waitUntil { manager.owners.first?.state == .failed }
        XCTAssertFalse(manager.isReady(track))
        let saved = try FoundationDownloadStorage.load(
            directory: FoundationDownloadStorage.directory(scope: scope, root: storageRoot))
        XCTAssertNil(saved.files[track.id])
        XCTAssertEqual(saved.owners.first?.requestedQuality, .aac320)
        XCTAssertEqual(saved.owners.first?.paused, true)
    }

    private func firstCompletionFixture() throws -> (
        store: FoundationNativeAllocationStore, proof: NativeFirstCompletionProof,
        delegate: FoundationNativeDownloadDelegate, session: URLSession, task: URLSessionTask
    ) {
        let directory = try root()
        try FoundationDownloadStorage.prepare(directory)
        let store = FoundationNativeAllocationStore(
            directory: directory,
            sessionIdentifier: "dev.novoluxor.velacanto.offline." + directory.lastPathComponent
                + "." + UUID().uuidString)
        try store.reserve()
        try store.beginCreating()
        let proof = try NativeFirstCompletionProof(directory: directory)
        let delegate = FoundationNativeDownloadDelegate(
            progress: { _, _ in }, store: store,
            announceAllocation: { try proof.announce($0, url: $1, task: $2) },
            sealAllocation: { try proof.seal($0, url: $1, task: $2) },
            backgroundEventsFinished: { _ in })
        let session = URLSession(configuration: .ephemeral)
        let task = try delegate.makeTask(session: session) {
            let task = session.dataTask(with: URL(string: "https://example.invalid/never-started")!)
            task.cancel()
            return task
        }
        return (store, proof, delegate, session, task)
    }

    func testAnnouncementAllowsAbsentTargetAndFirstSuccessfulCompletionSealsOnce() async throws {
        let f = try firstCompletionFixture()
        let run = Task { try await f.delegate.run(f.task) }
        let completionState = NativeCompletionFixtureState()
        addTeardownBlock { @MainActor in
            try await self.waitForNativeCompletion(
                run, delegate: f.delegate, session: f.session, state: completionState)
        }
        defer {
            run.cancel()
            f.delegate.activateDelegateQueue()
            f.session.invalidateAndCancel()
        }
        try await waitUntil { (try? f.store.load().phase) == .resuming }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.proof.target.path))
        try f.delegate.recordAnnouncement(f.proof.target, session: f.session, task: f.task)
        try f.delegate.recordAnnouncement(f.proof.target, session: f.session, task: f.task)
        XCTAssertEqual(f.proof.parentSnapshots, 1)
        XCTAssertEqual(f.proof.targetReads, 0)
        XCTAssertNil(try f.store.load().package)
        let parentPin = try f.store.load().namespaceBookmark
        try f.proof.materialize()  // Parent generation changes legitimately across child creation.
        f.delegate.urlSession(f.session, task: f.task, didCompleteWithError: nil)
        try await waitForNativeCompletion(
            run, delegate: f.delegate, session: f.session, state: completionState)
        let result = try await run.value
        XCTAssertEqual(result, f.proof.target)
        let sealed = try f.store.completedPackage(taskIdentifier: f.task.taskIdentifier)
        XCTAssertEqual(sealed.namespaceBookmark, parentPin)
        XCTAssertEqual(f.proof.packageSnapshots, 1)
        let receipt = try Data(contentsOf: f.store.receiptURL)
        f.delegate.urlSession(f.session, task: f.task, didCompleteWithError: nil)
        XCTAssertEqual(f.proof.packageSnapshots, 1)
        XCTAssertEqual(try Data(contentsOf: f.store.receiptURL), receipt)
        XCTAssertEqual(f.task.countOfBytesSent, 0)
    }

    func testFirstCompletionRejectsForeignSessionAndTaskBeforeTargetAccess() async throws {
        let f = try firstCompletionFixture()
        let foreignSession = URLSession(configuration: .ephemeral)
        let run = Task { try await f.delegate.run(f.task) }
        let completionState = NativeCompletionFixtureState()
        addTeardownBlock { @MainActor in
            try await self.waitForNativeCompletion(
                run, delegate: f.delegate, session: f.session, state: completionState)
        }
        defer {
            run.cancel()
            f.delegate.activateDelegateQueue()
            f.session.invalidateAndCancel()
            foreignSession.invalidateAndCancel()
        }
        try await waitUntil { (try? f.store.load().phase) == .resuming }
        try f.delegate.recordAnnouncement(f.proof.target, session: f.session, task: f.task)
        let foreignTask = f.session.dataTask(
            with: URL(string: "https://example.invalid/never-started")!)
        foreignTask.cancel()
        f.delegate.urlSession(foreignSession, task: f.task, didCompleteWithError: nil)
        f.delegate.urlSession(f.session, task: foreignTask, didCompleteWithError: nil)
        XCTAssertEqual(f.proof.targetReads, 0)
        XCTAssertNil(try f.store.load().completionAttempted)
        try f.proof.materialize()
        f.delegate.urlSession(f.session, task: f.task, didCompleteWithError: nil)
        try await waitForNativeCompletion(
            run, delegate: f.delegate, session: f.session, state: completionState)
        _ = try await run.value
        XCTAssertEqual(f.proof.packageSnapshots, 1)
    }

    func testFirstCompletionRejectsNamespaceReplacementBeforeAnyTargetRead() async throws {
        let f = try firstCompletionFixture()
        let run = Task { try await f.delegate.run(f.task) }
        let completionState = NativeCompletionFixtureState()
        addTeardownBlock { @MainActor in
            try await self.waitForNativeCompletion(
                run, delegate: f.delegate, session: f.session, state: completionState)
        }
        defer {
            run.cancel()
            f.delegate.activateDelegateQueue()
            f.session.invalidateAndCancel()
        }
        try await waitUntil { (try? f.store.load().phase) == .resuming }
        try f.delegate.recordAnnouncement(f.proof.target, session: f.session, task: f.task)
        try f.proof.materialize()
        f.proof.replaceParent()
        f.delegate.urlSession(f.session, task: f.task, didCompleteWithError: nil)
        try await waitForNativeCompletion(
            run, delegate: f.delegate, session: f.session, state: completionState)
        do {
            _ = try await run.value
            XCTFail("Replacement parent sealed")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .cleanup) }
        XCTAssertEqual(f.proof.targetReads, 0)
        XCTAssertEqual(f.proof.packageSnapshots, 0)
        XCTAssertEqual(try f.store.load().completionAttempted, true)
        XCTAssertNil(try f.store.load().package)
        f.delegate.urlSession(f.session, task: f.task, didCompleteWithError: nil)
        XCTAssertEqual(f.proof.targetReads, 0)
    }

    func testFailedFirstCompletionCannotResnapshotThroughDuplicateOrColdOwner() async throws {
        let f = try firstCompletionFixture()
        let run = Task { try await f.delegate.run(f.task) }
        let completionState = NativeCompletionFixtureState()
        addTeardownBlock { @MainActor in
            try await self.waitForNativeCompletion(
                run, delegate: f.delegate, session: f.session, state: completionState)
        }
        defer {
            run.cancel()
            f.delegate.activateDelegateQueue()
            f.session.invalidateAndCancel()
        }
        try await waitUntil { (try? f.store.load().phase) == .resuming }
        try f.delegate.recordAnnouncement(f.proof.target, session: f.session, task: f.task)
        try f.proof.materialize()
        f.proof.failPackageSnapshot()
        f.delegate.urlSession(f.session, task: f.task, didCompleteWithError: nil)
        try await waitForNativeCompletion(
            run, delegate: f.delegate, session: f.session, state: completionState)
        do {
            _ = try await run.value
            XCTFail("Failed bookmark sealed")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .cleanup) }
        let receipt = try Data(contentsOf: f.store.receiptURL)
        let cold = FoundationNativeDownloadDelegate(
            progress: { _, _ in }, store: f.store,
            announceAllocation: { try f.proof.announce($0, url: $1, task: $2) },
            sealAllocation: { try f.proof.seal($0, url: $1, task: $2) },
            backgroundEventsFinished: { _ in })
        defer { cold.activateDelegateQueue() }
        f.delegate.urlSession(f.session, task: f.task, didCompleteWithError: nil)
        cold.urlSession(f.session, task: f.task, didCompleteWithError: nil)
        XCTAssertThrowsError(
            try f.proof.seal(f.store, url: f.proof.target, task: f.task.taskIdentifier))
        XCTAssertThrowsError(
            try f.store.capture(f.proof.target, taskIdentifier: f.task.taskIdentifier))
        XCTAssertEqual(f.proof.packageSnapshots, 1)
        XCTAssertEqual(try Data(contentsOf: f.store.receiptURL), receipt)
        XCTAssertNil(try f.store.load().package)
    }

    func testFirstCompletionRejectsResourceGenerationChangeWithoutPublishingOrRefreshing()
        async throws
    {
        let f = try firstCompletionFixture()
        let run = Task { try await f.delegate.run(f.task) }
        let completionState = NativeCompletionFixtureState()
        addTeardownBlock { @MainActor in
            try await self.waitForNativeCompletion(
                run, delegate: f.delegate, session: f.session, state: completionState)
        }
        defer {
            run.cancel()
            f.delegate.activateDelegateQueue()
            f.session.invalidateAndCancel()
        }
        try await waitUntil { (try? f.store.load().phase) == .resuming }
        try f.delegate.recordAnnouncement(f.proof.target, session: f.session, task: f.task)
        try f.proof.materialize()
        f.proof.changeTargetDuringSnapshot()
        f.delegate.urlSession(f.session, task: f.task, didCompleteWithError: nil)
        try await waitForNativeCompletion(
            run, delegate: f.delegate, session: f.session, state: completionState)
        do {
            _ = try await run.value
            XCTFail("Changing resource identity sealed")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .cleanup) }
        XCTAssertEqual(f.proof.packageSnapshots, 1)
        XCTAssertNil(try f.store.load().package)
        XCTAssertEqual(try f.store.load().completionAttempted, true)
        let receipt = try Data(contentsOf: f.store.receiptURL)
        f.delegate.urlSession(f.session, task: f.task, didCompleteWithError: nil)
        XCTAssertEqual(f.proof.packageSnapshots, 1)
        XCTAssertEqual(try Data(contentsOf: f.store.receiptURL), receipt)
    }

    func testCancelledFatalAndRetiredAcquisitionsCannotCreateFirstCompletionProof() async throws {
        for mode in 0..<3 {
            let f = try firstCompletionFixture()
            let run = Task { try await f.delegate.run(f.task) }
            let completionState = NativeCompletionFixtureState()
            addTeardownBlock { @MainActor in
                try await self.waitForNativeCompletion(
                    run, delegate: f.delegate, session: f.session, state: completionState)
            }
            defer {
                run.cancel()
                f.delegate.activateDelegateQueue()
                f.session.invalidateAndCancel()
            }
            try await waitUntil { (try? f.store.load().phase) == .resuming }
            try f.delegate.recordAnnouncement(f.proof.target, session: f.session, task: f.task)
            if mode == 0 { run.cancel() }
            if mode == 1 {
                f.delegate.urlSession(f.session, didBecomeInvalidWithError: URLError(.unknown))
            }
            if mode == 2 {
                var receipt = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: Data(contentsOf: f.store.receiptURL))
                        as? [String: Any])
                receipt["retired"] = true
                try JSONSerialization.data(withJSONObject: receipt).write(to: f.store.receiptURL)
            }
            f.delegate.urlSession(f.session, task: f.task, didCompleteWithError: nil)
            try await waitForNativeCompletion(
                run, delegate: f.delegate, session: f.session, state: completionState)
            do {
                _ = try await run.value
                XCTFail("Ineligible acquisition sealed")
            } catch { XCTAssertEqual(error as? FoundationDownloadError, .cleanup) }
            XCTAssertEqual(f.proof.targetReads, 0)
            XCTAssertEqual(f.proof.packageSnapshots, 0)
            XCTAssertNil(try f.store.load().package)
        }
    }

    private final class NativeCompletionFixtureState {
        var timedOut = false
    }

    private func waitForNativeCompletion(
        _ task: Task<URL, Error>, delegate: FoundationNativeDownloadDelegate, session: URLSession,
        state: NativeCompletionFixtureState
    ) async throws {
        guard !state.timedOut else { return }
        let returned = XCTestExpectation(description: "native fixture completion returned")
        let observer = Task {
            _ = await task.result
            returned.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [returned], timeout: 5) == .completed else {
            state.timedOut = true
            task.cancel()
            delegate.activateDelegateQueue()
            session.invalidateAndCancel()
            observer.cancel()
            await rootRetention.retain()
            throw FixtureWorkTimeout(
                description: "Native completion did not return in 5 seconds; fixture retained")
        }
    }

    private func creationFixture() throws -> (FoundationNativeAllocationStore, URL) {
        let directory = try root()
        try FoundationDownloadStorage.prepare(directory)
        let store = FoundationNativeAllocationStore(
            directory: directory,
            sessionIdentifier: "dev.novoluxor.velacanto.offline." + directory.lastPathComponent
                + "." + UUID().uuidString,
            trackID: "synthetic-track")
        try store.reserve()
        return (store, directory)
    }

    func testFactoryQueuedAllocationRunsOnlyAfterExactBindingContinuationAndResuming() async throws
    {
        let (store, directory) = try creationFixture()
        try store.beginCreating()
        let delegate = FoundationNativeDownloadDelegate(
            progress: { _, _ in }, store: store,
            backgroundEventsFinished: { _ in })
        let session = URLSession(configuration: .ephemeral)
        defer {
            delegate.activateDelegateQueue()
            session.invalidateAndCancel()
        }
        let target = directory.appendingPathComponent("synthetic.movpkg", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let observation = NativeDownloadVerificationFixture()
        let task = try delegate.makeTask(session: session) {
            let task = session.dataTask(with: URL(string: "https://example.invalid/never-started")!)
            task.cancel()
            // Simulate the OS enqueueing its location callback inside task creation.
            delegate.delegateQueue.addOperation {
                do {
                    let before = try store.load()
                    XCTAssertEqual(before.taskIdentifier, task.taskIdentifier)
                    XCTAssertEqual(before.phase, .resuming)
                    try store.capture(
                        target, taskIdentifier: task.taskIdentifier,
                        snapshot: { _ in Data("pinned synthetic identity".utf8) },
                        prove: { _ in true }, namespaceProof: { _ in true })
                    observation.recordVerification()
                } catch { XCTFail("Gated allocation did not retain strict binding") }
                // Fatal final delivery exercises the attached real run continuation.
                delegate.urlSession(session, didBecomeInvalidWithError: URLError(.unknown))
            }
            return task
        }
        XCTAssertTrue(delegate.delegateQueue.isSuspended)
        XCTAssertEqual(observation.verifications, 0)
        XCTAssertEqual(try store.load().phase, .creating)
        do {
            _ = try await delegate.run(task)
            XCTFail("Synthetic failure succeeded")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .cleanup) }
        XCTAssertFalse(delegate.delegateQueue.isSuspended)
        XCTAssertEqual(observation.verifications, 1)
        let receipt = try store.load()
        XCTAssertEqual(receipt.phase, .allocated)
        XCTAssertEqual(receipt.nativeURL, target)
        XCTAssertNotNil(receipt.package)
        XCTAssertNil(receipt.retired)
        XCTAssertThrowsError(try store.beginResuming(taskIdentifier: task.taskIdentifier))
        XCTAssertEqual(try store.load().package?.bookmark, receipt.package?.bookmark)
        XCTAssertEqual(task.countOfBytesSent, 0)
    }

    func testCreatingPhaseSurvivesFactoryCrashAndCannotBeRetiredOrReset() throws {
        let (store, directory) = try creationFixture()
        try store.beginCreating()
        let before = try Data(contentsOf: store.receiptURL)
        let relaunched = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: store.sessionIdentifier)
        XCTAssertEqual(try relaunched.load().phase, .creating)
        XCTAssertEqual(try relaunched.load().taskIdentifier, 0)
        XCTAssertThrowsError(try relaunched.retire())
        XCTAssertThrowsError(try relaunched.reserve())
        XCTAssertThrowsError(
            try relaunched.capture(
                directory.appendingPathComponent("foreign.movpkg"), taskIdentifier: 99))
        XCTAssertEqual(try Data(contentsOf: store.receiptURL), before)
    }

    func testBindingWriteFailureCancelsFactoryTaskAndReleasesQueuedEventsWithoutAdoptingID()
        async throws
    {
        let (store, directory) = try creationFixture()
        try store.beginCreating()
        let before = try Data(contentsOf: store.receiptURL)
        let delegate = FoundationNativeDownloadDelegate(
            progress: { _, _ in }, store: store,
            backgroundEventsFinished: { _ in })
        let session = URLSession(configuration: .ephemeral)
        let observation = NativeDownloadVerificationFixture()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: directory.path)
            delegate.activateDelegateQueue()
            session.invalidateAndCancel()
        }
        let task = session.dataTask(with: URL(string: "https://example.invalid/never-started")!)
        XCTAssertThrowsError(
            try delegate.makeTask(session: session) {
                delegate.delegateQueue.addOperation { observation.finish() }
                // The existing protected receipt stays readable; its replacement write fails.
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o500], ofItemAtPath: directory.path)
                return task
            })
        try await waitUntil { observation.finished }
        XCTAssertFalse(delegate.delegateQueue.isSuspended)
        XCTAssertTrue(task.state == .canceling || task.state == .completed)
        XCTAssertEqual(task.countOfBytesSent, 0)
        XCTAssertEqual(try Data(contentsOf: store.receiptURL), before)
        XCTAssertEqual(try store.load().taskIdentifier, 0)
        XCTAssertThrowsError(try store.retire())
    }

    func testFactoryBindingRejectsForeignCallbackAndNeverOverwritesCapturedAuthority() throws {
        let (store, directory) = try creationFixture()
        try store.beginCreating()
        let delegate = FoundationNativeDownloadDelegate(
            progress: { _, _ in }, store: store,
            backgroundEventsFinished: { _ in })
        let session = URLSession(configuration: .ephemeral)
        defer {
            delegate.activateDelegateQueue()
            session.invalidateAndCancel()
        }
        let task = try delegate.makeTask(session: session) {
            let task = session.dataTask(with: URL(string: "https://example.invalid/never-started")!)
            task.cancel()
            return task
        }
        let target = directory.appendingPathComponent("synthetic.movpkg", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.capture(target, taskIdentifier: task.taskIdentifier + 1))
        XCTAssertEqual(try store.load().phase, .creating)
        try store.capture(
            target, taskIdentifier: task.taskIdentifier,
            snapshot: { _ in Data("unchanged pinned identity".utf8) },
            prove: { _ in true }, namespaceProof: { _ in true })
        let before = try Data(contentsOf: store.receiptURL)
        XCTAssertThrowsError(try store.bindCreatedTask(taskIdentifier: task.taskIdentifier))
        XCTAssertThrowsError(try store.reserve(taskIdentifier: task.taskIdentifier))
        XCTAssertThrowsError(try store.beginResuming(taskIdentifier: task.taskIdentifier))
        XCTAssertThrowsError(
            try store.capture(
                directory.appendingPathComponent("different.movpkg"),
                taskIdentifier: task.taskIdentifier))
        XCTAssertEqual(try Data(contentsOf: store.receiptURL), before)
        try store.retire(resolve: { _ in .available(target) })
        let retired = try Data(contentsOf: store.receiptURL)
        XCTAssertThrowsError(try store.capture(target, taskIdentifier: task.taskIdentifier))
        XCTAssertEqual(try Data(contentsOf: store.receiptURL), retired)
    }

    func testLegacyReservedIncludingRetiredRemainsUnknownButTerminalProofStillRetires() throws {
        for retired in [false, true] {
            let (store, _) = try creationFixture()
            var json = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(contentsOf: store.receiptURL))
                    as? [String: Any])
            json.removeValue(forKey: "creationVersion")
            json["retired"] = retired
            let legacy = try JSONSerialization.data(withJSONObject: json)
            try legacy.write(to: store.receiptURL)
            XCTAssertNil(try store.load().creationVersion)
            XCTAssertThrowsError(try store.retire())
            XCTAssertThrowsError(try store.reserve())
            XCTAssertThrowsError(try store.beginCreating())
            XCTAssertEqual(try Data(contentsOf: store.receiptURL), legacy)
        }
        let (terminal, _) = try creationFixture()
        try terminal.reserve(taskIdentifier: 7)
        try terminal.recordTerminalNoAllocation(taskIdentifier: 7)
        var json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: terminal.receiptURL))
                as? [String: Any])
        json.removeValue(forKey: "creationVersion")
        try JSONSerialization.data(withJSONObject: json).write(to: terminal.receiptURL)
        XCTAssertNoThrow(try terminal.retire())
        XCTAssertEqual(try terminal.load().retired, true)
    }

    #if DEBUG
        func testBindingFailureDiagnosticEmitsOnlyFixedFlagsAndPhase() throws {
            let input = URL(string: "file:///private/tmp/synthetic-secret.movpkg")!
            let flags = FoundationNativeDownloadErrorFields.Binding(
                taskZero: true, taskMatches: false, urlPresent: false, urlMatches: false,
                retired: false, phase: .creating)
            let event = FoundationNativeDownloadErrorFields.capture(
                stage: .binding, location: input, binding: flags)
            XCTAssertEqual(
                event,
                "download.native stage=allocation.capture substage=binding outcome=failed fileURL=1 basePresent=0 plain=1 taskZero=1 taskMatches=0 urlPresent=0 urlMatches=0 retired=0 phase=creating"
            )
            XCTAssertFalse(event.contains("secret"))
            XCTAssertFalse(event.contains("file:"))
        }
    #endif

    func testActualNativeDelegateCancellationBeforeAllocationSurvivesRelaunchAndClearsAccount()
        async throws
    {
        let storageRoot = try root()
        let scope = "delegate-preallocation-cancel"
        let directory = FoundationDownloadStorage.directory(scope: scope, root: storageRoot)
        try FoundationDownloadStorage.prepare(directory)
        let identifier =
            "dev.novoluxor.velacanto.offline." + directory.lastPathComponent + "."
            + UUID().uuidString
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: identifier, trackID: "track")
        try store.reserve()
        try store.beginCreating()
        let delegate = FoundationNativeDownloadDelegate(progress: { _, _ in }, store: store)
        let session = URLSession(
            configuration: .ephemeral, delegate: delegate, delegateQueue: delegate.delegateQueue)
        defer {
            delegate.activateDelegateQueue()
            session.invalidateAndCancel()
        }
        let task = try delegate.makeTask(session: session) {
            session.dataTask(with: URL(string: "https://example.invalid/must-never-resume")!)
        }
        let gate = DownloadGate()
        let observation = NativeDownloadVerificationFixture()
        let operation = Task {
            await gate.wait()
            do {
                _ = try await delegate.run(task)
                XCTFail("Cancelled task succeeded")
            } catch { observation.finish() }
        }
        guard await gate.waitForStart() else {
            operation.cancel()
            await gate.resume()
            do {
                try await waitForExternalFixtureTask(operation, name: "abandoned native operation")
            } catch { XCTFail("Download fixture cleanup did not drain: \(error)") }
            XCTFail("Download fixture gate did not enter within 3 seconds")
            return
        }
        addTeardownBlock { @MainActor in
            operation.cancel()
            await gate.resume()
            try await self.waitForExternalFixtureTask(operation, name: "native operation teardown")
        }
        operation.cancel()  // Already cancelled before run attaches/resumes its URLSession task.
        await gate.resume()
        try await waitUntil { observation.finished }
        XCTAssertEqual(task.countOfBytesSent, 0)
        let receipt = try store.load()
        XCTAssertEqual(receipt.taskIdentifier, task.taskIdentifier)
        XCTAssertEqual(receipt.phase, .terminalNoAllocation)
        XCTAssertNil(receipt.nativeURL)
        XCTAssertEqual(receipt.retired, true)
        // Simulate cold account inventory using the actual delegate's durable terminal record.
        var manifest = FoundationDownloadManifest()
        manifest.nativePendingSessions = [identifier]
        try FoundationDownloadStorage.save(manifest, directory: directory)
        let manager = FoundationDownloads(
            scope: scope, library: DownloadsLibrary(tracks: []), root: storageRoot,
            monitorConnectivity: false,
            nativeRetirement: { identifiers, directory in
                var retired: Set<String> = []
                for identifier in identifiers {
                    let store = FoundationNativeAllocationStore(
                        directory: directory, sessionIdentifier: identifier)
                    do {
                        try store.retire()
                        retired.insert(identifier)
                    } catch {}
                }
                return retired
            })
        try await waitUntil { !manager.isLoading }
        XCTAssertTrue(
            try FoundationDownloadStorage.load(directory: directory).nativePendingSessions?.isEmpty
                == true)
        XCTAssertNoThrow(try store.load(), "Fixture receipt remained readable after inventory")
        let enumeratedReceipt = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix("native-receipt-") }))
        let expectedURL = store.receiptURL
        let identity = FoundationManagedPackageMetadata.comparison(
            try FoundationManagedPackageMetadata.resources(expectedURL),
            try FoundationManagedPackageMetadata.resources(enumeratedReceipt))
        let flags =
            "rawEqual=\(expectedURL == enumeratedReceipt) "
            + "absoluteEqual=\(expectedURL.absoluteURL == enumeratedReceipt.absoluteURL) "
            + "canonicalEqual=\(FoundationManagedPackageMetadata.equalPath(FoundationManagedPackageMetadata.canonical(expectedURL), FoundationManagedPackageMetadata.canonical(enumeratedReceipt))) "
            + "expectedHasBase=\(expectedURL.baseURL != nil) enumeratedHasBase=\(enumeratedReceipt.baseURL != nil) "
            + "file=\(identity.file.rawValue) volume=\(identity.volume.rawValue)"
        XCTAssertNoThrow(
            try FoundationNativeAllocationStore.existingReceipt(
                at: enumeratedReceipt, directory: directory),
            "Fixture receipt sweep binding: " + flags)
        let cleared = await manager.clearAccount()
        XCTAssertTrue(cleared)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testBackgroundEventsReuseExistingInventoryWithoutOpeningAnotherNativeSession() async throws
    {
        let storageRoot = try root()
        let scope = "background-inventory"
        let directory = FoundationDownloadStorage.directory(scope: scope, root: storageRoot)
        try FoundationDownloadStorage.prepare(directory)
        let identifier =
            "dev.novoluxor.velacanto.offline." + directory.lastPathComponent + "."
            + UUID().uuidString
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: identifier)
        try store.reserve()
        var manifest = FoundationDownloadManifest()
        manifest.nativePendingSessions = [identifier]
        try FoundationDownloadStorage.save(manifest, directory: directory)
        let gate = DownloadGate()
        let observation = NativeDownloadVerificationFixture()
        let manager = FoundationDownloads(
            scope: scope, library: DownloadsLibrary(tracks: []), root: storageRoot,
            monitorConnectivity: false,
            nativeTransfer: { _, _, _, _ in
                XCTFail("Callback acquired a new asset")
                throw FoundationDownloadError.network
            },
            nativeRetirement: { identifiers, directory in
                observation.recordVerification()
                await gate.wait()
                for identifier in identifiers {
                    try? FoundationNativeAllocationStore(
                        directory: directory, sessionIdentifier: identifier
                    ).retire()
                }
                return identifiers
            })
        guard await gate.waitForStart() else {
            do { try await drainDownloadFixture(manager, gate: gate) } catch {
                XCTFail("Download fixture cleanup did not drain: \(error)")
            }
            XCTFail("Download fixture gate did not enter within 3 seconds")
            return
        }
        addTeardownBlock { @MainActor in
            try await self.drainDownloadFixture(manager, gate: gate)
        }
        var completed = false
        let callback = Task {
            let admitted = await manager.reconcileBackgroundSession(identifier)
            completed = true
            return admitted
        }
        let unknown = await manager.reconcileBackgroundSession(identifier + ".unknown")
        XCTAssertFalse(unknown)
        XCTAssertFalse(completed)
        XCTAssertEqual(observation.verifications, 1)
        await gate.resume()
        try await waitForFixtureWork(
            "held testBackgroundEventsReuseExistingInventoryWithoutOpeningAnotherNativeSession completion",
            manager: manager
        ) {
            _ = await callback.value
        }
        let admitted = await callback.value
        XCTAssertFalse(admitted)
        XCTAssertEqual(observation.verifications, 1)
        XCTAssertEqual(try store.load().retired, true)
        XCTAssertTrue(
            try FoundationDownloadStorage.load(directory: directory).nativePendingSessions?.isEmpty
                == true)
        let historical = await manager.reconcileBackgroundSession(identifier)
        XCTAssertFalse(historical)
        manager.recordBackgroundSessionDrain(identifier)
        let alreadyDrainedHistorical = await manager.reconcileBackgroundSession(identifier)
        XCTAssertTrue(alreadyDrainedHistorical)
        manager.invalidate()
    }

    func testBackgroundEventsWaitForLiveAcquisitionWithoutCancellingOrDuplicatingIt() async throws {
        let storageRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
        // This fixture deliberately leaves an ambiguous native receipt. Retain its
        // protected store after owned work returns; no synthetic finality is invented.
        let scope = "background-live-acquisition"
        let track = item("live-native")
        let directory = FoundationDownloadStorage.directory(scope: scope, root: storageRoot)
        let gate = OneShotDownloadGate()
        let observation = NativeDownloadVerificationFixture()
        let terminalDelivery = NativeDownloadVerificationFixture()
        let manager = FoundationDownloads(
            scope: scope, library: DownloadsLibrary(tracks: [track]), root: storageRoot,
            monitorConnectivity: false, requestedQuality: { .aac192 },
            systemManagedDownloads: { true },
            nativeTransfer: { _, store, _, _ in
                observation.recordVerification()
                let delegate = FoundationNativeDownloadDelegate(
                    progress: { _, _ in }, store: store,
                    backgroundEventsFinished: { incoming in
                        XCTAssertEqual(incoming, store.sessionIdentifier)
                        terminalDelivery.recordVerification()
                    })
                // A pre-cancelled task cannot issue network requests. The test drives
                // the actual delegate's run continuation and fatal callback directly.
                try store.reserve()
                try store.beginCreating()
                let session = URLSession(configuration: .ephemeral)
                let task = try delegate.makeTask(session: session) {
                    session.dataTask(with: URL(string: "https://example.invalid/never-started")!)
                }
                task.cancel()
                defer {
                    session.invalidateAndCancel()
                    XCTAssertEqual(task.countOfBytesSent, 0)
                }
                let failure = Task {
                    await gate.wait()
                    delegate.urlSessionDidFinishEvents(forBackgroundURLSession: session)
                    delegate.urlSession(
                        session,
                        didBecomeInvalidWithError: URLError(.backgroundSessionWasDisconnected))
                    delegate.urlSession(
                        session,
                        didBecomeInvalidWithError: URLError(.backgroundSessionWasDisconnected))
                }
                do {
                    _ = try await delegate.run(task)
                    await failure.value
                    XCTFail("Systemic invalidation returned a successful allocation")
                    throw FoundationDownloadError.incomplete
                } catch {
                    await failure.value
                    throw error
                }
            },
            nativeRetirement: { _, _ in
                XCTFail("Live task opened a duplicate recovery session")
                return []
            })
        var callback: Task<Bool, Never>?
        var drainAttempted = false
        func drainOwnedWork() async -> Bool {
            guard !drainAttempted else { return false }
            drainAttempted = true
            let finished = XCTestExpectation(description: "live acquisition fixture drained")
            let drain = Task {
                let cleared = await manager.clearAccount()
                if let callback { _ = await callback.value }
                finished.fulfill()
                return cleared
            }
            let result = await XCTWaiter.fulfillment(of: [finished], timeout: 5)
            guard result == .completed else {
                drain.cancel()
                return false
            }
            let cleared = await drain.value
            XCTAssertFalse(cleared, "Ambiguous live acquisition receipt must refuse cleanup")
            await rootRetention.retain()
            guard !cleared else { return false }
            return true
        }
        do {
            manager.updateConnectivity(isAllowed: true)
            manager.download(track)
            try await waitUntilAsync { await gate.started }
            let identifier = try XCTUnwrap(
                FoundationDownloadStorage.load(directory: directory).nativePendingSessions?.first)
            let store = FoundationNativeAllocationStore(
                directory: directory, sessionIdentifier: identifier)
            try await waitUntil { (try? store.load().phase) == .resuming }
            manager.recordBackgroundSessionDrain(identifier)
            XCTAssertTrue(manager.backgroundSessionHasDrained(identifier))
            guard manager.backgroundSessionHasDrained(identifier) else { throw CancellationError() }
            #if DEBUG
                let joinEntered = XCTestExpectation(description: "live session join registered")
                let functionReturned = XCTestExpectation(
                    description: "background reconcile returned")
                var joinTime: ContinuousClock.Instant?
                var functionReturnTime: ContinuousClock.Instant?
                var joinCount = 0
                var returnCount = 0
                manager.backgroundSessionJoinEnteredForTesting = { incoming, instant in
                    guard incoming == identifier else { return }
                    joinCount += 1
                    if joinTime == nil {
                        joinTime = instant
                        joinEntered.fulfill()
                    }
                }
                manager.backgroundSessionReconcileReturnedForTesting = { incoming, instant in
                    guard incoming == identifier else { return }
                    returnCount += 1
                    if functionReturnTime == nil {
                        functionReturnTime = instant
                        functionReturned.fulfill()
                    }
                }
                defer {
                    manager.backgroundSessionJoinEnteredForTesting = nil
                    manager.backgroundSessionReconcileReturnedForTesting = nil
                }
                func retireObservedCallback() async {
                    callback?.cancel()
                    await gate.resume()
                    manager.invalidate()
                    if !drainAttempted { _ = await drainOwnedWork() }
                }
            #endif
            var completed = false
            let callbackTask = Task {
                let admitted = await manager.reconcileBackgroundSession(identifier)
                completed = true
                return admitted
            }
            callback = callbackTask
            #if DEBUG
                guard await XCTWaiter.fulfillment(of: [joinEntered], timeout: 5) == .completed
                else {
                    await retireObservedCallback()
                    XCTFail(
                        "Live background callback did not register its session join within 5 seconds"
                    )
                    return
                }
                XCTAssertEqual(joinCount, 1)
                guard functionReturnTime == nil else {
                    await retireObservedCallback()
                    XCTFail("The actual reconcile function returned while acquisition was held")
                    return
                }
            #else
                await Task.yield()
            #endif
            XCTAssertFalse(completed)
            XCTAssertEqual(observation.verifications, 1)
            XCTAssertFalse(manager.isReady(track))
            guard !completed, observation.verifications == 1, !manager.isReady(track)
            else { throw CancellationError() }
            await gate.resume()
            #if DEBUG
                guard await XCTWaiter.fulfillment(of: [functionReturned], timeout: 5) == .completed
                else {
                    await retireObservedCallback()
                    XCTFail(
                        "Live background reconcile did not acknowledge its function return within 5 seconds"
                    )
                    return
                }
                guard let releasedAt = await gate.releasedAtForTesting,
                    let joinedAt = joinTime, let returnedAt = functionReturnTime
                else {
                    await retireObservedCallback()
                    XCTFail("Missing actual session join/release/return receipts")
                    return
                }
                XCTAssertLessThanOrEqual(joinedAt, releasedAt)
                XCTAssertGreaterThanOrEqual(
                    returnedAt, releasedAt,
                    "The actual reconcile function returned before the held producer was released")
                XCTAssertEqual(returnCount, 1)
            #endif
            let completedEvent = XCTestExpectation(description: "live background callback returned")
            var admitted: Bool?
            let callbackObserver = Task {
                admitted = await callbackTask.value
                completedEvent.fulfill()
            }
            let callbackResult = await XCTWaiter.fulfillment(of: [completedEvent], timeout: 5)
            guard callbackResult == .completed else {
                callbackObserver.cancel()
                callbackTask.cancel()
                XCTFail("Live background callback did not finish; fixture retained")
                throw CancellationError()
            }
            XCTAssertEqual(admitted, false)
            XCTAssertEqual(terminalDelivery.verifications, 1)
            XCTAssertEqual(observation.verifications, 1)
            let saved = try FoundationDownloadStorage.load(directory: directory)
            XCTAssertTrue(saved.nativePendingSessions?.contains(identifier) == true)
            XCTAssertEqual(saved.owners.first?.paused, true)
            XCTAssertEqual(manager.owners.first?.state, .failed)
            let retained = try FoundationNativeAllocationStore(
                directory: directory, sessionIdentifier: identifier
            ).load()
            XCTAssertEqual(retained.phase, .resuming)
            XCTAssertNil(retained.retired)
            XCTAssertFalse(manager.isReady(track))
            guard admitted == false, terminalDelivery.verifications == 1,
                observation.verifications == 1,
                saved.nativePendingSessions?.contains(identifier) == true,
                saved.owners.first?.paused == true,
                manager.owners.first?.state == .failed, retained.phase == .resuming,
                retained.retired == nil, !manager.isReady(track)
            else { throw CancellationError() }
            manager.invalidate()
            guard await drainOwnedWork() else {
                XCTFail("Live acquisition did not drain; fixture retained")
                throw CancellationError()
            }
        } catch {
            await gate.resume()
            manager.invalidate()
            if !drainAttempted, !(await drainOwnedWork()) {
                XCTFail("Live acquisition did not drain after failure; fixture retained")
            }
            throw error
        }
    }

    func testNativeBackgroundDelegateForwardsOnlyActualEventDrain() throws {
        let directory = try root()
        let identifier =
            "dev.novoluxor.velacanto.offline." + directory.lastPathComponent + "."
            + UUID().uuidString
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: identifier)
        let observation = NativeDownloadVerificationFixture()
        let delegate = FoundationNativeDownloadDelegate(
            progress: { _, _ in }, store: store,
            backgroundEventsFinished: { incoming in
                XCTAssertEqual(incoming, identifier)
                observation.recordVerification()
            })
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        delegate.urlSessionDidFinishEvents(forBackgroundURLSession: session)
        XCTAssertEqual(observation.verifications, 1)
        delegate.urlSession(session, didBecomeInvalidWithError: nil)
        XCTAssertEqual(observation.verifications, 1)
        delegate.urlSession(session, didBecomeInvalidWithError: URLError(.unknown))
        XCTAssertEqual(observation.verifications, 1)
        // Merely draining callbacks cannot invent a receipt, retire a file or mark ready.
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.receiptURL.path))
    }

    func testFatalSessionInvalidationBeforeRunIsLatchedWithoutAllocationOrRetirementProof()
        async throws
    {
        let directory = try root()
        try FoundationDownloadStorage.prepare(directory)
        let identifier =
            "dev.novoluxor.velacanto.offline." + directory.lastPathComponent + "."
            + UUID().uuidString
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: identifier)
        try store.reserve()
        let deliveries = NativeDownloadVerificationFixture()
        let delegate = FoundationNativeDownloadDelegate(
            progress: { _, _ in }, store: store,
            backgroundEventsFinished: { _ in deliveries.recordVerification() })
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://example.invalid/never-started")!)
        task.cancel()
        XCTAssertEqual(deliveries.verifications, 0)
        delegate.urlSessionDidFinishEvents(forBackgroundURLSession: session)
        XCTAssertEqual(deliveries.verifications, 1)
        delegate.urlSession(
            session, didBecomeInvalidWithError: URLError(.backgroundSessionWasDisconnected))
        delegate.urlSession(session, didBecomeInvalidWithError: URLError(.unknown))
        XCTAssertEqual(deliveries.verifications, 1)
        do {
            _ = try await delegate.run(task)
            XCTFail("Fatal session resumed its task")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .cleanup) }
        let beforeLateTask = try Data(contentsOf: store.receiptURL)
        delegate.urlSession(session, task: task, didCompleteWithError: URLError(.cancelled))
        XCTAssertEqual(try Data(contentsOf: store.receiptURL), beforeLateTask)
        let receipt = try store.load()
        XCTAssertTrue(delegate.failedSession)
        XCTAssertEqual(receipt.phase, .reserved)
        XCTAssertNil(receipt.nativeURL)
        XCTAssertNil(receipt.retired)
        XCTAssertEqual(task.countOfBytesSent, 0)
    }

    func testFatalSessionInvalidationBeforeColdRetirementPreservesReceiptAndCompletesOnce()
        async throws
    {
        let directory = try root()
        try FoundationDownloadStorage.prepare(directory)
        let identifier =
            "dev.novoluxor.velacanto.offline." + directory.lastPathComponent + "."
            + UUID().uuidString
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: identifier)
        try store.reserve(taskIdentifier: 1)
        try store.beginResuming(taskIdentifier: 1)
        let before = try Data(contentsOf: store.receiptURL)
        let deliveries = NativeDownloadVerificationFixture()
        let delegate = FoundationNativeDownloadDelegate(
            progress: { _, _ in }, store: store,
            backgroundEventsFinished: { _ in deliveries.recordVerification() })
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        XCTAssertEqual(deliveries.verifications, 0)
        delegate.urlSessionDidFinishEvents(forBackgroundURLSession: session)
        delegate.urlSession(
            session, didBecomeInvalidWithError: URLError(.backgroundSessionInUseByAnotherProcess))
        delegate.urlSession(session, didBecomeInvalidWithError: URLError(.unknown))
        let retirementChecks = NativeDownloadVerificationFixture()
        do {
            try await delegate.retire(
                session,
                mayRetire: {
                    retirementChecks.recordVerification()
                    return true
                })
            XCTFail("Failed reconnection invented retirement proof")
        } catch { XCTAssertEqual(error as? FoundationDownloadError, .cleanup) }
        XCTAssertEqual(retirementChecks.verifications, 0)
        XCTAssertEqual(deliveries.verifications, 1)
        XCTAssertEqual(try Data(contentsOf: store.receiptURL), before)
        XCTAssertEqual(try store.load().phase, .resuming)
        XCTAssertNil(try store.load().retired)
    }

    func testReservedReceiptAndUnknownColdResumingReceiptHaveDifferentRetirementAuthority() throws {
        let directory = try root()
        try FoundationDownloadStorage.prepare(directory)
        func store() -> FoundationNativeAllocationStore {
            .init(
                directory: directory,
                sessionIdentifier: "dev.novoluxor.velacanto.offline." + directory.lastPathComponent
                    + "." + UUID().uuidString)
        }
        let reserved = store()
        try reserved.reserve(taskIdentifier: 1)
        try reserved.retire()  // Durable ordering proves no resume was issued.
        XCTAssertEqual(try reserved.load().retired, true)
        let unknown = store()
        try unknown.reserve(taskIdentifier: 2)
        try unknown.beginResuming(taskIdentifier: 2)
        let relaunched = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: unknown.sessionIdentifier)
        XCTAssertThrowsError(try relaunched.retire())
        XCTAssertEqual(try relaunched.load().phase, .resuming)
        XCTAssertNil(try relaunched.load().retired)
        let missing = store()
        XCTAssertThrowsError(try missing.retire())  // Missing receipt is never "no allocation".
    }

    func testColdDelegateTerminalWithoutEarlierAllocationCallbackDoesNotInventNoAllocationProof()
        throws
    {
        let directory = try root()
        try FoundationDownloadStorage.prepare(directory)
        let identifier =
            "dev.novoluxor.velacanto.offline." + directory.lastPathComponent + "."
            + UUID().uuidString
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: identifier)
        let coldDelegate = FoundationNativeDownloadDelegate(progress: { _, _ in }, store: store)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://example.invalid/never-started")!)
        try store.reserve(taskIdentifier: task.taskIdentifier)
        try store.beginResuming(taskIdentifier: task.taskIdentifier)
        // This delegate never owned the original live run, so a terminal callback in
        // the new process cannot prove that no earlier allocation callback occurred.
        coldDelegate.urlSession(session, task: task, didCompleteWithError: URLError(.cancelled))
        XCTAssertEqual(try store.load().phase, .resuming)
        XCTAssertNil(try store.load().retired)
        XCTAssertThrowsError(try store.retire())
    }

    func testExplicitRetryRevalidatesQuarantinedNativeWithoutReacquiringOrFalseReady() async throws
    {
        try await checkNativeRevalidation(.retry)
    }

    func testForegroundRevalidatesQuarantinedNativeWithoutReacquiringOrFalseReady() async throws {
        try await checkNativeRevalidation(.foreground)
    }

    func testDownloadAgainWaitsForFullNativeVerification() async throws {
        try await checkNativeRevalidation(.again)
    }

    func testDownloadAgainRejectsResolvableButUnplayablePackage() async throws {
        try await checkNativeRevalidation(.againRejected)
    }

    func testSceneActivationRecoversNativeTrackAndPlaylistRefreshWithdrawsStaleReadiness()
        async throws
    {
        try await checkNativeRevalidation(.scene)
    }

    private enum NativeRecovery: Sendable {
        case retry, foreground, scene, again, againRejected
    }

    private func checkNativeRevalidation(_ recovery: NativeRecovery) async throws {
        let storageRoot = try root()
        let scope = "native-revalidation"
        let directory = FoundationDownloadStorage.directory(scope: scope, root: storageRoot)
        try FoundationDownloadStorage.prepare(directory)
        let track = item("recoverable-native")
        let package = FoundationNativeDownloadPackage(
            nativeURL: directory.appendingPathComponent("issued.movpkg"),
            bookmark: Data("unchanged pinned bookmark".utf8), sessionIdentifier: "synthetic")
        var manifest = FoundationDownloadManifest()
        manifest.owners = [
            .init(
                id: "track:" + track.id, item: FoundationStoredDownloadItem(track),
                tracks: [FoundationStoredDownloadItem(track)], paused: false, expanded: true,
                requestedQuality: .aac192, systemManaged: true)
        ]
        manifest.files[track.id] = .init(
            name: "pinned.movpkg", bytes: 1, digest: "", nativePackage: package)
        try FoundationDownloadStorage.save(manifest, directory: directory)
        let fixture = NativeDownloadVerificationFixture()
        let manager = FoundationDownloads(
            scope: scope, library: DownloadsLibrary(tracks: [track]), root: storageRoot,
            transfer: { _, _, _, _ in XCTFail("Revalidation must not download progressive bytes") },
            monitorConnectivity: false,
            nativeTransfer: { _, _, _, _ in
                XCTFail("Revalidation must not reacquire native media")
                throw FoundationDownloadError.response
            },
            nativeResolution: { _, _ in
                fixture.available ? .available(package.nativeURL) : .unverifiable
            },
            verifyInventoryFiles: { files, _ in
                if !files.isEmpty { fixture.recordVerification() }
                return fixture.available && recovery != .againRejected ? files : [:]
            })
        try await waitUntil { !manager.isLoading }
        manager.updateConnectivity(isAllowed: true)
        XCTAssertFalse(manager.isReady(track))
        XCTAssertEqual(manager.owners.first?.state, .failed)
        let before = fixture.verifications
        fixture.makeAvailable()
        switch recovery {
        case .retry:
            manager.retry(ownerID: "track:" + track.id)
        case .foreground:
            manager.refreshPresentation()
        case .scene:
            manager.reconcilePlaylists(afterForeground: true)
            manager.reconcilePlaylists(afterForeground: true)
        case .again, .againRejected:
            manager.downloadAgain(track)
        }
        // Ownership alone doesn't publish ready synchronously; full verifier must finish.
        XCTAssertFalse(manager.isReady(track))
        XCTAssertTrue(manager.downloadedSongs.isEmpty)
        if recovery == .againRejected {
            try await waitUntil {
                fixture.verifications > before && manager.errorMessage != nil
            }
            XCTAssertFalse(manager.isReady(track))
            XCTAssertTrue(manager.downloadedSongs.isEmpty)
            XCTAssertEqual(manager.owners.first?.state, .failed)
        } else {
            try await waitUntil { manager.isReady(track) }
            XCTAssertEqual(manager.owners.first?.state, .ready)
        }
        XCTAssertEqual(fixture.verifications, before + 1)
        if recovery == .scene {
            XCTAssertEqual(manager.owners.first?.availability, .ready)
            fixture.makeUnavailable()
            manager.reconcilePlaylists()
            XCTAssertFalse(manager.isReady(track))
            XCTAssertTrue(manager.downloadedSongs.isEmpty)
            XCTAssertEqual(manager.owners.first?.availability, .unavailable)
            XCTAssertEqual(manager.owners.first?.state, .failed)
            #if DEBUG
                XCTAssertNil(manager.inventoryTaskForTesting)
            #endif
            fixture.makeAvailable()
            manager.reconcilePlaylists(afterForeground: true)
            XCTAssertFalse(manager.isReady(track))
            try await waitUntil { manager.isReady(track) }
            XCTAssertEqual(manager.owners.first?.availability, .ready)
            XCTAssertEqual(fixture.verifications, before + 2)
        }
        let persisted = try FoundationDownloadStorage.load(directory: directory)
        XCTAssertEqual(persisted.files[track.id]?.nativePackage?.bookmark, package.bookmark)
        XCTAssertFalse(persisted.excludedTrackIDs?.contains(track.id) == true)
        manager.invalidate()
    }

    func testNativeCallbackAcceptsOnlySuppliedLocalFileBaseResolution() throws {
        let base = URL(
            fileURLWithPath: "/private/tmp/com.apple.UserManagedAssets.synthetic/",
            isDirectory: true)
        let based = try XCTUnwrap(URL(string: "asset%20one.movpkg", relativeTo: base))
        XCTAssertNotNil(based.baseURL)
        let result = try FoundationNativeDownloadDelegate.validatedCallbackURL(based)
        XCTAssertEqual(result, based.absoluteURL)
        XCTAssertNil(result.baseURL)
        XCTAssertTrue(FoundationManagedPackageMetadata.plain(result))
        // No normalization of the issued spelling or symlink-style prefix is allowed.
        let issued = try XCTUnwrap(URL(string: "file:///private/tmp/.nofollow/asset%20two.movpkg"))
        XCTAssertEqual(try FoundationNativeDownloadDelegate.validatedCallbackURL(issued), issued)
        let localhost = try XCTUnwrap(URL(string: "file://localhost/private/tmp/asset.movpkg"))
        XCTAssertEqual(
            try FoundationNativeDownloadDelegate.validatedCallbackURL(localhost),
            localhost.absoluteURL)
    }

    func testNativeCallbackRejectsNonlocalOrCredentialedSuppliedComponents() throws {
        for raw in [
            "https://foreign.invalid/asset.movpkg", "relative.movpkg", "file:relative.movpkg",
            "file://foreign.invalid/private/tmp/asset.movpkg",
            "file://user:password@localhost/private/tmp/asset.movpkg",
            "file:///private/tmp/asset.movpkg?ApiKey=synthetic",
            "file:///private/tmp/asset.movpkg#fragment",
        ] {
            let invalid = try XCTUnwrap(URL(string: raw))
            XCTAssertThrowsError(try FoundationNativeDownloadDelegate.validatedCallbackURL(invalid))
        }
        // The child itself can hide a base query/fragment. Every supplied base node
        // must be validated before taking Foundation's absolute resolution.
        for rawBase in [
            "https://foreign.invalid/root/", "file://foreign.invalid/private/tmp/root/",
            "file:///private/tmp/root/?ApiKey=synthetic", "file:///private/tmp/root/#fragment",
        ] {
            let base = try XCTUnwrap(URL(string: rawBase))
            let child = try XCTUnwrap(URL(string: "asset.movpkg", relativeTo: base))
            XCTAssertNotNil(child.baseURL)
            XCTAssertThrowsError(try FoundationNativeDownloadDelegate.validatedCallbackURL(child))
        }
    }

    func testNormalizedNativeCallbackPinsTheSameAbsoluteURLThroughStoreCapture() throws {
        let directory = try root()
        try FoundationDownloadStorage.prepare(directory)
        let base = directory.appendingPathComponent("synthetic-namespace", isDirectory: true)
        let supplied = try XCTUnwrap(URL(string: "asset.movpkg", relativeTo: base))
        let absolute = try FoundationNativeDownloadDelegate.validatedCallbackURL(supplied)
        try FileManager.default.createDirectory(at: absolute, withIntermediateDirectories: true)
        let store = FoundationNativeAllocationStore(
            directory: directory,
            sessionIdentifier: "dev.novoluxor.velacanto.offline." + directory.lastPathComponent
                + "." + UUID().uuidString)
        try store.reserve(taskIdentifier: 7)
        try store.beginResuming(taskIdentifier: 7)
        var snapshots: [URL] = []
        try store.capture(
            absolute, taskIdentifier: 7,
            snapshot: { url in
                XCTAssertNil(url.baseURL)
                XCTAssertTrue(FoundationManagedPackageMetadata.plain(url))
                snapshots.append(url)
                return Data("synthetic pinned snapshot".utf8)
            },
            prove: { package in
                XCTAssertEqual(package.nativeURL, absolute)
                return true
            },
            namespaceProof: { url in
                XCTAssertEqual(url, absolute)
                return true
            })
        XCTAssertEqual(snapshots, [absolute.deletingLastPathComponent(), absolute])
        let package = try store.completedPackage(taskIdentifier: 7)
        XCTAssertEqual(package.nativeURL, absolute)
        XCTAssertEqual(package.nativeURL, supplied.absoluteURL)
        XCTAssertNil(package.nativeURL.baseURL)
        // Durable storage still refuses the raw based representation directly.
        XCTAssertThrowsError(try store.capture(supplied, taskIdentifier: 7))
        XCTAssertEqual(try store.completedPackage(taskIdentifier: 7).bookmark, package.bookmark)
    }

    func testNativeDiagnosticFollowupPreservesEarlyURLAndTaskBindingRejection() throws {
        let directory = try root()
        try FoundationDownloadStorage.prepare(directory)
        let identifier =
            "dev.novoluxor.velacanto.offline." + directory.lastPathComponent + "."
            + UUID().uuidString
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: identifier, trackID: "track")
        try store.reserve(taskIdentifier: 1)
        try store.beginResuming(taskIdentifier: 1)
        let based = try XCTUnwrap(
            URL(string: "asset.movpkg", relativeTo: directory))
        XCTAssertNotNil(based.baseURL)
        let plain = based.absoluteURL
        for (url, task) in [(based, 1), (plain, 2)] {
            XCTAssertThrowsError(
                try store.capture(
                    url, taskIdentifier: task,
                    snapshot: { _ in
                        XCTFail("Early rejection reached bookmark access")
                        return Data()
                    },
                    prove: { _ in
                        XCTFail("Early rejection reached ownership proof")
                        return false
                    },
                    namespaceProof: { _ in
                        XCTFail("Early rejection reached namespace access")
                        return false
                    }))
            let retained = try store.load()
            XCTAssertEqual(retained.phase, .resuming)
            XCTAssertEqual(retained.taskIdentifier, 1)
            XCTAssertNil(retained.nativeURL)
            XCTAssertNil(retained.package)
            XCTAssertNil(retained.namespaceBookmark)
            XCTAssertNil(retained.retired)
        }
    }

    func testNativeCallbackBookmarkFailureRetainsDurableObservedAuthority() throws {
        let directory = try root()
        try FoundationDownloadStorage.prepare(directory)
        let session =
            "dev.novoluxor.velacanto.offline." + directory.lastPathComponent + "."
            + UUID().uuidString
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: session, trackID: "track")
        let target = directory.appendingPathComponent("synthetic.movpkg", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        var calls = 0
        XCTAssertThrowsError(
            try store.capture(
                target, taskIdentifier: 7,
                snapshot: { _ in
                    // Synchronous ordering: authority is on disk before either bookmark call.
                    XCTAssertEqual(try store.load().nativeURL, target)
                    calls += 1
                    if calls == 2 { throw CocoaError(.fileReadNoPermission) }
                    return Data("namespace snapshot".utf8)
                },
                prove: { _ in
                    XCTFail("Failed snapshot cannot authorize reuse")
                    return true
                }, namespaceProof: { _ in true }))
        let relaunched = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: session)
        let receipt = try relaunched.load()
        XCTAssertEqual(receipt.taskIdentifier, 7)
        XCTAssertEqual(receipt.trackID, "track")
        XCTAssertNil(receipt.package)
        XCTAssertNotNil(receipt.namespaceBookmark)
        XCTAssertThrowsError(
            try relaunched.retire(
                resolve: { _ in .unverifiable },
                remove: { _ in XCTFail("Unproved target must survive") }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        XCTAssertNil(try relaunched.load().retired)
    }

    func testNativeDurableReceiptSurvivesCancellationAndRetiresIdempotentlyAfterRelaunch() throws {
        let directory = try root()
        try FoundationDownloadStorage.prepare(directory)
        let session =
            "dev.novoluxor.velacanto.offline." + directory.lastPathComponent + "."
            + UUID().uuidString
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: session, trackID: "track")
        try store.reserve()
        try store.beginCreating()
        try store.bindCreatedTask(taskIdentifier: 8)
        let target = directory.appendingPathComponent("synthetic.movpkg", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try store.capture(
            target, taskIdentifier: 8, snapshot: { _ in Data("pinned identity".utf8) },
            prove: { _ in true }, namespaceProof: { _ in true })
        let pinned = try store.completedPackage(taskIdentifier: 8)
        // Replayed callback must reuse the pinned snapshot, never refresh it from a path.
        try store.capture(
            target, taskIdentifier: 8,
            snapshot: { _ in
                XCTFail("Snapshot refreshed")
                return Data()
            })
        XCTAssertEqual(try store.completedPackage(taskIdentifier: 8).bookmark, pinned.bookmark)
        XCTAssertThrowsError(try store.capture(target, taskIdentifier: 9))
        let relaunched = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: session)
        try relaunched.retire(resolve: { _ in .available(target) })
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(try relaunched.load().retired, true)
        // A crash before manifest publication leaves a protected tombstone, not a bare ID.
        try relaunched.retire(resolve: { _ in
            XCTFail("Retired allocation re-opened")
            return .unverifiable
        })
        XCTAssertEqual(try relaunched.load().retired, true)
    }

    func testOwnedNativeResourceRejectsGenerationChangeReplacementAndDistinguishesConfirmedAbsence()
        throws
    {
        typealias Metadata = FoundationManagedPackageMetadata
        let home = try root()
        let namespace = home.appendingPathComponent(
            "Library/com.apple.UserManagedAssets.synthetic", isDirectory: true)
        let target = namespace.appendingPathComponent("asset.movpkg", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let bookmark = try target.bookmarkData(
            options: [], includingResourceValuesForKeys: Set(Metadata.keys), relativeTo: nil)
        let namespaceBookmark = try namespace.bookmarkData(
            options: [], includingResourceValuesForKeys: Set(Metadata.keys), relativeTo: nil)
        let package = FoundationNativeDownloadPackage(
            nativeURL: target, bookmark: bookmark,
            sessionIdentifier: "synthetic", namespaceBookmark: namespaceBookmark)
        func stable(_ url: URL) throws -> [URLResourceKey: Any] {
            var values = try Metadata.resources(url)
            values[.generationIdentifierKey] = Data([1]) as NSData
            return values
        }
        func inspect(_ read: (URL) throws -> [URLResourceKey: Any]) -> Metadata.Result {
            var report = Metadata.Report()
            report.bound = true
            return Metadata.inspectResult(
                .init(nativeURL: target, canonicalURL: target, completedBookmark: bookmark),
                home: home, initial: report, readResources: read)
        }
        XCTAssertNotNil(inspect(stable).resolvedURL)
        let canonicalTarget = Metadata.canonical(target)
        func isSyntheticTarget(_ url: URL) -> Bool {
            Metadata.equalPath(Metadata.canonical(url), canonicalTarget)
        }
        var reads = 0
        let changing = inspect { url in
            var values = try stable(url)
            if isSyntheticTarget(url) {
                reads += 1
                values[.generationIdentifierKey] = Data([UInt8(reads)]) as NSData
            }
            return values
        }
        XCTAssertGreaterThanOrEqual(
            reads, 2, "Changing reader must reach the same canonical synthetic target twice")
        XCTAssertNil(changing.resolvedURL)
        try FileManager.default.removeItem(at: target)
        XCTAssertTrue(package.provesMissing(home: home, resources: stable))
        if case .provenMissing = package.resolution(
            home: home, inspect: { _ in inspect(stable) },
            missing: { $0.provesMissing(home: home, resources: stable) })
        {
        } else {
            XCTFail("Confirmed owned namespace absence was not recognized")
        }
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        // Deterministically model an already-replaced resource with different file identity.
        let replaced = inspect { url in
            var values = try stable(url)
            if isSyntheticTarget(url) {
                values[.fileResourceIdentifierKey] = Data("different file".utf8) as NSData
            }
            return values
        }
        XCTAssertNil(replaced.resolvedURL)
        if case .unverifiable = package.resolution(
            home: home, inspect: { _ in replaced },
            missing: { $0.provesMissing(home: home, resources: stable) })
        {
        } else {
            XCTFail("Replacement became absence or availability")
        }
        XCTAssertFalse(
            package.provesMissing(
                home: home, resources: { _ in throw CocoaError(.fileReadNoPermission) }))
    }

    #if DEBUG
        func testNativeMetadataDiagnosticContainsOnlyFixedReportFields() throws {
            var report = FoundationManagedPackageMetadata.Report()
            report.bound = true
            report.stage = .directory
            report.error = .init(domain: .cocoa, code: 260)
            let event = FoundationManagedPackageMetadata.diagnosticEvent(report)
            let prefix = "download.native stage=metadata report="
            XCTAssertTrue(event.hasPrefix(prefix))
            let data = try XCTUnwrap(String(event.dropFirst(prefix.count)).data(using: .utf8))
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(fields["stage"] as? String, "directory")
            XCTAssertEqual(fields["bound"] as? Bool, true)
            XCTAssertEqual(fields["nativeCacheQueried"] as? Bool, false)
            XCTAssertEqual(fields["receiptWritten"] as? Bool, false)
            let error = try XCTUnwrap(fields["error"] as? [String: Any])
            XCTAssertEqual(Set(error.keys), ["domain", "code"])
            XCTAssertEqual(error["domain"] as? String, "cocoa")
            XCTAssertEqual(error["code"] as? Int, 260)
            XCTAssertLessThanOrEqual(data.count, 8192)
            for key in ["nativeURL", "canonicalURL", "bookmark", "sessionIdentifier", "scope"] {
                XCTAssertNil(fields[key])
            }
        }
    #endif

    func testNativeAbsenceRejectsIssuedAliasWhileCompletedBookmarkTargetExists() throws {
        typealias Metadata = FoundationManagedPackageMetadata
        let home = try root()
        let namespace = home.appendingPathComponent("Library/com.apple.UserManagedAssets.synthetic")
        let target = namespace.appendingPathComponent("asset.movpkg")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let bookmark = try target.bookmarkData(
            options: [], includingResourceValuesForKeys: Set(Metadata.keys), relativeTo: nil)
        let parentBookmark = try namespace.bookmarkData(
            options: [], includingResourceValuesForKeys: Set(Metadata.keys), relativeTo: nil)
        let issuedHome = home.appendingPathComponent("issued-alias")
        let issuedNamespace = issuedHome.appendingPathComponent(
            "Library/com.apple.UserManagedAssets.synthetic")
        let issued = issuedNamespace.appendingPathComponent("asset.movpkg")
        let package = FoundationNativeDownloadPackage(
            nativeURL: issued, bookmark: bookmark, sessionIdentifier: "synthetic",
            namespaceBookmark: parentBookmark)
        func resources(_ url: URL) throws -> [URLResourceKey: Any] {
            let mapped: URL
            if url.path == issuedNamespace.path {
                mapped = namespace
            } else if url.path == issuedHome.path {
                mapped = home
            } else if url.path == issuedHome.appendingPathComponent("Library").path {
                mapped = home.appendingPathComponent("Library")
            } else {
                mapped = url
            }
            var values = try Metadata.resources(mapped)
            values[.generationIdentifierKey] = Data([1]) as NSData
            return values
        }
        var rejectedProbes = 0
        XCTAssertFalse(
            package.provesMissing(
                home: home, resources: resources,
                absent: { _ in
                    rejectedProbes += 1
                    return true
                },
                resolveBookmark: { data in
                    if data == bookmark { throw CocoaError(.fileReadNoPermission) }
                    XCTFail("Permission failure must not use an absence fallback")
                    return namespace
                }))
        let differentLeaf = FoundationNativeDownloadPackage(
            nativeURL: issuedNamespace.appendingPathComponent("different.movpkg"),
            bookmark: bookmark, sessionIdentifier: "synthetic", namespaceBookmark: parentBookmark)
        XCTAssertFalse(
            differentLeaf.provesMissing(
                home: home, resources: resources,
                absent: { _ in
                    rejectedProbes += 1
                    return true
                },
                resolveBookmark: { data in
                    if data == bookmark { throw CocoaError(.fileNoSuchFile) }
                    return namespace
                }))
        let foreignNamespace = home.appendingPathComponent(
            "Library/com.apple.UserManagedAssets.foreign")
        try FileManager.default.createDirectory(
            at: foreignNamespace, withIntermediateDirectories: true)
        XCTAssertFalse(
            package.provesMissing(
                home: home, resources: resources,
                absent: { _ in
                    rejectedProbes += 1
                    return true
                },
                resolveBookmark: { data in
                    if data == bookmark { throw CocoaError(.fileNoSuchFile) }
                    return foreignNamespace
                }))
        XCTAssertEqual(rejectedProbes, 0)
        var probes: [String] = []
        XCTAssertFalse(
            package.provesMissing(
                home: home, resources: resources,
                absent: {
                    probes.append($0.path)
                    return true
                },
                resolveBookmark: { _ in target }))
        XCTAssertEqual(probes, [target.path, target.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        // Even an alias that returns ENOENT cannot overrule Foundation presence.
        XCTAssertThrowsError(
            try package.removeOwnedPackage(
                resolved: .available(target), remove: { _ in }, resources: resources,
                absent: { _ in true }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        try package.removeOwnedPackage(
            resolved: .available(target), resources: resources)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testInterruptedNativeAliasAbsenceRetiresReceiptAndAllowsFreshAllocation() throws {
        typealias Metadata = FoundationManagedPackageMetadata
        let home = try root()
        let namespace = home.appendingPathComponent("Library/com.apple.UserManagedAssets.synthetic")
        try FileManager.default.createDirectory(at: namespace, withIntermediateDirectories: true)
        let target = namespace.appendingPathComponent("cancelled.movpkg")
        let parentBookmark = try namespace.bookmarkData(
            options: [], includingResourceValuesForKeys: Set(Metadata.keys), relativeTo: nil)
        let issued = home.appendingPathComponent(
            "issued-alias/Library/com.apple.UserManagedAssets.synthetic/cancelled.movpkg")
        let directory = FoundationDownloadStorage.directory(scope: "cancel-retry", root: home)
        try FoundationDownloadStorage.prepare(directory)
        let identifier =
            "dev.novoluxor.velacanto.offline." + directory.lastPathComponent + "."
            + UUID().uuidString
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: identifier, trackID: "synthetic")
        try store.reserve()
        try store.beginCreating()
        try store.bindCreatedTask(taskIdentifier: 1)
        try store.beginResuming(taskIdentifier: 1)
        func resources(_ url: URL) throws -> [URLResourceKey: Any] {
            var values = try Metadata.resources(url)
            values[.generationIdentifierKey] = Data([1]) as NSData
            return values
        }
        let parentValues = try resources(namespace)
        try store.announce(
            issued, taskIdentifier: 1, snapshot: { _ in parentBookmark },
            namespaceProof: { _ in true }, resources: { _ in parentValues },
            embedded: { _ in parentValues })
        XCTAssertNil(try store.load().package)
        try store.retire(resolve: { package in
            // The cancelled OS allocation is absent in the bound namespace. A raw
            // issued alias cannot establish this; it must not block a later retry.
            package.provesMissing(
                home: home, resources: resources,
                absent: { $0.path == target.path }, resolveBookmark: { _ in namespace })
                ? .provenMissing : .unverifiable
        })
        XCTAssertEqual(try store.load().retired, true)
        let retry = FoundationNativeAllocationStore(
            directory: directory,
            sessionIdentifier:
                "dev.novoluxor.velacanto.offline." + directory.lastPathComponent + "."
                + UUID().uuidString,
            trackID: "synthetic")
        try retry.reserve()
        try retry.beginCreating()
        try retry.bindCreatedTask(taskIdentifier: 2)
        try retry.beginResuming(taskIdentifier: 2)
        XCTAssertEqual(try retry.load().phase, .resuming)
        XCTAssertEqual(try retry.load().taskIdentifier, 2)
        XCTAssertEqual(try store.load().retired, true)
    }

    func testFinalizedPartialIssuedAliasUsesPinnedNamespaceForRemoval() throws {
        typealias Metadata = FoundationManagedPackageMetadata
        let home = try root()
        let namespace = home.appendingPathComponent("Library/com.apple.UserManagedAssets.alias")
        let target = namespace.appendingPathComponent("partial.movpkg")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: target.appendingPathComponent("partial"))
        // AVFoundation's issued address can retain a nofollow/container alias while
        // its pinned namespace bookmark resolves the current, owned directory.
        let issued = URL(fileURLWithPath: "/.nofollow" + target.path)
        let directory = FoundationDownloadStorage.directory(scope: "partial-alias", root: home)
        try FoundationDownloadStorage.prepare(directory)
        let store = FoundationNativeAllocationStore(
            directory: directory,
            sessionIdentifier: "dev.novoluxor.velacanto.offline." + directory.lastPathComponent
                + "." + UUID().uuidString, trackID: "synthetic")
        try store.reserve()
        try store.beginCreating()
        try store.bindCreatedTask(taskIdentifier: 1)
        try store.beginResuming(taskIdentifier: 1)
        func resources(_ url: URL) throws -> [URLResourceKey: Any] {
            // Foundation may recognize .nofollow on macOS; model the measured
            // original-address ownership failure explicitly without assuming absence.
            if url.pathComponents.contains(".nofollow") {
                throw CocoaError(.fileReadNoSuchFile)
            }
            var values = try Metadata.resources(url)
            values[.generationIdentifierKey] = Data([1]) as NSData
            return values
        }
        XCTAssertFalse(
            FoundationNativeDownloadPackage.ownsNamespace(issued, home: home, resources: resources))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        let parentValues = try resources(namespace)
        let bookmark = try namespace.bookmarkData(
            options: [], includingResourceValuesForKeys: Set(Metadata.keys), relativeTo: nil)
        try store.announce(
            issued, taskIdentifier: 1, snapshot: { _ in bookmark },
            namespaceProof: { _ in true }, resources: { _ in parentValues },
            embedded: { _ in parentValues })
        XCTAssertThrowsError(
            try store.retire(home: home, resources: resources, resolve: { _ in .unverifiable }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        XCTAssertNil(try store.load().retired)
        let mismatched = FoundationNativeDownloadPackage(
            nativeURL: issued.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("com.apple.UserManagedAssets.other")
                .appendingPathComponent(target.lastPathComponent),
            bookmark: Data(), sessionIdentifier: store.sessionIdentifier,
            namespaceBookmark: bookmark)
        var mismatchedTargetReads = 0
        XCTAssertThrowsError(
            try mismatched.removeInterruptedAllocation(
                home: home,
                resources: { url in
                    if url.path == target.path { mismatchedTargetReads += 1 }
                    return try resources(url)
                }, remove: { _ in XCTFail("Mismatched saved namespace must not remove payload") }))
        XCTAssertEqual(mismatchedTargetReads, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        try store.retire(
            allowPartialAllocation: true, home: home, resources: resources,
            resolve: { _ in .unverifiable })
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertTrue(try store.load().hasProvenRetirement)
        XCTAssertNil(try store.load().package)
    }

    func testPartialNativeRetirementRequiresFinalityAndPreservesFailedCompletionAuthority() throws {
        typealias Metadata = FoundationManagedPackageMetadata
        let home = try root()
        let namespace = home.appendingPathComponent("Library/com.apple.UserManagedAssets.partial")
        let target = namespace.appendingPathComponent("partial.movpkg")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let directory = FoundationDownloadStorage.directory(scope: "partial", root: home)
        try FoundationDownloadStorage.prepare(directory)
        let store = FoundationNativeAllocationStore(
            directory: directory,
            sessionIdentifier: "dev.novoluxor.velacanto.offline." + directory.lastPathComponent
                + "." + UUID().uuidString, trackID: "synthetic")
        try store.reserve()
        try store.beginCreating()
        try store.bindCreatedTask(taskIdentifier: 1)
        try store.beginResuming(taskIdentifier: 1)
        func resources(_ url: URL) throws -> [URLResourceKey: Any] {
            var values = try Metadata.resources(url)
            values[.generationIdentifierKey] = Data([1]) as NSData
            return values
        }
        let parentValues = try resources(namespace)
        let parentBookmark = try namespace.bookmarkData(
            options: [], includingResourceValuesForKeys: Set(Metadata.keys), relativeTo: nil)
        try store.announce(
            target, taskIdentifier: 1, snapshot: { _ in parentBookmark },
            namespaceProof: { _ in true }, resources: { _ in parentValues },
            embedded: { _ in parentValues })
        XCTAssertThrowsError(try store.retire(resolve: { _ in .unverifiable }))
        XCTAssertThrowsError(
            try store.retire(
                allowPartialAllocation: true, home: try root(), resources: resources,
                resolve: { _ in .unverifiable }))
        let foreignDirectory = FoundationDownloadStorage.directory(
            scope: "other-account", root: home)
        try FoundationDownloadStorage.prepare(foreignDirectory)
        let foreign = FoundationNativeAllocationStore(
            directory: foreignDirectory, sessionIdentifier: store.sessionIdentifier)
        try FileManager.default.copyItem(at: store.receiptURL, to: foreign.receiptURL)
        XCTAssertThrowsError(
            try foreign.retire(
                allowPartialAllocation: true, home: home, resources: resources,
                resolve: { _ in .unverifiable }))
        // Bookmark resolution can return a different spelling of the temporary directory.
        // Inject faults against the actual fixture identities before changing their metadata.
        let targetValues = try resources(target)
        func matches(_ values: [URLResourceKey: Any], _ fixture: [URLResourceKey: Any]) -> Bool {
            let identity = Metadata.comparison(values, fixture)
            return identity.file == .equal && identity.volume == .equal
        }
        var namespaceReplaced = false
        var targetReads = 0
        XCTAssertThrowsError(
            try store.retire(
                allowPartialAllocation: true, home: home,
                resources: { url in
                    var values = try resources(url)
                    if matches(values, targetValues) { targetReads += 1 }
                    if matches(values, parentValues) {
                        namespaceReplaced = true
                        values[.fileResourceIdentifierKey] =
                            Data("replaced namespace".utf8) as NSData
                    }
                    return values
                }, resolve: { _ in .unverifiable }))
        XCTAssertTrue(namespaceReplaced)
        XCTAssertEqual(targetReads, 0)
        XCTAssertThrowsError(
            try store.retire(
                allowPartialAllocation: true, home: home,
                resources: { url in
                    var values = try resources(url)
                    if matches(values, targetValues) {
                        targetReads += 1
                        if targetReads > 1 {
                            values[.fileResourceIdentifierKey] =
                                Data("replaced target".utf8) as NSData
                        }
                    }
                    return values
                }, resolve: { _ in .unverifiable }))
        XCTAssertGreaterThanOrEqual(targetReads, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        XCTAssertNil(try store.load().retired)
        for replaceNamespace in [true, false] {
            var capturedTargetReads = 0
            var handoff = false
            XCTAssertThrowsError(
                try store.retire(
                    allowPartialAllocation: true, home: home,
                    resources: { url in
                        var values = try resources(url)
                        // Replace an identity only after the original target's first
                        // and repeat reads, during handoff to the final removal helper.
                        if capturedTargetReads >= 2, matches(values, parentValues) {
                            handoff = true
                            if replaceNamespace {
                                values[.fileResourceIdentifierKey] =
                                    Data("handoff parent".utf8) as NSData
                            }
                        }
                        if matches(values, targetValues) {
                            capturedTargetReads += 1
                            if handoff && !replaceNamespace {
                                values[.fileResourceIdentifierKey] =
                                    Data("handoff target".utf8) as NSData
                            }
                        }
                        return values
                    }, resolve: { _ in .unverifiable }))
            XCTAssertTrue(handoff)
            XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
            XCTAssertNil(try store.load().retired)
        }
        XCTAssertThrowsError(
            try store.sealAnnouncement(
                target, taskIdentifier: 1,
                snapshot: { _ in throw CocoaError(.fileReadNoPermission) },
                namespaceProof: { _ in true }, resources: resources,
                embedded: { _ in parentValues }, prove: { _ in true }))
        XCTAssertEqual(try store.load().completionAttempted, true)
        XCTAssertThrowsError(
            try store.retire(
                allowPartialAllocation: true, home: home, resources: resources,
                resolve: { _ in .unverifiable }))
        XCTAssertNil(try store.load().package)
        XCTAssertNil(try store.load().retired)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
    }

    #if DEBUG
        func testColdPartialRemoveAllJoinsRetirementBeforeReportingSuccess() async throws {
            try await checkColdPartialRemoveAll(retireOwner: false, proveRetirement: true)
        }

        func testColdPartialRemoveAllRejectsUnprovedRetirement() async throws {
            try await checkColdPartialRemoveAll(retireOwner: false, proveRetirement: false)
        }

        func testColdPartialRemoveAllCannotPublishAfterOwnerRetires() async throws {
            try await checkColdPartialRemoveAll(retireOwner: true, proveRetirement: false)
        }

        private func checkColdPartialRemoveAll(retireOwner: Bool, proveRetirement: Bool)
            async throws
        {
            typealias Metadata = FoundationManagedPackageMetadata
            let home = try root()
            let namespace = home.appendingPathComponent(
                "Library/com.apple.UserManagedAssets.removeall")
            let target = namespace.appendingPathComponent("partial.movpkg")
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: target.appendingPathComponent("partial"))
            let downloadRoot = home.appendingPathComponent("downloads")
            let scope = "cold-partial-remove-all"
            let directory = FoundationDownloadStorage.directory(scope: scope, root: downloadRoot)
            try FoundationDownloadStorage.prepare(directory)
            let identifier =
                "dev.novoluxor.velacanto.offline." + directory.lastPathComponent
                + "." + UUID().uuidString
            let store = FoundationNativeAllocationStore(
                directory: directory, sessionIdentifier: identifier, trackID: "synthetic")
            try store.reserve()
            try store.beginCreating()
            try store.bindCreatedTask(taskIdentifier: 1)
            try store.beginResuming(taskIdentifier: 1)
            let stable: @Sendable (URL) throws -> [URLResourceKey: Any] = { url in
                var values = try Metadata.resources(url)
                values[.generationIdentifierKey] = Data([1]) as NSData
                return values
            }
            let parentValues = try stable(namespace)
            let parentBookmark = try namespace.bookmarkData(
                options: [], includingResourceValuesForKeys: Set(Metadata.keys), relativeTo: nil)
            try store.announce(
                target, taskIdentifier: 1, snapshot: { _ in parentBookmark },
                namespaceProof: { _ in true }, resources: { _ in parentValues },
                embedded: { _ in parentValues })
            let regular = item("retained-regular")
            let regularURL = directory.appendingPathComponent("regular.mp3")
            let regularBytes = Data("verified retained audio".utf8)
            try regularBytes.write(to: regularURL)
            try FoundationDownloadStorage.protect(regularURL)
            let stored = FoundationStoredDownloadItem(regular)
            var manifest = FoundationDownloadManifest()
            manifest.owners = [
                .init(
                    id: "track:" + regular.id, item: stored, tracks: [stored],
                    paused: true, expanded: true)
            ]
            manifest.files[regular.id] = .init(
                name: regularURL.lastPathComponent, bytes: Int64(regularBytes.count),
                digest: try FoundationDownloadStorage.digest(regularURL))
            manifest.nativePendingSessions = [identifier]
            try FoundationDownloadStorage.save(manifest, directory: directory)
            let initialReceipt = try Data(contentsOf: store.receiptURL)
            let gate = DownloadGate()
            let calls = NativeDownloadVerificationFixture()
            let retiredOwner = NativeDownloadVerificationFixture()
            let manager = FoundationDownloads(
                scope: scope, library: DownloadsLibrary(tracks: []), root: downloadRoot,
                transfer: { _, _, _, _ in XCTFail("Remove All must not acquire media") },
                monitorConnectivity: false,
                nativeRetirement: { identifiers, _ in
                    calls.recordVerification()
                    // Startup finds the cold receipt but cannot retire it in this fixture.
                    // The explicit Remove All must start its own current retirement lane.
                    guard calls.verifications == 2 else { return [] }
                    XCTAssertEqual(identifiers, [identifier])
                    await gate.wait()
                    if proveRetirement && !retiredOwner.available && !Task.isCancelled {
                        do {
                            try store.retire(
                                allowPartialAllocation: true, home: home, resources: stable,
                                resolve: { _ in .unverifiable })
                        } catch { XCTFail("Bound partial retirement did not complete") }
                    }
                    // A claimed ID is deliberately insufficient without its durable tombstone.
                    return identifiers
                })
            try await waitUntil { !manager.isLoading }
            XCTAssertEqual(calls.verifications, 1)
            let removal = Task { await manager.removeAll() }
            addTeardownBlock { @MainActor in
                removal.cancel()
                await gate.resume()
                try await self.waitForExternalFixtureTask(removal, name: "cold partial removal")
                try await self.waitForFixtureWork("cold removal owner retirement", manager: manager)
                {
                    await manager.retireOwnedFixtureTasksForTesting()
                }
            }
            guard await gate.waitForStart() else {
                XCTFail("Remove All did not enter native retirement before the deadline")
                return
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
            XCTAssertEqual(try Data(contentsOf: store.receiptURL), initialReceipt)
            XCTAssertEqual(
                try FoundationDownloadStorage.load(directory: directory).nativePendingSessions,
                [identifier])
            if retireOwner {
                retiredOwner.makeAvailable()
                manager.invalidate()
            }
            await gate.resume()
            try await waitForExternalFixtureTask(removal, name: "explicit cold partial removal")
            let removed = await removal.value
            XCTAssertEqual(
                calls.verifications, 2,
                "One Remove All action must join only one retirement attempt")
            if proveRetirement && !retireOwner {
                XCTAssertTrue(removed, "Successful joined retirement must finish Remove All itself")
                XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
                let saved = try FoundationDownloadStorage.load(directory: directory)
                XCTAssertTrue(saved.nativePendingSessions?.isEmpty ?? true)
                XCTAssertTrue(saved.files.isEmpty)
                XCTAssertTrue(saved.owners.isEmpty)
                XCTAssertNil(manager.errorMessage)
            } else {
                XCTAssertFalse(removed)
                if !retireOwner {
                    XCTAssertTrue(manager.isReady(regular))
                    XCTAssertEqual(try Data(contentsOf: regularURL), regularBytes)
                    XCTAssertTrue(
                        manager.errorMessage?.contains("Verified downloads remain available")
                            == true)
                }
                XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
                XCTAssertEqual(try Data(contentsOf: store.receiptURL), initialReceipt)
                XCTAssertEqual(
                    try FoundationDownloadStorage.load(directory: directory).nativePendingSessions,
                    [identifier])
            }
        }

        func testCancelledAllocatedNativeTransferCleansPartialBeforeRetryBecomesReady() async throws
        {
            typealias Metadata = FoundationManagedPackageMetadata
            let home = try root()
            let namespace = home.appendingPathComponent("Library/com.apple.UserManagedAssets.retry")
            try FileManager.default.createDirectory(
                at: namespace, withIntermediateDirectories: true)
            let downloadRoot = home.appendingPathComponent("downloads")
            let scope = "partial-cancel-retry"
            let track = item("native-retry")
            let gate = DownloadGate()
            let attempts = NativeDownloadVerificationFixture()
            let stable: @Sendable (URL) throws -> [URLResourceKey: Any] = { url in
                var values = try Metadata.resources(url)
                values[.generationIdentifierKey] = Data([1]) as NSData
                return values
            }
            let manager = FoundationDownloads(
                scope: scope, library: DownloadsLibrary(tracks: [track]), root: downloadRoot,
                transfer: { _, _, _, _ in XCTFail("Native retry must not use file fallback") },
                monitorConnectivity: false, requestedQuality: { .aac192 },
                systemManagedDownloads: { true },
                nativeTransfer: { _, store, _, progress in
                    attempts.recordVerification()
                    let first = attempts.verifications == 1
                    let target = namespace.appendingPathComponent(
                        first ? "partial.movpkg" : "ready.movpkg")
                    try FileManager.default.createDirectory(
                        at: target, withIntermediateDirectories: true)
                    try store.reserve()
                    try store.beginCreating()
                    try store.bindCreatedTask(taskIdentifier: 1)
                    try store.beginResuming(taskIdentifier: 1)
                    let parentValues = try stable(namespace)
                    let parentBookmark = try namespace.bookmarkData(
                        options: [], includingResourceValuesForKeys: Set(Metadata.keys),
                        relativeTo: nil)
                    try store.announce(
                        target, taskIdentifier: 1, snapshot: { _ in parentBookmark },
                        namespaceProof: { _ in true }, resources: { _ in parentValues },
                        embedded: { _ in parentValues })
                    if first {
                        progress(1, nil)
                        // The gate models an owned native transfer's finality boundary;
                        // Cancel/Retry must not overlap a still-held original worker.
                        await gate.wait()
                        do {
                            try Task.checkCancellation()
                            XCTFail("The first native transfer must be cancelled")
                        } catch {
                            try store.retire(
                                allowPartialAllocation: true, home: home, resources: stable,
                                resolve: { _ in .unverifiable })
                            XCTAssertNil(try store.load().package)
                            throw error
                        }
                    }
                    let packageBookmark = try target.bookmarkData(
                        options: [], includingResourceValuesForKeys: Set(Metadata.keys),
                        relativeTo: nil)
                    let targetValues = try stable(target)
                    try store.sealAnnouncement(
                        target, taskIdentifier: 1, snapshot: { _ in packageBookmark },
                        namespaceProof: { _ in true }, resources: stable,
                        embedded: { $0 == parentBookmark ? parentValues : targetValues },
                        prove: { _ in true })
                    return .init(
                        name: "synthetic.movpkg", bytes: 1, digest: "",
                        nativePackage: try store.completedPackage(taskIdentifier: 1))
                }, nativeResolution: { package, _ in .available(package.nativeURL) })
            addTeardownBlock { @MainActor in
                await gate.resume()
                try await self.waitForFixtureWork("cancel/retry owner retirement", manager: manager)
                {
                    await manager.retireOwnedFixtureTasksForTesting()
                }
            }
            manager.updateConnectivity(isAllowed: true)
            manager.download(track)
            guard await gate.waitForStart() else {
                XCTFail("Native allocation did not enter before the deadline")
                return
            }
            let owner = try XCTUnwrap(manager.owners.first?.id)
            manager.cancel(ownerID: owner)
            XCTAssertEqual(manager.owners.first?.state, .cancelled)
            manager.retry(ownerID: owner)
            XCTAssertEqual(attempts.verifications, 1, "Retry must wait for old transfer finality")
            await gate.resume()
            try await waitUntil(timeout: .seconds(15)) { manager.isReady(track) }
            XCTAssertTrue(manager.isReady(track))
            XCTAssertEqual(attempts.verifications, 2)
            XCTAssertNil(manager.errorMessage)
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: namespace.appendingPathComponent("partial.movpkg").path))
            XCTAssertTrue(
                FileManager.default.fileExists(
                    atPath: namespace.appendingPathComponent("ready.movpkg").path))
            let directory = FoundationDownloadStorage.directory(scope: scope, root: downloadRoot)
            let saved = try FoundationDownloadStorage.load(directory: directory)
            XCTAssertEqual(saved.files.count, 1)
            XCTAssertTrue(saved.nativePendingSessions?.isEmpty ?? true)
            let receipts = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            )
            .filter { $0.lastPathComponent.hasPrefix("native-receipt-") }
            .map {
                try FoundationNativeAllocationStore.existingReceipt(at: $0, directory: directory)
                    .load()
            }
            XCTAssertEqual(receipts.filter { $0.retired == true && $0.package == nil }.count, 1)
        }
    #endif

    func testUnverifiableNativeInventoryPreservesAuthorityAndOtherVerifiedDownloads() async throws {
        try await checkNativeInventoryResolution(provenMissing: false)
    }

    func testProvenNativeAbsenceAloneExcludesTrackAndPreservesOtherDownloads() async throws {
        try await checkNativeInventoryResolution(provenMissing: true)
    }

    func testDeletedOriginalColdInventoryKeepsReceiptForAccountCleanup() async throws {
        try await checkDeletedOriginal(cold: true)
    }

    func testDeletedOriginalLiveInventoryKeepsReceiptForAccountCleanup() async throws {
        try await checkDeletedOriginal(cold: false)
    }

    private func checkDeletedOriginal(cold: Bool) async throws {
        typealias File = FoundationDownloadManifest.File
        let storage = try root()
        let library = intentLibrary()
        let account = library.catalogAccountIdentity
        let directory = FoundationDownloadStorage.directory(scope: account, root: storage)
        try FoundationDownloadStorage.prepare(directory)
        let scope = directory.lastPathComponent
        let track = intentTrack
        let other = item("regular")
        let session = "dev.novoluxor.velacanto.offline." + scope + "." + UUID().uuidString
        let url = directory.appendingPathComponent("fixture.movpkg", isDirectory: true)
        let store = FoundationNativeAllocationStore(
            directory: directory, sessionIdentifier: session, trackID: track.id)
        let package = FoundationNativeDownloadPackage(
            nativeURL: url, bookmark: Data([1]), sessionIdentifier: session,
            namespaceBookmark: Data([2]))
        let receipt = FoundationNativeAllocationStore.Receipt(
            scope: scope, sessionIdentifier: session, taskIdentifier: 7, trackID: track.id,
            nativeURL: url, phase: .allocated, namespaceBookmark: package.namespaceBookmark,
            package: package, creationVersion: 1, completionAttempted: true)
        try JSONEncoder().encode(receipt).write(to: store.receiptURL)
        let timeline = File.Original.Timeline(frames: 96_017, rate: 48_000, channels: 2)
        let proof = try File.Original(
            timeline: timeline, name: "original-test.movpkg", bytes: 1024,
            receipt: receipt, deliveryV1: Data(repeating: 1, count: 32))
        let file = File(
            name: "original-test.movpkg", bytes: 1024, digest: "", nativePackage: package,
            nativeRendition: .init(
                requestedQuality: .original, declaredAudioCodec: "flac", container: "hls",
                duration: timeline.duration), original: proof)
        try file.requireOriginalBinding(trackID: track.id, directory: directory)
        var manifest = FoundationDownloadManifest()
        manifest.owners = [track, other].map { value in
            .init(
                id: "track:" + value.id, item: .init(value), tracks: [.init(value)],
                paused: false, expanded: true, systemManaged: value.id == track.id)
        }
        manifest.files[track.id] = file
        let regular = directory.appendingPathComponent("regular.mp3")
        let data = Data("unrelated verified audio".utf8)
        try data.write(to: regular)
        try FoundationDownloadStorage.protect(regular)
        manifest.files[other.id] = .init(
            name: "regular.mp3", bytes: Int64(data.count),
            digest: try FoundationDownloadStorage.digest(regular))
        try FoundationDownloadStorage.save(manifest, directory: directory)
        let operation = UUID()
        func candidates() async -> [FoundationScopedAccountRemoval.ColdAllocatedCandidate]? {
            await FoundationScopedAccountRemoval.coldAllocatedCandidates(
                root: storage, scope: scope, operation: operation)
        }
        let initial = await candidates()
        XCTAssertEqual(initial?.map(\.identifier), [session])
        let missing = NativeDownloadVerificationFixture()
        if cold { missing.makeAvailable() }
        let manager = FoundationDownloads(
            scope: account, library: library, root: storage,
            monitorConnectivity: false, nativeTransfer: intentOnlyNativeTransfer,
            nativeResolution: { _, _ in missing.available ? .provenMissing : .unverifiable },
            verifyInventoryFiles: { files, directory in
                try await FoundationDownloadStorage.verifiedFiles(
                    files.filter { $0.value.nativePackage == nil }, directory: directory)
            })
        defer { manager.invalidate() }
        try await waitUntil { !manager.isLoading }
        if !cold {
            let uncertain = try FoundationDownloadStorage.load(directory: directory)
            XCTAssertEqual(uncertain.files[track.id], file)
            XCTAssertFalse(uncertain.excludedTrackIDs?.contains(track.id) == true)
            XCTAssertFalse(manager.isReady(track))
            XCTAssertTrue(manager.isReady(other))
            missing.makeAvailable()
            manager.refreshPresentation()
        }
        let after = try FoundationDownloadStorage.load(directory: directory)
        XCTAssertNil(after.files[track.id])
        XCTAssertTrue(after.excludedTrackIDs?.contains(track.id) == true)
        XCTAssertFalse(manager.isReady(track))
        XCTAssertTrue(manager.isReady(other))
        XCTAssertEqual(try Data(contentsOf: regular), data)
        try file.requireOriginalBinding(trackID: track.id, directory: directory)
        let retained = await candidates()
        XCTAssertEqual(retained?.map(\.identifier), [session])
        XCTAssertEqual(retained?.first?.trackID, track.id)
        XCTAssertEqual(retained?.first?.package, package)
        guard let candidate = retained?.first else { return }
        manager.invalidate()
        let originalData = try Data(contentsOf: store.receiptURL)
        var bad = try XCTUnwrap(
            JSONSerialization.jsonObject(with: originalData) as? [String: Any])
        for (key, value) in [("taskIdentifier", 8 as Any), ("scope", "wrong" as Any)] {
            let previous = bad[key]
            bad[key] = value
            try JSONSerialization.data(withJSONObject: bad).write(to: store.receiptURL)
            let rejected = await candidates()
            XCTAssertNil(rejected)
            bad[key] = previous
        }
        try originalData.write(to: store.receiptURL)
        if !cold {
            var replaced = after
            replaced.files[track.id] = manifest.files[other.id]
            try FoundationDownloadStorage.save(replaced, directory: directory)
        }
        try store.recordColdFinality(
            operation: operation, expectedTrackID: track.id, expectedPackage: package)
        try store.retire(
            resolve: { _ in .provenMissing },
            remove: { _ in
                XCTFail("No file removal is authorized for a missing package")
            })
        let checkpoint = await FoundationScopedAccountRemoval.publishColdAllocatedRetirement(
            root: storage, scope: scope, operation: operation, candidate: candidate,
            checkpoint: .afterAuthorization)
        XCTAssertFalse(checkpoint)
        let resumed = await candidates()
        XCTAssertEqual(resumed?.map(\.identifier), [session])
        let published = await FoundationScopedAccountRemoval.publishColdAllocatedRetirement(
            root: storage, scope: scope, operation: operation, candidate: candidate)
        XCTAssertTrue(published)
        let retired = await candidates()
        XCTAssertEqual(retired?.first?.manifestAlreadyPublished, true)
        let final = try FoundationDownloadStorage.load(directory: directory)
        XCTAssertTrue(final.excludedTrackIDs?.contains(track.id) == true)
        XCTAssertEqual(final.files[other.id], manifest.files[other.id])
        if !cold {
            XCTAssertEqual(final.files[track.id], manifest.files[other.id])
            let repeated = await FoundationScopedAccountRemoval.publishColdAllocatedRetirement(
                root: storage, scope: scope, operation: operation, candidate: candidate)
            XCTAssertTrue(repeated)
            XCTAssertEqual(
                try FoundationDownloadStorage.load(directory: directory).files[track.id],
                manifest.files[other.id])
        }
        XCTAssertEqual(try Data(contentsOf: regular), data)
    }

    private func checkNativeInventoryResolution(provenMissing: Bool) async throws {
        let storageRoot = try root()
        let scope = "native-inventory"
        let directory = FoundationDownloadStorage.directory(scope: scope, root: storageRoot)
        try FoundationDownloadStorage.prepare(directory)
        let good = item("regular")
        let native = item("native")
        let next = item("next")
        let bytes = Data("regular verified audio".utf8)
        let url = directory.appendingPathComponent("regular.mp3")
        try bytes.write(to: url)
        try FoundationDownloadStorage.protect(url)
        var manifest = FoundationDownloadManifest()
        manifest.owners = [good, native].map { track in
            .init(
                id: "track:" + track.id, item: FoundationStoredDownloadItem(track),
                tracks: [FoundationStoredDownloadItem(track)], paused: false, expanded: true)
        }
        manifest.files[good.id] = .init(
            name: "regular.mp3", bytes: Int64(bytes.count),
            digest: try FoundationDownloadStorage.digest(url))
        let package = FoundationNativeDownloadPackage(
            nativeURL: directory.appendingPathComponent("issued.movpkg"),
            bookmark: Data("saved identity".utf8), sessionIdentifier: "synthetic")
        manifest.files[native.id] = .init(
            name: "native.movpkg", bytes: 1, digest: "", nativePackage: package)
        if !provenMissing {
            let session =
                "dev.novoluxor.velacanto.offline." + directory.lastPathComponent + "."
                + UUID().uuidString
            manifest.nativePendingSessions = [session]
            let pending = FoundationNativeAllocationStore(
                directory: directory, sessionIdentifier: session, trackID: native.id)
            XCTAssertThrowsError(
                try pending.capture(
                    package.nativeURL, taskIdentifier: 10,
                    snapshot: { _ in Data("namespace identity".utf8) }, prove: { _ in false },
                    namespaceProof: { _ in true }))
        }
        try FoundationDownloadStorage.save(manifest, directory: directory)
        let downloads = FoundationDownloads(
            scope: scope, library: DownloadsLibrary(tracks: [good, native, next]),
            root: storageRoot,
            transfer: transfer, monitorConnectivity: false,
            nativeRetirement: { identifiers, directory in
                for identifier in identifiers {
                    let store = FoundationNativeAllocationStore(
                        directory: directory, sessionIdentifier: identifier)
                    do { try store.retire(resolve: { _ in .unverifiable }) } catch {
                        // Preserve unknown authority without starting an OS session in this fixture.
                    }
                }
                return []
            },
            nativeResolution: { _, _ in provenMissing ? .provenMissing : .unverifiable },
            verifyInventoryFiles: { files, _ in files.filter { $0.value.nativePackage == nil } })
        try await waitUntil { !downloads.isLoading }
        XCTAssertTrue(downloads.isReady(good))
        XCTAssertFalse(downloads.isReady(native))
        downloads.refreshPresentation()
        let saved = try FoundationDownloadStorage.load(directory: directory)
        XCTAssertEqual(saved.files[native.id] == nil, provenMissing)
        XCTAssertEqual(saved.excludedTrackIDs?.contains(native.id) == true, provenMissing)
        XCTAssertEqual(saved.nativePendingSessions?.isEmpty == false, !provenMissing)
        downloads.download(next)
        downloads.updateConnectivity(isAllowed: true)
        try await waitUntil { downloads.isReady(next) }
        if !provenMissing {
            let cleared = await downloads.clearAccount()
            XCTAssertFalse(cleared)
            XCTAssertNotNil(
                try FoundationDownloadStorage.load(directory: directory).files[native.id])
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        } else {
            downloads.invalidate()
        }
    }

    func testNativeFinitePlaylistRejectsLiveForeignAndCredentialResources() throws {
        let base = URL(string: "https://example.invalid/Audio/synthetic/main.m3u8")!
        let finite = "#EXTM3U\n#EXTINF:1,\nsegment.mp4\n#EXT-X-ENDLIST\n"
        XCTAssertNoThrow(
            try FoundationNativeDownloadTransport.validateFinitePlaylist(
                finite, base: base, expectedDuration: 1))
        for invalid in [
            finite.replacingOccurrences(of: "#EXT-X-ENDLIST\n", with: ""),
            finite.replacingOccurrences(
                of: "segment.mp4", with: "https://foreign.invalid/segment.mp4"),
            finite.replacingOccurrences(
                of: "segment.mp4", with: "segment.mp4?api_key=synthetic-secret"),
            finite.replacingOccurrences(of: "#EXTINF:1,", with: "#EXTINF:0.1,"),
            finite.replacingOccurrences(
                of: "#EXTINF:1,", with: "#EXT-X-KEY:METHOD=AES-128\n#EXTINF:1,"),
        ] {
            XCTAssertThrowsError(
                try FoundationNativeDownloadTransport.validateFinitePlaylist(
                    invalid, base: base, expectedDuration: 1))
        }
    }

    func testManagedManifestDecodesLegacyIntentAndRejectsMalformedBookmarkBeforeNativeUse() throws {
        let owner = FoundationDownloadManifest.Owner(
            id: "track:legacy", item: FoundationStoredDownloadItem(item("legacy")), tracks: [],
            paused: false, expanded: false)
        let encoded = try JSONEncoder().encode(owner)
        let decoded = try JSONDecoder().decode(FoundationDownloadManifest.Owner.self, from: encoded)
        XCTAssertNil(decoded.systemManaged)
        XCTAssertNil(decoded.requestedQuality)
        let package = FoundationNativeDownloadPackage(
            nativeURL: URL(string: "https://example.invalid/not-a-local-allocation")!,
            bookmark: Data("not a bookmark".utf8), sessionIdentifier: "synthetic")
        XCTAssertNil(package.resolveOwnedURL())
        let file = FoundationDownloadManifest.File(
            name: "synthetic.movpkg", bytes: 1, digest: "", nativePackage: package)
        XCTAssertFalse(FoundationDownloadStorage.valid(file, directory: try root()))
        XCTAssertNil(FoundationDownloadStorage.fileURL(file, directory: try root()))
    }

    func testConvertedOwnerSnapshotsQualityAndPublishesActualRenditionWithoutReplacingReadyFile()
        async throws
    {
        let root = try root()
        let track = item("converted")
        let library = DownloadsLibrary(tracks: [track])
        var quality = FoundationDownloadQuality.aac128
        let manager = FoundationDownloads(
            scope: "converted", library: library, root: root,
            transfer: { _, _, _, _ in XCTFail("AAC intent must not use Original transport") },
            monitorConnectivity: false,
            convertedTransfer: Self.syntheticConvertedTransfer,
            requestedQuality: { quality })
        manager.download(track)
        quality = .aac320  // An existing owner keeps the original intent, even before starting.
        XCTAssertEqual(manager.owners.first?.requestedQuality, .aac128)
        manager.updateConnectivity(isAllowed: true)
        try await waitUntil { manager.isReady(track) }
        let directory = FoundationDownloadStorage.directory(scope: "converted", root: root)
        let manifest = try FoundationDownloadStorage.load(directory: directory)
        let file = try XCTUnwrap(manifest.files[track.id])
        XCTAssertEqual(manifest.owners.first?.requestedQuality, .aac128)
        XCTAssertEqual(file.convertedRendition?.codec, "aac")
        XCTAssertEqual(file.convertedRendition?.duration, 1)
        XCTAssertEqual(
            file.digest,
            try FoundationDownloadStorage.digest(
                directory.appendingPathComponent(file.name)))
        let requests = await library.requestedQualities
        XCTAssertEqual(requests, [.aac128])
        manager.download(track)
        try await waitUntil { manager.owners.first?.state == .ready }
        let reused = try FoundationDownloadStorage.load(directory: directory)
        XCTAssertEqual(reused.files[track.id]?.name, file.name)
        let afterReuse = await library.requestedQualities
        XCTAssertEqual(afterReuse, [.aac128])
        _ = await manager.clearAccount()
    }

    func testCancelledConvertedOwnerRetainsQualityAcrossRetry() async throws {
        let track = item("retry-converted")
        let library = DownloadsLibrary(tracks: [track])
        let gate = DownloadGate()
        await library.setConversionGate(gate)
        var quality = FoundationDownloadQuality.aac192
        let manager = FoundationDownloads(
            scope: "retry-converted", library: library, root: try root(),
            monitorConnectivity: false, convertedTransfer: Self.syntheticConvertedTransfer,
            requestedQuality: { quality })
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        guard await gate.waitForStart() else {
            do { try await drainDownloadFixture(manager, gate: gate) } catch {
                XCTFail("Download fixture cleanup did not drain: \(error)")
            }
            XCTFail("Download fixture gate did not enter within 3 seconds")
            return
        }
        addTeardownBlock { @MainActor in
            try await self.drainDownloadFixture(manager, gate: gate)
        }
        manager.cancel(ownerID: "track:" + track.id)
        quality = .aac320
        await gate.resume()
        // A subsequent retry retains the cancelled owner's choice. The old proposal
        // cannot publish because its cancelled worker must pass ownership checks.
        manager.retry(ownerID: "track:" + track.id)
        try await waitUntil { manager.isReady(track) }
        XCTAssertEqual(manager.owners.first?.requestedQuality, .aac192)
        let qualities = await library.requestedQualities
        XCTAssertTrue(qualities.allSatisfy { $0 == .aac192 })
        _ = await clearFixtureOwner(manager)
    }

    func testRetiredAccountRejectsLateConvertedCompletionAndRemovesStagedBytes() async throws {
        let root = try root()
        let track = item("late-converted")
        let gate = OneShotDownloadGate()
        let cancelled = XCTestExpectation(description: "converted transfer cancelled on retirement")
        let finished = XCTestExpectation(description: "converted account cleanup finished")
        let manager = FoundationDownloads(
            scope: "late-converted", library: DownloadsLibrary(tracks: [track]), root: root,
            monitorConnectivity: false,
            convertedTransfer: { proposal, target, cellular, progress in
                await withTaskCancellationHandler {
                    // Deliberately ignores cancellation to emulate a late result.
                    await gate.wait()
                } onCancel: {
                    cancelled.fulfill()
                }
                return try await Self.syntheticConvertedTransfer(
                    proposal, target, cellular, progress)
            }, requestedQuality: { .aac128 })
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        guard await gate.waitForStart() else {
            manager.invalidate()
            await gate.resume()
            XCTFail("Download transfer did not enter its hold within 3 seconds")
            return
        }
        var removed: Bool?
        let cleanup = Task {
            removed = await manager.clearAccount()
            finished.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [cancelled], timeout: 5) == .completed else {
            manager.invalidate()
            cleanup.cancel()
            await gate.resume()
            XCTFail("Converted transfer was not cancelled by account retirement within 5 seconds")
            return
        }
        XCTAssertNil(removed, "Cleanup must wait for the held transfer")
        await gate.resume()
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            cleanup.cancel()
            XCTFail("Converted download cleanup did not finish within 5 seconds")
            return
        }
        XCTAssertEqual(removed, true)
        XCTAssertFalse(manager.isReady(track))
        XCTAssertTrue(manager.owners.isEmpty)
        let directory = FoundationDownloadStorage.directory(scope: "late-converted", root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testFailedConvertedCleanupDoesNotPublishOrLeavePartialFile() async throws {
        let root = try root()
        let track = item("failed-converted")
        let manager = FoundationDownloads(
            scope: "failed-converted", library: DownloadsLibrary(tracks: [track]), root: root,
            monitorConnectivity: false,
            convertedTransfer: { _, target, _, _ in
                try Data("unpublished bytes".utf8).write(to: target)
                throw FoundationDownloadError.conversionCleanup
            }, requestedQuality: { .aac128 })
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        try await waitUntil { manager.owners.first?.state == .failed }
        XCTAssertFalse(manager.isReady(track))
        let directory = FoundationDownloadStorage.directory(scope: "failed-converted", root: root)
        let saved = try FoundationDownloadStorage.load(directory: directory)
        XCTAssertTrue(saved.files.isEmpty)
        let remaining = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)
        XCTAssertFalse(remaining.contains { $0.lastPathComponent.hasPrefix("stage-") })
        XCTAssertEqual(saved.owners.first?.requestedQuality, .aac128)
        _ = await manager.clearAccount()
    }

    private nonisolated static var syntheticConvertedTransfer: FoundationDownloads.ConvertedTransfer
    {
        { _, target, _, progress in
            let data = Data("inspected synthetic AAC".utf8)
            try data.write(to: target)
            progress(Int64(data.count), nil)
            return FoundationVerifiedConvertedDownload(
                bytes: Int64(data.count), digest: try FoundationDownloadStorage.digest(target),
                rendition: .init(
                    container: "m4a", codec: "aac", sampleRate: 48_000,
                    channels: 2, duration: 1))
        }
    }

    func testPersistedDownloadQualitySurvivesRetryAndReusesExistingVerifiedFile() async throws {
        let root = try root()
        let directory = FoundationDownloadStorage.directory(scope: "quality-fixture", root: root)
        try FoundationDownloadStorage.prepare(directory)
        let track = item("quality-track")
        let fileURL = directory.appendingPathComponent("existing.m4a")
        let original = Data("verified original fixture".utf8)
        try original.write(to: fileURL)
        let file = FoundationDownloadManifest.File(
            name: "existing.m4a", bytes: Int64(original.count),
            digest: try FoundationDownloadStorage.digest(fileURL))
        var manifest = FoundationDownloadManifest()
        manifest.owners = [
            .init(
                id: "track:quality-track", item: FoundationStoredDownloadItem(track),
                tracks: [FoundationStoredDownloadItem(track)], paused: true, expanded: true,
                requestedQuality: .aac128)
        ]
        manifest.files = [track.id: file]
        try FoundationDownloadStorage.save(manifest, directory: directory)
        let manager = FoundationDownloads(
            scope: "quality-fixture", library: DownloadsLibrary(tracks: [track]), root: root,
            transfer: { _, _, _, _ in XCTFail("Existing ready bytes must not be replaced") },
            monitorConnectivity: false)
        try await waitUntil { !manager.isLoading }
        XCTAssertTrue(manager.isReady(track))
        XCTAssertEqual(manager.owners.first?.requestedQuality, .aac128)
        manager.download(track)  // Existing ownership is retry, not a new quality snapshot.
        manager.setAllowsCellular(false)  // A normal manifest save must retain quality.
        let saved = try FoundationDownloadStorage.load(directory: directory)
        XCTAssertEqual(saved.owners.first?.requestedQuality, .aac128)
        XCTAssertEqual(saved.files[track.id]?.name, "existing.m4a")
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        manager.invalidate()
    }

    func testMetadataPreparationDoesNotCreateAdditionalOwnedPlaylistReconciliation() async throws {
        let ready = item("ready")
        let playlist = item("owned", kind: .playlist)
        let library = DownloadsLibrary(tracks: [ready], preparesOfflinePlaylists: true)
        await library.setOfflinePlaylistFixture(
            candidates: [playlist], memberships: [playlist.id: [ready]])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        try await waitUntil {
            manager.offlinePlaylistPreparationMessage
                == "Playlist availability saved for offline browsing."
        }
        let ownedOffsets = await library.playlistOffsets
        XCTAssertEqual(
            ownedOffsets, [0],
            "Ready files may trigger optional metadata only, not an owned playlist refresh")
        let optionalOffsets = await library.offlinePlaylistOffsets
        XCTAssertTrue(
            optionalOffsets.isEmpty, "The already-owned playlist needs no duplicate optional read")
        let requestedTracks = await library.downloadSourceIDs
        XCTAssertEqual(requestedTracks, [ready.id])
        XCTAssertTrue(manager.isReady(ready))
        _ = await manager.clearAccount()
    }

    func testNeverOpenedPlaylistsArePreparedAcrossPagesAndSurviveColdOfflineRelaunch() async throws
    {
        let directory = try root()
        let ready = item("ready")
        let target = item("playlist-7", kind: .playlist)
        let remote = (0..<110).map { item("remote-\($0)") }
        let contents = remote + [ready, ready]
        let library = DownloadsLibrary(tracks: [], preparesOfflinePlaylists: true)
        let candidates = (0..<7).map { item("playlist-\($0 + 1)", kind: .playlist) }
        await library.setOfflinePlaylistFixture(
            candidates: candidates, memberships: [target.id: contents], pageSize: 2)
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(ready)
        try await waitUntil {
            manager.offlinePlaylistPreparationMessage
                == "Playlist availability saved for offline browsing."
        }
        XCTAssertEqual(manager.downloadedPlaylists.map(\.id), [target.id])
        XCTAssertEqual(manager.knownCollectionTracks(for: target).map(\.id), contents.map(\.id))
        XCTAssertEqual(manager.browseTracks(for: target).map(\.id), ["ready", "ready"])
        XCTAssertEqual(manager.owners.map { $0.item.kind }, [.track])
        let offsets = await library.offlinePlaylistOffsets
        XCTAssertEqual(offsets[target.id], [0, 100])
        let candidateOffsets = await library.offlineCandidateOffsets
        XCTAssertEqual(candidateOffsets, [0, 2, 4, 6])
        let sourceIDs = await library.downloadSourceIDs
        XCTAssertEqual(
            sourceIDs, [ready.id], "Metadata preparation must not download playlist songs")
        manager.invalidate()
        let restored = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        try await waitUntil { !restored.isLoading }
        XCTAssertEqual(restored.downloadedPlaylists.map(\.id), [target.id])
        XCTAssertEqual(restored.browseTracks(for: target).map(\.id), ["ready", "ready"])
        let offlineCandidateOffsets = await library.offlineCandidateOffsets
        XCTAssertEqual(
            offlineCandidateOffsets, candidateOffsets,
            "Cold offline launch must not prepare remotely")
        restored.removeTrack(ready)
        XCTAssertTrue(restored.itemsWithDownloadedMusic(in: restored.downloadedPlaylists).isEmpty)
        XCTAssertEqual(restored.knownCollectionTracks(for: target).map(\.id), contents.map(\.id))
        _ = await restored.clearAccount()
    }

    func testFailedAutomaticPlaylistPreparationPreservesKnownMembership() async throws {
        let ready = item("ready")
        let target = item("playlist", kind: .playlist)
        let library = DownloadsLibrary(tracks: [], preparesOfflinePlaylists: true)
        await library.setOfflinePlaylistFixture(
            candidates: [target], memberships: [target.id: [ready, ready]])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(ready)
        try await waitUntil {
            manager.offlinePlaylistPreparationMessage
                == "Playlist availability saved for offline browsing."
        }
        await library.setFailure(true)
        manager.reconcilePlaylists()
        await manager.waitForCurrentReconciliationForTesting()
        XCTAssertEqual(manager.browseTracks(for: target).map(\.id), [ready.id, ready.id])
        XCTAssertEqual(
            manager.offlinePlaylistPreparationMessage,
            "Some playlist availability is not saved yet. Refresh online to try again.")
        XCTAssertNil(
            manager.errorMessage, "Optional metadata failure must not fail a ready download")
        XCTAssertTrue(manager.isReady(ready))
        _ = await manager.clearAccount()
    }

    func testOfflineOrRetiredPreparationRejectsLateMembershipResponse() async throws {
        for retire in [false, true] {
            let ready = item("ready")
            let target = item("playlist", kind: .playlist)
            let gate = DownloadGate()
            let library = DownloadsLibrary(tracks: [], preparesOfflinePlaylists: true)
            await library.setOfflinePlaylistFixture(
                candidates: [target], memberships: [target.id: [ready]])
            await library.setOfflinePlaylistGate(gate)
            let directory = try root()
            let manager = FoundationDownloads(
                scope: "fixture", library: library, root: directory, transfer: transfer,
                monitorConnectivity: false)
            manager.updateConnectivity(isAllowed: true)
            manager.download(ready)
            guard await gate.waitForStart() else {
                do { try await drainDownloadFixture(manager, gate: gate) } catch {
                    XCTFail("Download fixture cleanup did not drain: \(error)")
                }
                XCTFail("Download fixture gate did not enter within 3 seconds")
                return
            }
            addTeardownBlock { @MainActor in
                try await self.drainDownloadFixture(manager, gate: gate)
            }
            XCTAssertTrue(manager.isReady(ready), "Optional preparation must not delay ready files")
            if retire { manager.invalidate() } else { manager.updateConnectivity(isAllowed: false) }
            await gate.resume()
            try await waitForFixtureWork("held reconciliation", manager: manager) {
                await manager.waitForCurrentReconciliationForTesting()
            }
            XCTAssertTrue(manager.downloadedPlaylists.isEmpty)
            XCTAssertTrue(manager.knownCollectionTracks(for: target).isEmpty)
            let stored = try FoundationDownloadStorage.load(
                directory: FoundationDownloadStorage.directory(scope: "fixture", root: directory))
            XCTAssertTrue(
                stored.collections?.isEmpty ?? true,
                "A retired response must not write membership to disk")
            _ = await clearFixtureOwner(manager)
        }
    }

    func testPreparationRefreshesUnchangedLoadedCanonicalMembershipBeforeOfflineFiltering()
        async throws
    {
        let ready = item("ready")
        let remote = item("remote")
        let target = item("playlist", kind: .playlist)
        let gate = DownloadGate()
        let directory = try root()
        let library = DownloadsLibrary(tracks: [], preparesOfflinePlaylists: true)
        await library.setOfflinePlaylistFixture(
            candidates: [target], memberships: [target.id: [ready, ready]])
        await library.setOfflinePlaylistGate(gate)
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        let canonical = manager.collectionModel(for: target)
        await canonical.load(.refresh) { _ in .init(items: [remote], nextStartIndex: nil) }
        XCTAssertTrue(canonical.loaded)
        XCTAssertFalse(canonical.isRetainedSnapshot)
        manager.updateConnectivity(isAllowed: true)
        manager.download(ready)
        guard await gate.waitForStart() else {
            do { try await drainDownloadFixture(manager, gate: gate) } catch {
                XCTFail("Download fixture cleanup did not drain: \(error)")
            }
            XCTFail("Download fixture gate did not enter within 3 seconds")
            return
        }
        addTeardownBlock { @MainActor in
            try await self.drainDownloadFixture(manager, gate: gate)
        }
        await gate.resume()
        try await waitForFixtureWork("held reconciliation", manager: manager) {
            await manager.waitForCurrentReconciliationForTesting()
        }
        XCTAssertEqual(canonical.rawItems.map(\.id), [ready.id, ready.id])
        XCTAssertEqual(manager.availability(for: target), .ready)
        XCTAssertEqual(
            manager.itemsWithDownloadedMusic(in: manager.downloadedPlaylists).map(\.id), [target.id]
        )
        manager.updateConnectivity(isAllowed: false)
        XCTAssertEqual(manager.browseTracks(for: target).map(\.id), [ready.id, ready.id])
        manager.invalidate()
        let restored = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        try await waitUntil { !restored.isLoading }
        XCTAssertEqual(restored.browseTracks(for: target).map(\.id), [ready.id, ready.id])
        #if DEBUG
            try await waitForFixtureWork("restored preparation owner retirement", manager: restored)
            {
                await restored.retireOwnedFixtureTasksForTesting()
            }
            _ = await clearFixtureOwner(manager)
        #else
            _ = await clearFixtureOwner(restored)
        #endif
    }

    func testNewOrIndependentlyChangedCanonicalPageWinsPendingPreparation() async throws {
        for existedBeforeRequest in [false, true] {
            let ready = item("ready")
            let remote = item("remote")
            let target = item("playlist", kind: .playlist)
            let gate = DownloadGate()
            let directory = try root()
            let library = DownloadsLibrary(tracks: [], preparesOfflinePlaylists: true)
            await library.setOfflinePlaylistFixture(
                candidates: [target], memberships: [target.id: []])
            await library.setOfflinePlaylistGate(gate)
            let manager = FoundationDownloads(
                scope: "fixture", library: library, root: directory, transfer: transfer,
                monitorConnectivity: false)
            if existedBeforeRequest {
                let old = manager.collectionModel(for: target)
                await old.load(.refresh) { _ in .init(items: [remote], nextStartIndex: nil) }
            }
            manager.updateConnectivity(isAllowed: true)
            manager.download(ready)
            guard await gate.waitForStart() else {
                do { try await drainDownloadFixture(manager, gate: gate) } catch {
                    XCTFail("Download fixture cleanup did not drain: \(error)")
                }
                XCTFail("Download fixture gate did not enter within 3 seconds")
                return
            }
            addTeardownBlock { @MainActor in
                try await self.drainDownloadFixture(manager, gate: gate)
            }
            let current = manager.collectionModel(for: target)
            await current.load(.refresh) { _ in .init(items: [ready, ready], nextStartIndex: nil) }
            await gate.resume()
            try await waitForFixtureWork("held reconciliation", manager: manager) {
                await manager.waitForCurrentReconciliationForTesting()
            }
            XCTAssertEqual(current.rawItems.map(\.id), [ready.id, ready.id])
            XCTAssertEqual(
                manager.knownCollectionTracks(for: target).map(\.id), [ready.id, ready.id])
            XCTAssertEqual(
                manager.offlinePlaylistPreparationMessage,
                "Some playlist availability is not saved yet. Refresh online to try again.")
            let stored = try FoundationDownloadStorage.load(
                directory: FoundationDownloadStorage.directory(scope: "fixture", root: directory))
            XCTAssertTrue(
                stored.collections?.isEmpty ?? true,
                "An older preparation must not persist over a newly opened or independently changed page"
            )
            _ = await clearFixtureOwner(manager)
        }
    }

    func testExplicitNewerMembershipWinsOverPendingAutomaticPreparation() async throws {
        let ready = item("ready")
        let target = item("playlist", kind: .playlist)
        let gate = DownloadGate()
        let library = DownloadsLibrary(tracks: [], preparesOfflinePlaylists: true)
        await library.setOfflinePlaylistFixture(candidates: [target], memberships: [target.id: []])
        await library.setOfflinePlaylistGate(gate)
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(ready)
        guard await gate.waitForStart() else {
            do { try await drainDownloadFixture(manager, gate: gate) } catch {
                XCTFail("Download fixture cleanup did not drain: \(error)")
            }
            XCTFail("Download fixture gate did not enter within 3 seconds")
            return
        }
        addTeardownBlock { @MainActor in
            try await self.drainDownloadFixture(manager, gate: gate)
        }
        manager.rememberCollection(target, tracks: [ready, ready], complete: true)
        await gate.resume()
        try await waitForFixtureWork("held reconciliation", manager: manager) {
            await manager.waitForCurrentReconciliationForTesting()
        }
        XCTAssertEqual(manager.knownCollectionTracks(for: target).map(\.id), [ready.id, ready.id])
        XCTAssertEqual(manager.downloadedPlaylists.map(\.id), [target.id])
        _ = await clearFixtureOwner(manager)
    }

    func testAutomaticPlaylistPreparationReportsCandidateBudgetWithoutFalseCompletion() async throws
    {
        let ready = item("ready")
        let candidates = (0..<129).map { item("playlist-\($0)", kind: .playlist) }
        let library = DownloadsLibrary(tracks: [], preparesOfflinePlaylists: true)
        await library.setOfflinePlaylistFixture(candidates: candidates, memberships: [:])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(ready)
        try await waitUntil {
            manager.offlinePlaylistPreparationMessage
                == "Offline preparation reached its limit. Some playlists may not appear offline."
        }
        let offsets = await library.offlinePlaylistOffsets
        XCTAssertEqual(offsets.count, 128)
        XCTAssertNil(offsets[candidates.last!.id])
        XCTAssertTrue(manager.isReady(ready))
        _ = await manager.clearAccount()
    }

    func testOfflinePresentationHidesCachedContainersWithoutPlayableMusic() async throws {
        var ready = item("ready")
        ready.album = .init(id: "album", title: "Synthetic album")
        ready.artist = .init(id: "artist", title: "Synthetic artist")
        let remote = item("remote")
        let album = item("album", kind: .album)
        let playlist = item("playlist", kind: .playlist)
        let emptyPlaylist = item("empty", kind: .playlist)
        let artist = item("artist", kind: .artist)
        let cachedItems = [remote, playlist, ready, ready, album, emptyPlaylist, artist]
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [ready, remote]),
            root: try root(), transfer: transfer, monitorConnectivity: false)
        manager.rememberCollection(album, tracks: [remote, ready], complete: true)
        manager.rememberCollection(playlist, tracks: [remote, ready, ready], complete: true)
        manager.rememberCollection(emptyPlaylist, tracks: [remote], complete: true)
        manager.updateConnectivity(isAllowed: true)
        manager.download(ready)
        try await waitUntil { manager.isReady(ready) }
        XCTAssertEqual(
            manager.itemsWithDownloadedMusic(in: cachedItems).map(\.id),
            ["playlist", "ready", "ready", "album", "artist"])
        let selection = try XCTUnwrap(
            FoundationTrackQueueSelection(
                in: manager.itemsWithDownloadedMusic(in: [remote, ready, ready]), selecting: 1))
        XCTAssertEqual(selection.items.map(\.id), ["ready", "ready"])
        XCTAssertEqual(selection.index, 1)
        manager.removeTrack(ready)
        XCTAssertTrue(manager.itemsWithDownloadedMusic(in: cachedItems).isEmpty)
        XCTAssertTrue(manager.localCatalogItems().isEmpty)
        // Presentation filtering never erases cached membership or repeated occurrences.
        XCTAssertEqual(
            manager.knownCollectionTracks(for: playlist).map(\.id), ["remote", "ready", "ready"])
        _ = await manager.clearAccount()
    }

    func testTrackDownloadDiscoversRelatedCollectionsAcrossColdOfflineRelaunch() async throws {
        var first = item("first")
        first.album = .init(id: "album", title: "Synthetic album")
        first.artist = .init(id: "artist", title: "Synthetic artist")
        var unavailable = item("unavailable")
        unavailable.album = first.album
        unavailable.artist = first.artist
        let album = item("album", kind: .album)
        let playlist = item("playlist", kind: .playlist)
        let directory = try root()
        let library = DownloadsLibrary(tracks: [first, unavailable])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        manager.rememberCollection(album, tracks: [first, unavailable], complete: true)
        manager.rememberCollection(playlist, tracks: [unavailable, first, first], complete: true)
        manager.updateConnectivity(isAllowed: true)
        manager.download(first)
        try await waitUntil { manager.isReady(first) }
        XCTAssertEqual(manager.downloadedAlbums.map(\.id), ["album"])
        XCTAssertEqual(manager.downloadedArtists.map(\.id), ["artist"])
        XCTAssertEqual(manager.downloadedPlaylists.map(\.id), ["playlist"])
        XCTAssertEqual(manager.availability(for: album), .partial(ready: 1, total: 2))
        manager.invalidate()
        let restored = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        try await waitUntil { !restored.isLoading }
        XCTAssertEqual(
            restored.knownCollectionTracks(for: playlist).map(\.id),
            ["unavailable", "first", "first"])
        XCTAssertEqual(restored.browseTracks(for: playlist).map(\.id), ["first", "first"])
        XCTAssertEqual(restored.downloadedAlbums(artistID: "artist").map(\.id), ["album"])
        XCTAssertEqual(restored.downloadedArtists.map(\.id), ["artist"])
        let artist = item("artist", kind: .artist)
        XCTAssertEqual(restored.browseTracks(for: artist).map(\.id), ["first"])
        XCTAssertFalse(restored.hasCompleteCollectionSnapshot(for: artist))
        XCTAssertEqual(restored.availability(for: artist), .partial(ready: 1, total: 1))
        XCTAssertFalse(restored.isReady(unavailable))
        let other = FoundationDownloads(
            scope: "other-account-server", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        XCTAssertTrue(other.downloadedAlbums.isEmpty)
        XCTAssertTrue(other.knownCollectionTracks(for: playlist).isEmpty)
        _ = await other.clearAccount()
        _ = await restored.clearAccount()
    }

    func testRememberedPlaylistDoesNotOwnAudioAfterAlbumRemoval() async throws {
        let track = item("track")
        let album = item("album", kind: .album)
        let playlist = item("playlist", kind: .playlist)
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track]), root: try root(),
            transfer: transfer, monitorConnectivity: false)
        manager.rememberCollection(playlist, tracks: [track], complete: true)
        manager.updateConnectivity(isAllowed: true)
        manager.download(album)
        try await waitUntil { manager.isReady(track) }
        XCTAssertEqual(manager.downloadedPlaylists.map(\.id), ["playlist"])
        XCTAssertEqual(manager.owners.count, 1)
        manager.removeDownloads(for: album)
        XCTAssertFalse(manager.isReady(track))
        XCTAssertTrue(manager.downloadedPlaylists.isEmpty)
        XCTAssertEqual(manager.knownCollectionTracks(for: playlist).map(\.id), ["track"])
        XCTAssertEqual(manager.audioBytes, 0)
        _ = await manager.clearAccount()
    }

    func testOfflineCategoryUsesOneLiveProjectionForSearchAndSeed() async throws {
        var exact = item("exact")
        exact.title = "Beacon"
        var prefix = item("prefix")
        prefix.title = "Beacon live"
        var related = item("related")
        related.title = "Night"
        var stale = related
        stale.title = "Former title"
        var missing = item("missing")
        missing.title = "Beacon Road"
        var projections = 0
        let manager = try await catalogFixture(
            owners: [
                (item("list", kind: .playlist), [related, prefix, exact, related, missing])
            ],
            ready: [related, prefix, exact],
            projectTracks: { tracks, _ in
                projections += 1
                return tracks
            })
        let seed = [stale, stale, missing, prefix]
        let query = "  beACON\n"
        projections = 0
        let ranked = manager.localCategoryResults(query: query, kind: .track, seed: seed)
        XCTAssertEqual(projections, 1)
        XCTAssertEqual(ranked.map(\.id), [exact.id, prefix.id, related.id])
        XCTAssertEqual(ranked.last?.title, related.title)
        XCTAssertEqual(
            manager.localCategoryResults(query: " \n", kind: .track, seed: seed).map(\.id),
            [prefix.id, related.id])
        XCTAssertEqual(
            manager.localCategoryResults(query: query, kind: .track, seed: []).map(\.id),
            [exact.id, prefix.id])
        manager.removeTrack(related)
        XCTAssertFalse(manager.isReady(related))
        XCTAssertEqual(
            manager.localCategoryResults(query: query, kind: .track, seed: seed).map(\.id),
            [exact.id, prefix.id])
        let cleared = await clearFixtureOwner(manager)
        XCTAssertTrue(cleared)
        XCTAssertTrue(manager.localCategoryResults(query: query, kind: .track, seed: seed).isEmpty)
    }

    func testOfflineOverviewProjectsContainersOnceButReadsCurrentMembership() async throws {
        var one = item("one")
        one.album = .init(id: "a", title: "Album A")
        one.artist = .init(id: "x", title: "Artist X")
        var two = item("two")
        two.album = .init(id: "b", title: "Album B")
        two.artist = .init(id: "y", title: "Artist Y")
        let playlist = item("p", kind: .playlist)
        var songProjections = 0
        let manager = try await catalogFixture(
            owners: [(playlist, [one]), (item("q", kind: .playlist), [two])],
            ready: [one, two],
            projectTracks: { tracks, _ in
                // Each individual album, artist and playlist contains only one song.
                if tracks.count == 2 { songProjections += 1 }
                return tracks
            })
        let overview = FoundationDownloads.OfflineOverview(
            downloads: manager, isCurrent: { true }, visibilityRevision: { 0 })
        songProjections = 0
        let songs = try overview.search(query: " Synthetic ", kind: .track, limit: 1)
        XCTAssertEqual(songs.items.map(\.id), ["one"])
        XCTAssertEqual(songs.nextStartIndex, 1)
        XCTAssertEqual(songProjections, 1)
        let albums = try overview.search(query: " Album ", kind: .album, limit: 50)
        XCTAssertEqual(albums.items.map(\.id), ["a", "b"])
        XCTAssertEqual(try overview.catalogItems(kind: .artist).map(\.id), ["x", "y"])
        XCTAssertEqual(try overview.catalogItems(kind: .playlist).map(\.id), ["p", "q"])
        let prefix = try overview.search(query: "alb", kind: .album, limit: 50)
        XCTAssertEqual(prefix.items, albums.items)
        XCTAssertEqual(songProjections, 2)

        let model = manager.collectionModel(for: playlist)
        model.installSnapshot([])
        XCTAssertEqual(try overview.catalogItems(kind: .playlist).map(\.id), ["q"])
        model.installSnapshot([one])
        XCTAssertEqual(try overview.catalogItems(kind: .playlist).map(\.id), ["p", "q"])
        let newList = item("remembered", kind: .playlist)
        manager.rememberCollection(newList, tracks: [one], complete: true)
        XCTAssertEqual(
            try overview.catalogItems(kind: .playlist).map(\.id), ["p", "q", "remembered"])
        manager.removeTrack(one)
        for kind in [FoundationItem.Kind.album, .artist, .playlist, .track] {
            XCTAssertEqual(
                try overview.catalogItems(kind: kind), manager.localCatalogItems(kind: kind))
        }
        XCTAssertEqual(try overview.catalogItems(kind: .playlist).map(\.id), ["q"])
        let cleared = await clearFixtureOwner(manager)
        XCTAssertTrue(cleared)
        XCTAssertTrue(try overview.catalogItems(kind: .playlist).isEmpty)
    }

    func testOfflineOverviewRejectsStaleScopeCancellationAndChangedVisibility() async throws {
        var song = item("song")
        song.album = .init(id: "a", title: "Album")
        var visibility = 0
        var scope = "first"
        let manager = try await catalogFixture(
            owners: [(item("list", kind: .playlist), [song])], ready: [song],
            projectTracks: { tracks, _ in visibility == 0 ? [] : tracks })
        let overview = FoundationDownloads.OfflineOverview(
            downloads: manager, isCurrent: { scope == "first" }, visibilityRevision: { visibility })
        XCTAssertTrue(try overview.catalogItems(kind: .album).isEmpty)
        visibility += 1
        XCTAssertEqual(try overview.catalogItems(kind: .album).map(\.id), ["a"])
        let cancelled = Task { @MainActor in
            try overview.search(query: "Album", kind: .album, limit: 50)
        }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled searches must not return the retained projection")
        } catch is CancellationError {}
        scope = "replacement"
        XCTAssertThrowsError(try overview.search(query: "Album", kind: .album, limit: 50)) {
            XCTAssertTrue($0 is CancellationError)
        }
        let replacement = FoundationDownloads.OfflineOverview(
            downloads: manager, isCurrent: { true }, visibilityRevision: { visibility })
        XCTAssertEqual(try replacement.catalogItems(kind: .album).map(\.id), ["a"])
        manager.invalidate()
        XCTAssertTrue(try replacement.catalogItems(kind: .album).isEmpty)
    }

    func testLocalSearchMatchesRelatedContainersAndOnlyPlayableSongs() async throws {
        var track = item("ready")
        track.album = .init(id: "album", title: "Synthetic album")
        track.artist = .init(id: "artist", title: "Synthetic artist")
        let unavailable = item("unavailable")
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track]), root: try root(),
            transfer: transfer, monitorConnectivity: false)
        manager.rememberCollection(
            item("playlist", kind: .playlist), tracks: [track, unavailable], complete: true)
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        try await waitUntil { manager.isReady(track) }
        let first = manager.localSearch(query: " synthetic ", limit: 2)
        XCTAssertEqual(first.items.count, 2)
        XCTAssertEqual(first.nextStartIndex, 2)
        let second = manager.localSearch(query: "SYNTHETIC", startIndex: 2, limit: 2)
        XCTAssertEqual(second.items.count, 2)
        XCTAssertNil(second.nextStartIndex)
        XCTAssertEqual(
            Set((first.items + second.items).map(\.id)), ["ready", "album", "artist", "playlist"])
        XCTAssertEqual(
            manager.localSearch(query: "fixture", kind: .track).items.map(\.id), ["ready"])
        XCTAssertEqual(
            Set(manager.localCatalogItems().map(\.id)), ["ready", "album", "artist", "playlist"])
        XCTAssertEqual(manager.localCatalogItems(kind: .track).map(\.id), ["ready"])
        XCTAssertTrue(manager.localSearch(query: " ").items.isEmpty)
        XCTAssertTrue(manager.localSearch(query: "synthetic", startIndex: Int.max).items.isEmpty)
        _ = await manager.clearAccount()
        XCTAssertTrue(manager.localSearch(query: "synthetic").items.isEmpty)
        XCTAssertTrue(manager.localCatalogItems().isEmpty)
    }

    func testIncompleteRefreshPreservesLastCompleteMembershipAndPublishesOnlyChanges() throws {
        let directory = try root()
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: []), root: directory,
            transfer: transfer, monitorConnectivity: false)
        let playlist = item("playlist", kind: .playlist)
        let first = item("first")
        let second = item("second")
        manager.rememberCollection(playlist, tracks: [first, second], complete: true)
        let revision = manager.catalogRevision
        manager.rememberCollection(playlist, tracks: [first], complete: false)
        XCTAssertEqual(manager.catalogRevision, revision)
        XCTAssertEqual(manager.knownCollectionTracks(for: playlist).map(\.id), ["first", "second"])
        XCTAssertTrue(manager.hasCompleteCollectionSnapshot(for: playlist))
        manager.rememberCollection(playlist, tracks: [second], complete: true)
        XCTAssertEqual(manager.catalogRevision, revision + 1)
        XCTAssertEqual(manager.knownCollectionTracks(for: playlist).map(\.id), ["second"])
        manager.rememberCollection(playlist, tracks: [second], complete: true)
        XCTAssertEqual(manager.catalogRevision, revision + 1)
        let saved = try FoundationDownloadStorage.load(
            directory: FoundationDownloadStorage.directory(scope: "fixture", root: directory))
        XCTAssertEqual(saved.collections?.first?.tracks.map(\.id), ["second"])
        XCTAssertTrue(manager.owners.isEmpty)
        manager.invalidate()
    }

    func testRememberedCollectionMetadataHasBoundedRecordRetention() throws {
        let directory = try root()
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: []), root: directory,
            transfer: transfer, monitorConnectivity: false)
        for index in 0..<140 {
            manager.rememberCollection(
                item("playlist-\(index)", kind: .playlist), tracks: [], complete: true)
        }
        let saved = try FoundationDownloadStorage.load(
            directory: FoundationDownloadStorage.directory(scope: "fixture", root: directory))
        XCTAssertEqual(saved.collections?.count, 128)
        XCTAssertEqual(saved.collections?.first?.item.id, "playlist-12")
        manager.invalidate()
    }

    func testSharedTransferProgressUsesMeasuredCurrentTrackAndRejectsCancelledCallback()
        async throws
    {
        let first = item("first")
        let second = item("second")
        let gate = OneShotDownloadGate()
        let reporter = DownloadProgressReporter()
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [first, second]), root: try root(),
            transfer: { _, destination, _, progress in
                await reporter.install(progress)
                await gate.wait()
                try Task.checkCancellation()
                try Data("synthetic audio".utf8).write(to: destination)
            }, monitorConnectivity: false)
        let playlist = item("playlist", kind: .playlist)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        XCTAssertEqual(manager.transferOwner(for: playlist)?.state, .queued)
        guard await gate.waitForStart() else {
            manager.invalidate()
            await gate.resume()
            XCTFail("Download transfer did not enter its hold within 3 seconds")
            return
        }
        XCTAssertEqual(manager.transferOwner(for: first)?.activeTrackID, "first")
        XCTAssertNil(manager.transferOwner(for: first)?.activeTrackProgress)
        XCTAssertEqual(manager.transferOwner(for: second)?.activeTrackID, "first")
        // Establish a non-nil value so its return to nil acknowledges the unknown-total callback.
        func waitForProgress(_ value: Double?) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while manager.transferOwner(for: first)?.activeTrackProgress != value,
                !Task.isCancelled, ContinuousClock.now < deadline
            {
                try? await Task.sleep(for: .milliseconds(5))
            }
            return !Task.isCancelled
                && manager.transferOwner(for: first)?.activeTrackProgress == value
        }
        await reporter.report(5, 20)
        guard await waitForProgress(0.25) else {
            manager.invalidate()
            await gate.resume()
            XCTFail("Known transfer progress did not arrive within 3 seconds")
            return
        }
        await reporter.report(5, nil)
        guard await waitForProgress(nil) else {
            manager.invalidate()
            await gate.resume()
            XCTFail("Unknown transfer progress did not arrive within 3 seconds")
            return
        }
        XCTAssertNil(manager.transferOwner(for: first)?.activeTrackProgress)
        await reporter.report(5, 20)
        guard await waitForProgress(0.25) else {
            manager.invalidate()
            await gate.resume()
            XCTFail("Repeated transfer progress did not arrive within 3 seconds")
            return
        }
        // Cancelling a different queued owner must not revoke the active owner's progress callbacks.
        manager.download(second)
        XCTAssertEqual(manager.transferOwner(for: second)?.state, .queued)
        manager.cancel(ownerID: "track:second")
        await reporter.report(10, 20)
        guard await waitForProgress(0.5) else {
            manager.invalidate()
            await gate.resume()
            XCTFail("Advanced transfer progress did not arrive within 3 seconds")
            return
        }
        manager.cancel(ownerID: "playlist:playlist")
        #if DEBUG
            let staleCallbackSettled = XCTestExpectation(
                description: "stale progress callback settled")
            manager.progressCallbackSettledForTesting = { staleCallbackSettled.fulfill() }
            defer { manager.progressCallbackSettledForTesting = nil }
            await reporter.report(20, 20)
            guard await XCTWaiter.fulfillment(of: [staleCallbackSettled], timeout: 3) == .completed
            else {
                manager.invalidate()
                await gate.resume()
                XCTFail("Cancelled progress callback did not settle within 3 seconds")
                return
            }
        #else
            await reporter.report(20, 20)
            for _ in 0..<10 { await Task.yield() }
        #endif
        XCTAssertNil(manager.transferOwner(for: first)?.activeTrackID)
        XCTAssertNil(manager.transferOwner(for: first)?.activeTrackProgress)
        XCTAssertEqual(manager.transferOwner(for: first)?.state, .cancelled)
        await gate.resume()
        _ = await manager.clearAccount()
    }

    func testSharedRetentionDuplicatesAndPlaybackLeaseDelayDeletion() async throws {
        let track = item("track")
        let library = DownloadsLibrary(tracks: [track, track])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(item("playlist", kind: .playlist))
        try await waitUntil { manager.owners.first?.state == .ready }
        let playlistID = try XCTUnwrap(manager.owners.first?.id)
        XCTAssertEqual(manager.readyTracks(ownerID: playlistID).map(\.id), ["track", "track"])
        manager.download(track)
        try await waitUntil {
            manager.owners.count == 2 && manager.owners.allSatisfy { $0.state == .ready }
        }
        let resource = try await manager.playbackResource(for: track)
        manager.remove(ownerID: playlistID)
        XCTAssertTrue(manager.isReady(track))
        manager.remove(ownerID: "track:track")
        XCTAssertTrue(FileManager.default.fileExists(atPath: resource.url.path))
        await resource.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: resource.url.path))
        XCTAssertFalse(manager.isReady(track))
        _ = await manager.clearAccount()
    }

    @MainActor
    private final class LeaseCleanupObservation {
        let finished = XCTestExpectation(description: "download cleanup finished")
        let premature: XCTestExpectation = {
            let event = XCTestExpectation(description: "cleanup while second lease is held")
            event.isInverted = true
            return event
        }()
        var observingSecondLease = false
        private(set) var result: Bool?

        func record(_ value: Bool) {
            result = value
            if observingSecondLease { premature.fulfill() }
            finished.fulfill()
        }
    }

    func testAccountCleanupWaitsForAllPlaybackLeasesBeforeReportingSuccess() async throws {
        let track = item("track")
        let directory = try root()
        let account = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
        let leaseEntered = XCTestExpectation(description: "download cleanup entered lease wait")
        let observation = LeaseCleanupObservation()
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track]), root: directory,
            transfer: transfer, monitorConnectivity: false,
            leaseWaitStarted: { leaseEntered.fulfill() })
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        try await waitUntil { manager.isReady(track) }
        let first = try await manager.playbackResource(for: track)
        let second = try await manager.playbackResource(for: track)
        let cleanup = Task {
            let result = await manager.clearAccount(waitForPlayback: true)
            observation.record(result)
        }
        guard await XCTWaiter.fulfillment(of: [leaseEntered], timeout: 5) == .completed else {
            cleanup.cancel()
            await first.release()
            await second.release()
            XCTFail("Download cleanup did not enter lease wait within 5 seconds")
            return
        }
        // The account is retired while native items still own both file leases.
        XCTAssertNil(observation.result)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.url.path))
        observation.observingSecondLease = true
        await first.release()
        let heldResult = await XCTWaiter.fulfillment(of: [observation.premature], timeout: 0.2)
        observation.observingSecondLease = false
        guard heldResult == .completed && observation.result == nil else {
            cleanup.cancel()
            await second.release()
            XCTFail("Download cleanup finished while the second lease was still held")
            return
        }
        XCTAssertNil(observation.result)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.url.path))
        await second.release()
        guard await XCTWaiter.fulfillment(of: [observation.finished], timeout: 5) == .completed
        else {
            cleanup.cancel()
            XCTFail("Download cleanup did not finish after lease release within 5 seconds")
            return
        }
        XCTAssertEqual(observation.result, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: account.path))
        XCTAssertTrue(manager.owners.isEmpty)
        XCTAssertEqual(manager.storageBytes, 0)
    }

    func testCancelledAccountCleanupWaitDoesNotHangOrDeleteLeasedAudio() async throws {
        let track = item("track")
        let directory = try root()
        let account = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
        let leaseEntered = XCTestExpectation(description: "download cleanup entered lease wait")
        let cleanupFinished = XCTestExpectation(description: "download cleanup finished")
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track]), root: directory,
            transfer: transfer, monitorConnectivity: false,
            leaseWaitStarted: { leaseEntered.fulfill() })
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        try await waitUntil { manager.isReady(track) }
        let resource = try await manager.playbackResource(for: track)
        var cleared: Bool?
        let cleanup = Task {
            cleared = await manager.clearAccount(waitForPlayback: true)
            cleanupFinished.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [leaseEntered], timeout: 5) == .completed else {
            cleanup.cancel()
            await resource.release()
            XCTFail("Download cleanup did not enter lease wait within 5 seconds")
            return
        }
        cleanup.cancel()
        guard await XCTWaiter.fulfillment(of: [cleanupFinished], timeout: 5) == .completed else {
            await resource.release()
            XCTFail("Cancelled download cleanup did not finish within 5 seconds")
            return
        }
        XCTAssertEqual(cleared, false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: resource.url.path))
        await resource.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: account.path))
    }

    func testCancellationRacingFinalLeaseReleaseStillRemovesAccountFiles() async throws {
        let track = item("track")
        let directory = try root()
        let account = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
        let leaseEntered = XCTestExpectation(description: "download cleanup entered lease wait")
        let cleanupFinished = XCTestExpectation(description: "download cleanup finished")
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track]), root: directory,
            transfer: transfer, monitorConnectivity: false,
            leaseWaitStarted: { leaseEntered.fulfill() })
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        try await waitUntil { manager.isReady(track) }
        let resource = try await manager.playbackResource(for: track)
        let cleanup = Task {
            _ = await manager.clearAccount(waitForPlayback: true)
            cleanupFinished.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [leaseEntered], timeout: 5) == .completed else {
            cleanup.cancel()
            await resource.release()
            XCTFail("Download cleanup did not enter lease wait within 5 seconds")
            return
        }
        cleanup.cancel()
        // Deliberately release before joining cleanup, unlike the retained-lease cancellation case.
        await resource.release()
        guard await XCTWaiter.fulfillment(of: [cleanupFinished], timeout: 5) == .completed else {
            XCTFail("Racing download cleanup did not finish within 5 seconds")
            return
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: account.path))
    }

    #if DEBUG
        func testPlaybackProtectionDefersExpansionUntilPauseAndKeepsCancelledOwnerPaused()
            async throws
        {
            let track = item("playback-queued")
            let cancelled = item("playback-cancelled")
            let library = DownloadsLibrary(tracks: [track])
            let manager = FoundationDownloads(
                scope: "protection-pause", library: library, root: try root(),
                transfer: transfer, monitorConnectivity: false)
            let gate = DownloadGate()
            let player = FoundationPlayer(
                resolve: { _ in
                    await gate.wait()
                    throw FoundationLibraryError.unavailable
                }, activateSession: {}, deactivateSession: {}, observeSystemEvents: false,
                startPlayback: { _ in XCTFail("A paused resolver cannot start playback") })
            addTeardownBlock { @MainActor in
                player.stop()
                try await self.drainDownloadFixture(manager, gate: gate)
            }
            player.observePlaybackProtection { [weak player] protected, _ in
                manager.setPlaybackProtected(protected && player?.state != .playing)
            }
            manager.updateConnectivity(isAllowed: true)
            player.setQueue([item("playing")], selectedIndex: 0)
            manager.download(item("playlist", kind: .playlist))
            manager.download(cancelled)
            manager.cancel(ownerID: "track:" + cancelled.id)
            guard await gate.waitForStart() else { return XCTFail("Resolver never entered") }
            try await waitUntil { manager.downloadWorkSettledForTesting }
            let offsets = await library.playlistOffsets
            XCTAssertTrue(offsets.isEmpty)
            XCTAssertEqual(manager.owners.first?.state, .queued)
            player.pause()
            player.pause()
            try await waitUntil { manager.isReady(track) && manager.downloadWorkSettledForTesting }
            let starts = await library.downloadSourceIDs
            let pages = await library.playlistOffsets
            XCTAssertEqual(starts, [track.id])
            XCTAssertEqual(pages, [0])
            XCTAssertEqual(manager.owners.last?.state, .cancelled)
        }

        func testPlaybackProtectionFinishesActiveTransferThenDefersNextTrack() async throws {
            let first = item("playing-first")
            let next = item("queued-next")
            let library = DownloadsLibrary(tracks: [first, next])
            let gate = DownloadGate()
            let manager = FoundationDownloads(
                scope: "protection-next", library: library, root: try root(),
                transfer: { _, destination, _, _ in
                    await gate.wait()
                    try Task.checkCancellation()
                    try Data("synthetic audio".utf8).write(to: destination)
                }, monitorConnectivity: false)
            addTeardownBlock { @MainActor in
                try await self.drainDownloadFixture(manager, gate: gate)
            }
            manager.updateConnectivity(isAllowed: true)
            manager.download(item("playlist", kind: .playlist))
            guard await gate.waitForStart() else { return XCTFail("First transfer never entered") }
            manager.setPlaybackProtected(true)
            await gate.resume()
            try await waitUntil { manager.isReady(first) && manager.downloadWorkSettledForTesting }
            let initial = await library.downloadSourceIDs
            XCTAssertEqual(initial, [first.id])
            XCTAssertFalse(manager.isReady(next))
            XCTAssertEqual(manager.owners.first?.state, .queued)
            XCTAssertNil(manager.owners.first?.activeTrackID)
            XCTAssertNil(manager.errorMessage)
            manager.setPlaybackProtected(false)
            manager.setPlaybackProtected(false)
            try await waitUntil { manager.isReady(next) && manager.downloadWorkSettledForTesting }
            let all = await library.downloadSourceIDs
            XCTAssertEqual(all, [first.id, next.id])
            XCTAssertEqual(manager.owners.first?.state, .ready)
        }

        func testPlaybackProtectionDefersOfflineArtworkInventoryUntilRelease() async throws {
            let gate = DownloadGate()
            let track = artworkTrack("deferred-cover")
            let library = DownloadsLibrary(tracks: [track])
            await library.setPlaylistGate(gate)
            await library.setArtwork(try artworkData(width: 16, height: 16))
            let manager = FoundationDownloads(
                scope: "held-artwork", library: library, root: try root(),
                transfer: transfer, monitorConnectivity: false)
            addTeardownBlock { @MainActor in
                try await self.drainDownloadFixture(manager, gate: gate)
            }
            manager.updateConnectivity(isAllowed: true)
            manager.download(item("playlist", kind: .playlist))
            guard await gate.waitForStart() else { return XCTFail("Expansion never entered") }
            manager.setPlaybackProtected(true)
            let before = manager.offlineArtworkScansForTesting
            await gate.resume()
            try await waitUntil { manager.downloadWorkSettledForTesting }
            XCTAssertEqual(manager.offlineArtworkScansForTesting, before)
            XCTAssertNil(manager.artworkTask)
            let held = await library.artworkPolicies
            XCTAssertTrue(held.isEmpty)
            manager.setPlaybackProtected(false)
            manager.setPlaybackProtected(false)
            try await waitUntil {
                manager.isReady(track) && manager.artworkBytes > 0
                    && manager.downloadWorkSettledForTesting
            }
            let resumed = await library.artworkPolicies
            XCTAssertEqual(resumed, [false])
            let finished = manager.offlineArtworkScansForTesting
            manager.setPlaybackProtected(true)
            manager.setPlaybackProtected(false)
            XCTAssertEqual(manager.offlineArtworkScansForTesting, finished)
        }

        func testPlaybackProtectionFinishesOfflineCoverAndHoldsNextUntilEligible() async throws {
            let first = artworkTrack("first-cover")
            var second = artworkTrack("second-cover")
            second.album = .init(id: "other-album", title: "Other album", primaryImageTag: "tag")
            let library = DownloadsLibrary(tracks: [first, second])
            let gate = DownloadGate()
            await library.setArtwork(try artworkData(width: 16, height: 16))
            await library.setArtworkGate(gate)
            let manager = FoundationDownloads(
                scope: "held-next-cover", library: library, root: try root(),
                transfer: transfer, monitorConnectivity: false)
            addTeardownBlock { @MainActor in
                try await self.drainDownloadFixture(manager, gate: gate)
            }
            manager.updateConnectivity(isAllowed: true)
            manager.download(item("playlist", kind: .playlist))
            guard await gate.waitForStart() else { return XCTFail("First cover never entered") }
            try await waitUntil { manager.isReady(first) && manager.isReady(second) }
            manager.setPlaybackProtected(true)
            await gate.resume()
            try await waitUntil { manager.downloadWorkSettledForTesting }
            let held = await library.artworkPolicies
            XCTAssertEqual(held, [false])
            XCTAssertNotNil(manager.retainedArtworkIdentity(for: first))
            XCTAssertNil(manager.retainedArtworkIdentity(for: second))
            manager.updateConnectivity(isAllowed: false)
            let scans = manager.offlineArtworkScansForTesting
            manager.setPlaybackProtected(false)
            XCTAssertNil(manager.artworkTask)
            XCTAssertEqual(manager.offlineArtworkScansForTesting, scans)
            manager.updateConnectivity(isAllowed: true)
            try await waitUntil {
                manager.retainedArtworkIdentity(for: second) != nil
                    && manager.downloadWorkSettledForTesting
            }
            let completed = await library.artworkPolicies
            XCTAssertEqual(completed, [false, false])
            XCTAssertNotNil(manager.retainedArtworkIdentity(for: first))
            XCTAssertTrue(manager.isReady(first) && manager.isReady(second))
        }

        func testPlaybackProtectionRechecksConvertedPreparationAndConnectivity() async throws {
            let track = item("late-preparation")
            let library = DownloadsLibrary(tracks: [track])
            let gate = DownloadGate()
            await library.setConversionGate(gate)
            let manager = FoundationDownloads(
                scope: "protection-converted", library: library, root: try root(),
                monitorConnectivity: false, convertedTransfer: Self.syntheticConvertedTransfer,
                requestedQuality: { .aac192 })
            addTeardownBlock { @MainActor in
                try await self.drainDownloadFixture(manager, gate: gate)
            }
            manager.updateConnectivity(isAllowed: true)
            manager.download(track)
            guard await gate.waitForStart() else { return XCTFail("Preparation never entered") }
            manager.setPlaybackProtected(true)
            await gate.resume()
            try await waitUntil { manager.downloadWorkSettledForTesting }
            XCTAssertFalse(manager.isReady(track))
            XCTAssertEqual(manager.owners.first?.state, .queued)
            XCTAssertNil(manager.owners.first?.activeTrackID)
            manager.updateConnectivity(isAllowed: false)
            manager.setPlaybackProtected(false)
            XCTAssertEqual(manager.owners.first?.state, .waitingForWiFi)
            let before = await library.requestedQualities
            XCTAssertEqual(before, [.aac192])
            manager.updateConnectivity(isAllowed: true)
            try await waitUntil { manager.isReady(track) && manager.downloadWorkSettledForTesting }
            let after = await library.requestedQualities
            XCTAssertEqual(after, [.aac192, .aac192])
        }

        func testPlaybackProtectionDefersNativeAllocationAndCannotResumeRetiredAccount()
            async throws
        {
            let track = item("held-native")
            let library = DownloadsLibrary(tracks: [track])
            let gate = DownloadGate()
            await library.setNativeProposalGate(gate)
            let manager = FoundationDownloads(
                scope: "protection-native", library: library, root: try root(),
                monitorConnectivity: false, requestedQuality: { .aac192 },
                systemManagedDownloads: { true }, nativeTransfer: intentOnlyNativeTransfer)
            addTeardownBlock { @MainActor in
                try await self.drainDownloadFixture(manager, gate: gate)
            }
            manager.updateConnectivity(isAllowed: true)
            manager.download(track)
            guard await gate.waitForStart() else { return XCTFail("Proposal never entered") }
            manager.setPlaybackProtected(true)
            await gate.resume()
            try await waitUntil { manager.downloadWorkSettledForTesting }
            XCTAssertEqual(manager.owners.first?.state, .queued)
            XCTAssertFalse(manager.hasPendingNativeCleanup)
            XCTAssertNil(manager.errorMessage)
            manager.invalidate()
            manager.setPlaybackProtected(false)
            let proposals = await library.nativeProposalIDs
            XCTAssertEqual(proposals, [track.id])
        }
    #endif

    func testCellularDefaultCancellationAndExplicitRetry() async throws {
        let track = item("track")
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track]), root: try root(),
            transfer: transfer, monitorConnectivity: false)
        manager.updateConnectivity(isConnected: true, usesWiFi: false)
        manager.download(track)
        XCTAssertEqual(manager.owners.first?.state, .waitingForWiFi)
        manager.cancel(ownerID: "track:track")
        manager.setAllowsCellular(true)
        XCTAssertEqual(manager.owners.first?.state, .cancelled)
        XCTAssertFalse(manager.isReady(track))
        manager.retry(ownerID: "track:track")
        try await waitUntil { manager.owners.first?.state == .ready }
        _ = await manager.clearAccount()
    }

    func testFailedPlaylistRefreshPreservesSnapshotAndSharedFile() async throws {
        let track = item("track")
        let library = DownloadsLibrary(tracks: [track, track])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(item("playlist", kind: .playlist))
        try await waitUntil { manager.owners.first?.state == .ready }
        await library.setFailure(true)
        manager.reconcilePlaylists()
        try await waitUntil { manager.errorMessage != nil }
        XCTAssertEqual(manager.owners.first?.tracks.map(\.id), ["track", "track"])
        XCTAssertTrue(manager.isReady(track))
        _ = await manager.clearAccount()
    }

    func testOfflineTrackRevisionFollowsOwnerMetadataAndMembershipWithoutReadyIDChanges()
        async throws
    {
        let track = item("track")
        let playlist = item("playlist", kind: .playlist)
        let library = DownloadsLibrary(tracks: [track])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        manager.download(track)
        try await waitUntil {
            manager.owners.count == 2 && manager.owners.allSatisfy { $0.state == .ready }
        }
        let readyRevision = manager.verifiedReadyRevision
        let beforeMetadata = manager.offlineTrackCatalogRevision
        var updated = track
        updated.title = "Updated synthetic title"
        await library.setTracks([updated])
        manager.reconcilePlaylists()
        try await waitUntil {
            manager.owners.first(where: { $0.id == "playlist:playlist" })?.tracks.first?.title
                == updated.title
        }
        XCTAssertEqual(manager.verifiedReadyRevision, readyRevision)
        XCTAssertGreaterThan(manager.offlineTrackCatalogRevision, beforeMetadata)
        XCTAssertEqual(manager.downloadedSongs.first?.title, updated.title)

        let beforeStateOnly = manager.offlineTrackCatalogRevision
        manager.cancel(ownerID: "track:track")
        XCTAssertEqual(manager.offlineTrackCatalogRevision, beforeStateOnly)
        manager.remove(ownerID: "playlist:playlist")
        XCTAssertEqual(manager.verifiedReadyRevision, readyRevision)
        XCTAssertGreaterThan(manager.offlineTrackCatalogRevision, beforeStateOnly)
        XCTAssertEqual(manager.downloadedSongs.first?.title, track.title)
        _ = await manager.clearAccount()
    }

    func testRelaunchRejectsSameLengthCorruptionAndRemovesStaging() async throws {
        let track = item("track")
        let directory = try root()
        let library = DownloadsLibrary(tracks: [track])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        try await waitUntil { manager.owners.first?.state == .ready }
        let resource = try await manager.playbackResource(for: track)
        await resource.release()
        manager.invalidate()
        let bytes = try Data(contentsOf: resource.url).count
        try Data(repeating: 0, count: bytes).write(to: resource.url)
        let staging = resource.url.deletingLastPathComponent().appendingPathComponent(
            "stage-interrupted")
        try Data("partial".utf8).write(to: staging)
        let restored = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        try await waitUntil { !restored.isLoading }
        XCTAssertFalse(restored.isReady(track))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertEqual(restored.owners.first?.state, .waitingForWiFi)
        _ = await restored.clearAccount()
    }

    func testOfflineRelaunchRetainsReadyOccurrencesWithoutAnotherTransfer() async throws {
        let track = item("track")
        let directory = try root()
        let library = DownloadsLibrary(tracks: [track, track])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(item("playlist", kind: .playlist))
        try await waitUntil { manager.owners.first?.state == .ready }
        manager.invalidate()
        await library.setFailure(true)

        let restored = FoundationDownloads(
            scope: "fixture", library: library, root: directory,
            transfer: { _, _, _, _ in
                XCTFail("Offline restoration must not start another transfer")
                throw FoundationLibraryError.unavailable
            }, monitorConnectivity: false)
        try await waitUntil { !restored.isLoading }
        XCTAssertEqual(restored.owners.first?.state, .ready)
        XCTAssertEqual(
            restored.readyTracks(ownerID: "playlist:playlist").map(\.id), ["track", "track"])
        XCTAssertFalse(restored.allowsCellular)
        let resource = try await restored.playbackResource(for: track)
        XCTAssertTrue(resource.url.isFileURL)
        XCTAssertEqual(try Data(contentsOf: resource.url), Data("synthetic audio".utf8))
        await resource.release()
        let cleared = await restored.clearAccount()
        XCTAssertTrue(cleared)
    }

    func testStoredFilesRetainProtectionAfterManifestReplacement() async throws {
        let track = item("track")
        let directory = try root()
        let account = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track]), root: directory,
            transfer: transfer, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        try await waitUntil { manager.owners.first?.state == .ready }
        let resource = try await manager.playbackResource(for: track)
        let manifest = account.appendingPathComponent("manifest.json")
        for cellular in [true, false] {
            // Each settings save atomically replaces the manifest, so verify the resulting inode.
            manager.setAllowsCellular(cellular)
            XCTAssertEqual(
                try FoundationDownloadStorage.load(directory: account).allowsCellular, cellular)
            for url in [account, manifest, resource.url] {
                XCTAssertEqual(
                    try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
                        .isExcludedFromBackup,
                    true)
                #if os(macOS)
                    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                    XCTAssertEqual(
                        (attributes[.posixPermissions] as? NSNumber)?.intValue,
                        url == account ? 0o700 : 0o600)
                #endif
            }
        }
        await resource.release()
        let cleared = await manager.clearAccount()
        XCTAssertTrue(cleared)
    }

    #if os(iOS)
        func testPhysicalIOSArtworkAndCatalogProtectionAfterReplacement() async throws {
            #if targetEnvironment(simulator)
                throw XCTSkip(
                    "Simulator does not expose iOS Data Protection; requires a signed device run")
            #else
                let directory = try root()
                let downloadRoot = directory.appendingPathComponent("downloads")
                let artworkRoot = directory.appendingPathComponent("artwork")
                let catalogRoot = directory.appendingPathComponent("catalog")
                let scope = "physical-storage-protection"
                let library = DownloadsLibrary(tracks: [artworkTrack("track")])
                let manager = FoundationDownloads(
                    scope: scope, library: library, root: downloadRoot, transfer: transfer,
                    monitorConnectivity: false)
                let artwork = FoundationArtworkCache(scope: scope, root: artworkRoot)
                let catalog = FoundationCatalogPageCache(scope: scope, root: catalogRoot)
                addTeardownBlock { @MainActor in
                    try await self.waitForFixtureWork("physical cache cleanup", manager: manager) {
                        let downloadsCleared = await manager.clearAccount()
                        let artworkCleared = await artwork.invalidate(removeDisk: true)
                        let catalogCleared = await catalog.invalidate(removeDisk: true)
                        XCTAssertTrue(downloadsCleared)
                        XCTAssertTrue(artworkCleared)
                        XCTAssertTrue(catalogCleared)
                    }
                }
                let downloadDirectory = FoundationDownloadStorage.directory(
                    scope: scope, root: downloadRoot)
                let artworkDirectory = artworkRoot.appendingPathComponent(artwork.scope)
                let catalogDirectory = catalogRoot.appendingPathComponent(catalog.scope)
                let pageKey = "physical-page"
                let primaryKey = "physical-primary"
                let pageURL = catalogDirectory.appendingPathComponent(
                    FoundationArtworkCache.digest(pageKey) + ".page")
                let primaryURL = catalogDirectory.appendingPathComponent(
                    FoundationArtworkCache.digest(primaryKey) + ".primarygenres")
                let revisionURL = artworkDirectory.appendingPathComponent("revisions.plist")
                let primaryScope = FoundationPrimaryGenreIndex.Scope(
                    source: try .jellyfin(scope: String(repeating: "a", count: 64)), libraryID: nil)
                var previousArtworkURL: URL?
                var previousRevisions: Data?
                var previousPage: Data?
                var previousPrimary: Data?
                manager.updateConnectivity(isAllowed: true)

                func assertProtectedFile(_ url: URL, excludedBy root: URL) throws {
                    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                    XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeRegular)
                    XCTAssertEqual(
                        attributes[.protectionKey] as? FileProtectionType,
                        .completeUntilFirstUserAuthentication)
                    // Disposable files inherit backup exclusion from their owning directory;
                    // an explicit per-file marker is not required for that subtree policy.
                    XCTAssertTrue(url.path.hasPrefix(root.path + "/"))
                    XCTAssertEqual(
                        try root.resourceValues(forKeys: [.isExcludedFromBackupKey])
                            .isExcludedFromBackup, true)
                }

                for revision in 0..<2 {
                    let track = artworkTrack("track", tag: "revision-\(revision)")
                    let bytes = try artworkData(width: 1024, height: 512 + revision * 128)
                    await library.setArtwork(bytes)
                    await library.setTracks([track])
                    let oldRevision = manager.artworkRevision
                    if revision == 0 {
                        manager.download(item("playlist", kind: .playlist))
                    } else {
                        manager.reconcilePlaylists()
                    }
                    try await waitUntil(timeout: .seconds(15)) {
                        manager.isReady(track) && manager.artworkRevision > oldRevision
                    }
                    try await waitForFixtureWork("physical artwork persistence", manager: manager) {
                        await manager.artworkTask?.value
                        do {
                            let loaded = try await artwork.result(
                                for: track, pixels: 640, allowsNetwork: true,
                                load: { _, _ in bytes })
                            XCTAssertNotNil(loaded)
                        } catch {
                            XCTFail("Synthetic cache artwork did not load")
                        }
                        await artwork.flushPersistence()
                    }
                    let manifest = try FoundationDownloadStorage.load(directory: downloadDirectory)
                    let retained = try XCTUnwrap(manifest.artwork?.values.first)
                    let retainedURL = try XCTUnwrap(
                        FoundationDownloadStorage.fileURL(
                            retained.file, directory: downloadDirectory))
                    try assertProtectedFile(retainedURL, excludedBy: downloadDirectory)
                    XCTAssertEqual(
                        try retainedURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
                            .isExcludedFromBackup, true)
                    if let previousArtworkURL {
                        XCTAssertNotEqual(retainedURL, previousArtworkURL)
                        XCTAssertFalse(
                            FileManager.default.fileExists(atPath: previousArtworkURL.path))
                    }
                    previousArtworkURL = retainedURL

                    await catalog.write(
                        FoundationPage(items: [track], nextStartIndex: nil), key: pageKey)
                    let snapshot = FoundationPrimaryGenreIndex.Snapshot(
                        scope: primaryScope, songCount: 0, censusID: UUID(), completedAt: Date(),
                        songCountsByGenre: [:], eligibleGenreIDs: [], primaryBySongID: [:],
                        orderedSongIDs: [])
                    try await catalog.writePrimaryGenres(
                        .init(snapshot: snapshot, descriptors: []), key: primaryKey,
                        permit: .init())
                    for url in [pageURL, primaryURL] {
                        try assertProtectedFile(url, excludedBy: catalogDirectory)
                    }
                    let artworkFiles = try FileManager.default.contentsOfDirectory(
                        at: artworkDirectory, includingPropertiesForKeys: nil)
                    XCTAssertTrue(artworkFiles.contains { $0.pathExtension == "art" })
                    XCTAssertTrue(artworkFiles.contains(revisionURL))
                    for url in artworkFiles {
                        try assertProtectedFile(url, excludedBy: artworkDirectory)
                    }
                    let revisions = try Data(contentsOf: revisionURL)
                    let page = try Data(contentsOf: pageURL)
                    let primary = try Data(contentsOf: primaryURL)
                    if let previousRevisions { XCTAssertNotEqual(revisions, previousRevisions) }
                    if let previousPage { XCTAssertNotEqual(page, previousPage) }
                    if let previousPrimary { XCTAssertNotEqual(primary, previousPrimary) }
                    previousRevisions = revisions
                    previousPage = page
                    previousPrimary = primary
                }
            #endif
        }

        func testPhysicalIOSStorageProtection() async throws {
            #if targetEnvironment(simulator)
                throw XCTSkip(
                    "Simulator does not expose iOS Data Protection; requires a signed device run")
            #else
                let track = item("track")
                let directory = try root()
                let account = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
                let manager = FoundationDownloads(
                    scope: "fixture", library: DownloadsLibrary(tracks: [track]), root: directory,
                    transfer: transfer, monitorConnectivity: false)
                manager.updateConnectivity(isAllowed: true)
                manager.download(track)
                try await waitUntil { manager.isReady(track) }
                let resource = try await manager.playbackResource(for: track)
                for cellular in [true, false] {
                    manager.setAllowsCellular(cellular)
                    for url in [
                        account, account.appendingPathComponent("manifest.json"), resource.url,
                    ] {
                        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                        XCTAssertEqual(
                            attributes[.protectionKey] as? FileProtectionType,
                            .completeUntilFirstUserAuthentication)
                    }
                }
                await resource.release()
                let cleared = await manager.clearAccount()
                XCTAssertTrue(cleared)
            #endif
        }
    #endif

    func testAccountCleanupDoesNotRemoveAnotherScopesReadyFile() async throws {
        let track = item("track")
        let directory = try root()
        let library = DownloadsLibrary(tracks: [track])
        let first = FoundationDownloads(
            scope: "first-account", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        let second = FoundationDownloads(
            scope: "second-account", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        first.updateConnectivity(isAllowed: true)
        first.download(track)
        try await waitUntil { first.isReady(track) }
        XCTAssertFalse(second.isReady(track))
        second.updateConnectivity(isAllowed: true)
        second.download(track)
        try await waitUntil { second.isReady(track) }
        let resource = try await second.playbackResource(for: track)
        let cleared = await first.clearAccount()
        XCTAssertTrue(cleared)
        XCTAssertTrue(second.isReady(track))
        XCTAssertEqual(try Data(contentsOf: resource.url), Data("synthetic audio".utf8))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: FoundationDownloadStorage.directory(
                    scope: "first-account", root: directory
                ).path))
        await resource.release()
        let secondCleared = await second.clearAccount()
        XCTAssertTrue(secondCleared)
    }

    func testStorageFailureStaysUnavailableAndCanBeExplicitlyRetried() async throws {
        let track = item("track")
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track]), root: try root(),
            transfer: { _, destination, _, _ in
                try Data("partial".utf8).write(to: destination)
                throw CocoaError(.fileWriteOutOfSpace)
            }, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        try await waitUntil { manager.owners.first?.state == .failed }
        XCTAssertFalse(manager.isReady(track))
        XCTAssertNotNil(manager.errorMessage)
        let cleared = await manager.clearAccount()
        XCTAssertTrue(cleared)
    }

    func testLateTransferAfterAccountInvalidationCannotPublish() async throws {
        let track = item("track")
        let gate = OneShotDownloadGate()
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track]), root: try root(),
            transfer: { _, destination, _, _ in
                await gate.wait()
                try Data("late result".utf8).write(to: destination)
            }, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        // The producer must be held before retirement, with a downloading owner.
        guard await gate.waitForStart() else {
            manager.invalidate()
            await gate.resume()
            XCTFail("Transfer did not start within 3 seconds")
            return
        }
        guard manager.owners.first?.state == .downloading else {
            manager.invalidate()
            await gate.resume()
            XCTFail("Held transfer did not have a downloading owner")
            return
        }
        manager.invalidate()
        await gate.resume()
        let cleared = await manager.clearAccount()
        XCTAssertTrue(cleared)
        XCTAssertFalse(manager.isReady(track))
        XCTAssertEqual(manager.owners.count, 0)
    }

    func testPlaylistReconciliationAddsAndReordersWithoutDroppingExplicitRetention() async throws {
        let first = item("first")
        let second = item("second")
        let library = DownloadsLibrary(tracks: [first, first])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(item("playlist", kind: .playlist))
        manager.download(first)
        try await waitUntil {
            manager.owners.count == 2 && manager.owners.allSatisfy { $0.state == .ready }
        }
        await library.setTracks([second, second])
        manager.reconcilePlaylists()
        try await waitUntil {
            manager.owners.first?.tracks.map(\.id) == ["second", "second"]
                && manager.isReady(second)
        }
        XCTAssertTrue(manager.isReady(first))
        XCTAssertEqual(
            manager.readyTracks(ownerID: "playlist:playlist").map(\.id), ["second", "second"])
        _ = await manager.clearAccount()
    }

    #if DEBUG

        func testRecreatedCoverKeepsRenderedLeafWhileReleasedPreviewUpgradesToFull() async throws {
            let directory = try root()
            let data = try artworkData(width: 640, height: 640)
            // Match production's independent artwork-cache and downloaded-media owners.
            let cacheRoot = directory.appendingPathComponent("artwork-cache", isDirectory: true)
            let cache = FoundationArtworkCache(scope: "recreated-view", root: cacheRoot)
            addTeardownBlock { _ = await cache.invalidate(removeDisk: true) }
            let gate = RecreatedArtworkReadGate()
            addTeardownBlock { await gate.release() }
            let library = FoundationJellyfinLibrary(
                session: .init(
                    serverURL: URL(string: "https://example.invalid")!, accessToken: "synthetic",
                    userID: "user", deviceID: "device"),
                load: { _ in
                    await gate.recordGET()
                    XCTFail("Recreated warm covers must not need another artwork GET")
                    throw FoundationLibraryError.unavailable
                }, artworkCache: cache)
            let album = FoundationItem(
                id: "11111111111111111111111111111111", title: "Synthetic cover", subtitle: "",
                kind: .album, duration: nil, primaryImageTag: "first")
            _ = try await cache.result(
                for: album, pixels: 640, allowsNetwork: true, load: { _, _ in data })
            // Real Home-sized pressure evicts the full rendition while retaining its preview.
            for index in 0..<23 {
                let sibling = FoundationItem(
                    id: String(format: "%032x", index + 1), title: "Sibling", subtitle: "",
                    kind: .album, duration: nil, primaryImageTag: "first")
                _ = try await cache.result(
                    for: sibling, pixels: 640, allowsNetwork: true, load: { _, _ in data })
            }
            await cache.flushPersistence()
            let preview = try XCTUnwrap(cache.immediateResult(for: album, pixels: 640))
            XCTAssertEqual(preview.image.width, 160)
            let expectedPreview = Image(decorative: preview.image, scale: 1)
            let manager = FoundationDownloads(
                scope: "recreated-view", library: library, root: directory,
                monitorConnectivity: false)
            defer { manager.invalidate() }
            let records =
                FileManager.default.enumerator(
                    at: cacheRoot, includingPropertiesForKeys: nil)?.allObjects
                .compactMap { $0 as? URL }.filter { $0.pathExtension == "art" } ?? []
            XCTAssertEqual(records.count, 24, "Download inventory must not remove artwork records")
            XCTAssertTrue(records.allSatisfy { $0.lastPathComponent.hasSuffix("-640.art") })
            let connectivity = FoundationConnectivity(monitorConnectivity: false, retry: {})
            let state = RecreatedArtworkState()
            let content = RecreatedArtworkHost(
                state: state, item: album, library: library, gate: gate
            )
            .environmentObject(manager).environmentObject(connectivity)
            .environment(\.displayScale, 3)
            #if os(macOS)
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                    styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: content)
                window.orderFront(nil)
                defer { window.close() }
            #else
                let scene = try XCTUnwrap(
                    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let window = UIWindow(windowScene: scene)
                window.rootViewController = UIHostingController(rootView: content)
                window.makeKeyAndVisible()
                defer { window.isHidden = true }
            #endif
            let initial = state.incarnation
            try await waitUntil { state.leafFrames[initial]?.last?.image == expectedPreview }
            try await waitUntilAsync { await gate.begun >= 1 }
            state.incarnation = UUID()
            let recreated = state.incarnation
            try await waitUntil { state.leafFrames[recreated]?.last?.image == expectedPreview }
            try await waitUntilAsync { await gate.begun >= 2 }
            XCTAssertNotEqual(
                state.leafFrames[initial]?.first?.lifetime,
                state.leafFrames[recreated]?.first?.lifetime,
                "This check must actually recreate the artwork node")
            XCTAssertEqual(state.firstFrames[recreated]?.image, expectedPreview)
            XCTAssertNil(state.completed[recreated], "The upgrade has not been released")
            await gate.release()
            // Await an actual leaf update with the full bitmap, not just task completion or
            // a held first-body observation. No animation-duration sleep is needed.
            try await waitUntil {
                guard state.completed[recreated] == true,
                    let full = cache.immediateResult(for: album, pixels: 640),
                    full.image.width == 640
                else { return false }
                return state.leafFrames[recreated]?.last?.image
                    == Image(decorative: full.image, scale: 1)
            }
            let frames = try XCTUnwrap(state.leafFrames[recreated])
            XCTAssertEqual(
                Set(frames.map(\.lifetime)).count, 1,
                "A same-cover resolution upgrade must not replace the rendered image leaf")
            XCTAssertTrue(frames.allSatisfy { $0.image != nil })
            XCTAssertTrue(state.renderedImages[recreated]?.allSatisfy { $0 != nil } == true)
            XCTAssertEqual(cache.immediateResult(for: album, pixels: 640)?.image.width, 640)
            let requests = await gate.requests
            XCTAssertEqual(requests, 0)
            let pending = await gate.pending
            XCTAssertEqual(pending, 0)
        }
        func testTwentyFourCoverWorkingSetRecreationDrawsBeforeAsyncDiskRead() async throws {
            let directory = try root()
            let data = try artworkData(width: 640, height: 640)
            let cache = FoundationArtworkCache(scope: "recreated-view", root: directory)
            addTeardownBlock { _ = await cache.invalidate(removeDisk: true) }
            let gate = RecreatedArtworkReadGate()
            addTeardownBlock { await gate.release() }
            let library = FoundationJellyfinLibrary(
                session: .init(
                    serverURL: URL(string: "https://example.invalid")!, accessToken: "synthetic",
                    userID: "user", deviceID: "device"),
                load: { _ in
                    await gate.recordGET()
                    XCTFail("Recreated warm covers must not need another artwork GET")
                    throw FoundationLibraryError.unavailable
                }, artworkCache: cache)
            let album = FoundationItem(
                id: "11111111111111111111111111111111", title: "Synthetic cover", subtitle: "",
                kind: .album, duration: nil, primaryImageTag: "first")
            let albums = (0..<24).map { index in
                FoundationItem(
                    id: String(format: "%032x", index + 1), title: "Synthetic cover", subtitle: "",
                    kind: .album, duration: nil, primaryImageTag: "first")
            }
            for entry in albums {
                _ = try await cache.result(
                    for: entry, pixels: 640, allowsNetwork: true, load: { _, _ in data })
                let usage = await cache.usage()
                XCTAssertLessThanOrEqual(usage.memory, 16 * 1_024 * 1_024)
            }
            let expected = albums.map { entry in
                cache.immediateResult(for: entry, pixels: 640).map {
                    Image(decorative: $0.image, scale: 1)
                }
            }
            XCTAssertEqual(cache.immediateResult(for: albums[0], pixels: 640)?.image.width, 160)
            let manager = FoundationDownloads(
                scope: "recreated-view", library: library, root: directory,
                monitorConnectivity: false)
            defer { manager.invalidate() }
            let connectivity = FoundationConnectivity(monitorConnectivity: false, retry: {})
            let state = RecreatedArtworkState()
            state.select(albums[0])
            let content = RecreatedArtworkHost(
                state: state, item: album, library: library, gate: gate
            )
            .environmentObject(manager).environmentObject(connectivity)
            .environment(\.displayScale, 3)
            #if os(macOS)
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                    styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: content)
                window.orderFront(nil)
                defer { window.close() }
            #else
                let scene = try XCTUnwrap(
                    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let window = UIWindow(windowScene: scene)
                window.rootViewController = UIHostingController(rootView: content)
                window.makeKeyAndVisible()
                defer { window.isHidden = true }
            #endif
            for index in albums.indices {
                if index > 0 {
                    state.select(albums[index])
                }
                let identity = state.incarnation
                try await waitUntil { state.firstFrames[identity] != nil }
                try await waitUntilAsync { await gate.begun >= index + 1 }
                let first = try XCTUnwrap(state.firstFrames[identity])
                XCTAssertNotNil(
                    first.image, "A recreated loaded cover must never start as a placeholder")
                XCTAssertEqual(
                    first.image, expected[index],
                    "Every cover must draw its retained preview or full image before async load")
                XCTAssertNil(state.completed[identity], "The asynchronous disk path is still held")
            }
            await gate.release()
            try await waitUntil { state.completed[state.incarnation] == true }
            let requests = await gate.requests
            XCTAssertEqual(requests, 0)
            let pending = await gate.pending
            XCTAssertEqual(pending, 0)
        }
        func testRecreatedArtworkFirstDrawUsesWarmDecodedCoverWhileAsyncReadIsHeld() async throws {
            let directory = try root()
            let data = try artworkData()
            let cache = FoundationArtworkCache(scope: "recreated-view", root: directory)
            addTeardownBlock { _ = await cache.invalidate(removeDisk: true) }
            let gate = RecreatedArtworkReadGate()
            addTeardownBlock { await gate.release() }
            let library = FoundationJellyfinLibrary(
                session: .init(
                    serverURL: URL(string: "https://example.invalid")!, accessToken: "synthetic",
                    userID: "user", deviceID: "device"),
                load: { _ in
                    await gate.recordGET()
                    XCTFail("Recreated warm covers must not need another artwork GET")
                    throw FoundationLibraryError.unavailable
                }, artworkCache: cache)
            let album = FoundationItem(
                id: "11111111111111111111111111111111", title: "Synthetic cover", subtitle: "",
                kind: .album, duration: nil, primaryImageTag: "first")
            let cached = try await cache.result(
                for: album, pixels: 160, allowsNetwork: true, load: { _, _ in data })
            let expected = Image(decorative: try XCTUnwrap(cached).image, scale: 1)
            let manager = FoundationDownloads(
                scope: "recreated-view", library: library, root: directory,
                monitorConnectivity: false)
            defer { manager.invalidate() }
            let connectivity = FoundationConnectivity(monitorConnectivity: false, retry: {})
            let state = RecreatedArtworkState()
            let content = RecreatedArtworkHost(
                state: state, item: album, library: library, gate: gate
            )
            .environmentObject(manager).environmentObject(connectivity)
            .environment(\.displayScale, 1)
            #if os(macOS)
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                    styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: content)
                window.orderFront(nil)
                defer { window.close() }
            #else
                let scene = try XCTUnwrap(
                    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let window = UIWindow(windowScene: scene)
                window.rootViewController = UIHostingController(rootView: content)
                window.makeKeyAndVisible()
                defer { window.isHidden = true }
            #endif
            for incarnation in 1...3 {
                if incarnation > 1 { state.incarnation = UUID() }
                let identity = state.incarnation
                try await waitUntil { state.firstFrames[identity] != nil }
                try await waitUntilAsync { await gate.begun >= incarnation }
                let first = try XCTUnwrap(state.firstFrames[identity])
                XCTAssertEqual(
                    first.image, expected,
                    "Recreated view \(incarnation) must draw its warm cover before any asynchronous read"
                )
                XCTAssertNil(state.completed[identity], "The asynchronous read is still held")
            }
            await gate.release()
            try await waitUntil { state.completed[state.incarnation] == true }
            let requests = await gate.requests
            XCTAssertEqual(requests, 0)
            let pending = await gate.pending
            XCTAssertEqual(pending, 0)
        }
        func testRemovedAndRecreatedPlaylistRejectsOldReconciliationSnapshot() async throws {
            let oldTrack = item("old-owner-track")
            let newTrack = item("new-owner-track")
            let playlist = item("recreated-playlist", kind: .playlist)
            let library = DownloadsLibrary(tracks: [oldTrack])
            let manager = FoundationDownloads(
                scope: "recreated-owner", library: library, root: try root(), transfer: transfer,
                monitorConnectivity: false)
            manager.updateConnectivity(isAllowed: true)
            manager.download(playlist)
            try await waitUntil { manager.owners.first?.state == .ready }
            let canonical = manager.collectionModel(for: playlist)
            XCTAssertEqual(canonical.items.map(\.id), [oldTrack.id])

            // Snapshot A has completed before the real manager awaits permissions.
            let gate = DownloadGate()
            await library.setPermissionGate(gate)
            manager.reconcilePlaylists()
            guard await gate.waitForStart() else {
                do { try await drainDownloadFixture(manager, gate: gate) } catch {
                    XCTFail("Download fixture cleanup did not drain: \(error)")
                }
                XCTFail("Download fixture gate did not enter within 3 seconds")
                return
            }
            addTeardownBlock { @MainActor in
                try await self.drainDownloadFixture(manager, gate: gate)
            }
            manager.remove(ownerID: "playlist:" + playlist.id)
            await library.setTracks([newTrack])
            manager.download(playlist)
            try await waitUntil {
                manager.owners.first?.state == .ready && manager.isReady(newTrack)
            }
            let resource = try await manager.playbackResource(
                for: newTrack, allowsRemoteFallback: false)
            let newFile = resource.url
            await resource.release()
            XCTAssertTrue(FileManager.default.fileExists(atPath: newFile.path))
            XCTAssertEqual(canonical.items.map(\.id), [newTrack.id])

            // Join actual reconciliation, without a sleep or synthetic publication callback.
            await gate.resume()
            try await waitForFixtureWork("held reconciliation", manager: manager) {
                await manager.waitForCurrentReconciliationForTesting()
            }
            XCTAssertEqual(manager.owners.first?.tracks.map(\.id), [newTrack.id])
            XCTAssertEqual(canonical.items.map(\.id), [newTrack.id])
            XCTAssertEqual(manager.knownCollectionTracks(for: playlist).map(\.id), [newTrack.id])
            XCTAssertTrue(manager.isReady(newTrack))
            XCTAssertTrue(FileManager.default.fileExists(atPath: newFile.path))
            let requestedTracks = await library.downloadSourceIDs
            XCTAssertEqual(requestedTracks, [oldTrack.id, newTrack.id])
            _ = await clearFixtureOwner(manager)
        }
        func testExplicitPlaylistReacquisitionRejectsOlderReconciliationSnapshot() async throws {
            let oldTrack = item("old-owner-track")
            let newTrack = item("new-owner-track")
            let playlist = item("reacquired-playlist", kind: .playlist)
            let library = DownloadsLibrary(tracks: [oldTrack])
            let manager = FoundationDownloads(
                scope: "reacquired-owner", library: library, root: try root(), transfer: transfer,
                monitorConnectivity: false)
            manager.updateConnectivity(isAllowed: true)
            manager.download(playlist)
            try await waitUntil { manager.owners.first?.state == .ready }
            let canonical = manager.collectionModel(for: playlist)
            XCTAssertEqual(canonical.items.map(\.id), [oldTrack.id])

            // Snapshot A has completed before the real manager awaits permissions.
            let gate = DownloadGate()
            await library.setPermissionGate(gate)
            manager.reconcilePlaylists()
            guard await gate.waitForStart() else {
                do { try await drainDownloadFixture(manager, gate: gate) } catch {
                    XCTFail("Download fixture cleanup did not drain: \(error)")
                }
                XCTFail("Download fixture gate did not enter within 3 seconds")
                return
            }
            addTeardownBlock { @MainActor in
                try await self.drainDownloadFixture(manager, gate: gate)
            }
            await library.setTracks([newTrack])
            // The same retained owner receives a newer explicit Download Again intent.
            manager.downloadAgain(playlist)
            try await waitUntil {
                manager.owners.first?.state == .ready && manager.isReady(newTrack)
            }
            let resource = try await manager.playbackResource(
                for: newTrack, allowsRemoteFallback: false)
            let newFile = resource.url
            await resource.release()
            XCTAssertTrue(FileManager.default.fileExists(atPath: newFile.path))
            XCTAssertEqual(canonical.items.map(\.id), [newTrack.id])

            // Join actual reconciliation, without a sleep or synthetic publication callback.
            await gate.resume()
            try await waitForFixtureWork("held reconciliation", manager: manager) {
                await manager.waitForCurrentReconciliationForTesting()
            }
            XCTAssertEqual(manager.owners.first?.tracks.map(\.id), [newTrack.id])
            XCTAssertEqual(canonical.items.map(\.id), [newTrack.id])
            XCTAssertEqual(manager.knownCollectionTracks(for: playlist).map(\.id), [newTrack.id])
            XCTAssertTrue(manager.isReady(newTrack))
            XCTAssertTrue(FileManager.default.fileExists(atPath: newFile.path))
            let requestedTracks = await library.downloadSourceIDs
            XCTAssertEqual(requestedTracks, [oldTrack.id, newTrack.id])
            _ = await clearFixtureOwner(manager)
        }
        func testFailedExplicitPlaylistReacquisitionPreservesCurrentReconciliation() async throws {
            let directory = try root()
            let first = item("original-track")
            let refreshed = item("valid-refresh-track")
            let rejected = item("failed-intent-track")
            let playlist = item("failed-reacquisition", kind: .playlist)
            let library = DownloadsLibrary(tracks: [first])
            let manager = FoundationDownloads(
                scope: "failed-reacquisition", library: library, root: directory,
                transfer: transfer,
                monitorConnectivity: false)
            manager.updateConnectivity(isAllowed: true)
            manager.download(playlist)
            try await waitUntil { manager.owners.first?.state == .ready }
            let canonical = manager.collectionModel(for: playlist)

            // B is a valid in-flight refresh of the retained owner A.
            await library.setTracks([refreshed])
            let gate = DownloadGate()
            await library.setPermissionGate(gate)
            manager.reconcilePlaylists()
            guard await gate.waitForStart() else {
                do { try await drainDownloadFixture(manager, gate: gate) } catch {
                    XCTFail("Download fixture cleanup did not drain: \(error)")
                }
                XCTFail("Download fixture gate did not enter within 3 seconds")
                return
            }
            addTeardownBlock { @MainActor in
                try await self.drainDownloadFixture(manager, gate: gate)
            }

            // C's newer explicit intent cannot commit because its real manifest save fails.
            await library.setTracks([rejected])
            let target = FoundationDownloadStorage.directory(
                scope: "failed-reacquisition", root: directory
            ).appendingPathComponent("manifest.json")
            let saved = try Data(contentsOf: target)
            try FileManager.default.removeItem(at: target)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            manager.downloadAgain(playlist)
            XCTAssertNotNil(manager.errorMessage)
            XCTAssertEqual(manager.owners.first?.tracks.map(\.id), [first.id])
            XCTAssertEqual(canonical.items.map(\.id), [first.id])
            XCTAssertTrue(manager.isReady(first))
            try FileManager.default.removeItem(at: target)
            try saved.write(to: target)

            await gate.resume()
            try await waitForFixtureWork("held reconciliation", manager: manager) {
                await manager.waitForCurrentReconciliationForTesting()
            }
            try await waitUntil { manager.isReady(refreshed) }
            XCTAssertEqual(manager.owners.first?.tracks.map(\.id), [refreshed.id])
            XCTAssertEqual(canonical.items.map(\.id), [refreshed.id])
            XCTAssertEqual(manager.knownCollectionTracks(for: playlist).map(\.id), [refreshed.id])
            let resource = try await manager.playbackResource(
                for: refreshed, allowsRemoteFallback: false)
            XCTAssertTrue(FileManager.default.fileExists(atPath: resource.url.path))
            await resource.release()
            XCTAssertFalse(manager.isReady(rejected))
            let requestedTracks = await library.downloadSourceIDs
            XCTAssertEqual(requestedTracks, [first.id, refreshed.id])
            _ = await clearFixtureOwner(manager)
        }
    #endif

    func testUnreadableManifestOffersExplicitLiveRecovery() async throws {
        let directory = try root()
        let account = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
        try FoundationDownloadStorage.prepare(account)
        try Data("broken JSON".utf8).write(to: account.appendingPathComponent("manifest.json"))
        let track = item("track")
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track]), root: directory,
            transfer: transfer, monitorConnectivity: false)
        XCTAssertNotNil(manager.errorMessage)
        let removed = await manager.removeAll()
        XCTAssertTrue(removed)
        XCTAssertNil(manager.errorMessage)
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        try await waitUntil { manager.owners.first?.state == .ready }
        _ = await manager.clearAccount()
    }

    func testRemoveAllPreservesInstalledFileUntilLeaseRelease() async throws {
        let track = item("track")
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track]), root: try root(),
            transfer: transfer, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        try await waitUntil { manager.owners.first?.state == .ready }
        let resource = try await manager.playbackResource(for: track)
        let removed = await manager.removeAll()
        XCTAssertTrue(removed)
        XCTAssertTrue(manager.owners.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: resource.url.path))
        await resource.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: resource.url.path))
        _ = await manager.clearAccount()
    }

    func testProjectionsAndFootprintsDeduplicateSharedOccurrences() async throws {
        var first = item("first")
        first.album = FoundationItemReference(
            id: "album", title: "Synthetic album", primaryImageTag: nil)
        let second = item("second")
        let playlist = item("playlist", kind: .playlist)
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [first, first, second]),
            root: try root(), transfer: transfer, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        manager.download(first)
        try await waitUntil {
            manager.owners.count == 2 && manager.owners.allSatisfy { $0.state == .ready }
        }
        XCTAssertEqual(manager.downloadedSongs.map(\.id), ["first", "second"])
        XCTAssertEqual(manager.browseTracks(for: playlist).map(\.id), ["first", "first", "second"])
        XCTAssertEqual(manager.downloadedPlaylists.map(\.id), ["playlist"])
        XCTAssertEqual(manager.downloadedAlbums.map(\.id), ["album"])
        XCTAssertEqual(manager.availability(for: playlist), .ready)
        XCTAssertEqual(
            manager.availability(for: item("album", kind: .album)), .partial(ready: 1, total: 1))
        let bytes = Int64(Data("synthetic audio".utf8).count)
        XCTAssertEqual(manager.itemBytes(playlist), 2 * bytes)
        XCTAssertEqual(manager.itemBytes(first), bytes)
        XCTAssertEqual(
            manager.reclaimableBytes(ownerIDs: ["playlist:playlist"], trackIDs: []), bytes)
        XCTAssertEqual(
            manager.reclaimableBytes(ownerIDs: ["playlist:playlist", "track:first"], trackIDs: []),
            2 * bytes)
        let lease = try await manager.playbackResource(for: first)
        XCTAssertEqual(manager.reclaimableBytes(ownerIDs: [], trackIDs: ["first"]), 0)
        await lease.release()
        XCTAssertEqual(manager.reclaimableBytes(ownerIDs: [], trackIDs: ["first"]), bytes)
        _ = await manager.clearAccount()
    }

    func testTrackExclusionPreservesSnapshotsAcrossRefreshAndRelaunchUntilDownloadAgain()
        async throws
    {
        let first = item("first")
        let second = item("second")
        let playlist = item("playlist", kind: .playlist)
        let library = DownloadsLibrary(tracks: [first, first, second])
        let directory = try root()
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        manager.download(first)
        try await waitUntil {
            manager.owners.count == 2 && manager.owners.allSatisfy { $0.state == .ready }
        }
        let lease = try await manager.playbackResource(for: first)
        manager.removeTrack(first)
        XCTAssertEqual(manager.owners.count, 1)
        XCTAssertEqual(manager.owners.first?.tracks.map(\.id), ["first", "first", "second"])
        XCTAssertFalse(manager.isReady(first))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lease.url.path))
        let fallback = try await manager.playbackResource(for: first)
        XCTAssertFalse(fallback.url.isFileURL)
        await fallback.release()
        XCTAssertEqual(manager.availability(for: playlist), .partial(ready: 1, total: 3))
        XCTAssertEqual(manager.owners.first?.status, "Partially On Device")
        await library.setTracks([second, first, first])
        manager.reconcilePlaylists()
        try await waitUntil {
            manager.owners.first?.tracks.map(\.id) == ["second", "first", "first"]
        }
        XCTAssertFalse(manager.isReady(first))
        await lease.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: lease.url.path))
        manager.invalidate()
        let restored = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        try await waitUntil { !restored.isLoading }
        restored.updateConnectivity(isAllowed: true)
        restored.reconcilePlaylists()
        try await waitForFixtureWork("restored playlist reconciliation", manager: restored) {
            await restored.waitForCurrentReconciliationForTesting()
        }
        XCTAssertFalse(restored.isReady(first))
        XCTAssertEqual(restored.browseTracks(for: playlist).map(\.id), ["second"])
        restored.downloadAgain(first)
        try await waitUntil { restored.isReady(first) }
        XCTAssertEqual(restored.availability(for: playlist), .ready)
        XCTAssertEqual(
            restored.browseTracks(for: playlist).map(\.id), ["second", "first", "first"])
        _ = await restored.clearAccount()
    }

    func testAllExcludedSavedCollectionsRemainReachableAfterRelaunchAndRedownload() async throws {
        let directory = try root()
        let track = item("track")
        let playlist = item("playlist", kind: .playlist)
        let album = item("album", kind: .album)
        let library = DownloadsLibrary(tracks: [track, track])
        let original = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        original.updateConnectivity(isAllowed: true)
        original.download(playlist)
        original.download(album)
        try await waitUntil {
            original.owners.count == 2 && original.owners.allSatisfy { $0.state == .ready }
        }
        original.removeTrack(track)
        XCTAssertTrue(original.downloadedSongs.isEmpty)
        XCTAssertEqual(original.downloadedPlaylists.map(\.id), ["playlist"])
        XCTAssertEqual(original.downloadedAlbums.map(\.id), ["album"])
        XCTAssertEqual(original.availability(for: playlist), .unavailable)
        XCTAssertEqual(original.availability(for: album), .unavailable)
        original.invalidate()
        let restored = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        try await waitUntil { !restored.isLoading }
        XCTAssertTrue(restored.downloadedSongs.isEmpty)
        XCTAssertEqual(restored.downloadedPlaylists.map(\.id), ["playlist"])
        XCTAssertEqual(restored.downloadedAlbums.map(\.id), ["album"])
        XCTAssertEqual(restored.owners.first?.tracks.map(\.id), ["track", "track"])
        XCTAssertTrue(restored.browseTracks(for: playlist).isEmpty)
        XCTAssertEqual(restored.availability(for: playlist), .unavailable)
        restored.updateConnectivity(isAllowed: true)
        restored.downloadAgain(playlist)
        try await waitUntil { restored.isReady(track) }
        XCTAssertEqual(restored.browseTracks(for: playlist).map(\.id), ["track", "track"])
        XCTAssertEqual(restored.availability(for: playlist), .ready)
        XCTAssertEqual(restored.availability(for: album), .ready)
        XCTAssertEqual(restored.downloadedSongs.map(\.id), ["track"])
        _ = await restored.clearAccount()
    }

    func testVersionOneManifestMigratesWithoutChangingRetainedMediaOrOccurrences() async throws {
        let directory = try root()
        let account = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
        try FoundationDownloadStorage.prepare(account)
        let track = item("track")
        let fileURL = account.appendingPathComponent("fixture.mp3")
        let data = Data("synthetic audio".utf8)
        try data.write(to: fileURL)
        var manifest = FoundationDownloadManifest()
        manifest.version = 1
        manifest.owners = [
            .init(
                id: "playlist:playlist",
                item: FoundationStoredDownloadItem(item("playlist", kind: .playlist)),
                tracks: [FoundationStoredDownloadItem(track), FoundationStoredDownloadItem(track)],
                paused: false, expanded: true)
        ]
        manifest.files = [
            track.id: .init(
                name: "fixture.mp3", bytes: Int64(data.count),
                digest: try FoundationDownloadStorage.digest(fileURL))
        ]
        try FoundationDownloadStorage.save(manifest, directory: account)
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: []), root: directory,
            transfer: transfer, monitorConnectivity: false)
        try await waitUntil { !manager.isLoading }
        XCTAssertTrue(manager.isReady(track))
        XCTAssertEqual(manager.readyTracks(ownerID: "playlist:playlist").count, 2)
        XCTAssertEqual(try Data(contentsOf: fileURL), data)
        let migrated = try FoundationDownloadStorage.load(directory: account)
        XCTAssertEqual(migrated.version, 2)
        XCTAssertNotEqual(migrated.owners.first?.reacquiresExcludedTracks, true)
        XCTAssertTrue(migrated.excludedTrackIDs?.isEmpty ?? true)
        _ = await manager.clearAccount()
    }

    func testFailedRemovalAndRedownloadManifestWritesRollBackIntentAndReadiness() async throws {
        let directory = try root()
        let track = item("track")
        let playlist = item("playlist", kind: .playlist)
        let transferWitness = DownloadTransferWitness()
        let fixtureTransfer = transfer
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track, track]), root: directory,
            transfer: { source, destination, cellular, progress in
                await transferWitness.record()
                try await fixtureTransfer(source, destination, cellular, progress)
            }, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        try await waitUntil { manager.owners.first?.state == .ready }
        let initialTransferCount = await transferWitness.count
        XCTAssertEqual(initialTransferCount, 1)
        manager.updateConnectivity(isAllowed: false)
        let target = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
            .appendingPathComponent("manifest.json")
        let saved = try Data(contentsOf: target)
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        manager.removeSelected(ownerIDs: ["playlist:playlist"], trackIDs: ["track"])
        XCTAssertTrue(manager.isReady(track))
        XCTAssertEqual(manager.owners.first?.tracks.count, 2)
        XCTAssertNotNil(manager.errorMessage)
        try FileManager.default.removeItem(at: target)
        try saved.write(to: target)
        manager.removeTrack(track)
        XCTAssertFalse(manager.isReady(track))
        let excluded = try Data(contentsOf: target)
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        manager.downloadAgain(track)
        XCTAssertFalse(manager.isReady(track))
        XCTAssertEqual(manager.owners.count, 1)
        try FileManager.default.removeItem(at: target)
        try excluded.write(to: target)
        manager.updateConnectivity(isAllowed: true)
        #if DEBUG
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !manager.downloadWorkSettledForTesting, !Task.isCancelled,
                ContinuousClock.now < deadline
            {
                try? await Task.sleep(for: .milliseconds(5))
            }
            guard !Task.isCancelled, manager.downloadWorkSettledForTesting else {
                manager.invalidate()
                XCTFail("Redownload reconciliation did not settle within 3 seconds")
                return
            }
        #else
            for _ in 0..<30 { await Task.yield() }
        #endif
        let finalTransferCount = await transferWitness.count
        XCTAssertEqual(finalTransferCount, initialTransferCount)
        XCTAssertFalse(manager.isReady(track))
        _ = await manager.clearAccount()
    }

    func testTrackRemovalRejectsLateTransferDespitePreservedSnapshot() async throws {
        let gate = DownloadGate()
        let track = item("track")
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track, track]), root: try root(),
            transfer: { _, destination, _, _ in
                await gate.wait()
                try Data("late result".utf8).write(to: destination)
            }, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(item("playlist", kind: .playlist))
        guard await gate.waitForStart() else {
            do { try await drainDownloadFixture(manager, gate: gate) } catch {
                XCTFail("Download fixture cleanup did not drain: \(error)")
            }
            XCTFail("Download fixture gate did not enter within 3 seconds")
            return
        }
        addTeardownBlock { @MainActor in
            try await self.drainDownloadFixture(manager, gate: gate)
        }
        manager.removeTrack(track)
        await gate.resume()
        try await waitUntil { manager.owners.first?.state == .ready }
        XCTAssertFalse(manager.isReady(track))
        XCTAssertEqual(manager.owners.first?.tracks.count, 2)
        XCTAssertTrue(manager.downloadedSongs.isEmpty)
        _ = await clearFixtureOwner(manager)
    }

    #if DEBUG
        func
            testArtworkVisibilityReentryKeepsEquivalentRetainedCoverWithoutAnotherDecodePublication()
            async throws
        {
            var track = artworkTrack("track")
            track.album = .init(
                id: "11111111111111111111111111111111", title: "Synthetic album",
                primaryImageTag: "first")
            let data = try artworkData()
            let downloadLibrary = DownloadsLibrary(tracks: [track])
            await downloadLibrary.setArtwork(data)
            let directory = try root()
            let manager = FoundationDownloads(
                scope: "fixture", library: downloadLibrary, root: directory, transfer: transfer,
                monitorConnectivity: false)
            defer { manager.invalidate() }
            manager.updateConnectivity(isAllowed: true)
            manager.download(track)
            try await waitUntil(timeout: .seconds(15)) {
                manager.artworkBytes > 0 && manager.owners.allSatisfy { $0.state == .ready }
            }
            XCTAssertNotNil(manager.retainedArtworkIdentity(for: track))
            let cache = FoundationArtworkCache(scope: "hosted", root: directory)
            addTeardownBlock { _ = await cache.invalidate(removeDisk: true) }
            let cached = try await cache.result(
                for: track, pixels: 160, allowsNetwork: true, load: { _, _ in data })
            let expected = Image(decorative: try XCTUnwrap(cached).image, scale: 1)
            let library = FoundationJellyfinLibrary(
                session: .init(
                    serverURL: URL(string: "https://example.invalid")!, accessToken: "synthetic",
                    userID: "user", deviceID: "device"),
                load: { _ in
                    XCTFail("Visibility reentry must reuse the warm cache, never issue another GET")
                    throw FoundationLibraryError.unavailable
                }, artworkCache: cache)
            let connectivity = FoundationConnectivity(monitorConnectivity: false, retry: {})
            let state = HostedArtworkVisibilityState()
            let content = HostedArtworkVisibilityView(state: state, item: track, library: library)
                .environmentObject(manager).environmentObject(connectivity)
                .environment(\.displayScale, 1)
            #if os(macOS)
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                    styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: content)
                window.orderFront(nil)
                defer { window.close() }
            #else
                let scene = try XCTUnwrap(
                    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let window = UIWindow(windowScene: scene)
                window.rootViewController = UIHostingController(rootView: content)
                window.makeKeyAndVisible()
                defer { window.isHidden = true }
            #endif
            try await waitUntil { state.image == expected && state.completed[state.phase] == true }
            XCTAssertEqual(
                state.completed[state.phase], true,
                "Initial artwork phase \(state.phase) not completed; observed \(state.completed)")
            let frameBoundary = HostedArtworkFrameBoundary()
            defer { frameBoundary.invalidate() }
            func awaitAppliedFrame(_ phase: UUID) async throws {
                // The task's synchronous defer acknowledges application, not presentation.
                // Do not feed another task identity into the same SwiftUI render frame.
                #if os(macOS)
                    frameBoundary.arm(phase, view: try XCTUnwrap(window.contentView))
                #else
                    frameBoundary.arm(phase)
                #endif
                try await waitUntil { frameBoundary.completed == phase }
                XCTAssertEqual(
                    frameBoundary.completed, phase, "Artwork phase must cross a display frame")
            }
            try await awaitAppliedFrame(state.phase)
            let initial = state.images.count
            for (index, active) in [false, true, false, true].enumerated() {
                // Observe the actual artwork task epoch, not a SwiftUI body callback or image count.
                // A late canceled task carries its old phase and cannot acknowledge this boundary.
                let phase = UUID()
                state.selection = .init(phase: phase, active: active)
                try await waitUntil { state.completed[phase] == active }
                XCTAssertEqual(
                    state.completed[phase], active,
                    "Artwork boundary \(index) expected \(active) for phase \(phase); observed \(state.completed)"
                )
                XCTAssertEqual(
                    state.image, expected, "A visibility change keeps the installed cover")
                XCTAssertTrue(
                    state.images.dropFirst(initial).allSatisfy { $0 == expected },
                    "No nil or newly decoded retained cover may replace the equivalent cached image"
                )
                try await awaitAppliedFrame(phase)
                XCTAssertEqual(state.image, expected, "The applied frame keeps the installed cover")
                XCTAssertTrue(
                    state.images.dropFirst(initial).allSatisfy { $0 == expected },
                    "The display boundary must not publish a nil or newly decoded retained cover")
            }
        }

    #endif

    func testOriginalStorageRequestUsesCoverFinishingDuringPreparation() async throws {
        let track = artworkTrack("track")
        let library = DownloadsLibrary(tracks: [track])
        let gate = DownloadGate()
        await library.setArtwork(try artworkData())
        await library.setArtworkGate(gate)
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        addTeardownBlock { @MainActor in
            try await self.drainDownloadFixture(manager, gate: gate)
        }
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        let entered = await gate.waitForStart()
        XCTAssertTrue(entered)
        let early = await manager.retainedArtwork(for: track)
        XCTAssertNil(early)
        let release = Task { await gate.resume() }
        let request = try await manager.originalStorageRequest(for: track, admit: { true })
        await release.value
        let actual = try XCTUnwrap(request.artwork)
        let retained = await manager.retainedArtwork(for: track)
        XCTAssertEqual(actual, retained)
        XCTAssertNotNil(FoundationCurrentArtwork.decode(actual))
        XCTAssertEqual(request.trackID, track.id)
        XCTAssertEqual(request.title, track.title)
        let cached = try await manager.originalStorageRequest(for: track, admit: { true })
        XCTAssertEqual(cached.artwork, actual)
        let policies = await library.artworkPolicies
        XCTAssertEqual(policies, [false])
    }

    func testOriginalStorageRequestDoesNotJoinSlowArtworkOrIgnoreRevocation() async throws {
        let track = artworkTrack("track")
        let library = DownloadsLibrary(tracks: [track])
        let gate = DownloadGate()
        await library.setArtworkGate(gate)
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        addTeardownBlock { @MainActor in
            try await self.drainDownloadFixture(manager, gate: gate)
        }
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        let entered = await gate.waitForStart()
        XCTAssertTrue(entered)
        @MainActor final class Admission {
            var available = true
        }
        let admission = Admission()
        let revoked = Task { @MainActor in
            manager.setPlaybackProtected(true)
            admission.available = false
        }
        do {
            _ = try await manager.originalStorageRequest(
                for: track, admit: { admission.available })
            XCTFail("A revoked transfer cannot start a native session")
        } catch {
            XCTAssertEqual(error as? FoundationDownloadError, .cancelled)
        }
        await revoked.value
        manager.setPlaybackProtected(false)
        let release = Task {
            try? await Task.sleep(for: .seconds(3))
            await gate.resume()
        }
        defer { release.cancel() }
        let fallback = try await manager.originalStorageRequest(for: track, admit: { true })
        XCTAssertNil(fallback.artwork)
        XCTAssertNotNil(manager.artworkTask)
        let policies = await library.artworkPolicies
        XCTAssertEqual(policies, [false])
        await gate.resume()
    }

    func testArtworkSharesBoundedRenditionPersistsOfflineAndDeletesAfterFinalReference()
        async throws
    {
        let first = artworkTrack("first")
        let second = artworkTrack("second")
        let playlist = item("playlist", kind: .playlist)
        let library = DownloadsLibrary(tracks: [first, first, second])
        await library.setArtwork(try artworkData())
        let directory = try root()
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        manager.download(first)
        try await waitUntil(timeout: .seconds(15)) {
            manager.artworkBytes > 0 && manager.owners.allSatisfy { $0.state == .ready }
        }
        let identity = try XCTUnwrap(manager.retainedArtworkIdentity(for: first))
        XCTAssertEqual(manager.retainedArtworkIdentity(for: second), identity)
        XCTAssertEqual(manager.retainedArtworkIdentity(for: first.catalogArtworkItem), identity)
        XCTAssertNil(manager.retainedArtworkIdentity(for: item("album", kind: .artist)))
        let missing = item("unknown-cover", kind: .album)
        XCTAssertNil(manager.retainedArtworkIdentity(for: missing))
        let absent = await manager.retainedArtwork(for: missing)
        XCTAssertNil(absent)
        let retained = await manager.retainedArtwork(for: first)
        let data = try XCTUnwrap(retained)
        let decoded = try XCTUnwrap(FoundationCurrentArtwork.decode(data))
        XCTAssertEqual(decoded.image.width, 640)
        XCTAssertEqual(decoded.image.height, 320)
        XCTAssertLessThanOrEqual(data.count, FoundationCurrentArtwork.maximumBytes)
        let secondArtwork = await manager.retainedArtwork(for: second)
        XCTAssertEqual(secondArtwork, data)
        let policies = await library.artworkPolicies
        XCTAssertEqual(policies, [false])
        let account = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
        let manifest = try FoundationDownloadStorage.load(directory: account)
        XCTAssertEqual(manifest.artwork?.count, 1)
        let record = try XCTUnwrap(manifest.artwork?.values.first)
        let artURL = try XCTUnwrap(
            FoundationDownloadStorage.fileURL(record.file, directory: account))
        XCTAssertTrue(
            try artURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
                == true)
        XCTAssertEqual(
            manager.itemBytes(first), Int64(Data("synthetic audio".utf8).count + data.count))
        manager.invalidate()
        let restored = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        try await waitUntil { !restored.isLoading }
        let restoredData = await restored.retainedArtwork(for: first)
        XCTAssertEqual(restoredData, data)
        let policiesAfterRelaunch = await library.artworkPolicies
        XCTAssertEqual(policiesAfterRelaunch, [false])
        restored.removeTrack(first)
        XCTAssertEqual(restored.artworkBytes, Int64(data.count))
        XCTAssertEqual(restored.retainedArtworkIdentity(for: second), identity)
        restored.removeTrack(second)
        XCTAssertNil(restored.retainedArtworkIdentity(for: second))
        XCTAssertEqual(restored.artworkBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: artURL.path))
        let removedData = await restored.retainedArtwork(for: first)
        XCTAssertNil(removedData)
        _ = await restored.clearAccount()
    }

    func testRestoredReadyAudioSchedulesMissingArtworkAfterInitialInventoryCompletes() async throws
    {
        let directory = try root()
        let track = artworkTrack("track")
        let library = DownloadsLibrary(tracks: [track])
        let original = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        original.updateConnectivity(isAllowed: true)
        original.download(track)
        try await waitUntil { original.isReady(track) }
        await original.artworkTask?.value
        XCTAssertEqual(original.artworkBytes, 0)
        let originalPolicies = await library.artworkPolicies
        XCTAssertEqual(originalPolicies, [false])
        original.invalidate()
        await library.setArtwork(try artworkData())
        let restored = FoundationDownloads(
            scope: "fixture", library: library, root: directory,
            transfer: { _, _, _, _ in
                XCTFail("Restored complete audio must not be downloaded again")
                throw FoundationLibraryError.unavailable
            }, monitorConnectivity: false)
        XCTAssertTrue(restored.isLoading)
        restored.updateConnectivity(isAllowed: true)
        try await waitUntil { !restored.isLoading && restored.artworkBytes > 0 }
        await restored.artworkTask?.value
        XCTAssertTrue(restored.isReady(track))
        let policies = await library.artworkPolicies
        XCTAssertEqual(policies, [false, false])
        let retained = await restored.retainedArtwork(for: track)
        XCTAssertNotNil(retained)
        _ = await restored.clearAccount()
    }

    func testManifestPublicationRejectsInvalidTargetAndLeavesNoStagingFiles() throws {
        let directory = try root()
        let account = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
        try FoundationDownloadStorage.prepare(account)
        var initial = FoundationDownloadManifest()
        try FoundationDownloadStorage.save(initial, directory: account)
        let target = account.appendingPathComponent("manifest.json")
        let original = try Data(contentsOf: target)
        initial.allowsCellular = true
        try FoundationDownloadStorage.save(initial, directory: account)
        XCTAssertTrue(try FoundationDownloadStorage.load(directory: account).allowsCellular)
        XCTAssertTrue(
            try target.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
                == true)
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let sentinel = target.appendingPathComponent("sentinel")
        try original.write(to: sentinel)
        XCTAssertThrowsError(try FoundationDownloadStorage.save(initial, directory: account))
        XCTAssertEqual(try Data(contentsOf: sentinel), original)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: account.path), ["manifest.json"])
    }

    func testFailedArtworkTagRefreshRetainsPreviousImageWithoutBlockingAudio() async throws {
        let first = artworkTrack("track")
        let library = DownloadsLibrary(tracks: [first])
        await library.setArtwork(try artworkData())
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(item("playlist", kind: .playlist))
        try await waitUntil { manager.artworkBytes > 0 }
        let oldImage = await manager.retainedArtwork(for: first)
        let changed = artworkTrack("track", tag: "second")
        await library.setArtworkFailure(true)
        await library.setTracks([changed])
        manager.reconcilePlaylists()
        try await waitUntil {
            manager.owners.first?.tracks.first?.album?.primaryImageTag == "second"
        }
        try await waitUntilAsync { await library.artworkPolicies.count >= 2 }
        try await waitForFixtureWork("changed artwork request", manager: manager) {
            await manager.artworkTask?.value
        }
        XCTAssertTrue(manager.isReady(changed))
        let fallback = await manager.retainedArtwork(for: changed)
        XCTAssertEqual(fallback, oldImage)
        manager.reconcilePlaylists()
        try await waitForFixtureWork("artwork retry reconciliation", manager: manager) {
            await manager.waitForCurrentReconciliationForTesting()
            await manager.artworkTask?.value
        }
        let policies = await library.artworkPolicies
        XCTAssertEqual(policies.count, 2)
        _ = await manager.clearAccount()
    }

    func testFailedArtworkPublicationKeepsPreviousFileAndRemovesStagedReplacement() async throws {
        let directory = try root()
        let track = artworkTrack("track")
        let library = DownloadsLibrary(tracks: [track])
        await library.setArtwork(try artworkData())
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(item("playlist", kind: .playlist))
        // Artwork and audio have independent workers. Finish audio before corrupting
        // the manifest so the injected failure exercises only artwork publication.
        try await waitUntil(timeout: .seconds(15)) {
            manager.artworkBytes > 0 && manager.isReady(track)
                && manager.owners.allSatisfy { $0.state == .ready }
        }
        await manager.artworkTask?.value
        let oldData = await manager.retainedArtwork(for: track)
        let revision = manager.artworkRevision
        let account = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
        let oldManifest = try FoundationDownloadStorage.load(directory: account)
        let originalFiles = Set(try FileManager.default.contentsOfDirectory(atPath: account.path))
        let gate = DownloadGate()
        await library.setArtworkGate(gate)
        let changed = artworkTrack("track", tag: "second")
        await library.setTracks([changed])
        manager.reconcilePlaylists()
        guard await gate.waitForStart() else {
            do { try await drainDownloadFixture(manager, gate: gate) } catch {
                XCTFail("Download fixture cleanup did not drain: \(error)")
            }
            XCTFail("Download fixture gate did not enter within 3 seconds")
            return
        }
        addTeardownBlock { @MainActor in
            try await self.drainDownloadFixture(manager, gate: gate)
        }
        let task = manager.artworkTask
        let target = account.appendingPathComponent("manifest.json")
        let saved = try Data(contentsOf: target)
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        await gate.resume()
        try await waitForFixtureWork(
            "held testFailedArtworkPublicationKeepsPreviousFileAndRemovesStagedReplacement completion",
            manager: manager
        ) {
            _ = await task?.value
        }
        await task?.value
        XCTAssertEqual(manager.artworkRevision, revision)
        let retained = await manager.retainedArtwork(for: changed)
        XCTAssertEqual(retained, oldData)
        XCTAssertTrue(manager.isReady(changed))
        try FileManager.default.removeItem(at: target)
        try saved.write(to: target)
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: account.path)), originalFiles)
        let restored = try FoundationDownloadStorage.load(directory: account)
        XCTAssertEqual(
            restored.artwork?.values.first?.file.name, oldManifest.artwork?.values.first?.file.name)
        _ = await clearFixtureOwner(manager)
    }

    func testHeldArtworkTransferUsesRemainingSharedAlbumUntilFinalExclusion() async throws {
        let gate = DownloadGate()
        let first = artworkTrack("first")
        let second = artworkTrack("second")
        let library = DownloadsLibrary(tracks: [first, second])
        await library.setArtwork(try artworkData(width: 16, height: 16))
        await library.setArtworkGate(gate)
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        addTeardownBlock { @MainActor in
            try await self.drainDownloadFixture(manager, gate: gate)
        }
        manager.updateConnectivity(isAllowed: true)
        manager.download(item("playlist", kind: .playlist))
        guard await gate.waitForStart() else {
            XCTFail("Shared album artwork request did not start")
            return
        }
        try await waitUntil(timeout: .seconds(15)) {
            manager.isReady(first) && manager.isReady(second)
        }
        #if DEBUG
            // Seed the first eligible reference while the provider response is held.
            XCTAssertTrue(manager.retainsArtworkForTesting(first))
        #endif
        let task = try XCTUnwrap(manager.artworkTask)
        manager.removeTrack(first)
        XCTAssertFalse(manager.isReady(first))
        XCTAssertTrue(manager.isReady(second))
        XCTAssertEqual(manager.artworkBytes, 0)
        await gate.resume()
        try await waitForFixtureWork("shared cover commit", manager: manager) {
            await task.value
        }
        let identity = try XCTUnwrap(manager.retainedArtworkIdentity(for: second))
        XCTAssertEqual(manager.retainedArtworkIdentity(for: first.catalogArtworkItem), identity)
        let policies = await library.artworkPolicies
        XCTAssertEqual(policies.count, 1)
        XCTAssertGreaterThan(manager.artworkBytes, 0)
        manager.removeTrack(second)
        XCTAssertEqual(manager.artworkBytes, 0)
        XCTAssertNil(manager.retainedArtworkIdentity(for: first.catalogArtworkItem))
        let removed = await manager.retainedArtwork(for: second)
        XCTAssertNil(removed)
    }

    func testRemovedArtworkReferenceRejectsLateOptionalResponse() async throws {
        let gate = DownloadGate()
        let track = artworkTrack("track")
        let library = DownloadsLibrary(tracks: [track])
        await library.setArtwork(try artworkData())
        await library.setArtworkGate(gate)
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        guard await gate.waitForStart() else {
            do { try await drainDownloadFixture(manager, gate: gate) } catch {
                XCTFail("Download fixture cleanup did not drain: \(error)")
            }
            XCTFail("Download fixture gate did not enter within 3 seconds")
            return
        }
        addTeardownBlock { @MainActor in
            try await self.drainDownloadFixture(manager, gate: gate)
        }
        // A held artwork response does not imply the separate audio transfer committed.
        try await waitUntil(timeout: .seconds(15)) { manager.isReady(track) }
        XCTAssertTrue(manager.isReady(track))
        let task = manager.artworkTask
        manager.removeTrack(track)
        await gate.resume()
        try await waitForFixtureWork(
            "held testRemovedArtworkReferenceRejectsLateOptionalResponse completion",
            manager: manager
        ) {
            _ = await task?.value
        }
        await task?.value
        XCTAssertEqual(manager.artworkBytes, 0)
        let data = await manager.retainedArtwork(for: track)
        XCTAssertNil(data)
        _ = await clearFixtureOwner(manager)
    }

    func testAutoStreamingDoesNotSampleQualityOrNetworkForRetainedLocalPlayback() async throws {
        let track = item("track")
        let directory = try root()
        let original = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track]), root: directory,
            transfer: transfer, monitorConnectivity: false)
        original.updateConnectivity(isAllowed: true)
        original.download(track)
        try await waitUntil { original.isReady(track) }
        original.invalidate()
        let remote = FoundationJellyfinLibrary(
            session: FoundationSession(
                serverURL: URL(string: "https://example.invalid/")!, accessToken: "synthetic-token",
                userID: "00000000000000000000000000000002",
                deviceID: "00000000-0000-0000-0000-000000000003"),
            streamingQuality: {
                XCTFail("Retained local audio must not sample Auto streaming quality")
                return .auto
            },
            load: { _ in
                XCTFail("Retained local audio must not negotiate a remote stream")
                throw FoundationLibraryError.unavailable
            })
        let restored = FoundationDownloads(
            scope: "fixture", library: remote, root: directory,
            transfer: { _, _, _, _ in
                XCTFail("Streaming quality must not replace an existing download")
                throw FoundationLibraryError.unavailable
            }, monitorConnectivity: false)
        try await waitUntil { !restored.isLoading }
        restored.updateConnectivity(isAllowed: false)
        for allowsFallback in [false, true] {
            let resource = try await restored.playbackResource(
                for: track, allowsRemoteFallback: allowsFallback)
            XCTAssertTrue(resource.url.isFileURL)
            XCTAssertEqual(try Data(contentsOf: resource.url), Data("synthetic audio".utf8))
            await resource.release()
        }
        let cleared = await restored.clearAccount()
        XCTAssertTrue(cleared)
    }

    func testLocalOnlyResolverRevalidatesMissingFileWithoutStartingRemoteRequest() async throws {
        let track = item("track")
        let library = DownloadsLibrary(tracks: [track])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        try await waitUntil { manager.isReady(track) }
        let local = try await manager.playbackResource(for: track, allowsRemoteFallback: false)
        XCTAssertTrue(local.url.isFileURL)
        await local.release()
        manager.updateConnectivity(isAllowed: false)
        try FileManager.default.removeItem(at: local.url)
        XCTAssertTrue(
            manager.isReady(track), "The cached projection is revalidated by the resolver")
        do {
            _ = try await manager.playbackResource(for: track, allowsRemoteFallback: false)
            XCTFail("A missing local file must fail in local-only mode")
        } catch {
            XCTAssertTrue(error is FoundationLibraryError)
        }
        XCTAssertFalse(manager.isReady(track))
        let requests = await library.playbackRequests
        XCTAssertEqual(requests, 0)
        _ = await manager.clearAccount()
    }

    func testCanonicalCollectionModelSharesNormalCatalogDataByKindAndAccountIdentity() async throws
    {
        let directory = try root()
        let library = DownloadsLibrary(tracks: [])
        let manager = FoundationDownloads(
            scope: "first-account", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        let album = item("collection", kind: .album)
        var renamedAlbum = album
        renamedAlbum.title = "Changed synthetic title"
        let model = manager.collectionModel(for: album)
        XCTAssertTrue(model === manager.collectionModel(for: renamedAlbum))
        XCTAssertFalse(model === manager.collectionModel(for: item("collection", kind: .playlist)))
        let track = item("track")
        await model.load(.initial) { _ in .init(items: [track, track], nextStartIndex: nil) }
        XCTAssertEqual(
            manager.knownCollectionTracks(for: renamedAlbum).map(\.id), ["track", "track"])
        XCTAssertTrue(manager.hasCompleteCollectionSnapshot(for: album))
        XCTAssertFalse(manager.hasDownloadedData(for: album))
        let secondAccount = FoundationDownloads(
            scope: "second-account", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        XCTAssertFalse(model === secondAccount.collectionModel(for: album))
        manager.invalidate()
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertFalse(model.loaded)
        XCTAssertTrue(manager.knownCollectionTracks(for: album).isEmpty)
        _ = await manager.clearAccount()
        _ = await secondAccount.clearAccount()
    }

    func testCanonicalSavedSnapshotIncludesExcludedOccurrencesAndRemovalKeepsBrowseData()
        async throws
    {
        let track = item("track")
        let playlist = item("playlist", kind: .playlist)
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track, track]), root: try root(),
            transfer: transfer, monitorConnectivity: false)
        let model = manager.collectionModel(for: playlist)
        XCTAssertFalse(model.loaded)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        try await waitUntil { manager.owners.first?.state == .ready }
        XCTAssertTrue(model === manager.collectionModel(for: playlist))
        XCTAssertEqual(model.items.map(\.id), ["track", "track"])
        XCTAssertTrue(manager.hasCompleteCollectionSnapshot(for: playlist))
        manager.removeTrack(track)
        XCTAssertEqual(manager.knownCollectionTracks(for: playlist).map(\.id), ["track", "track"])
        XCTAssertTrue(manager.browseTracks(for: playlist).isEmpty)
        XCTAssertTrue(manager.hasDownloadedData(for: playlist))
        manager.removeDownloads(for: playlist)
        XCTAssertFalse(manager.hasDownloadedData(for: playlist))
        XCTAssertEqual(model.items.map(\.id), ["track", "track"])
        XCTAssertEqual(manager.knownCollectionTracks(for: playlist).count, 2)
        _ = await manager.clearAccount()
    }

    func testDerivedAlbumSeedsPartialRowsButAllowsNormalFullServerMembershipLoad() async throws {
        let first = artworkTrack("first")
        let second = artworkTrack("second")
        let album = item("album", kind: .album)
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [first]), root: try root(),
            transfer: transfer, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(first)
        try await waitUntil { manager.isReady(first) }
        let model = manager.collectionModel(for: album)
        XCTAssertEqual(model.items.map(\.id), ["first"])
        XCTAssertFalse(model.loaded)
        XCTAssertFalse(manager.hasCompleteCollectionSnapshot(for: album))
        XCTAssertTrue(manager.hasDownloadedData(for: album))
        await model.load(.initial) { _ in .init(items: [first, second, first], nextStartIndex: nil)
        }
        XCTAssertEqual(
            manager.knownCollectionTracks(for: album).map(\.id), ["first", "second", "first"])
        XCTAssertEqual(manager.browseTracks(for: album).map(\.id), ["first", "first"])
        XCTAssertTrue(manager.hasCompleteCollectionSnapshot(for: album))
        XCTAssertTrue(model === manager.collectionModel(for: album))
        _ = await manager.clearAccount()
    }

    func testCanonicalCollectionKeepsNewServerDataUntilSuccessfulPlaylistReconciliation()
        async throws
    {
        let first = item("first")
        let second = item("second")
        let playlist = item("playlist", kind: .playlist)
        let library = DownloadsLibrary(tracks: [first, first])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        try await waitUntil { manager.owners.first?.state == .ready }
        let model = manager.collectionModel(for: playlist)
        await model.load(.refresh) { _ in .init(items: [second, first], nextStartIndex: nil) }
        XCTAssertTrue(model === manager.collectionModel(for: playlist))
        XCTAssertEqual(manager.knownCollectionTracks(for: playlist).map(\.id), ["second", "first"])
        await library.setTracks([second, second, first])
        manager.reconcilePlaylists()
        try await waitUntil { model.items.map(\.id) == ["second", "second", "first"] }
        XCTAssertTrue(model === manager.collectionModel(for: playlist))
        _ = await manager.clearAccount()
    }

    func testLatestCanonicalMembershipChangesAvailabilityAndFullDerivedAlbumCanBecomeReady()
        async throws
    {
        let first = artworkTrack("first")
        let second = artworkTrack("second")
        let album = item("album", kind: .album)
        let playlist = item("playlist", kind: .playlist)
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [first, first]), root: try root(),
            transfer: transfer, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        try await waitUntil { manager.owners.first?.state == .ready }
        let playlistModel = manager.collectionModel(for: playlist)
        XCTAssertEqual(manager.availability(for: playlist), .ready)
        await playlistModel.load(.refresh) { _ in
            .init(items: [first, second, first], nextStartIndex: nil)
        }
        XCTAssertEqual(manager.availability(for: playlist), .partial(ready: 2, total: 3))
        let albumModel = manager.collectionModel(for: album)
        XCTAssertEqual(manager.availability(for: album), .partial(ready: 1, total: 1))
        await albumModel.load(.initial) { _ in
            .init(items: [first, second], nextStartIndex: nil)
        }
        XCTAssertEqual(manager.availability(for: album), .partial(ready: 1, total: 2))
        manager.download(second)
        try await waitUntil { manager.isReady(second) }
        XCTAssertEqual(manager.availability(for: album), .ready)
        XCTAssertEqual(manager.availability(for: playlist), .ready)
        XCTAssertFalse(manager.owners.contains { $0.item.kind == .album })
        _ = await manager.clearAccount()
    }

    func testRefreshedCanonicalPageRemainsPartialDespiteOlderExpandedOwner() async throws {
        let track = item("track")
        let playlist = item("playlist", kind: .playlist)
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track, track]), root: try root(),
            transfer: transfer, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        try await waitUntil { manager.owners.first?.state == .ready }
        let model = manager.collectionModel(for: playlist)
        XCTAssertTrue(manager.hasCompleteCollectionSnapshot(for: playlist))
        await model.load(.refresh) { _ in
            .init(items: [track, track], nextStartIndex: 2)
        }
        XCTAssertTrue(manager.owners.first?.tracks.allSatisfy { manager.isReady($0) } == true)
        XCTAssertFalse(manager.hasCompleteCollectionSnapshot(for: playlist))
        XCTAssertEqual(manager.availability(for: playlist), .partial(ready: 2, total: 2))
        _ = await manager.clearAccount()
    }

    func testExplicitRedownloadUsesCanonicalMembershipAfterSavedOwnerRemoval() async throws {
        let track = item("track")
        let playlist = item("playlist", kind: .playlist)
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track, track]), root: try root(),
            transfer: transfer, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        try await waitUntil { manager.owners.first?.state == .ready }
        let model = manager.collectionModel(for: playlist)
        manager.removeTrack(track)
        manager.removeDownloads(for: playlist)
        XCTAssertTrue(manager.owners.isEmpty)
        XCTAssertFalse(manager.isReady(track))
        XCTAssertEqual(manager.knownCollectionTracks(for: playlist).map(\.id), ["track", "track"])
        XCTAssertFalse(manager.hasDownloadedData(for: playlist))
        manager.downloadAgain(playlist)
        try await waitUntil { manager.isReady(track) }
        XCTAssertTrue(model === manager.collectionModel(for: playlist))
        XCTAssertEqual(manager.browseTracks(for: playlist).map(\.id), ["track", "track"])
        XCTAssertEqual(manager.availability(for: playlist), .ready)
        _ = await manager.clearAccount()
    }

    func testRedownloadExpansionReplacesRetainedCanonicalSnapshotAfterOwnerRemoval() async throws {
        let first = item("first")
        let second = item("second")
        let playlist = item("playlist", kind: .playlist)
        let library = DownloadsLibrary(tracks: [first, first])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        try await waitUntil { manager.owners.first?.state == .ready }
        let model = manager.collectionModel(for: playlist)
        XCTAssertTrue(model.isRetainedSnapshot)
        manager.removeTrack(first)
        manager.removeDownloads(for: playlist)
        XCTAssertEqual(model.items.map(\.id), ["first", "first"])
        await library.setTracks([first, second, first])
        manager.downloadAgain(playlist)
        try await waitUntil { manager.isReady(first) && manager.isReady(second) }
        XCTAssertTrue(model === manager.collectionModel(for: playlist))
        XCTAssertEqual(model.items.map(\.id), ["first", "second", "first"])
        XCTAssertEqual(
            manager.knownCollectionTracks(for: playlist).map(\.id), ["first", "second", "first"])
        XCTAssertEqual(manager.availability(for: playlist), .ready)
        _ = await manager.clearAccount()
    }

    func testNonownedPlaylistRemovalRemovesSharedSongsWithWarningAndLeaseProtection() async throws {
        let track = item("track")
        let retainedPlaylist = item("retained", kind: .playlist)
        let normalPlaylist = item("normal", kind: .playlist)
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track, track]), root: try root(),
            transfer: transfer, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(retainedPlaylist)
        try await waitUntil { manager.owners.first?.state == .ready }
        let model = manager.collectionModel(for: normalPlaylist)
        await model.load(.initial) { _ in .init(items: [track, track], nextStartIndex: nil) }
        XCTAssertTrue(manager.hasDownloadedData(for: normalPlaylist))
        XCTAssertTrue(manager.removalAffectsPlaylist(for: normalPlaylist))
        let lease = try await manager.playbackResource(for: track)
        manager.removeDownloads(for: normalPlaylist)
        XCTAssertFalse(manager.isReady(track))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lease.url.path))
        XCTAssertEqual(manager.owners.count, 1)
        XCTAssertEqual(
            manager.knownCollectionTracks(for: retainedPlaylist).map(\.id), ["track", "track"])
        XCTAssertEqual(
            manager.knownCollectionTracks(for: normalPlaylist).map(\.id), ["track", "track"])
        XCTAssertTrue(
            manager.hasDownloadedData(for: normalPlaylist), "The lease still retains physical bytes"
        )
        await lease.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: lease.url.path))
        XCTAssertFalse(manager.hasDownloadedData(for: normalPlaylist))
        XCTAssertTrue(
            manager.hasDownloadedData(for: retainedPlaylist),
            "Explicit saved intent remains removable")
        _ = await manager.clearAccount()
    }

    func testSharedTrackRemovalAndDerivedAlbumRemovalPreserveOtherCollectionSnapshotsAndLeases()
        async throws
    {
        let first = artworkTrack("first")
        let second = artworkTrack("second")
        let unrelated = item("unrelated")
        let playlist = item("playlist", kind: .playlist)
        let album = item("album", kind: .album)
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [first, first, second, unrelated]),
            root: try root(), transfer: transfer, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        try await waitUntil { manager.owners.first?.state == .ready }
        XCTAssertTrue(manager.hasDownloadedData(for: first))
        XCTAssertTrue(manager.removalAffectsPlaylist(for: first))
        XCTAssertTrue(manager.hasDownloadedData(for: album))
        XCTAssertTrue(manager.removalAffectsPlaylist(for: album))
        let lease = try await manager.playbackResource(for: first)
        manager.removeDownloads(for: album)
        XCTAssertFalse(manager.isReady(first))
        XCTAssertFalse(manager.isReady(second))
        XCTAssertTrue(manager.isReady(unrelated))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lease.url.path))
        XCTAssertTrue(
            manager.hasDownloadedData(for: first), "Leased audio remains physical downloaded data")
        XCTAssertEqual(
            manager.knownCollectionTracks(for: playlist).map(\.id),
            ["first", "first", "second", "unrelated"])
        await lease.release()
        XCTAssertFalse(manager.hasDownloadedData(for: first))
        XCTAssertFalse(manager.hasDownloadedData(for: album))
        XCTAssertTrue(manager.hasDownloadedData(for: playlist))
        _ = await manager.clearAccount()
    }

    func testExplicitCollectionRemovalPreservesSharedTrackAndFailedWritePreservesRemovalIntent()
        async throws
    {
        let directory = try root()
        let track = item("track")
        let playlist = item("playlist", kind: .playlist)
        let album = item("album", kind: .album)
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track, track]), root: directory,
            transfer: transfer, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        manager.download(album)
        try await waitUntil {
            manager.owners.count == 2 && manager.owners.allSatisfy { $0.state == .ready }
        }
        XCTAssertFalse(manager.removalAffectsPlaylist(for: album))
        manager.removeDownloads(for: album)
        XCTAssertTrue(manager.isReady(track))
        XCTAssertTrue(manager.hasDownloadedData(for: playlist))
        let target = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
            .appendingPathComponent("manifest.json")
        let saved = try Data(contentsOf: target)
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        manager.removeDownloads(for: playlist)
        XCTAssertTrue(manager.hasDownloadedData(for: playlist))
        XCTAssertTrue(manager.isReady(track))
        try FileManager.default.removeItem(at: target)
        try saved.write(to: target)
        _ = await manager.clearAccount()
    }

    func testQueuedReacquisitionSurvivesColdRelaunchAndClearsUnknownPaginatedExcludedMember()
        async throws
    {
        let directory = try root()
        let first = item("first")
        let excluded = item("excluded")
        let playlist = item("playlist", kind: .playlist)
        let library = DownloadsLibrary(tracks: [first, excluded, excluded])
        await library.setPlaylistPageSize(1)
        let original = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        original.updateConnectivity(isAllowed: true)
        original.download(playlist)
        try await waitUntil { original.owners.first?.state == .ready }
        original.removeTrack(excluded)
        original.removeDownloads(for: playlist)
        original.invalidate()
        let queued = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        // Discovery metadata survives owner removal, without retaining audio or acquisition intent.
        XCTAssertEqual(
            queued.knownCollectionTracks(for: playlist).map(\.id),
            ["first", "excluded", "excluded"])
        XCTAssertTrue(queued.owners.isEmpty)
        XCTAssertTrue(queued.downloadedSongs.isEmpty)
        XCTAssertTrue(queued.browseTracks(for: playlist).isEmpty)
        queued.downloadAgain(playlist)
        let account = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
        let intent = try FoundationDownloadStorage.load(directory: account)
        XCTAssertEqual(intent.owners.first?.reacquiresExcludedTracks, true)
        XCTAssertEqual(intent.owners.first?.expanded, false)
        XCTAssertTrue(intent.excludedTrackIDs?.contains(excluded.id) == true)
        queued.invalidate()
        let restored = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        restored.updateConnectivity(isAllowed: true)
        try await waitUntil { restored.isReady(first) && restored.isReady(excluded) }
        XCTAssertEqual(
            restored.knownCollectionTracks(for: playlist).map(\.id),
            ["first", "excluded", "excluded"])
        let finished = try FoundationDownloadStorage.load(directory: account)
        XCTAssertNotEqual(finished.owners.first?.reacquiresExcludedTracks, true)
        XCTAssertFalse(finished.excludedTrackIDs?.contains(excluded.id) == true)
        let offsets = await library.playlistOffsets
        XCTAssertTrue(offsets.contains(2), "The complete snapshot must include later pages")
        _ = await restored.clearAccount()
    }

    func testOrdinaryCollectionDownloadPreservesUnknownExclusionUntilExplicitReacquisition()
        async throws
    {
        let directory = try root()
        let first = item("first")
        let excluded = item("excluded")
        let playlist = item("playlist", kind: .playlist)
        let library = DownloadsLibrary(tracks: [first, excluded])
        let original = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        original.updateConnectivity(isAllowed: true)
        original.download(playlist)
        try await waitUntil { original.owners.first?.state == .ready }
        original.removeTrack(excluded)
        original.removeDownloads(for: playlist)
        original.invalidate()
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        try await waitUntil { manager.owners.first?.state == .ready }
        XCTAssertTrue(manager.isReady(first))
        XCTAssertFalse(manager.isReady(excluded))
        XCTAssertEqual(manager.availability(for: playlist), .partial(ready: 1, total: 2))
        manager.downloadAgain(playlist)
        try await waitUntil { manager.isReady(excluded) }
        XCTAssertEqual(manager.availability(for: playlist), .ready)
        _ = await manager.clearAccount()
    }

    func testFailedReacquisitionExpansionPreservesSnapshotExclusionsAndRetryableIntent()
        async throws
    {
        let directory = try root()
        let first = item("first")
        let excluded = item("excluded")
        let playlist = item("playlist", kind: .playlist)
        let library = DownloadsLibrary(tracks: [first, excluded])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        try await waitUntil { manager.owners.first?.state == .ready }
        manager.removeTrack(excluded)
        await library.setPlaylistPageSize(1)
        await library.setFailingPlaylistOffset(1)
        manager.downloadAgain(playlist)
        try await waitUntil { manager.owners.first?.state == .failed }
        XCTAssertTrue(manager.isReady(first))
        XCTAssertFalse(manager.isReady(excluded))
        XCTAssertEqual(
            manager.knownCollectionTracks(for: playlist).map(\.id), ["first", "excluded"])
        let account = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
        let failed = try FoundationDownloadStorage.load(directory: account)
        XCTAssertEqual(failed.owners.first?.reacquiresExcludedTracks, true)
        XCTAssertTrue(failed.excludedTrackIDs?.contains(excluded.id) == true)
        await library.setFailingPlaylistOffset(nil)
        manager.retry(ownerID: "playlist:playlist")
        try await waitUntil { manager.isReady(excluded) }
        _ = await manager.clearAccount()
    }

    func testReacquisitionPublicationFailureRollsBackFetchedMembershipAndExclusionClearing()
        async throws
    {
        let directory = try root()
        let first = item("first")
        let excluded = item("excluded")
        let added = item("added")
        let playlist = item("playlist", kind: .playlist)
        let library = DownloadsLibrary(tracks: [first, excluded])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: directory, transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        try await waitUntil { manager.owners.first?.state == .ready }
        manager.removeTrack(excluded)
        let gate = DownloadGate()
        await library.setPlaylistGate(gate)
        await library.setTracks([first, excluded, added])
        manager.downloadAgain(playlist)
        guard await gate.waitForStart() else {
            do { try await drainDownloadFixture(manager, gate: gate) } catch {
                XCTFail("Download fixture cleanup did not drain: \(error)")
            }
            XCTFail("Download fixture gate did not enter within 3 seconds")
            return
        }
        addTeardownBlock { @MainActor in
            try await self.drainDownloadFixture(manager, gate: gate)
        }
        let account = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
        let target = account.appendingPathComponent("manifest.json")
        let saved = try Data(contentsOf: target)
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        await gate.resume()
        try await waitUntil { manager.owners.first?.state == .failed }
        XCTAssertEqual(manager.owners.first?.tracks.map(\.id), ["first", "excluded"])
        XCTAssertTrue(manager.isReady(first))
        XCTAssertFalse(manager.isReady(excluded))
        XCTAssertFalse(manager.isReady(added))
        try FileManager.default.removeItem(at: target)
        try saved.write(to: target)
        manager.retry(ownerID: "playlist:playlist")
        try await waitUntil { manager.isReady(excluded) && manager.isReady(added) }
        _ = await clearFixtureOwner(manager)
    }

    func testSystemDeletionSupersedesPendingCollectionReacquisitionOnRelaunch() async throws {
        try await checkSystemDeletionDuringReacquisition(cold: true)
    }

    func testSystemDeletionDuringLeaseVerificationPreservesNewerExclusion() async throws {
        try await checkSystemDeletionDuringReacquisition(cold: false)
    }

    private func checkSystemDeletionDuringReacquisition(cold: Bool) async throws {
        let storage = try root()
        let scope = "system-deletion"
        let directory = FoundationDownloadStorage.directory(scope: scope, root: storage)
        try FoundationDownloadStorage.prepare(directory)
        let playlist = item("collection", kind: .playlist)
        let removed = item("external")
        let retained = item("retained")
        let tracks = [removed, retained, removed]
        let bytes = Data("retained synthetic audio".utf8)
        let local = directory.appendingPathComponent("retained.mp3")
        try bytes.write(to: local)
        try FoundationDownloadStorage.protect(local)
        let package = FoundationNativeDownloadPackage(
            nativeURL: directory.appendingPathComponent("issued.movpkg"),
            bookmark: Data("synthetic pinned identity".utf8), sessionIdentifier: "synthetic")
        var manifest = FoundationDownloadManifest()
        // This is the persisted shape after Download Again, before the playlist expands.
        manifest.owners = [
            .init(
                id: "playlist:" + playlist.id, item: FoundationStoredDownloadItem(playlist),
                tracks: tracks.map(FoundationStoredDownloadItem.init), paused: false,
                expanded: false, reacquiresExcludedTracks: true),
            .init(
                id: "track:" + removed.id, item: FoundationStoredDownloadItem(removed),
                tracks: [FoundationStoredDownloadItem(removed)], paused: false, expanded: true,
                requestedQuality: .aac192, systemManaged: true),
        ]
        manifest.files[retained.id] = .init(
            name: local.lastPathComponent, bytes: Int64(bytes.count),
            digest: try FoundationDownloadStorage.digest(local))
        manifest.files[removed.id] = .init(
            name: "native.movpkg", bytes: 1, digest: "", nativePackage: package)
        try FoundationDownloadStorage.save(manifest, directory: directory)

        let gate = DownloadGate()
        let existence = NativeDownloadVerificationFixture()
        if !cold { existence.makeAvailable() }
        let library = DownloadsLibrary(tracks: tracks)
        let manager = FoundationDownloads(
            scope: scope, library: library, root: storage, transfer: transfer,
            monitorConnectivity: false, nativeTransfer: intentOnlyNativeTransfer,
            nativeRetirement: { _, _ in [] },
            nativeResolution: { package, _ in
                existence.available ? .available(package.nativeURL) : .provenMissing
            },
            verifyReacquisitionFiles: { files, _ in
                if !cold { await gate.wait() }
                return files
            },
            verifyInventoryFiles: { files, _ in
                files.filter { $0.value.nativePackage == nil || existence.available }
            })
        try await waitUntil { !manager.isLoading }
        XCTAssertEqual(manager.isReady(removed), !cold)
        let lease = try await manager.playbackResource(for: retained, allowsRemoteFallback: false)
        #if FOUNDATION_ISOLATED_TEST_HOST
            let nativeLease =
                cold
                ? nil
                : try manager.isolatedAcquireNativePlaybackLease(
                    trackID: removed.id)
        #endif
        addTeardownBlock { @MainActor in
            await gate.resume()
            #if FOUNDATION_ISOLATED_TEST_HOST
                await nativeLease?.release()
            #endif
            await lease.release()
            try await self.drainDownloadFixture(manager, gate: gate)
        }
        manager.updateConnectivity(isAllowed: true)
        if !cold {
            guard await gate.waitForStart() else { return XCTFail("Verification never entered") }
            existence.makeUnavailable()
            manager.reconcilePlaylists(afterForeground: true)
            XCTAssertFalse(manager.isReady(removed))
            await gate.resume()
        }
        try await waitUntil { manager.owners.first?.state == .ready }
        let saved = try FoundationDownloadStorage.load(directory: directory)
        XCTAssertTrue(saved.excludedTrackIDs?.contains(removed.id) == true)
        XCTAssertNil(saved.files[removed.id])
        XCTAssertNil(saved.owners.first?.reacquiresExcludedTracks)
        XCTAssertEqual(manager.knownCollectionTracks(for: playlist).map(\.id), tracks.map(\.id))
        XCTAssertEqual(manager.browseTracks(for: playlist).map(\.id), [retained.id])
        XCTAssertEqual(manager.availability(for: playlist), .partial(ready: 1, total: 3))
        XCTAssertEqual(manager.availability(for: removed), .unavailable)
        XCTAssertEqual(try Data(contentsOf: lease.url), bytes)
        let transfers = await library.downloadSourceIDs
        let native = await library.nativeProposalIDs
        XCTAssertTrue(transfers.isEmpty)
        XCTAssertTrue(native.isEmpty)
    }

    func testLaterTrackRemovalCancelsPendingReacquisitionAndPreservesNewestExclusion() async throws
    {
        let track = item("track")
        let playlist = item("playlist", kind: .playlist)
        let library = DownloadsLibrary(tracks: [track, track])
        let manager = FoundationDownloads(
            scope: "fixture", library: library, root: try root(), transfer: transfer,
            monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        try await waitUntil { manager.owners.first?.state == .ready }
        let gate = DownloadGate()
        await library.setPlaylistGate(gate)
        manager.downloadAgain(playlist)
        guard await gate.waitForStart() else {
            do { try await drainDownloadFixture(manager, gate: gate) } catch {
                XCTFail("Download fixture cleanup did not drain: \(error)")
            }
            XCTFail("Download fixture gate did not enter within 3 seconds")
            return
        }
        addTeardownBlock { @MainActor in
            try await self.drainDownloadFixture(manager, gate: gate)
        }
        manager.removeTrack(track)
        await gate.resume()
        try await waitUntil { manager.owners.first?.state == .ready }
        XCTAssertFalse(manager.isReady(track))
        XCTAssertEqual(manager.knownCollectionTracks(for: playlist).map(\.id), ["track", "track"])
        _ = await clearFixtureOwner(manager)
    }

    func testExplicitReacquisitionReusesVerifiedLeasedFileWithoutReplacement() async throws {
        let directory = try root()
        let track = item("track")
        let playlist = item("playlist", kind: .playlist)
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track, track]), root: directory,
            transfer: transfer, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        try await waitUntil { manager.owners.first?.state == .ready }
        let lease = try await manager.playbackResource(for: track)
        manager.removeTrack(track)
        XCTAssertFalse(manager.isReady(track))
        manager.downloadAgain(playlist)
        try await waitUntil { manager.isReady(track) }
        let reacquired = try await manager.playbackResource(for: track)
        XCTAssertEqual(reacquired.url, lease.url)
        await reacquired.release()
        await lease.release()
        XCTAssertTrue(FileManager.default.fileExists(atPath: lease.url.path))
        _ = await manager.clearAccount()
    }

    func testLeaseReleasedDuringReacquisitionVerificationTransfersCollectedFileAgain() async throws
    {
        let track = item("track")
        let playlist = item("playlist", kind: .playlist)
        let gate = DownloadGate()
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [track]), root: try root(),
            transfer: transfer, monitorConnectivity: false,
            verifyReacquisitionFiles: { files, directory in
                let verified = try await FoundationDownloadStorage.verifiedFiles(
                    files, directory: directory)
                if !files.isEmpty { await gate.wait() }
                return verified
            })
        manager.updateConnectivity(isAllowed: true)
        manager.download(playlist)
        try await waitUntil { manager.owners.first?.state == .ready }
        let lease = try await manager.playbackResource(for: track)
        manager.removeTrack(track)
        manager.downloadAgain(playlist)
        guard await gate.waitForStart() else {
            await lease.release()
            do { try await drainDownloadFixture(manager, gate: gate) } catch {
                XCTFail("Download fixture cleanup did not drain: \(error)")
            }
            XCTFail("Download fixture gate did not enter within 3 seconds")
            return
        }
        addTeardownBlock { @MainActor in
            await lease.release()
            try await self.drainDownloadFixture(manager, gate: gate)
        }
        await lease.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: lease.url.path))
        await gate.resume()
        try await waitUntil { manager.isReady(track) }
        let replacement = try await manager.playbackResource(for: track)
        XCTAssertNotEqual(replacement.url, lease.url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: replacement.url.path))
        await replacement.release()
        _ = await clearFixtureOwner(manager)
    }

    func testCollectionTransferProjectionUsesCurrentPreferenceAndKeepsCanonicalOccurrences()
        async throws
    {
        var first = item("first")
        first.album = .init(id: "album", title: "Album")
        first.trackNumber = 1
        first.discNumber = 1
        var alternate = item("alternate")
        alternate.album = first.album
        alternate.trackNumber = first.trackNumber
        alternate.discNumber = first.discNumber
        var next = item("next")
        next.album = first.album
        next.discNumber = first.discNumber
        next.title = "Next Song"
        next.trackNumber = 2
        for kind in [FoundationItem.Kind.album, .playlist] {
            for showDuplicates in [false, true] {
                let source = item(kind.rawValue, kind: kind)
                let library = DownloadsLibrary(tracks: [first, first, alternate, next])
                let manager = FoundationDownloads(
                    scope: "fixture", library: library, root: try root(), transfer: transfer,
                    monitorConnectivity: false,
                    projectTracks: { items, albumID in
                        FoundationAlbumTrackPolicy.visibleTracks(
                            items, albumID: albumID, showDuplicates: showDuplicates)
                    })
                manager.download(source)
                manager.updateConnectivity(isAllowed: true)
                try await waitUntil { manager.owners.first?.state == .ready }
                let expected =
                    showDuplicates
                    ? ["first", "first", "alternate", "next"] : ["first", "first", "next"]
                XCTAssertEqual(
                    manager.owners.first?.tracks.map(\.id), ["first", "first", "alternate", "next"])
                XCTAssertEqual(manager.browseTracks(for: source).map(\.id), expected)
                XCTAssertEqual(manager.isReady(alternate), showDuplicates)
                XCTAssertTrue(manager.isReady(first))
                XCTAssertTrue(manager.isReady(next))
                _ = await manager.clearAccount()
            }
        }
    }

    func testDownloadedVisibilityToggleDoesNotDeleteRetainedPhysicalCopies() async throws {
        var first = item("first")
        first.album = .init(id: "album", title: "Album")
        first.trackNumber = 1
        var alternate = item("alternate")
        alternate.album = first.album
        alternate.trackNumber = first.trackNumber
        alternate.discNumber = first.discNumber
        var showDuplicates = true
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: [first, alternate]),
            root: try root(),
            transfer: transfer, monitorConnectivity: false,
            projectTracks: { items, albumID in
                FoundationAlbumTrackPolicy.visibleTracks(
                    items, albumID: albumID, showDuplicates: showDuplicates)
            })
        manager.updateConnectivity(isAllowed: true)
        let album = item("album", kind: .album)
        manager.download(album)
        try await waitUntil { manager.owners.first?.state == .ready }
        let bytes = manager.storageBytes
        showDuplicates = false
        XCTAssertEqual(manager.downloadedSongs.map(\.id), ["first"])
        XCTAssertEqual(manager.localCatalogItems(kind: .track).map(\.id), ["first"])
        XCTAssertEqual(
            manager.localCatalogItems(kind: .track),
            manager.localCatalogItems().filter { $0.kind == .track })
        XCTAssertEqual(
            manager.localSearch(query: "synthetic", kind: .track).items.map(\.id), ["first"])
        XCTAssertEqual(manager.browseTracks(for: album).map(\.id), ["first"])
        XCTAssertEqual(manager.owners.first?.tracks.count, 2)
        XCTAssertTrue(manager.isReady(alternate))
        XCTAssertEqual(manager.storageBytes, bytes)
        showDuplicates = true
        XCTAssertEqual(manager.downloadedSongs.map(\.id), ["first", "alternate"])
        XCTAssertEqual(manager.localCatalogItems(kind: .track).map(\.id), ["first", "alternate"])
        XCTAssertEqual(
            manager.localCatalogItems(kind: .track),
            manager.localCatalogItems().filter { $0.kind == .track })
        XCTAssertEqual(
            manager.localSearch(query: "synthetic", kind: .track).items.map(\.id),
            ["alternate", "first"])
        manager.removeTrack(first)
        XCTAssertFalse(manager.isReady(first))
        XCTAssertTrue(manager.isReady(alternate))
        XCTAssertEqual(manager.localCatalogItems(kind: .track).map(\.id), ["alternate"])
        XCTAssertEqual(
            manager.localCatalogItems(kind: .track),
            manager.localCatalogItems().filter { $0.kind == .track })
        XCTAssertEqual(
            manager.localSearch(query: "synthetic", kind: .track).items.map(\.id), ["alternate"])
        _ = await manager.clearAccount()
        XCTAssertTrue(manager.localCatalogItems().isEmpty)
        XCTAssertTrue(manager.localCatalogItems(kind: .track).isEmpty)
        XCTAssertTrue(manager.localSearch(query: "synthetic", kind: .track).items.isEmpty)
    }

    /// Load real verified fixture files while retaining distinct metadata occurrences per owner.
    private func catalogFixture(
        owners: [(FoundationItem, [FoundationItem])], ready: [FoundationItem],
        rootOverride: URL? = nil,
        projectTracks: @escaping @MainActor ([FoundationItem], String?) -> [FoundationItem] = {
            items, _ in items
        }
    ) async throws -> FoundationDownloads {
        let directory = try rootOverride ?? root()
        let account = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
        try FoundationDownloadStorage.prepare(account)
        var manifest = FoundationDownloadManifest()
        manifest.owners = owners.map { owner, tracks in
            .init(
                id: "\(owner.kind.rawValue):\(owner.id)",
                item: FoundationStoredDownloadItem(owner),
                tracks: tracks.map(FoundationStoredDownloadItem.init),
                paused: true, expanded: true)
        }
        for track in ready {
            let file = account.appendingPathComponent("\(track.id).mp3")
            let data = Data("synthetic audio".utf8)
            try data.write(to: file)
            manifest.files[track.id] = .init(
                name: file.lastPathComponent, bytes: Int64(data.count),
                digest: try FoundationDownloadStorage.digest(file))
        }
        try FoundationDownloadStorage.save(manifest, directory: account)
        let manager = FoundationDownloads(
            scope: "fixture", library: DownloadsLibrary(tracks: []), root: directory,
            transfer: transfer, monitorConnectivity: false, projectTracks: projectTracks)
        addTeardownBlock { @MainActor in
            let cleared = await self.clearFixtureOwner(manager)
            XCTAssertTrue(cleared, "Catalog fixture account cleanup must finish")
        }
        try await waitUntil { !manager.isLoading }
        XCTAssertNil(manager.errorMessage)
        return manager
    }

    #if DEBUG
        func testRetainedArtworkPrefilterUsesAlbumIdentityAndPreservesKindAndSource() async throws {
            let album = item("cover:é", kind: .album)
            var alias = item(album.id)
            alias.album = .init(id: "another", title: "Other")
            var track = item("late-song")
            track.album = .init(id: "cover:e\u{301}", title: "Album")
            let owner = item("art-filter", kind: .playlist)
            let manager = try await catalogFixture(
                owners: [(owner, [alias, track])], ready: [alias, track])
            XCTAssertTrue(manager.retainsArtworkForTesting(track))
            XCTAssertTrue(manager.retainsArtworkForTesting(album))
            XCTAssertTrue(manager.retainsArtworkForTesting(alias))
            XCTAssertFalse(manager.retainsArtworkForTesting(item(album.id, kind: .artist)))
            var foreign = track
            foreign.catalogSource = try .jellyfin(scope: String(repeating: "a", count: 64))
            foreign.album?.catalogSource = try .jellyfin(scope: String(repeating: "b", count: 64))
            XCTAssertFalse(manager.retainsArtworkForTesting(foreign))
            manager.removeTrack(track)
            XCTAssertFalse(manager.retainsArtworkForTesting(album))
            XCTAssertTrue(manager.retainsArtworkForTesting(alias))
        }

        func testArtworkReferencesBoundedScopedAndLiveAcrossSharedExclusions() async throws {
            var tracks: [FoundationItem] = []
            for index in 0..<70 {
                var track = item("reference-\(index)")
                track.album = .init(id: "art-\(index)", title: "Cover")
                tracks.append(track)
            }
            var shared = item("shared-reference")
            shared.album = tracks[0].album
            tracks.append(shared)
            var oversized = item("oversized-reference")
            oversized.album = .init(id: String(repeating: "x", count: 1_025), title: "Cover")
            tracks.append(oversized)
            let owner = item("art-owner", kind: .playlist)
            let manager = try await catalogFixture(
                owners: [(owner, tracks)], ready: [tracks[0], shared])
            XCTAssertTrue(manager.retainsArtworkForTesting(oversized))
            XCTAssertEqual(manager.artworkReferenceCountForTesting, 0)
            for track in tracks.prefix(70) {
                XCTAssertTrue(manager.retainsArtworkForTesting(track))
                XCTAssertLessThanOrEqual(manager.artworkReferenceCountForTesting, 64)
            }
            XCTAssertGreaterThan(manager.artworkReferenceCountForTesting, 0)
            XCTAssertTrue(manager.retainsArtworkForTesting(owner))
            XCTAssertTrue(manager.retainsArtworkForTesting(tracks[0]))
            XCTAssertFalse(manager.retainsArtworkForTesting(item("art-0", kind: .artist)))
            XCTAssertFalse(manager.retainsArtworkForTesting(item("unrelated")))
            manager.removeTrack(tracks[0])
            XCTAssertTrue(manager.retainsArtworkForTesting(tracks[0]))
            manager.removeTrack(shared)
            XCTAssertFalse(manager.retainsArtworkForTesting(tracks[0]))
            XCTAssertTrue(manager.retainsArtworkForTesting(tracks[1]))
            manager.remove(ownerID: "playlist:art-owner")
            XCTAssertFalse(manager.retainsArtworkForTesting(owner))
            XCTAssertFalse(manager.retainsArtworkForTesting(tracks[1]))
            let other = try await catalogFixture(owners: [(owner, [shared])], ready: [shared])
            XCTAssertTrue(other.retainsArtworkForTesting(shared))
            XCTAssertFalse(manager.retainsArtworkForTesting(shared))
            let cleared = await clearFixtureOwner(other)
            XCTAssertTrue(cleared)
            XCTAssertEqual(other.artworkReferenceCountForTesting, 0)
        }

        func testArtworkReferencesDropOnReexpansionAndOwnerWriteback() async throws {
            let song = artworkTrack("shared")
            let playlist = item("expansion", kind: .playlist)
            let manager = try await catalogFixture(owners: [(playlist, [song])], ready: [song])
            XCTAssertTrue(manager.retainsArtworkForTesting(song))
            XCTAssertEqual(manager.artworkReferenceCountForTesting, 1)
            manager.cancel(ownerID: "playlist:expansion")
            XCTAssertEqual(manager.artworkReferenceCountForTesting, 0)
            XCTAssertTrue(manager.retainsArtworkForTesting(song))
            manager.downloadAgain(playlist)
            XCTAssertFalse(manager.retainsArtworkForTesting(song))
            XCTAssertFalse(manager.retainsArtworkForTesting(playlist))
        }
    #endif

    func testDerivedMembershipKeepsVisibilityReadinessAndCanonicalMembershipLive() async throws {
        let album = item("live-album", kind: .album)
        var first = item("live-first")
        first.album = .init(id: album.id, title: album.title)
        var second = item("live-second")
        second.album = first.album
        var remote = item("live-remote")
        remote.album = first.album
        var includesTracks = true
        let manager = try await catalogFixture(
            owners: [(item("live-owner", kind: .playlist), [first, second])],
            ready: [first, second],
            projectTracks: { tracks, _ in
                includesTracks ? tracks : []
            })
        // Warm raw derived membership, then change only the reversible projection.
        XCTAssertEqual(manager.knownCollectionTracks(for: album), [first, second])
        XCTAssertEqual(manager.availability(for: album), .partial(ready: 2, total: 2))
        includesTracks = false
        XCTAssertEqual(manager.availability(for: album), .unavailable)
        includesTracks = true
        XCTAssertEqual(manager.availability(for: album), .partial(ready: 2, total: 2))
        // Saved and loaded sources outrank an already-warm derived membership.
        manager.rememberCollection(album, tracks: [first, remote], complete: true)
        XCTAssertEqual(manager.availability(for: album), .partial(ready: 1, total: 2))
        let canonical = manager.collectionModel(for: album)
        await canonical.load(.refresh) { _ in .init(items: [remote], nextStartIndex: nil) }
        XCTAssertEqual(manager.availability(for: album), .unavailable)
        await canonical.load(.refresh) { _ in .init(items: [first], nextStartIndex: nil) }
        XCTAssertEqual(manager.availability(for: album), .ready)
        // Actual readiness changes without changing canonical membership.
        manager.removeTrack(first)
        XCTAssertEqual(manager.availability(for: album), .unavailable)
        let cleared = await clearFixtureOwner(manager)
        XCTAssertTrue(cleared)
        XCTAssertTrue(manager.knownCollectionTracks(for: album).isEmpty)
        XCTAssertEqual(manager.availability(for: album), .unavailable)
    }

    func testDerivedMembershipOwnerRemovalRollbackAndAccountIsolation() async throws {
        let directory = try root()
        var first = item("shared-member")
        first.album = .init(id: "first-album", title: "First album")
        first.artist = .init(id: "first-artist", title: "First artist")
        var second = first
        second.album = .init(id: "second-album", title: "Second album")
        second.artist = .init(id: "second-artist", title: "Second artist")
        let firstAlbum = item("first-album", kind: .album)
        let secondAlbum = item("second-album", kind: .album)
        let secondArtist = item("second-artist", kind: .artist)
        let manager = try await catalogFixture(
            owners: [
                (item("first-owner", kind: .playlist), [first]),
                (item("second-owner", kind: .playlist), [second]),
            ], ready: [first],
            rootOverride: directory)
        XCTAssertEqual(manager.knownCollectionTracks(for: firstAlbum), [first])
        XCTAssertEqual(manager.knownCollectionTracks(for: secondAlbum), [second])
        XCTAssertEqual(manager.knownCollectionTracks(for: secondArtist), [second])
        let manifestURL = FoundationDownloadStorage.directory(scope: "fixture", root: directory)
            .appendingPathComponent("manifest.json")
        let saved = try Data(contentsOf: manifestURL)
        try FileManager.default.removeItem(at: manifestURL)
        try FileManager.default.createDirectory(at: manifestURL, withIntermediateDirectories: false)
        // Keep this fixture recoverable if an assertion or later read throws.
        defer {
            if (try? manifestURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                try? FileManager.default.removeItem(at: manifestURL)
                try? saved.write(to: manifestURL, options: .atomic)
            }
        }
        manager.remove(ownerID: "playlist:second-owner")
        XCTAssertNotNil(manager.errorMessage)
        XCTAssertEqual(manager.owners.count, 2)
        XCTAssertEqual(manager.knownCollectionTracks(for: secondAlbum), [second])
        XCTAssertEqual(manager.knownCollectionTracks(for: secondArtist), [second])
        try FileManager.default.removeItem(at: manifestURL)
        try saved.write(to: manifestURL, options: .atomic)
        manager.remove(ownerID: "playlist:second-owner")
        XCTAssertEqual(manager.owners.count, 1)
        XCTAssertTrue(manager.knownCollectionTracks(for: secondAlbum).isEmpty)
        XCTAssertTrue(manager.knownCollectionTracks(for: secondArtist).isEmpty)
        XCTAssertEqual(manager.knownCollectionTracks(for: firstAlbum), [first])
        let other = try await catalogFixture(
            owners: [(item("other-owner", kind: .playlist), [second])], ready: [second])
        XCTAssertEqual(other.knownCollectionTracks(for: secondAlbum), [second])
        XCTAssertTrue(other.knownCollectionTracks(for: firstAlbum).isEmpty)
        XCTAssertTrue(manager.knownCollectionTracks(for: secondAlbum).isEmpty)
        let cleared = await clearFixtureOwner(manager)
        XCTAssertTrue(cleared)
        XCTAssertTrue(manager.knownCollectionTracks(for: firstAlbum).isEmpty)
        XCTAssertEqual(other.knownCollectionTracks(for: secondAlbum), [second])
        let otherCleared = await clearFixtureOwner(other)
        XCTAssertTrue(otherCleared)
    }

    #if DEBUG
        func testRequestedDerivedMembershipCapsEmptyMissesAndKeepsUncachedFallbackCurrent()
            async throws
        {
            var first = item("memo-first")
            first.album = .init(id: "shared-group", title: "Shared album")
            first.artist = .init(id: "shared-group", title: "Shared artist")
            var second = item("memo-second")
            second.album = .init(id: "other-group", title: "Other album")
            second.artist = first.artist
            let album = item("shared-group", kind: .album)
            let artist = item("shared-group", kind: .artist)
            let otherAlbum = item("other-group", kind: .album)
            let manager = try await catalogFixture(
                owners: [(item("memo-owner", kind: .playlist), [first, second])],
                ready: [first, second])
            XCTAssertEqual(manager.knownCollectionTracks(for: album), [first])
            XCTAssertEqual(manager.knownCollectionTracks(for: artist), [first, second])
            XCTAssertEqual(manager.derivedMembershipMemoEntryCountForTesting, 2)
            for index in 0..<40 {
                XCTAssertTrue(
                    manager.knownCollectionTracks(
                        for: item("memo-missing-\(index)", kind: .album)
                    ).isEmpty)
            }
            XCTAssertEqual(manager.derivedMembershipMemoEntryCountForTesting, 32)
            // A full memo must still return exact uncached data, without eviction.
            XCTAssertEqual(manager.knownCollectionTracks(for: otherAlbum), [second])
            XCTAssertEqual(manager.knownCollectionTracks(for: otherAlbum), [second])
            XCTAssertEqual(manager.derivedMembershipMemoEntryCountForTesting, 32)
            // Public cancel writes the same paused owner and invalidates raw values.
            manager.cancel(ownerID: "playlist:memo-owner")
            XCTAssertEqual(manager.derivedMembershipMemoEntryCountForTesting, 0)
            XCTAssertEqual(manager.knownCollectionTracks(for: otherAlbum), [second])
            XCTAssertEqual(manager.derivedMembershipMemoEntryCountForTesting, 1)
            manager.remove(ownerID: "playlist:memo-owner")
            XCTAssertEqual(manager.derivedMembershipMemoEntryCountForTesting, 0)
            XCTAssertTrue(manager.knownCollectionTracks(for: otherAlbum).isEmpty)
            let cleared = await clearFixtureOwner(manager)
            XCTAssertTrue(cleared)
            XCTAssertEqual(manager.derivedMembershipMemoEntryCountForTesting, 0)
            XCTAssertTrue(manager.knownCollectionTracks(for: album).isEmpty)
        }
    #endif

    func testLocalCatalogKeepsFirstOccurrenceWithinEachRawMembershipGroup() async throws {
        var sharedA = item("shared")
        sharedA.title = "A occurrence"
        sharedA.album = .init(id: "album-a", title: "Album A")
        sharedA.artist = .init(id: "artist-a", title: "Artist A")
        var sharedB = sharedA
        sharedB.title = "B first occurrence"
        sharedB.album = .init(id: "album-b", title: "Album B")
        sharedB.artist = .init(id: "artist-b", title: "Artist B")
        var laterB = sharedB
        laterB.title = "B later occurrence"
        var seedB = item("seed-b")
        seedB.title = "B seed"
        seedB.album = sharedB.album
        seedB.artist = sharedB.artist
        var projections: [(String?, [FoundationItem])] = []
        let manager = try await catalogFixture(
            owners: [
                (item("first", kind: .playlist), [sharedA]),
                (item("second", kind: .playlist), [sharedB, seedB]),
                (item("third", kind: .playlist), [laterB]),
            ], ready: [sharedA, seedB],
            projectTracks: { tracks, albumID in
                projections.append((albumID, tracks))
                return tracks
            })
        projections.removeAll()
        XCTAssertEqual(manager.localCatalogItems(kind: .album).map(\.id), ["album-a", "album-b"])
        let groupB = try XCTUnwrap(projections.first { $0.0 == "album-b" }?.1)
        XCTAssertEqual(groupB.map(\.id), ["shared", "seed-b"])
        XCTAssertEqual(groupB.map(\.title), ["B first occurrence", "B seed"])
        XCTAssertTrue(
            projections.contains {
                $0.0 == nil && $0.1.map(\.title) == ["B first occurrence", "B seed"]
            }, "Artist membership must also classify raw occurrences before deduplicating IDs")
        XCTAssertEqual(
            manager.localCatalogItems(kind: .artist).map(\.id), ["artist-a", "artist-b"])
        XCTAssertTrue(manager.localSearchItems(query: "Album B").contains { $0.id == "album-b" })
        let albumA = item("album-a", kind: .album)
        let albumB = item("album-b", kind: .album)
        let artistA = item("artist-a", kind: .artist)
        let artistB = item("artist-b", kind: .artist)
        projections.removeAll()
        XCTAssertEqual(
            manager.itemsWithDownloadedMusic(in: [
                albumA, albumB, albumB, artistA, artistB, item("absent", kind: .album),
            ]), [albumA, albumB, albumB, artistA, artistB],
            "Batch filtering must preserve every eligible candidate occurrence and its metadata")
        let batchGroupB = try XCTUnwrap(projections.first { $0.0 == "album-b" }?.1)
        XCTAssertEqual(batchGroupB.map(\.id), ["shared", "seed-b"])
        XCTAssertEqual(batchGroupB.map(\.title), ["B first occurrence", "B seed"])
        XCTAssertTrue(
            projections.contains {
                $0.0 == nil && $0.1.map(\.title) == ["B first occurrence", "B seed"]
            }, "Batch artist membership must retain its raw-owner metadata, independently of Songs")
        XCTAssertEqual(manager.owners[2].tracks.first?.title, "B later occurrence")
        _ = await clearFixtureOwner(manager)
    }

    func testLocalCatalogPreservesExplicitRememberedAndLoadedMembershipPrecedence() async throws {
        let album = item("album", kind: .album)
        var ready = item("ready")
        ready.album = .init(id: album.id, title: "Album")
        let remote = item("remote")
        let manager = try await catalogFixture(
            owners: [
                (item("playlist", kind: .playlist), [ready]),
                (album, [remote]),
            ], ready: [ready])
        // A derived ready song cannot override an explicit album's unavailable membership.
        XCTAssertEqual(manager.knownCollectionTracks(for: album).map(\.id), ["remote"])
        XCTAssertTrue(manager.localCatalogItems(kind: .album).isEmpty)
        manager.rememberCollection(album, tracks: [ready], complete: true)
        XCTAssertEqual(manager.localCatalogItems(kind: .album).map(\.id), [album.id])
        let model = manager.collectionModel(for: album)
        await model.load(.refresh) { _ in .init(items: [remote], nextStartIndex: nil) }
        XCTAssertTrue(manager.localCatalogItems(kind: .album).isEmpty)
        await model.load(.refresh) { _ in .init(items: [ready], nextStartIndex: nil) }
        XCTAssertEqual(manager.localCatalogItems(kind: .album).map(\.id), [album.id])
        manager.removeTrack(ready)
        XCTAssertTrue(manager.localCatalogItems(kind: .album).isEmpty)
        _ = await clearFixtureOwner(manager)
        XCTAssertTrue(manager.localCatalogItems().isEmpty)
    }

    func testLocalCatalogUsesActionsVisibilityWithDerivedAlbumContext() async throws {
        var remote = item("remote")
        remote.title = "Same song"
        remote.trackNumber = 1
        var ready = item("ready")
        ready.title = remote.title
        ready.trackNumber = remote.trackNumber
        ready.album = .init(id: "album", title: "Album")
        var showDuplicates = false
        let actions = FoundationLibraryActions(
            sourceScope: "catalog-fixture", read: { _ in nil }, write: { _, _ in },
            showDuplicateAlbumTracks: { showDuplicates }, mutateFavorite: { _, _ in })
        var albumProjections: [[String]] = []
        let manager = try await catalogFixture(
            owners: [(item("playlist", kind: .playlist), [remote, ready])], ready: [ready],
            projectTracks: { tracks, albumID in
                let visible = actions.visibleTracks(
                    tracks, albumID: albumID, isAvailable: { $0.id == "ready" })
                if albumID == "album" { albumProjections.append(visible.map(\.id)) }
                return visible
            })
        let album = item("album", kind: .album)
        // A loaded canonical album supplies context even for an occurrence lacking album metadata.
        await manager.collectionModel(for: album).load(.refresh) { _ in
            .init(items: [remote, ready], nextStartIndex: nil)
        }
        XCTAssertEqual(manager.localCatalogItems(kind: .album).map(\.id), [album.id])
        XCTAssertEqual(albumProjections.last, ["ready"])
        showDuplicates = true
        XCTAssertEqual(manager.localCatalogItems(kind: .album).map(\.id), [album.id])
        XCTAssertEqual(albumProjections.last, ["remote", "ready"])
        XCTAssertEqual(manager.owners.first?.tracks.map(\.id), ["remote", "ready"])
        _ = await clearFixtureOwner(manager)
        actions.invalidate()
    }

    func testManifestContainsNoTransientRequestSecretsAndScopesAreOpaque() async throws {
        let track = item("track")
        let directory = try root()
        let manager = FoundationDownloads(
            scope: "https://account.invalid/private", library: DownloadsLibrary(tracks: [track]),
            root: directory, transfer: transfer, monitorConnectivity: false)
        manager.updateConnectivity(isAllowed: true)
        manager.download(track)
        try await waitUntil { manager.owners.first?.state == .ready }
        let folders = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)
        let folder = try XCTUnwrap(folders.first)
        XCTAssertEqual(folder.lastPathComponent.count, 64)
        let text = try String(
            contentsOf: folder.appendingPathComponent("manifest.json"), encoding: .utf8)
        XCTAssertFalse(text.contains("fixture-secret"))
        XCTAssertFalse(text.contains("example.invalid"))
        XCTAssertFalse(text.contains("account.invalid"))
        _ = await manager.clearAccount()
    }
}

private actor DownloadsLibrary: FoundationLibrary {
    nonisolated let supportsOfflinePlaylistPreparation: Bool
    private var offlineCandidates: [FoundationItem] = []
    private var offlineMemberships: [String: [FoundationItem]] = [:]
    private var offlineCandidatePageSize = 50
    private var offlinePlaylistGate: DownloadGate?
    private(set) var offlineCandidateOffsets: [Int] = []
    private(set) var offlinePlaylistOffsets: [String: [Int]] = [:]
    func setOfflinePlaylistGate(_ gate: DownloadGate) { offlinePlaylistGate = gate }
    func setOfflinePlaylistFixture(
        candidates: [FoundationItem], memberships: [String: [FoundationItem]], pageSize: Int = 50
    ) {
        offlineCandidates = candidates
        offlineMemberships = memberships
        offlineCandidatePageSize = pageSize
    }
    func playlists(startIndex: Int) async throws -> FoundationPage {
        offlineCandidateOffsets.append(startIndex)
        let end = min(offlineCandidates.count, startIndex + offlineCandidatePageSize)
        return .init(
            items: Array(offlineCandidates[startIndex..<end]),
            nextStartIndex: end < offlineCandidates.count ? end : nil)
    }
    func playlistTracks(playlistID: String, startIndex: Int) async throws -> FoundationPage {
        offlinePlaylistOffsets[playlistID, default: []].append(startIndex)
        if let gate = offlinePlaylistGate {
            offlinePlaylistGate = nil
            await gate.wait()
        }
        if fails { throw FoundationLibraryError.unavailable }
        let tracks = offlineMemberships[playlistID] ?? []
        let end = min(tracks.count, startIndex + 100)
        return .init(
            items: Array(tracks[startIndex..<end]), nextStartIndex: end < tracks.count ? end : nil)
    }
    private var conversionGate: DownloadGate?
    private(set) var requestedQualities: [FoundationDownloadQuality] = []
    func setConversionGate(_ gate: DownloadGate) { conversionGate = gate }
    func downloadPreparation(for item: FoundationItem, quality: FoundationDownloadQuality)
        async throws -> FoundationDownloadPreparation
    {
        if quality == .original { return .original(try await downloadSource(for: item)) }
        requestedQualities.append(quality)
        if let gate = conversionGate {
            conversionGate = nil
            await gate.wait()
        }
        let plan = try FoundationDownloadConversionPlan(
            quality: quality, duration: 1, sourceID: "fixture-source", audioStreamIndex: 0)
        let base = URL(string: "https://example.invalid")!
        let request = URLRequest(url: base)
        return .converted(
            .init(
                request: request, cleanupRequest: request, plan: plan,
                base: base, itemID: item.id, deviceID: "fixture-device"))
    }
    private(set) var nativeProposalIDs: [String] = []
    private var nativeProposalGate: DownloadGate?
    func setNativeProposalGate(_ gate: DownloadGate) { nativeProposalGate = gate }

    func nativeDownloadProposal(
        for item: FoundationItem, quality: FoundationDownloadQuality, allowsCellular: Bool
    ) async throws -> FoundationNativeDownloadProposal {
        nativeProposalIDs.append(item.id)
        if let gate = nativeProposalGate {
            nativeProposalGate = nil
            await gate.wait()
        }
        // This fixture's nativeTransfer is injected; no URL is loaded or passed to AVFoundation.
        let plan = try FoundationDownloadConversionPlan(
            quality: quality, duration: 1, sourceID: "fixture-source", audioStreamIndex: 0)
        let request = URLRequest(url: URL(string: "https://example.invalid/master.m3u8")!)
        return .init(
            request: request, authenticatedMasterURL: request.url!, expectedToken: "fixture-token",
            expectedDeviceID: "fixture-device", cleanupRequest: request, plan: plan,
            title: "Synthetic", artwork: nil)
    }

    private var tracks: [FoundationItem]
    private var fails = false
    private var playlistPageSize: Int?
    private var failingPlaylistOffset: Int?
    func setFailingPlaylistOffset(_ offset: Int?) { failingPlaylistOffset = offset }
    private var playlistGate: DownloadGate?
    private var permissionGate: DownloadGate?
    func setPermissionGate(_ gate: DownloadGate) { permissionGate = gate }
    private(set) var downloadSourceIDs: [String] = []
    private(set) var playlistOffsets: [Int] = []
    func setPlaylistPageSize(_ size: Int) { playlistPageSize = size }
    func setPlaylistGate(_ gate: DownloadGate) { playlistGate = gate }
    private var artwork: Data?
    private var artworkFails = false
    private var artworkGate: DownloadGate?
    private(set) var artworkPolicies: [Bool] = []
    private(set) var playbackRequests = 0
    func setArtwork(_ data: Data?) { artwork = data }
    func setArtworkFailure(_ value: Bool) { artworkFails = value }
    func setArtworkGate(_ gate: DownloadGate) { artworkGate = gate }
    func downloadArtwork(for item: FoundationItem, size: Int, allowsCellular: Bool) async throws
        -> Data?
    {
        guard item.kind == .album else { return nil }
        artworkPolicies.append(allowsCellular)
        if let gate = artworkGate {
            artworkGate = nil
            await gate.wait()
        }
        if artworkFails { throw FoundationLibraryError.unavailable }
        return artwork
    }
    init(tracks: [FoundationItem], preparesOfflinePlaylists: Bool = false) {
        self.tracks = tracks
        self.supportsOfflinePlaylistPreparation = preparesOfflinePlaylists
    }
    func setFailure(_ value: Bool) { fails = value }
    func setTracks(_ value: [FoundationItem]) { tracks = value }
    func albums(startIndex: Int) async throws -> FoundationPage {
        .init(items: [], nextStartIndex: nil)
    }
    func tracks(albumID: String, startIndex: Int) async throws -> FoundationPage {
        .init(items: tracks, nextStartIndex: nil)
    }
    func playlistEntries(id: String, startIndex: Int) async throws -> FoundationPlaylistPage {
        playlistOffsets.append(startIndex)
        if let gate = playlistGate {
            playlistGate = nil
            await gate.wait()
        }
        if fails || failingPlaylistOffset == startIndex { throw FoundationLibraryError.unavailable }
        let end = min(tracks.count, startIndex + (playlistPageSize ?? tracks.count))
        return .init(
            entries: tracks.enumerated().filter { $0.offset >= startIndex && $0.offset < end }.map {
                FoundationPlaylistEntry(
                    id: "\($0.offset)", mutationID: "\($0.offset)", item: $0.element)
            }, nextStartIndex: end < tracks.count ? end : nil)
    }
    func playlistPermissions(id: String) async throws -> FoundationPlaylistPermissions {
        if let gate = permissionGate {
            permissionGate = nil
            await gate.wait()
        }
        if fails { throw FoundationLibraryError.unavailable }
        return .init(name: "Synthetic playlist", canEdit: true, canDelete: true)
    }
    func playbackURL(for item: FoundationItem) async throws -> URL {
        playbackRequests += 1
        return URL(string: "https://example.invalid/stream")!
    }
    func downloadSource(for item: FoundationItem) async throws -> FoundationDownloadSource {
        downloadSourceIDs.append(item.id)
        var request = URLRequest(url: URL(string: "https://example.invalid/original")!)
        request.setValue("fixture-secret", forHTTPHeaderField: "Authorization")
        return FoundationDownloadSource(request: request, fileExtension: "mp3", expectedBytes: nil)
    }
}

nonisolated private final class NativeFirstCompletionProof: @unchecked Sendable {
    let parent: URL
    let target: URL
    private let lock = NSLock()
    private var parentGeneration = 1
    private var replaced = false
    private var failSnapshot = false
    private var mutateTarget = false
    private var targetGeneration = 1
    private var parentCount = 0
    private var packageCount = 0
    private var targetCount = 0
    var parentSnapshots: Int { lock.withLock { parentCount } }
    var packageSnapshots: Int { lock.withLock { packageCount } }
    var targetReads: Int { lock.withLock { targetCount } }
    init(directory: URL) throws {
        parent = directory.appendingPathComponent(
            "com.apple.UserManagedAssets.synthetic", isDirectory: true)
        target = parent.appendingPathComponent("asset.movpkg", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
    }
    func materialize() throws {
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        lock.withLock { parentGeneration = 2 }
    }
    func replaceParent() { lock.withLock { replaced = true } }
    func failPackageSnapshot() { lock.withLock { failSnapshot = true } }
    func changeTargetDuringSnapshot() { lock.withLock { mutateTarget = true } }
    private func values(file: String, generation: Int) -> [URLResourceKey: Any] {
        [
            .fileResourceIdentifierKey: NSString(string: file),
            .volumeIdentifierKey: NSString(string: "volume"),
            .generationIdentifierKey: NSNumber(value: generation), .isDirectoryKey: true,
            .isSymbolicLinkKey: false,
        ]
    }
    private func resources(_ url: URL) throws -> [URLResourceKey: Any] {
        if url == parent {
            return lock.withLock {
                values(file: replaced ? "replacement" : "parent", generation: parentGeneration)
            }
        }
        guard url == target else { throw FoundationDownloadError.cleanup }
        lock.withLock { targetCount += 1 }
        guard FileManager.default.fileExists(atPath: target.path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return lock.withLock { values(file: "package", generation: targetGeneration) }
    }
    private func snapshot(_ url: URL) throws -> Data {
        if url == parent {
            lock.withLock { parentCount += 1 }
            return Data("parent-pin".utf8)
        }
        guard url == target else { throw FoundationDownloadError.cleanup }
        let fails = lock.withLock { () -> Bool in
            packageCount += 1
            if mutateTarget { targetGeneration = 2 }
            return failSnapshot
        }
        if fails { throw CocoaError(.fileReadNoSuchFile) }
        return Data("package-pin".utf8)
    }
    private func embedded(_ data: Data) -> [URLResourceKey: Any]? {
        if data == Data("parent-pin".utf8) { return values(file: "parent", generation: 1) }
        if data == Data("package-pin".utf8) { return values(file: "package", generation: 1) }
        return nil
    }
    func announce(_ store: FoundationNativeAllocationStore, url: URL, task: Int) throws {
        try store.announce(
            url, taskIdentifier: task, snapshot: snapshot,
            namespaceProof: { $0 == self.target }, resources: resources, embedded: embedded)
    }
    func seal(_ store: FoundationNativeAllocationStore, url: URL, task: Int) throws {
        try store.sealAnnouncement(
            url, taskIdentifier: task, snapshot: snapshot,
            namespaceProof: { $0 == self.target }, resources: resources, embedded: embedded,
            prove: { $0.nativeURL == self.target && $0.bookmark == Data("package-pin".utf8) })
    }
}

nonisolated private final class NativeDownloadVerificationFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var isAvailable = false
    private var count = 0
    private var isFinished = false
    var available: Bool { lock.withLock { isAvailable } }
    var verifications: Int { lock.withLock { count } }
    var finished: Bool { lock.withLock { isFinished } }
    func makeAvailable() { lock.withLock { isAvailable = true } }
    func makeUnavailable() { lock.withLock { isAvailable = false } }
    func recordVerification() { lock.withLock { count += 1 } }
    func finish() { lock.withLock { isFinished = true } }
}

private actor OneShotDownloadGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    #if DEBUG
        private(set) var releasedAtForTesting: ContinuousClock.Instant?
    #endif
    private(set) var started = false

    func wait() async {
        started = true
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func waitForStart() async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !started && !Task.isCancelled && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return started && !Task.isCancelled
    }

    func resume() {
        released = true
        #if DEBUG
            if releasedAtForTesting == nil { releasedAtForTesting = .now }
        #endif
        continuation?.resume()
        continuation = nil
    }
}

private actor DownloadGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private(set) var started = false
    func wait() async {
        started = true
        guard !released else { return }
        await withCheckedContinuation { continuations.append($0) }
    }
    func waitForStart() async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !started && !Task.isCancelled && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return started && !Task.isCancelled
    }
    func resume() {
        released = true
        let pending = continuations
        continuations.removeAll()
        for continuation in pending { continuation.resume() }
    }
}

private actor DownloadProgressReporter {
    private var callback: (@Sendable (Int64, Int64?) -> Void)?
    func install(_ callback: @escaping @Sendable (Int64, Int64?) -> Void) {
        self.callback = callback
    }
    func report(_ bytes: Int64, _ total: Int64?) { callback?(bytes, total) }
}

#if DEBUG
    @MainActor
    private final class HostedArtworkVisibilityState: ObservableObject {
        struct Selection {
            let phase: UUID
            let active: Bool
        }
        @Published var selection = Selection(phase: UUID(), active: true)
        var active: Bool { selection.active }
        var phase: UUID { selection.phase }
        var image: Image?
        var images: [Image?] = []
        var completed: [UUID: Bool] = [:]
    }

    /// One-shot display-clock acknowledgement, armed only after an artwork task completes.
    /// It does not drive the artwork or change the test's existing bounded wait deadline.
    @MainActor
    private final class HostedArtworkFrameBoundary: NSObject {
        private var link: CADisplayLink?
        private var armedAt: CFTimeInterval = 0
        private var phase: UUID?
        private(set) var completed: UUID?

        #if os(macOS)
            func arm(_ phase: UUID, view: NSView) {
                invalidate()
                self.phase = phase
                armedAt = CACurrentMediaTime()
                link = view.displayLink(target: self, selector: #selector(frame(_:)))
                link?.add(to: .main, forMode: .common)
            }
        #else
            func arm(_ phase: UUID) {
                invalidate()
                self.phase = phase
                armedAt = CACurrentMediaTime()
                link = CADisplayLink(target: self, selector: #selector(frame(_:)))
                link?.add(to: .main, forMode: .common)
            }
        #endif

        @objc private func frame(_ sender: CADisplayLink) {
            // A callback already in flight when armed may describe the previous frame.
            guard sender.timestamp > armedAt else { return }
            completed = phase
            invalidate()
        }

        func invalidate() {
            link?.invalidate()
            link = nil
        }
    }

    @MainActor
    private struct HostedArtworkVisibilityView: View {
        @ObservedObject var state: HostedArtworkVisibilityState
        let item: FoundationItem
        let library: any FoundationLibrary

        var body: some View {
            FoundationCatalogArtwork(
                item: item, library: library, isActive: state.active, size: 144,
                loadedImage: Binding(
                    get: { state.image },
                    set: {
                        state.image = $0
                        state.images.append($0)
                    })
            )
            .environment(
                \.foundationArtworkTaskObservation,
                .init(phase: state.phase) { phase, active in state.completed[phase] = active })
        }
    }

    @MainActor
    private final class RecreatedArtworkState: ObservableObject {
        struct Frame { let image: Image? }
        struct LeafFrame {
            let lifetime: UUID
            let image: Image?
        }
        struct Selection {
            let incarnation: UUID
            let item: FoundationItem?
        }
        @Published var selection = Selection(incarnation: UUID(), item: nil)
        var incarnation: UUID {
            get { selection.incarnation }
            set { selection = Selection(incarnation: newValue, item: selection.item) }
        }
        func select(_ item: FoundationItem) {
            selection = Selection(incarnation: UUID(), item: item)
        }
        var firstFrames: [UUID: Frame] = [:]
        var renderedImages: [UUID: [Image?]] = [:]
        var leafFrames: [UUID: [LeafFrame]] = [:]
        var completed: [UUID: Bool] = [:]
    }

    @MainActor
    private struct RecreatedArtworkHost: View {
        @ObservedObject var state: RecreatedArtworkState
        let item: FoundationItem
        let library: any FoundationLibrary
        let gate: RecreatedArtworkReadGate

        var body: some View {
            let selection = state.selection
            FoundationCatalogArtwork(
                item: selection.item ?? item, library: library, isActive: true, size: 144
            )
            .environment(
                \.foundationArtworkTaskObservation,
                .init(
                    phase: selection.incarnation,
                    rendered: { phase, image in
                        if state.firstFrames[phase] == nil {
                            state.firstFrames[phase] = .init(image: image)
                        }
                        state.renderedImages[phase, default: []].append(image)
                    },
                    beforeLoad: { try await gate.wait() },
                    leafUpdated: { phase, lifetime, image in
                        state.leafFrames[phase, default: []].append(
                            .init(lifetime: lifetime, image: image))
                    }
                ) { phase, active in state.completed[phase] = active }
            )
            .id(selection.incarnation)
        }
    }

    private actor RecreatedArtworkReadGate {
        private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        private(set) var begun = 0
        private(set) var requests = 0
        var pending: Int { waiters.count }

        func recordGET() { requests += 1 }

        func wait() async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        waiters[id] = continuation
                        begun += 1
                    }
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
        }

        private func cancel(_ id: UUID) {
            waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
        }

        func release() {
            let pending = waiters.values
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

#endif

/// Real bounded fixture traversal with injected platform protection metadata. No native cache.
nonisolated private final class NativeProtectionFixture: @unchecked Sendable {
    enum Failure: Equatable { case ignored, throwAfterWrite, generation, cancel, completeReadback }
    let container: URL
    let root: URL
    let leaf: URL
    let outside: URL
    let package: FoundationNativeDownloadPackage
    var classes: [String: String] = [:]
    var writes: [String] = []
    var resolutions = 0
    var replaceBeforeWrite = false
    var failure: Failure?
    let rootIdentity: String
    let leafIdentity: String
    var mismatchCanonicalRoot = false
    var classAtMutationGate: String?
    var replaceRootAtResolution: Int?
    private(set) var leafReads = 0
    private var changed = false

    init(aliased: Bool = false) throws {
        container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let parent =
            aliased ? container.appendingPathComponent("alias", isDirectory: true) : container
        root = parent.appendingPathComponent("allocation", isDirectory: true)
        leaf = root.appendingPathComponent("synthetic")
        outside = container.appendingPathComponent("outside")
        package = FoundationNativeDownloadPackage(
            nativeURL: root, bookmark: Data("immutable-completed-proof".utf8),
            sessionIdentifier: "synthetic", namespaceBookmark: Data("immutable-parent".utf8))
        if aliased {
            let actual = container.appendingPathComponent("real", isDirectory: true)
            try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: actual)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: leaf)
        try Data([9]).write(to: outside)
        rootIdentity = try Self.canonicalPath(root)
        leafIdentity = try Self.canonicalPath(leaf)
        classes[rootIdentity] = "NSFileProtectionCompleteUntilFirstUserAuthentication"
        classes[leafIdentity] = "NSFileProtectionNone"
    }
    private static func canonicalPath(_ url: URL) throws -> String {
        let fresh = NSURL(fileURLWithPath: url.path)
        fresh.removeAllCachedResourceValues()
        guard
            let path = try fresh.resourceValues(forKeys: [.canonicalPathKey])[.canonicalPathKey]
                as? String, path.hasPrefix("/")
        else { throw FoundationDownloadError.nativeProtection }
        return path
    }
    func remove() { try? FileManager.default.removeItem(at: container) }
    func strengthen() throws {
        try FoundationNativeDownloadTransport.strengthenAllocationProtection(
            package,
            resolve: { package in
                self.resolutions += 1
                return package.bookmark == self.package.bookmark ? self.root : nil
            },
            resources: { url in
                let identity = try Self.canonicalPath(url)
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                let type = attrs[.type] as? FileAttributeType
                if identity == self.leafIdentity {
                    self.leafReads += 1
                    if self.leafReads == 2, let changed = self.classAtMutationGate {
                        self.classes[identity] = changed
                    }
                }
                let replacement =
                    (self.replaceBeforeWrite && self.leafReads > 1 && identity == self.leafIdentity)
                    || (self.replaceRootAtResolution.map { self.resolutions >= $0 } == true
                        && identity == self.rootIdentity)
                    || (self.mismatchCanonicalRoot && url.path == self.rootIdentity)
                // Use actual resource/volume identity for both raw and canonical aliases.
                // Only the deliberate replacement and generation-failure seams alter it.
                var values = try FoundationManagedPackageMetadata.resources(url)
                if replacement { values[.fileResourceIdentifierKey] = "replacement" as NSString }
                values[.generationIdentifierKey] = NSNumber(
                    value: self.changed && identity == self.leafIdentity ? 2 : 1)
                values[.isDirectoryKey] = type == .typeDirectory
                values[.isRegularFileKey] = type == .typeRegular
                values[.isSymbolicLinkKey] = type == .typeSymbolicLink
                return values
            },
            protection: { self.classes[try Self.canonicalPath($0)] },
            setProtection: { url in
                self.writes.append(url.path)
                if self.failure != .ignored {
                    self.classes[try Self.canonicalPath(url)] =
                        "NSFileProtectionCompleteUntilFirstUserAuthentication"
                }
                if self.failure == .completeReadback {
                    self.classes[try Self.canonicalPath(url)] =
                        "NSFileProtectionComplete"
                }
                if self.failure == .throwAfterWrite { throw CocoaError(.fileWriteUnknown) }
                if self.failure == .generation { self.changed = true }
                if self.failure == .cancel { withUnsafeCurrentTask { $0?.cancel() } }
            })
    }
}

private actor DownloadTransferWitness {
    private(set) var count = 0
    func record() { count += 1 }
}

private actor DownloadFixtureRootRetention {
    private(set) var isRetained = false
    func retain() { isRetained = true }
}

#if os(macOS)
    private nonisolated enum ActualStoragePressureFixture {
        struct Snapshot: Sendable {
            let capacity: UInt64
            let available: UInt64
            let device: Int32
            let apfs: Bool
        }
        struct Fill: Sendable {
            let bytes: Int
            let errno: Int32
            let milliseconds: Int
        }
        final class WriteEvidence: @unchecked Sendable {
            private let lock = NSLock()
            private var observed = false
            var outOfSpace: Bool { lock.withLock { observed } }
            func record(_ error: Error) { lock.withLock { observed = isOutOfSpace(error) } }
        }
        static func isOutOfSpace(_ error: Error) -> Bool {
            var current = error as NSError
            for _ in 0..<4 {
                if current.domain == NSPOSIXErrorDomain && current.code == Int(ENOSPC) {
                    return true
                }
                if current.domain == NSCocoaErrorDomain
                    && current.code == NSFileWriteOutOfSpaceError
                {
                    return true
                }
                guard let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError else {
                    break
                }
                current = underlying
            }
            return false
        }
        static func snapshot(_ url: URL) throws -> Snapshot {
            var info = statfs()
            guard url.path.withCString({ statfs($0, &info) }) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            let apfs = withUnsafePointer(to: &info.f_fstypename) {
                $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) == "apfs" }
            }
            return Snapshot(
                capacity: UInt64(info.f_blocks) * UInt64(info.f_bsize),
                available: UInt64(max(0, info.f_bavail)) * UInt64(info.f_bsize),
                device: info.f_fsid.val.0, apfs: apfs)
        }
        static func fill(_ url: URL) throws -> Fill {
            let start = ContinuousClock.now
            let deadline = start.advanced(by: .seconds(60))
            let descriptor = url.path.withCString {
                open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            }
            guard descriptor >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            defer { close(descriptor) }
            let block = [UInt8](repeating: 0xa7, count: 1_024 * 1_024)
            var total = 0
            var size = block.count
            while ContinuousClock.now < deadline, total + size <= 128 * 1_024 * 1_024 {
                try Task.checkCancellation()
                let written = block.withUnsafeBytes { write(descriptor, $0.baseAddress!, size) }
                if written > 0 {
                    total += written
                    continue
                }
                let code = errno
                if written < 0 && code == EINTR { continue }
                if written < 0 && code == ENOSPC {
                    if size > 4_096 {
                        size = 4_096
                        continue
                    }
                    let elapsed = start.duration(to: .now).components
                    return Fill(
                        bytes: total, errno: code,
                        milliseconds: Int(
                            elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000))
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
    }
#endif

#if os(iOS) && !targetEnvironment(simulator)
    private nonisolated enum PhysicalIOSStoragePressure {
        struct Snapshot: Sendable {
            let capacity: UInt64
            let available: UInt64
        }
        struct Fill: Sendable {
            let bytes: UInt64
            let code: Int32
            let milliseconds: Int
        }
        static func machine() -> String {
            var size = 0
            guard sysctlbyname("hw.machine", nil, &size, nil, 0) == 0, size > 0, size < 256 else {
                return ""
            }
            var buffer = [CChar](repeating: 0, count: size)
            guard
                buffer.withUnsafeMutableBytes({
                    sysctlbyname("hw.machine", $0.baseAddress, &size, nil, 0)
                }) == 0
            else { return "" }
            return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        }
        static func snapshot() throws -> Snapshot {
            var info = statfs()
            guard NSHomeDirectory().withCString({ statfs($0, &info) }) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            return Snapshot(
                capacity: UInt64(info.f_blocks) * UInt64(info.f_bsize),
                available: UInt64(max(0, info.f_bavail)) * UInt64(info.f_bsize))
        }
        static func report(
            stage: String, snapshot: Snapshot, bytes: UInt64 = 0, error: Int32 = 0,
            milliseconds: Int = 0, writeCeilingBytes: UInt64 = 0,
            requestedCeilingBytes: UInt64 = 0
        ) {
            var fields: [String: Any] = [
                "stage": stage, "capacityBytes": snapshot.capacity,
                "availableBytes": snapshot.available, "writtenBytes": bytes, "errno": error,
                "milliseconds": milliseconds, "pid": getpid(),
            ]
            if writeCeilingBytes > 0 {
                fields["writeCeilingBytes"] = writeCeilingBytes
                fields["requestedCeilingBytes"] = requestedCeilingBytes
                fields["reclamationAllowanceBytes"] = 2 * 1_024 * 1_024 * 1_024
            }
            if let data = try? JSONSerialization.data(
                withJSONObject: fields, options: [.sortedKeys]),
                let text = String(data: data, encoding: .utf8)
            {
                let line = Data(("VELACANTO_PHYSICAL_PRESSURE " + text + "\n").utf8)
                line.withUnsafeBytes { buffer in
                    _ = write(STDOUT_FILENO, buffer.baseAddress, buffer.count)
                }
            }
        }
        static func fill(_ descriptor: Int32, ceiling: UInt64) throws -> Fill {
            let start = ContinuousClock.now
            // The measured spare device has about 95 GB free. This bounds one
            // capacity workload; it is not a playback or latency acceptance threshold.
            let deadline = start.advanced(by: .seconds(600))
            var nextProgress = start.advanced(by: .seconds(10))
            let block = [UInt8](repeating: 0xa7, count: 1_024 * 1_024)
            var written: UInt64 = 0
            var size = block.count
            while ContinuousClock.now < deadline, written + UInt64(size) <= ceiling {
                try Task.checkCancellation()
                let count = block.withUnsafeBytes { write(descriptor, $0.baseAddress!, size) }
                if count > 0 {
                    written += UInt64(count)
                    let now = ContinuousClock.now
                    if now >= nextProgress {
                        let elapsed = start.duration(to: now).components
                        report(
                            stage: "filling", snapshot: try snapshot(), bytes: written,
                            milliseconds: Int(
                                elapsed.seconds * 1_000 + elapsed.attoseconds
                                    / 1_000_000_000_000_000))
                        nextProgress = now.advanced(by: .seconds(10))
                    }
                    continue
                }
                let code = errno
                if count < 0 && code == EINTR { continue }
                if count < 0 && code == ENOSPC {
                    if size > 4_096 {
                        size = 4_096
                        continue
                    }
                    let elapsed = start.duration(to: .now).components
                    return Fill(
                        bytes: written, code: code,
                        milliseconds: Int(
                            elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000))
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
    }
#endif

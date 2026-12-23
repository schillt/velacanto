import AVFoundation
import Combine
import Foundation
import XCTest

@testable import VelacantoFoundation

@MainActor
final class FoundationOfflinePolicyTests: XCTestCase {
    private func waitForRetry(_ task: Task<Void, Never>, connectivity: FoundationConnectivity)
        async -> Bool
    {
        let finished = XCTestExpectation(description: "connectivity retry returned")
        let observer = Task {
            await task.value
            finished.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            task.cancel()
            connectivity.invalidate()
            observer.cancel()
            XCTFail("Connectivity retry did not return within 5 seconds")
            return false
        }
        return true
    }
    func testOfflineModePersistsWithoutChangingCellularPolicies() throws {
        let name = "FoundationOfflineModeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        XCTAssertFalse(preferences.offlineMode)
        preferences.setOfflineMode(true)
        let restored = FoundationPlaybackPreferences(defaults: defaults)
        XCTAssertTrue(restored.offlineMode)
        XCTAssertTrue(restored.allowsCellularStreaming)
        XCTAssertFalse(restored.allowsCellularDownloads)
        defaults.set(false, forKey: FoundationPlaybackPreferences.offlineModeKey)
        restored.refresh()
        XCTAssertFalse(restored.offlineMode)
    }

    func testManualOfflineModeBlocksRetryAndSurvivesPathRecovery() async {
        let connectivity = FoundationConnectivity(offlineMode: true, monitorConnectivity: false) {
            XCTFail("Manual Offline Mode must not contact the server")
        }
        connectivity.update(status: .available, wifiOrWired: true, cellular: false)
        XCTAssertEqual(connectivity.status, .available)
        XCTAssertTrue(connectivity.localOnly)
        XCTAssertFalse(connectivity.isConnected)
        XCTAssertFalse(connectivity.hasConnectionIssue)
        await connectivity.retryOnline()
        XCTAssertEqual(connectivity.successfulRetryRevision, 0)
        connectivity.setOfflineMode(false)
        XCTAssertFalse(connectivity.localOnly)
        XCTAssertTrue(connectivity.isConnected)
    }

    func testManualOfflineModeRejectsLateOnlineRetryPublication() async {
        let started = XCTestExpectation(description: "retry began")
        let (release, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let connectivity = FoundationConnectivity(monitorConnectivity: false) {
            started.fulfill()
            for await _ in release { break }
        }
        connectivity.update(status: .available, wifiOrWired: true, cellular: false)
        let retry = Task { await connectivity.retryOnline() }
        guard await XCTWaiter.fulfillment(of: [started], timeout: 2) == .completed else {
            retry.cancel()
            connectivity.invalidate()
            continuation.finish()
            XCTFail("Connectivity retry did not begin within 2 seconds")
            return
        }
        connectivity.setOfflineMode(true)
        continuation.yield(())
        continuation.finish()
        guard await waitForRetry(retry, connectivity: connectivity) else { return }
        XCTAssertTrue(connectivity.localOnly)
        XCTAssertFalse(connectivity.isConnected)
        XCTAssertEqual(connectivity.successfulRetryRevision, 0)
        connectivity.setOfflineMode(false)
        XCTAssertTrue(connectivity.isConnected)
    }

    func testScalarPreferencesPreserveDefaultsAndIndependentExternalChanges() throws {
        let name = "FoundationPolicyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        XCTAssertTrue(preferences.allowsCellularStreaming)
        XCTAssertFalse(preferences.allowsCellularDownloads)
        preferences.setAllowsCellularDownloads(true)
        XCTAssertTrue(preferences.allowsCellularStreaming)
        defaults.set(false, forKey: FoundationPlaybackPreferences.streamingCellularKey)
        preferences.refresh()
        XCTAssertFalse(preferences.allowsCellularStreaming)
        XCTAssertTrue(preferences.allowsCellularDownloads)
        preferences.setAllowsCellularDownloads(false)
        let restored = FoundationPlaybackPreferences(defaults: defaults)
        XCTAssertFalse(restored.allowsCellularStreaming)
        XCTAssertFalse(restored.allowsCellularDownloads)
    }

    func testStreamingProfilesMigrateValidLegacyWithoutChangingItsValue() throws {
        let name = "FoundationStreamingMigrationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        for quality in FoundationStreamingQuality.allCases {
            defaults.removePersistentDomain(forName: name)
            defaults.set(
                quality.rawValue, forKey: FoundationPlaybackPreferences.streamingQualityKey)
            let preferences = FoundationPlaybackPreferences(defaults: defaults)
            XCTAssertEqual(preferences.streamingWiFiQuality, quality)
            XCTAssertEqual(preferences.streamingCellularQuality, quality)
            XCTAssertEqual(
                defaults.string(forKey: FoundationPlaybackPreferences.streamingQualityKey),
                quality.rawValue)
            preferences.setStreamingWiFiQuality(.aac128)
            XCTAssertEqual(preferences.streamingCellularQuality, quality)
            let restored = FoundationPlaybackPreferences(defaults: defaults)
            XCTAssertEqual(restored.streamingWiFiQuality, .aac128)
            XCTAssertEqual(restored.streamingCellularQuality, quality)
        }
    }

    func testStreamingProfilesPreserveNewValuesAndUseDeterministicFallbacks() throws {
        let name = "FoundationStreamingProfileTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        for legacy in ["", "invalid", "hlsAAC"] {
            defaults.removePersistentDomain(forName: name)
            defaults.set(legacy, forKey: FoundationPlaybackPreferences.streamingQualityKey)
            let fresh = FoundationPlaybackPreferences(defaults: defaults)
            XCTAssertEqual(fresh.streamingWiFiQuality, .original)
            XCTAssertEqual(fresh.streamingCellularQuality, .auto)
        }
        defaults.removePersistentDomain(forName: name)
        defaults.set("aac192", forKey: FoundationPlaybackPreferences.streamingQualityKey)
        defaults.set("aac320", forKey: FoundationPlaybackPreferences.streamingWiFiQualityKey)
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        XCTAssertEqual(preferences.streamingWiFiQuality, .aac320)
        XCTAssertEqual(preferences.streamingCellularQuality, .aac192)
        defaults.set("original", forKey: FoundationPlaybackPreferences.streamingQualityKey)
        preferences.refresh()
        XCTAssertEqual(preferences.streamingWiFiQuality, .aac320)
        XCTAssertEqual(preferences.streamingCellularQuality, .aac192)
        defaults.set("invalid", forKey: FoundationPlaybackPreferences.streamingWiFiQualityKey)
        defaults.set("invalid", forKey: FoundationPlaybackPreferences.streamingCellularQualityKey)
        preferences.refresh()
        XCTAssertEqual(preferences.streamingWiFiQuality, .original)
        XCTAssertEqual(preferences.streamingCellularQuality, .auto)
        let restored = FoundationPlaybackPreferences(defaults: defaults)
        XCTAssertEqual(restored.streamingWiFiQuality, .original)
        XCTAssertEqual(restored.streamingCellularQuality, .auto)
        XCTAssertTrue(preferences.allowsCellularStreaming)
        XCTAssertFalse(preferences.allowsCellularDownloads)
    }

    func testAutoUsesExistingPathSnapshotAndIndependentConnectionProfiles() throws {
        let name = "FoundationAutoQualityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        let connectivity = FoundationConnectivity(monitorConnectivity: false, retry: {})
        defer { connectivity.invalidate() }
        let unknown = connectivity.streamingPath
        XCTAssertEqual(preferences.resolvedStreamingProfile(for: unknown), .aac192)
        connectivity.update(status: .available, wifiOrWired: true, cellular: false)
        let unmetered = connectivity.streamingPath
        XCTAssertEqual(preferences.resolvedStreamingProfile(for: unmetered), .original)
        preferences.setStreamingWiFiQuality(.auto)
        connectivity.update(
            status: .available, wifiOrWired: true, cellular: false, expensive: true)
        XCTAssertEqual(
            preferences.resolvedStreamingProfile(for: connectivity.streamingPath), .aac192)
        connectivity.update(
            status: .available, wifiOrWired: true, cellular: false, constrained: true)
        XCTAssertEqual(
            preferences.resolvedStreamingProfile(for: connectivity.streamingPath), .aac128)
        XCTAssertEqual(FoundationStreamingQuality.auto.resolved(for: unmetered), .original)
        preferences.setStreamingWiFiQuality(.aac320)
        preferences.setStreamingCellularQuality(.aac128)
        XCTAssertEqual(preferences.resolvedStreamingProfile(for: unmetered), .aac320)
        XCTAssertEqual(preferences.resolvedStreamingProfile(for: unknown), .aac128)
        connectivity.update(status: .available, wifiOrWired: true, cellular: true)
        XCTAssertEqual(
            preferences.resolvedStreamingProfile(for: connectivity.streamingPath), .aac128)
        connectivity.update(status: .connecting, wifiOrWired: true, cellular: false)
        XCTAssertEqual(
            preferences.resolvedStreamingProfile(for: connectivity.streamingPath), .aac128)
        connectivity.update(status: .available, wifiOrWired: false, cellular: true)
        XCTAssertEqual(
            preferences.resolvedStreamingProfile(for: connectivity.streamingPath), .aac128)
        for quality in FoundationStreamingQuality.allCases {
            preferences.setStreamingWiFiQuality(quality)
            preferences.setStreamingCellularQuality(quality)
            XCTAssertEqual(
                preferences.resolvedStreamingProfile(for: unmetered),
                quality.resolved(for: unmetered))
            XCTAssertEqual(
                preferences.resolvedStreamingProfile(for: unknown), quality.resolved(for: unknown))
            let restored = FoundationPlaybackPreferences(defaults: defaults)
            XCTAssertEqual(restored.streamingWiFiQuality, quality)
            XCTAssertEqual(restored.streamingCellularQuality, quality)
        }
    }

    func testExternalStreamingSettingsRefreshKeepsProfilesIndependent() throws {
        let name = "FoundationExternalStreamingSettings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("aac192", forKey: FoundationPlaybackPreferences.streamingQualityKey)
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        defaults.set("auto", forKey: FoundationPlaybackPreferences.streamingWiFiQualityKey)
        preferences.refresh()
        XCTAssertEqual(preferences.streamingWiFiQuality, .auto)
        XCTAssertEqual(preferences.streamingCellularQuality, .aac192)
        defaults.set("aac128", forKey: FoundationPlaybackPreferences.streamingCellularQualityKey)
        preferences.refresh()
        XCTAssertEqual(preferences.streamingWiFiQuality, .auto)
        XCTAssertEqual(preferences.streamingCellularQuality, .aac128)
        let restored = FoundationPlaybackPreferences(defaults: defaults)
        XCTAssertEqual(restored.streamingWiFiQuality, .auto)
        XCTAssertEqual(restored.streamingCellularQuality, .aac128)
        XCTAssertEqual(
            defaults.string(forKey: FoundationPlaybackPreferences.streamingQualityKey), "aac192")
        preferences.refresh()
        XCTAssertEqual(preferences.streamingWiFiQuality, .auto)
        XCTAssertEqual(preferences.streamingCellularQuality, .aac128)
    }

    func testProductionStreamingQualityHonorsPlatformBoundary() throws {
        let name = "FoundationProductionQualityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = FoundationPlaybackPreferences(defaults: defaults)
        let wifi = FoundationStreamingPath(isAvailable: true, usesWiFiOrWired: true)
        let cellular = FoundationStreamingPath(isAvailable: true, usesCellular: true)
        for quality in [FoundationStreamingQuality.auto, .aac128] {
            preferences.setStreamingWiFiQuality(quality)
            preferences.setStreamingCellularQuality(quality)
            #if os(macOS)
                XCTAssertEqual(preferences.resolvedStreamingQuality(for: wifi), .original)
                XCTAssertEqual(preferences.resolvedStreamingQuality(for: cellular), .original)
            #else
                XCTAssertEqual(
                    preferences.resolvedStreamingQuality(for: wifi), quality.resolved(for: wifi))
                XCTAssertEqual(
                    preferences.resolvedStreamingQuality(for: cellular),
                    quality.resolved(for: cellular))
            #endif
        }
    }

    func testAutoCostObservationDoesNotDiscardSuccessfulExplicitRetry() async {
        let started = XCTestExpectation(description: "explicit retry started")
        let (release, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let connectivity = FoundationConnectivity(monitorConnectivity: false) {
            started.fulfill()
            for await _ in release { break }
        }
        connectivity.update(status: .available, wifiOrWired: true, cellular: false)
        let retry = Task { await connectivity.retryOnline() }
        guard await XCTWaiter.fulfillment(of: [started], timeout: 2) == .completed else {
            retry.cancel()
            connectivity.invalidate()
            continuation.finish()
            XCTFail("Connectivity retry did not begin within 2 seconds")
            return
        }
        connectivity.update(
            status: .available, wifiOrWired: true, cellular: false,
            expensive: true, constrained: true)
        XCTAssertEqual(
            FoundationStreamingQuality.auto.resolved(for: connectivity.streamingPath), .aac128)
        continuation.yield(())
        continuation.finish()
        guard await waitForRetry(retry, connectivity: connectivity) else { return }
        XCTAssertEqual(connectivity.successfulRetryRevision, 1)
        XCTAssertFalse(connectivity.isRetrying)
        connectivity.invalidate()
        XCTAssertEqual(connectivity.streamingPath, FoundationStreamingPath())
    }

    func testAdvisoryUnavailablePathAllowsSuccessfulExplicitRetryOverride() async {
        let connectivity = FoundationConnectivity(
            monitorConnectivity: false, settleDuration: .zero, retry: {})
        connectivity.update(status: .unavailable, wifiOrWired: false, cellular: false)
        let offline = expectation(description: "settled unavailable")
        let subscription = connectivity.$localOnly.filter { $0 }.prefix(1).sink { _ in
            offline.fulfill()
        }
        await fulfillment(of: [offline], timeout: 2)
        XCTAssertTrue(connectivity.localOnly)
        await connectivity.retryOnline()
        XCTAssertFalse(connectivity.localOnly)
        XCTAssertTrue(connectivity.isConnected)
        // An identical stale observation must not defeat a real request success.
        connectivity.update(status: .unavailable, wifiOrWired: false, cellular: false)
        XCTAssertFalse(connectivity.localOnly)
        withExtendedLifetime(subscription) {}
        connectivity.invalidate()
    }

    func testRequiresConnectionAndServerFailureNeverClaimRadioDisconnection() async {
        let connectivity = FoundationConnectivity(monitorConnectivity: false) {
            throw URLError(.timedOut)
        }
        connectivity.update(status: .connecting, wifiOrWired: false, cellular: false)
        XCTAssertFalse(connectivity.localOnly)
        connectivity.update(status: .available, wifiOrWired: true, cellular: false)
        await connectivity.retryOnline()
        XCTAssertFalse(connectivity.localOnly)
        XCTAssertTrue(connectivity.isConnected)
        XCTAssertEqual(
            connectivity.statusMessage,
            "Server unavailable. Downloaded music is in Library.")
        connectivity.invalidate()
    }

    func testRestoredPathCancelsPendingOfflineTransition() async {
        let connectivity = FoundationConnectivity(
            monitorConnectivity: false, settleDuration: .milliseconds(10), retry: {})
        connectivity.update(status: .unavailable, wifiOrWired: false, cellular: false)
        connectivity.update(status: .available, wifiOrWired: false, cellular: true)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(connectivity.localOnly)
        XCTAssertTrue(connectivity.isConnected)
        XCTAssertTrue(connectivity.usesCellular)
        connectivity.invalidate()
    }
    func testExplicitRetryRefreshesContentEvenWhilePathRemainsAvailable() async {
        let connectivity = FoundationConnectivity(monitorConnectivity: false, retry: {})
        connectivity.update(status: .available, wifiOrWired: true, cellular: false)
        XCTAssertFalse(connectivity.hasConnectionIssue)
        await connectivity.retryOnline()
        XCTAssertEqual(connectivity.successfulRetryRevision, 1)
        await connectivity.retryOnline()
        XCTAssertEqual(connectivity.successfulRetryRevision, 2)
        XCTAssertFalse(connectivity.hasConnectionIssue)
        connectivity.invalidate()
    }

    func testFailedAndCancelledRetryDoNotSignalContentRefresh() async {
        let failed = FoundationConnectivity(monitorConnectivity: false) {
            throw URLError(.notConnectedToInternet)
        }
        failed.update(status: .available, wifiOrWired: true, cellular: false)
        await failed.retryOnline()
        XCTAssertTrue(failed.hasConnectionIssue)
        XCTAssertEqual(failed.successfulRetryRevision, 0)
        XCTAssertFalse(failed.localOnly)
        let cancelled = FoundationConnectivity(monitorConnectivity: false) {
            throw CancellationError()
        }
        cancelled.update(status: .available, wifiOrWired: true, cellular: false)
        await cancelled.retryOnline()
        XCTAssertFalse(cancelled.hasConnectionIssue)
        XCTAssertEqual(cancelled.successfulRetryRevision, 0)
        failed.invalidate()
        cancelled.invalidate()
    }

    func testRetryDistinguishesAuthenticationSecurityAndTransportFailures() async {
        let cases: [(any Error, String, String, String)] = [
            (
                FoundationLibraryError.authentication,
                "Sign in again or check your account permissions. Downloaded music is in Library.",
                "Account Access Needed", "person.crop.circle.badge.exclamationmark"
            ),
            (
                FoundationLibraryError.secureConnection,
                "A secure connection could not be established. Check the server address and connection. Downloaded music is in Library.",
                "Secure Connection Failed", "lock.shield"
            ),
            (
                URLError(.serverCertificateUntrusted),
                "A secure connection could not be established. Check the server address and connection. Downloaded music is in Library.",
                "Secure Connection Failed", "lock.shield"
            ),
            (
                FoundationLibraryError.unavailable,
                "Server unavailable. Downloaded music is in Library.", "No Connection",
                "wifi.exclamationmark"
            ),
            (
                URLError(.timedOut), "Server unavailable. Downloaded music is in Library.",
                "No Connection", "wifi.exclamationmark"
            ),
        ]
        for (failure, message, title, symbol) in cases {
            let connectivity = FoundationConnectivity(monitorConnectivity: false) { throw failure }
            defer { connectivity.invalidate() }
            connectivity.update(status: .available, wifiOrWired: true, cellular: false)
            await connectivity.retryOnline()
            XCTAssertEqual(connectivity.statusMessage, message)
            XCTAssertEqual(connectivity.retryFailure, FoundationLibraryError.category(failure))
            XCTAssertEqual(connectivity.recoveryTitle, title)
            XCTAssertEqual(connectivity.recoverySymbol, symbol)
            XCTAssertEqual(
                connectivity.status, .available, "A server response is not a radio disconnection")
            XCTAssertFalse(connectivity.localOnly)
            XCTAssertFalse(connectivity.offlineMode)
            XCTAssertFalse(connectivity.isRetrying)
            XCTAssertEqual(connectivity.successfulRetryRevision, 0)
        }
    }

    func testNormalizedRetryCancellationDoesNotBecomeServerFailure() async {
        let failures: [any Error] = [
            CancellationError(), FoundationLibraryError.cancelled, URLError(.cancelled),
        ]
        for failure in failures {
            let connectivity = FoundationConnectivity(monitorConnectivity: false) { throw failure }
            defer { connectivity.invalidate() }
            connectivity.update(status: .available, wifiOrWired: true, cellular: false)
            await connectivity.retryOnline()
            XCTAssertNil(connectivity.statusMessage)
            XCTAssertNil(connectivity.retryFailure)
            XCTAssertFalse(connectivity.hasConnectionIssue)
            XCTAssertFalse(connectivity.isRetrying)
            XCTAssertEqual(connectivity.successfulRetryRevision, 0)
        }
    }

    func testCancelledRetryCallerRejectsLateSuccessAndFailure() async {
        let untouched = FoundationConnectivity(monitorConnectivity: false) {
            XCTFail("An already-cancelled caller must not contact the server")
        }
        defer { untouched.invalidate() }
        let cancelledBeforeEntry = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await untouched.retryOnline()
        }
        guard await waitForRetry(cancelledBeforeEntry, connectivity: untouched) else { return }
        XCTAssertFalse(untouched.isRetrying)
        XCTAssertNil(untouched.retryFailure)
        XCTAssertEqual(untouched.successfulRetryRevision, 0)
        for returnsFailure in [false, true] {
            let started = XCTestExpectation(description: "cancelled retry entered")
            let (release, continuation) = AsyncStream<Void>.makeStream()
            defer { continuation.finish() }
            let connectivity = FoundationConnectivity(monitorConnectivity: false) {
                started.fulfill()
                // A cancellation-aware wait can return normally rather than throw.
                for await _ in release { break }
                if returnsFailure { throw FoundationLibraryError.authentication }
            }
            defer { connectivity.invalidate() }
            connectivity.update(status: .available, wifiOrWired: true, cellular: false)
            let task = Task { await connectivity.retryOnline() }
            guard await XCTWaiter.fulfillment(of: [started], timeout: 2) == .completed else {
                task.cancel()
                continuation.finish()
                _ = await waitForRetry(task, connectivity: connectivity)
                XCTFail("Cancelled retry did not enter its bounded wait")
                return
            }
            task.cancel()
            continuation.yield(())
            continuation.finish()
            guard await waitForRetry(task, connectivity: connectivity) else { return }
            XCTAssertNil(connectivity.statusMessage)
            XCTAssertNil(connectivity.retryFailure)
            XCTAssertEqual(connectivity.successfulRetryRevision, 0)
            XCTAssertFalse(connectivity.isRetrying)
            XCTAssertFalse(connectivity.localOnly)
        }
    }

    func testSuccessfulExplicitRetryClearsTypedFailureAndRestoresNotice() async {
        let attempts = RetryAttempts()
        let connectivity = FoundationConnectivity(monitorConnectivity: false) {
            if await attempts.next() == 1 { throw FoundationLibraryError.authentication }
        }
        defer { connectivity.invalidate() }
        connectivity.update(status: .available, wifiOrWired: true, cellular: false)
        await connectivity.retryOnline()
        XCTAssertEqual(connectivity.retryFailure, .authentication)
        XCTAssertEqual(connectivity.recoveryTitle, "Account Access Needed")
        XCTAssertEqual(connectivity.successfulRetryRevision, 0)
        await connectivity.retryOnline()
        XCTAssertNil(connectivity.retryFailure)
        XCTAssertNil(connectivity.statusMessage)
        XCTAssertEqual(connectivity.recoveryTitle, "No Connection")
        XCTAssertEqual(connectivity.recoverySymbol, "wifi.exclamationmark")
        XCTAssertFalse(connectivity.hasConnectionIssue)
        XCTAssertEqual(connectivity.successfulRetryRevision, 1)
        let count = await attempts.count
        XCTAssertEqual(count, 2, "Only the two explicit calls may contact the retry seam")
    }

    private actor RetryAttempts {
        private(set) var count = 0
        func next() -> Int {
            count += 1
            return count
        }
    }

}

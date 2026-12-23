#!/usr/bin/env python3
"""Exercise the real build.sh result verifier against synthetic xcresult trees."""
import json
import pathlib
import subprocess
import sys
import tempfile

root = pathlib.Path(__file__).resolve().parent.parent
build = (root / "scripts" / "build.sh").read_text(encoding="utf-8")
marker = "<<'PYTHON'\n"
program = build.split(marker, 1)[1].split("\nPYTHON\n", 1)[0]
prefix = program.split("seen = {}", 1)[0]

with tempfile.TemporaryDirectory(prefix="velacanto-inventory-") as directory:
    result = pathlib.Path(directory) / "synthetic.json"
    result.write_text('{"testNodes": []}', encoding="utf-8")
    for platform in ("macos", "ios"):
        namespace = {"__name__": "__main__"}
        previous = sys.argv
        try:
            sys.argv = ["verifier", str(result), platform]
            exec(compile(prefix, "build.sh verifier", "exec"), namespace)
        finally:
            sys.argv = previous
        expected = sorted(namespace["expected"])
        critical_genre_demand_tests = {
            "FoundationPrimaryGenresTests/testGenreDemandCoalescesWindowsAndRetainsSavedIndexOnFailure",
            "FoundationPrimaryGenresTests/testGenreDemandDetectsChangedThirdTagWhenPreviousPrimaryChoicesMatch",
            "FoundationPrimaryGenresTests/testGenreDemandLegacyRecordUpgradesOnceAndMalformedCursorRetainsPreviousIndex",
            "FoundationPrimaryGenresTests/testGenreDemandOfflineAndLibrarySwitchRejectLateProbe",
            "FoundationPrimaryGenresTests/testGenreDemandRebuildsSameVersionChangedTotalFromReceivedFirstPage",
            "FoundationPrimaryGenresTests/testGenreDemandRecoversMissingIndexAndHonorsCancellation",
            "FoundationPrimaryGenresTests/testGenreDemandExplainsIncompleteCensusWithoutPublishingOrLeakingMetadata",
            "FoundationPrimaryGenresTests/testCaseOnlyGenreNamesChooseStableSpellingAndKeepRawFreshnessEvidence",
            "FoundationPrimaryGenresTests/testGenreAliasesWithinSongAndAcrossPagesUseOneScopedSummaryAndStableRefresh",
            "FoundationPrimaryGenresTests/testGenreSummaryRejectsMissingDuplicateWrongKindAndIncompleteAuthority",
            "FoundationPrimaryGenresTests/testGenreDemandReusesCurrentRecordAndRotatesChecksAcrossPages",
        }
        assert critical_genre_demand_tests == namespace["genre_demand_required"], "genre demand inventory drifted"
        critical_search_tests = {
            "FoundationCatalogSourceTests/testEmptySearchSeedCanContinueFallbackToFirstMatch",
            "FoundationCatalogSourceTests/testFallbackFailureKeepsCursorForExplicitRetry",
            "FoundationCatalogSourceTests/testRetiredFallbackCannotPublishLatePage",
            "FoundationCatalogSourceTests/testSearchFallbackContinuationOwnsItsCursorAndRetainsProviderRows",
            "FoundationComposedCatalogModelTests/testCappedSearchSourceRoundTripCannotExposeAnotherRead",
            "FoundationComposedCatalogModelTests/testLocalFirstSearchFindsOnlyIndexedMatchWithoutRemoteRead",
            "FoundationComposedCatalogModelTests/testSearchFilterRoundTripPreservesSeedCoverage",
            "FoundationComposedCatalogModelTests/testSearchFilterSuspensionDrainsAndRejectsLateFallbackThenRetriesSameCursor",
            "FoundationComposedCatalogModelTests/testSearchSourceRoundTripRetainsContinuedRowsAndCursorWithoutReads",
            "FoundationSearchResolverTests/testEmptyCategoryContinuationEntryVisibility",
            "FoundationSearchResolverTests/testRankingKeepsFirstOccurrenceAndBreaksFoldedTitleTiesByKindAndID",
            "FoundationSearchResolverTests/testEmptyOriginalSeedWithoutFallbackContinuesExplicitly",
            "FoundationSearchResolverTests/testNativeEmptyFallbackSeedMakesOneExplicitReadAndClearsNotice",
            "FoundationSearchResolverTests/testNativeFilteredPageRetainsContinuationWithoutWalking",
            "FoundationSearchResolverTests/testNativeOriginalAndFallbackCursorsRetryIndependently",
            "FoundationSearchResolverTests/testNativeRetirementRejectsLateFallbackResult",
        }
        assert critical_search_tests == namespace["search_required"], "critical search inventory drifted"
        critical_playback_tests = {
            "FoundationAppLifecycleIsolationTests/testIncompleteOriginalMP3CannotPublishStaticURLFromIsolationHost",
        }
        critical_download_tests = {
            "FoundationDownloadsTests/testFinalizedPartialIssuedAliasUsesPinnedNamespaceForRemoval",
            "FoundationDownloadsTests/testColdPartialRemoveAllJoinsRetirementBeforeReportingSuccess",
            "FoundationDownloadsTests/testColdPartialRemoveAllRejectsUnprovedRetirement",
            "FoundationDownloadsTests/testColdPartialRemoveAllCannotPublishAfterOwnerRetires",
            "FoundationDownloadsTests/testPartialNativeRetirementRequiresFinalityAndPreservesFailedCompletionAuthority",
            "FoundationDownloadsTests/testCancelledAllocatedNativeTransferCleansPartialBeforeRetryBecomesReady",
            "FoundationDownloadsTests/testNativeAbsenceRejectsIssuedAliasWhileCompletedBookmarkTargetExists",
            "FoundationDownloadsTests/testInterruptedNativeAliasAbsenceRetiresReceiptAndAllowsFreshAllocation",
            "FoundationDownloadsTests/testDerivedMembershipKeepsVisibilityReadinessAndCanonicalMembershipLive",
            "FoundationDownloadsTests/testOfflineCategoryUsesOneLiveProjectionForSearchAndSeed",
            "FoundationDownloadsTests/testOfflineOverviewProjectsContainersOnceButReadsCurrentMembership",
            "FoundationDownloadsTests/testOfflineOverviewRejectsStaleScopeCancellationAndChangedVisibility",
            "FoundationDownloadsTests/testDerivedMembershipOwnerRemovalRollbackAndAccountIsolation",
            "FoundationDownloadsTests/testRequestedDerivedMembershipCapsEmptyMissesAndKeepsUncachedFallbackCurrent",
            "FoundationDownloadsTests/testHeldArtworkTransferUsesRemainingSharedAlbumUntilFinalExclusion",
        }
        assert critical_download_tests == namespace["download_required"], "critical download inventory drifted"
        critical_playlist_search_tests = {
            "FoundationCollectionOccurrenceIdentityTests/testPlaylistSearchPreservesOrdinalsDuplicateMembershipAndOrdinaryQueueMapping",
            "FoundationCollectionOccurrenceIdentityTests/testPlaylistSearchMatchesVisibleTrackMetadataWithoutReplacingTokens",
            "FoundationCollectionOccurrenceIdentityTests/testPlaylistSearchCompletesOnlyCurrentOwnerAndRejectsNonadvancingPage",
            "FoundationCollectionOccurrenceIdentityTests/testPlaylistSearchHasFiniteMembershipLimitAndOfflineDoesNotFetch",
            "FoundationCollectionOccurrenceIdentityTests/testPlaylistSearchJoinsRetainedRefreshAndCompletesLaterMatch",
            "FoundationCollectionOccurrenceIdentityTests/testPlaylistSearchRetainedRefreshRespectsCancellationFailureAndOwnerReset",
            "FoundationCollectionOccurrenceIdentityTests/testPlaylistAppearanceRefreshRearmsAlreadyCompletedSearchOnce",
            "FoundationCollectionOccurrenceIdentityTests/testCancelledSearchWaiterDoesNotCancelAnotherConsumersInitialPage",
        }
        assert critical_playlist_search_tests == namespace["playlist_search_required"], "critical playlist search inventory drifted"
        critical_artwork_tests = {
            "FoundationDownloadsTests/testRecreatedCoverKeepsRenderedLeafWhileReleasedPreviewUpgradesToFull",
            "FoundationDownloadsTests/testTwentyFourCoverWorkingSetRecreationDrawsBeforeAsyncDiskRead",
            "FoundationDownloadsTests/testRecreatedArtworkFirstDrawUsesWarmDecodedCoverWhileAsyncReadIsHeld",
            "FoundationArtworkCacheTests/testFastArtworkSkipsPreviewAndSlowArtworkShowsLocalFallback",
            "FoundationArtworkCacheTests/testTargetFailurePreservesLocalPreviewButSecurityFailureDoesNotReadIt",
            "FoundationArtworkCacheTests/testLocalPreviewRemainsUsableDuringCancelledHeroUpgrade",
            "FoundationArtworkCacheTests/testNowPlayingPromotesCoalescedArtworkWaitingForNetworkAdmission",
            "FoundationArtworkCacheTests/testNowPlayingUsesReservedArtworkWorkerWhileBrowseLoadIsHeld",
            "FoundationArtworkCacheTests/testScopedProductionImmediateLookupPreservesAccountSourceValidation",
        }
        assert critical_artwork_tests == namespace["artwork_required"], "critical artwork inventory drifted"
        critical_lyrics_tests = {
            "FoundationLyricsTests/testLayoutTaskCancellationPreservesPendingPresentationRequest",
            "FoundationLyricsTests/testLayoutTaskCancellationKeepsFailureActionable",
            "FoundationLyricsTests/testDismissedOrObsoleteSelectionRejectsLateCompletion",
        }
        if platform == "macos":
            critical_lyrics_tests.add("FoundationLyricsTests/testMountedLyricsStructuralReflowPreservesLoadedPresentation")
        assert critical_lyrics_tests == namespace["lyrics_required"], "critical lyrics inventory drifted"
        critical_now_playing_tests = {
            "FoundationNowPlayingTests/testSystemModesFollowPhoneChangesAndPreserveQueueOccurrence",
            "FoundationNowPlayingTests/testNativeTransportPausedSkipsPreserveIntentAcrossDuplicateOccurrencesAndModes",
            "FoundationNowPlayingTests/testNativeNextWrapAndBoundaryRemainPausedWithoutReplacingQueue",
            "FoundationNowPlayingTests/testTransportClockPausedHandoffPlayPauseAndPendingNext",
            "FoundationNowPlayingTests/testTransportClockScheduledFinalCorrectionAndClamp",
            "FoundationNowPlayingTests/testTransportClockScheduledSupersedingPausedSeekAndCompletion",
            "FoundationNowPlayingTests/testTransportClockRepeatOneRetainedItemNeverLeaksIntoPendingPause",
            "FoundationNowPlayingTests/testNativeRepeatedPreviousDuringHeldRestartUsesDuplicateHistory",
            "FoundationNowPlayingTests/testNativePreviousHonorsPendingScrubAndFirstOccurrenceBoundary",
            "FoundationNowPlayingTests/testNativePreviousInstalledContinuationUsesClampedTarget",
            "FoundationNowPlayingTests/testNativeBurstSkipsUnresolvedRestorationAndRejectsStaleCommands",
            "FoundationNowPlayingTests/testNativePreviousAdmitsOnlyActionableFirstDeferredOccurrence",
            "FoundationNowPlayingTests/testNativeSkipsRetainPlayingIntentWhileSourceResolutionIsPending",
        }
        if platform == "ios":
            critical_now_playing_tests.update({
                "FoundationCarPlayCatalogTests/testSupersededQueueRowCannotRestartPausedDuplicateHistory",
                "FoundationCarPlayCatalogTests/testPoppedQueueRejectsRetainedRowAndCurrentDuplicateStillPlays",
                "FoundationCarPlayCatalogTests/testBrowseRowRetiresAtPageRequestAndSurvivesReturnToCurrentList",
                "FoundationCarPlayCatalogTests/testCurrentQueueRowStillRequiresOccurrenceAndLiveContext",
            })
        assert critical_now_playing_tests == namespace["now_playing_required"], "critical Now Playing inventory drifted"
        critical_session_tests = {
            "FoundationAppLifecycleIsolationTests/testRetryFailuresPreserveCurrentAccountAndScopedPins",
            "FoundationAppLifecycleIsolationTests/testDurableCredentialDeleteFailureRetriesWithoutPrematureRevocation",
            "FoundationAppLifecycleIsolationTests/testDelayedServerConfirmationPreservesPartialDownloadFailureUntilRetry",
            "FoundationOfflinePolicyTests/testRetryDistinguishesAuthenticationSecurityAndTransportFailures",
            "FoundationOfflinePolicyTests/testNormalizedRetryCancellationDoesNotBecomeServerFailure",
            "FoundationOfflinePolicyTests/testCancelledRetryCallerRejectsLateSuccessAndFailure",
            "FoundationOfflinePolicyTests/testSuccessfulExplicitRetryClearsTypedFailureAndRestoresNotice",
        }
        assert critical_session_tests == namespace["session_required"], "critical session inventory drifted"
        critical_saved_session_tests = {
            "FoundationPlayerTests/testNewQueueReusesVisibleProjectionAndKeepsRepeatedOccurrences",
            "FoundationPlayerTests/testNewQueuePublishesHiddenSelectionInOrderAfterRetainedHistory",
            "FoundationPlayerTests/testInitialSavedQueueProjectsOnceAndPublishesDuplicateInOrder",
            "FoundationPlayerTests/testInitialSavedQueueAddsHiddenSelectionAfterPublishingVisibleHistory",
            "FoundationPlayerTests/testSavedPlaybackRestoresPositionPausedAndResumesTheSameDuplicateOccurrence",
            "FoundationPlayerTests/testNaturalSuccessorPublishesFreshPositionBeforeReplacingExhaustedItem",
            "FoundationHandoffPlayerTests/testRetainedCheckpointLandedUserSeekSurvivesPauseAndDiskReload",
            "FoundationHandoffPlayerTests/testRetainedCheckpointRejectsForeignReplacementAndStop",
            "FoundationHandoffPlayerTests/testRetainedCheckpointSameUUIDRestoreSupersedesCancelledGeneration",
            "FoundationHandoffPlayerTests/testRetainedCheckpointExplicitPlayReadsAdvancingClockAfterCancellation",
            "FoundationHandoffPlayerTests/testPausedHandoffCommitsDeferredTimeWithItsFirstQueueRevision",
            "FoundationPlayerTests/testSavedPositionValidationLegacyDefaultAndNearEndDoNotReplaceQueue",
            "FoundationPlayerTests/testUnavailableSavedSourceRetainsItsPositionForExplicitRetry",
            "FoundationPlayerTests/testSupersededSavedSeekCannotStartOrRepositionANewerOccurrence",
            "FoundationPlayerTests/testPausedSavedSeekAndPauseCheckpointImmediatelyWithoutPeriodicPausedWrites",
            "FoundationPlayerTests/testCheckpointScheduleHasFiveSecondCadenceAndImmediateExplicitBoundaries",
            "FoundationPlayerTests/testSavedSessionCheckpointBindsRevisionOccurrenceAndScopeAndCannotRecreateCleanup",
            "FoundationPlayerTests/testLocalSessionEnvelopeRejectsForeignUnknownAndOversizeWithoutDeletingSavedQueue",
            "FoundationPlayerTests/testLocalRecordRemainsReadableAndRewritableByTheUnchangedLegacySnapshotCodec",
            "FoundationNowPlayingTests/testSavedSessionMetadataKeepsPausedTimeAndRetiresItForANewerSelection",
            "FoundationNowPlayingTests/testSavedSessionMetadataUsesActualClockAfterNativeResumeReadiness",
            "FoundationPlayerTests/testRestoredPreviousRestartsSavedOccurrenceWithoutResolvingOrAutoplay",
            "FoundationPlayerTests/testExplicitAppSelectionKeepsAutoplayAndRetiredSavedPositionCannotRestartAnotherOccurrence",
            "FoundationPlayerTests/testPausedHandoffPreviousRestartsMatchingDeferredPositionWithoutResolution",
        }
        assert critical_saved_session_tests == namespace["saved_session_required"], "critical saved session inventory drifted"
        critical_background_session_tests = {
            "FoundationPlaybackSessionPersistenceTests/testCapturedPendingQueueReportsLaterRejectionThatDiscardsItsCoalescedValue",
            "FoundationPlaybackSessionPersistenceTests/testCapturedPendingQueueJoinsItsCoalescedReplacementAndReportsActualFailure",
            "FoundationPlaybackSessionPersistenceTests/testBackgroundQueueCoalescesLatestSnapshotAndPositionWithoutBlockingMainActor",
            "FoundationPlaybackSessionPersistenceTests/testOldCheckpointCannotOverwriteNewQueueRevision",
            "FoundationPlaybackSessionPersistenceTests/testFailedQueueSuppressesDependentCheckpointsUntilNextMutation",
            "FoundationPlaybackSessionPersistenceTests/testRetirementClosesAdmissionAndJoinsIOBeforeRemovalAndLeaseRelease",
            "FoundationPlaybackSessionPersistenceTests/testFlushSettlesCapturedSequenceWithoutWaitingForLaterHeldWrite",
            "FoundationPlaybackSessionPersistenceTests/testCapturedFlushIgnoresLaterRejectionWithoutErasingItsRetirementFailure",
            "FoundationPlaybackSessionPersistenceTests/testOversizeBackgroundRecordPreservesPreviouslyDurableQueue",
            "FoundationPlaybackSessionPersistenceTests/testLegacyRecordRequiresFullWriteBeforeCheckpointAndKeepsLegacyCodecReadable",
            "FoundationAppLifecycleIsolationTests/testSessionRetirementWaitsForPhysicalWriteBeforeRemovingAccountFilesAndReportsFailure",
            "FoundationAppLifecycleIsolationTests/testSameAccountReauthenticationRetainsPendingSessionAndPausedOccurrence",
            "FoundationAppLifecycleIsolationTests/testFailedLocalSignOutKeepsSessionWriteAdmissionAndExplicitFlushFailureVisible",
        }
        if platform == "macos":
            critical_background_session_tests.add("FoundationAppLifecycleIsolationTests/testFailedFullSaveRetainsNewLiveTimeThroughActualMacReauthenticationWithoutRetryingIO")
        assert critical_background_session_tests == namespace["background_session_required"], "critical background session inventory drifted"
        critical_home_fixture_tests = set()
        if platform == "macos":
            critical_home_fixture_tests.update({
                "FoundationIsolatedHomePerformanceTests/testAdmissionRequiresExactHostBothFlagsAndValidUUID",
                "FoundationIsolatedHomePerformanceTests/testCatalogIsBoundedAndImagesHaveRequestedRealisticDimensions",
                "FoundationIsolatedHomePerformanceTests/testMissingLocalMediaCannotPublishRemotePlaybackResource",
                "FoundationIsolatedHomePerformanceTests/testOwnedCleanupPreservesUnrelatedDataAndRejectsWrongMarkerAndReuse",
                "FoundationIsolatedHomePerformanceTests/testOwnPlayerObserversPublishRealLocalClockAndRetireWithoutLateUpdates",
            })
        assert critical_home_fixture_tests == namespace["home_fixture_required"], "critical Home fixture inventory drifted"
        critical_download_options_tests = {
            "FoundationDownloadsTests/testOriginalSettingsConflictAtLaunchKeepsOrdinaryDownloadBytesUnchanged",
            "FoundationDownloadsTests/testExternalOriginalPreferenceRefreshRequiresChoiceBeforeNewOriginalAdmission",
            "FoundationDownloadsTests/testExternalUnsupportedOptionsDoNotRerouteExistingValidRetryOrReacquisition",
            "FoundationDownloadsTests/testDownloadOptionsUnsupportedDraftAndUnavailablePlatformNeverWritePreferences",
            "FoundationDownloadsTests/testDownloadAgainConflictPreservesExclusionUntilExplicitResolution",
            "FoundationDownloadsTests/testDownloadAgainWaitsForFullNativeVerification",
            "FoundationDownloadsTests/testDownloadAgainRejectsResolvableButUnplayablePackage",
            "FoundationDownloadsTests/testDownloadOptionsCancelReacquisitionAndRetiredAccountCannotResumeOrWrite",
            "FoundationDownloadsTests/testHistoricalNativeOriginalRequiresExplicitNewRequestRatherThanRetryReroute",
            "FoundationDownloadsTests/testSystemManagedOriginalRejectsWithoutProgressiveOrNativeFallback",
            "FoundationDownloadsTests/testSystemManagementPreferenceDefaultsOffAndSnapshotsOnlyNewOwners",
            "FoundationDownloadsTests/testOriginalPreferenceSettersPreserveExistingRequestedQualityAndRoute",
            "FoundationAppLifecycleIsolationTests/testProductionDownloadFactoryRefreshesExternalOptionsBeforeAdmission",
        }
        if platform == "macos":
            critical_download_options_tests.add("FoundationDownloadsTests/testMacExternalAACSystemStorageRequiresExplicitFileChoiceBeforeAdmission")
        assert critical_download_options_tests == namespace["download_options_required"], "critical download options inventory drifted"
        critical_local_catalog_tests = {
            "FoundationLocalCatalogTests/testRestoreRejectsReplacedDirectoryAndSupportsRecovery",
            "FoundationLocalCatalogTests/testRestoreRejectsRedirectedIndexStorageAndPreservesEvidence",
            "FoundationLocalSourceTests/testSelectionDirectoryReplacementCannotBeReadOrRecursivelyForgotten",
            "FoundationLocalSourceTests/testSelectionRejectsDanglingAndLiveLinksWithoutRemovingThem",
            "FoundationLocalSourceTests/testExplicitForgetAllowsCorruptRegularSelectionAndRemainsIdempotent",
        }
        if platform == "macos":
            critical_local_catalog_tests.update({
                "FoundationIsolatedLocalCatalogTests/testLocalProofAdmissionRejectsOrdinaryAppsAndUnownedFolderShape",
                "FoundationIsolatedLocalCatalogTests/testLocalProofOwnedStorageRestoresAcrossRelaunchAndClosedRunCannotReopen",
                "FoundationIsolatedLocalCatalogTests/testLocalProofMarkersRejectWrongFolderAndUnsafeCleanup",
                "FoundationLocalSourceTests/testForgetRejectsNamedPipeWithoutOpeningIt",
                "FoundationIsolatedLocalCatalogTests/testLocalProofNativeWorkRetirementRejectsLateAndOverBudgetAdmissions",
            })
        assert critical_local_catalog_tests == namespace["local_catalog_required"], "critical local catalog inventory drifted"
        critical_mac_composition_fixture_tests = set()
        if platform == "macos":
            critical_mac_composition_fixture_tests.update({
                "FoundationIsolatedHomePerformanceTests/testCompositionRequiresDedicatedOptInAndOrdinaryContextStaysOff",
                "FoundationIsolatedHomePerformanceTests/testCompositionOwnsTwoProtectedCachedRecordsAndClosesBeforeRootCleanup",
                "FoundationMacIndexScrollPositionTests/testOwnedViewportRestoresNativeOriginWithoutTouchingOtherScrollView",
                "FoundationMacIndexScrollPositionTests/testRetirementRejectsQueuedCaptureAndRemovesNativeAndDataObservers",
                "FoundationMacIndexScrollPositionTests/testChangedLayoutAndSourceQueryContextCannotReuseNativeOrigin",
            })
        assert critical_mac_composition_fixture_tests == namespace["mac_composition_fixture_required"], "critical Mac composition fixture inventory drifted"
        critical_load_purpose_tests = {
            "FoundationLoadTimingTests/testExplicitGenreReadPurposeIsCarriedByExistingTimingWithoutRequestValues",
            "FoundationLoadTimingTests/testConcurrentExplicitGenreReadPurposesCannotLeakAcrossTasks",
            "FoundationLoadTimingTests/testCatalogTimingFallbackIsFiniteAndDoesNotExposeQueriesOrIdentities",
        }
        assert critical_load_purpose_tests == namespace["load_purpose_required"], "critical load purpose inventory drifted"
        critical_catalog_date_parser_tests = {
            "FoundationCatalogDateParserTests/testSDKFortyCaseDateMatrixPreservesExactValuesAndRawFailures",
            "FoundationCatalogDateParserTests/testLazyAllocationAndMixedFallbackNeverCreateMoreThanTwoFormatters",
            "FoundationCatalogDateParserTests/testActualSendKeepsInvalidDateCategoryAndNeverRetriesTransport",
            "FoundationCatalogDateParserTests/testConcurrentAccountDecodesKeepTheirOwnResponseDatesAndAdmission",
        }
        assert critical_catalog_date_parser_tests == namespace["catalog_date_parser_required"], "critical date parser inventory drifted"
        critical_alphabet_position_tests = set()
        if platform == "ios":
            critical_alphabet_position_tests.update({
                "FoundationAlphabetTableLayoutTests/testRecreatedTableRestoresUserPositionWithoutRepeatingRailOrDemand",
                "FoundationAlphabetTableLayoutTests/testRecreatedTableRejectsForeignQueryLetterLayoutAndUnavailableRows",
                "FoundationAlphabetTableLayoutTests/testNewRailAndClearRevokeQueuedRestorationOnRecreatedTable",
                "FoundationAlphabetTableLayoutTests/testAccessibilityScrollCreatesDemandAndRailLandingClearsIt",
                "FoundationAlphabetTableLayoutTests/testDistantRailLandingSurvivesHostedLayoutAndSortedPageReload",
            })
        assert critical_alphabet_position_tests == namespace["alphabet_position_required"], "critical alphabet position inventory drifted"
        critical_system_volume_tests = set()
        if platform == "ios":
            critical_system_volume_tests.update({
                "FoundationSystemVolumeDiagnosticsTests/testDiagnosticRequiresExactOptInAndPreservesTrueZero",
                "FoundationSystemVolumeDiagnosticsTests/testRecordsHaveOnlyBoundedCoarseRouteCategoriesAndPublicGeometry",
                "FoundationSystemVolumeDiagnosticsTests/testReplacedAndRetiredViewCallbacksCannotPublishForNewControl",
                "FoundationSystemVolumeDiagnosticsTests/testReopeningDoesNotRestartCaptureDeadlineOrRecordBudget",
                "FoundationSystemVolumeDiagnosticsTests/testUpdateSamplingDoesNotLogUnchangedLayoutAndBudgetEndsOnce",
                "FoundationSystemVolumeDiagnosticsTests/testMaximumTypedRecordPayloadFitsBoundedAggregate",
                "FoundationSystemVolumeDiagnosticsTests/testCallbackFloodAdmitsOnly96JobsBeforeAnyActorDrain",
                "FoundationSystemVolumeDiagnosticsTests/testConcurrentCallbackAdmissionCannotExceedFiniteBudget",
                "FoundationSystemVolumeDiagnosticsTests/testRetiredAndExpiredCallbacksAreRejectedBeforeSchedulingAcrossReopen",
                "FoundationSystemVolumeDiagnosticsTests/testQueuedKVOPayloadKeepsReceivedValueAndSeparateGeometryProcessingTime",
                "FoundationSystemVolumeDiagnosticsTests/testNonmonotonicOrNonfiniteClockFailsClosed",
            })
        if platform == "ios":
            critical_system_volume_tests.update({
                "FoundationSystemVolumeDiagnosticsTests/testManualArmRequiresBothFlagsCanonicalAppAndNonfixtureContext",
                "FoundationSystemVolumeDiagnosticsTests/testManualArmAllocatesNoCallbackAdmissionBeforeExplicitViewRequest",
                "FoundationSystemVolumeDiagnosticsTests/testManualArmDeadlineStartsAtArmAndCannotResetAfterReopening",
                "FoundationSystemVolumeDiagnosticsTests/testManualArmIsOneShotForEveryCaptureCompletion",
                "FoundationSystemVolumeDiagnosticsTests/testAutomaticModeKeepsExistingFirstViewStartWithoutManualArm",
                "FoundationSystemVolumeDiagnosticsTests/testManualArmSeedsCurrentOutputAndRetiresOldViewSamples",
                "FoundationSystemVolumeDiagnosticsTests/testManualTransportAndPublicSessionMarkersShareTheCaptureClock",
                "FoundationSystemVolumeDiagnosticsTests/testManualArmLongestTypedEventPreservesOriginalAggregateLimit",
            })
        assert critical_system_volume_tests == namespace["system_volume_required"], "critical system volume inventory drifted"
        critical_playback_session_activation_tests = set()
        if platform == "ios":
            critical_playback_session_activation_tests.update({
                "FoundationPlayerTests/testPlaybackSessionMatchingConfigurationSkipsSetterButStillActivates",
                "FoundationPlayerTests/testPlaybackSessionFreshConfigurationReusesResumeAndRepairsLaterDrift",
                "FoundationPlayerTests/testPlaybackSessionEveryConfigurationMismatchIsRepairedBeforeActivation",
                "FoundationPlayerTests/testPlaybackSessionConfigurationFailureNeverAttemptsActivation",
                "FoundationPlayerTests/testPlaybackSessionActivationDeclineAndErrorPropagateWithoutRetry",
                "FoundationPlayerTests/testPlaybackSessionLaterExplicitActivationRemainsAvailableAfterFailure",
                "FoundationPlayerTests/testPlaybackSessionPartiallyAppliedConfigurationFailureForcesNextMatchingAttempt",
                "FoundationPlayerTests/testPlaybackSessionFirstNativeEpochForcesOneConfigurationWhenMatching",
                "FoundationPlayerTests/testPlaybackSessionResetInvalidatesWithoutActionsUntilNextExplicitAttempt",
                "FoundationPlayerTests/testPlaybackSessionFailedResetConfigurationStaysPendingForExplicitRetry",
                "FoundationPlayerTests/testPlaybackSessionResetDuringConfigurationCannotBeClearedByOlderSuccess",
                "FoundationPlayerTests/testPlaybackSessionResetDuringActivationSurvivesOlderCompletion",
            })
        assert critical_playback_session_activation_tests == namespace["playback_session_activation_required"], "critical native session activation inventory drifted"
        negative_cases = critical_genre_demand_tests | critical_artwork_tests | critical_playback_session_activation_tests | critical_search_tests | critical_playback_tests | critical_download_tests | critical_lyrics_tests | critical_now_playing_tests | critical_session_tests | critical_saved_session_tests | critical_background_session_tests | critical_home_fixture_tests | critical_mac_composition_fixture_tests | critical_system_volume_tests | critical_load_purpose_tests | critical_alphabet_position_tests | critical_catalog_date_parser_tests | critical_download_options_tests | critical_local_catalog_tests
        assert negative_cases.issubset(expected)
        def run(nodes):
            result.write_text(json.dumps({"testNodes": nodes}), encoding="utf-8")
            return subprocess.run(
                [sys.executable, "-c", program, str(result), platform],
                capture_output=True, text=True, check=False)
        passing = [
            {"nodeType": "Test Case", "nodeIdentifier": name, "result": "Passed"}
            for name in expected
        ]
        assert run(passing).returncode == 0, "complete inventory should pass"
        for name in sorted(negative_cases):
            index = expected.index(name)
            missing = [node.copy() for node in passing]
            missing.pop(index)
            assert run(missing).returncode != 0, f"missing {name} accepted"
            skipped = [node.copy() for node in passing]
            skipped[index]["result"] = "Skipped"
            assert run(skipped).returncode != 0, f"skipped {name} accepted"
            wrong = [node.copy() for node in passing]
            wrong[index]["nodeIdentifier"] = "OtherTestClass/" + name.split("/", 1)[1]
            assert run(wrong).returncode != 0, f"wrong class for {name} accepted"
    print("Isolation inventory positive and missing/skipped/wrong-class controls passed for macOS and iOS")

# The retired in-process RootView UI traversal is replaced by mandatory external Mac UI coverage.
external_script = (root / "scripts" / "test-root-lyrics-retirement.sh").read_text(encoding="utf-8")
external_program = external_script.split(
    "python3 - \"$case_root/tests.json\" \"$case_root/export-summary.log\" \"$test_case\" <<'PY'\n", 1
)[1].split("\nPY\n", 1)[0]
external_required = {'FoundationRootLyricsRetirementUITests/testActualRootSignOutRetiresHeldLyricsWithoutChangingSelectedOccurrence', 'FoundationRootLyricsRetirementUITests/testActualRootPartialCleanupAndUnconfirmedServerSignOutAreTruthful', 'FoundationRootLyricsRetirementUITests/testActualRootTypedAccountAndSecureFailuresRecoverOnlyAfterRetryPress', 'FoundationRootLyricsRetirementUITests/testActualRootOtherTypedFailuresPreserveLocalStateAndRecover'}
mac_gate = build.split("isolation_macos() {", 1)[1].split("\n}", 1)[0]
assert mac_gate.index("./scripts/test-root-lyrics-retirement.sh") < mac_gate.index("isolation_macos_verified=YES")
loop = external_script.split("for test_case in ", 1)[1].split("\ndo\n", 1)[0]
loop_selectors = [line.strip().rstrip("\\").strip().strip('"')
                  for line in loop.splitlines() if "FoundationRootLyricsRetirementUITests/" in line]
assert len(loop_selectors) == 4 and set(loop_selectors) == external_required
assert 'run_bounded 180 "$case_root/test.log"' in external_script
assert '-resultBundlePath "$case_root/RootLyricsUI.xcresult"' in external_script
assert 'if [ "$case_number" -eq 1 ]; then' in external_script
assert 'case_root="$result_root"' in external_script
assert 'case_root="$result_root/Case$case_number"' in external_script
assert loop_selectors[0] == "FoundationRootLyricsRetirementUITests/testActualRootSignOutRetiresHeldLyricsWithoutChangingSelectedOccurrence"
with tempfile.TemporaryDirectory(prefix="velacanto-root-ui-inventory-") as directory:
    result = pathlib.Path(directory) / "tests.json"
    summary_path = pathlib.Path(directory) / "summary.json"
    def run_external(selector, nodes, **overrides):
        result.write_text(json.dumps({"testNodes": nodes}), encoding="utf-8")
        summary = dict(totalTestCount=1, passedTests=1, failedTests=0, skippedTests=0,
                       expectedFailures=0, runtimeWarnings=[])
        summary.update(overrides)
        summary_path.write_text(json.dumps(summary), encoding="utf-8")
        return subprocess.run(
            [sys.executable, "-c", external_program, str(result), str(summary_path), selector],
            capture_output=True, text=True, check=False)
    for selector in sorted(external_required):
        passing = [{"nodeType": "Test Case", "nodeIdentifier": selector, "result": "Passed"}]
        assert run_external(selector, passing).returncode == 0, "complete external UI inventory should pass"
        assert run_external(selector, []).returncode != 0, "empty external UI execution accepted"
        for state in ("Skipped", "Failed"):
            bad = [dict(passing[0], result=state)]
            assert run_external(selector, bad).returncode != 0, f"external UI {state} accepted"
        wrong = [dict(passing[0], nodeIdentifier="WrongClass/" + selector.split("/", 1)[1])]
        assert run_external(selector, wrong).returncode != 0, "wrong external UI class accepted"
        assert run_external(selector, passing * 2).returncode != 0, "duplicate external UI execution accepted"
        assert run_external(selector, passing, skippedTests=1).returncode != 0, "external UI summary skip accepted"
        assert run_external(selector, passing, runtimeWarnings=[{"message": "synthetic warning"}]).returncode != 0, "external UI runtime warning accepted"
    assert run_external("WrongClass/testUnrelated", []).returncode != 0, "unknown external UI selector admitted"
print("Four external Root UI cases: positive/missing/skipped/failed/wrong-class/duplicate/warning controls passed")

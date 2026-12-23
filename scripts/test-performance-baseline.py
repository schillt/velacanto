#!/usr/bin/env python3
"""Regression controls for incomplete/mixed/private performance evidence."""

import copy
import importlib.util
import json
import pathlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).with_name("performance-baseline.py")
spec = importlib.util.spec_from_file_location("baseline", SCRIPT)
baseline = importlib.util.module_from_spec(spec)
spec.loader.exec_module(baseline)


def event(name, ms, generation=1, **extra):
    values = dict(generation=generation, state="loading", item="unknown", control="paused",
                  intent=1, selectionMs=ms, requestedDelivery="unresolved")
    values.update(extra)
    return "time=123 player." + name + " " + " ".join(f"{k}={v}" for k, v in values.items()) + "\n"


def successful_start(delay=400, generation=1):
    return (event("selection.started", 0, generation, item="ready", control="playing")
            + event("item.installed", 50, generation, requestedDelivery="hlsAAC")
            + event("native.observed", 100, generation, item="ready", requestedDelivery="hlsAAC")
            + event("native.observed", delay, generation, state="playing", item="ready",
                    control="playing", requestedDelivery="hlsAAC"))


class EvidenceTests(unittest.TestCase):
    def setUp(self):
        self.identity = dict(sourceSHA="a" * 40, executableSHA256="b" * 64,
                             workloadSHA256="d" * 64, buildNumber="342", marketingVersion="0.7.0",
                             platform="macOS", osVersion="27.0", configuration="Debug",
                             condition="warm", route="speaker", network="wifi",
                             deliveryClass="converted", libraryItems=1000,
                             queueOccurrences=20, readyDownloads=3)

    def summary(self, journal):
        return baseline.summarize(journal.encode(), self.identity)

    def test_previous_ready_item_does_not_become_new_selection_readiness(self):
        report = self.summary(successful_start())
        stages = report["startup"]["hlsAAC"]["milestones"]
        self.assertEqual(stages["selectionToNativeReady"]["medianMs"], 100)
        self.assertEqual(stages["selectionToNativePlaying"]["medianMs"], 400)
        self.assertFalse(report["nativePlayingIsAudibleEvidence"])

    def test_failures_supersession_and_incomplete_are_not_successful_samples(self):
        journal = (event("native.observed", 50, 99)
                   + event("selection.started", 0)
                   + event("failure.resolution.connectivity", 80)
                   + event("selection.started", 0, 2)
                   + successful_start(300, 3)
                   + event("selection.started", 0, 4))
        report = self.summary(journal)
        totals = {}
        for group in report["startup"].values():
            for outcome, count in group["outcomes"].items():
                totals[outcome] = totals.get(outcome, 0) + count
        self.assertEqual(totals, dict(nativePlayingObserved=1, failedBeforePlaying=1,
                                      interruptedBeforePlaying=0, superseded=1, incomplete=1))
        self.assertEqual(report["unmatchedPlaybackEvents"], 1)
        self.assertEqual(report["selectionCount"], 4)

    def test_first_play_after_interruption_does_not_count_wait_as_startup(self):
        for interruption in ("command.pause", "start.rejected", "initiallyPaused"):
            with self.subTest(interruption=interruption):
                waiting = interruption == "initiallyPaused"
                journal = (event("selection.started", 0, intent=0 if waiting else 1)
                           + event("item.installed", 40, requestedDelivery="hlsAAC")
                           + ("" if waiting else event(interruption, 60))
                           + event("command.play", 40000)
                           + event("native.observed", 40100, item="ready", state="playing",
                                   control="playing", requestedDelivery="hlsAAC")
                           + successful_start(210, 2))
                report = self.summary(journal)
                self.assertEqual(report["nativePlayingCount"], 1)
                group = report["startup"]["hlsAAC"]
                self.assertEqual(group["outcomes"]["interruptedBeforePlaying"], 1)
                self.assertEqual(group["milestones"]["selectionToNativePlaying"]["medianMs"], 210)

    def test_failed_successor_does_not_inherit_delivery_of_retained_item(self):
        journal = (successful_start() + event("command.pause", 500)
                   + event("selection.started", 0, 2, item="ready", requestedDelivery="hlsAAC")
                   + event("failure.resolution.timeout", 900, 2, intent=0,
                           requestedDelivery="hlsAAC"))
        groups = self.summary(journal)["startup"]
        self.assertEqual(groups["hlsAAC"]["outcomes"]["nativePlayingObserved"], 1)
        self.assertEqual(groups["hlsAAC"]["outcomes"]["failedBeforePlaying"], 0)
        self.assertEqual(groups["unknown"]["outcomes"]["failedBeforePlaying"], 1)

    def test_comparison_rejects_mixed_startup_policies(self):
        current = self.summary(successful_start())
        old = copy.deepcopy(current)
        old.pop("startupPolicy", None)
        with self.assertRaises(ValueError):
            baseline.compare(old, current)

    def test_repeated_cache_and_network_decodes_preserve_all_samples(self):
        operation = "00000000-0000-0000-0000-000000000001"
        stages = [("decodeStarted", 2), ("decodeFinished", 3), ("requestStarted", 4),
                  ("responseReceived", 80), ("decodeStarted", 81),
                  ("decodeFinished", 86), ("published", 88), ("persistStarted", 90)]
        journal = "".join(f"timing category=artwork operation={operation} stage={stage} elapsedMs={ms}\n"
                          for stage, ms in stages)
        report = self.summary(journal)
        self.assertEqual(report["loadTimings"]["artwork.decode"]["count"], 2)
        self.assertEqual(report["loadTimings"]["artwork.decode"]["medianMs"], 3)
        self.assertEqual(report["loadTimings"]["artwork.request"]["medianMs"], 76)
        self.assertEqual(report["incompleteLoadTimings"], {"artwork.persist": 1})

    def test_bad_or_reversed_timing_rejected(self):
        for journal in ["ordinary line\n", event("selection.started", 300),
                        successful_start() + event("native.observed", 200),
                        event("selection.started", 0) + event("item.installed", -1)]:
            with self.subTest(journal=journal):
                with self.assertRaises(ValueError):
                    self.summary(journal)

    def test_comparison_refuses_changed_context(self):
        before = self.summary(successful_start(400))
        after = self.summary(successful_start(250))
        after["identity"] = copy.deepcopy(after["identity"])
        after["identity"]["sourceSHA"] = "c" * 40
        comparison = baseline.compare(before, after)
        self.assertEqual(comparison["startupDeltas"]["hlsAAC.selectionToNativePlaying"]["medianDeltaMs"], -150)
        self.assertFalse(comparison["acceptanceClaimed"])
        for key in baseline.COMPARABLE:
            altered = copy.deepcopy(after)
            altered["identity"][key] = "different"
            with self.subTest(key=key):
                with self.assertRaises(ValueError):
                    baseline.compare(before, altered)

    def test_bounds_and_unknown_stages(self):
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "bounded.log"
            with path.open("wb") as stream:
                stream.truncate(baseline.MAX_BYTES + 1)
            with self.assertRaises(ValueError):
                baseline.bounded_bytes(path)
        with self.assertRaises(ValueError):
            self.summary("timing category=artwork operation=private-media stage=unknown elapsedMs=8")

    def test_comparison_retains_missing_load_samples_without_fabricated_delta(self):
        before = self.summary(successful_start())
        after = self.summary(successful_start())
        before["loadTimings"] = {"catalog.request": baseline.distribution([50, 150])}
        after["loadTimings"] = {"artwork.decode": baseline.distribution([10])}
        comparison = baseline.compare(before, after)
        self.assertEqual(comparison["loadTimingDeltas"]["catalog.request"],
                         dict(beforeCount=2, afterCount=0))
        self.assertEqual(comparison["loadTimingDeltas"]["artwork.decode"],
                         dict(beforeCount=0, afterCount=1))

    def test_malformed_report_objects_are_rejected(self):
        report = self.summary(successful_start())
        for malformed in (None, [], "not a report", {}, dict(report, identity="invalid")):
            with self.subTest(malformed=malformed):
                with self.assertRaises(ValueError):
                    baseline.compare(malformed, report)

    def test_cli_never_echoes_raw_content_paths_or_unknown_fields(self):
        sentinel = "PRIVATE_MEDIA_SECRET"
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / (sentinel + ".log")
            path.write_text(successful_start() + sentinel + " api_key=" + sentinel)
            args = [sys.executable, str(SCRIPT), "summarize", str(path),
                    "--source-sha", "a" * 40, "--artifact-sha256", "b" * 64,
                    "--workload-sha256", "d" * 64, "--build-number", "342",
                    "--marketing-version", "0.7.0",
                    "--platform", "macOS", "--os-version", "27.0", "--configuration", "Debug",
                    "--condition", "warm", "--route", "speaker", "--network", "wifi",
                    "--delivery-class", "converted", "--library-items", "1000",
                    "--queue-occurrences", "20", "--ready-downloads", "3"]
            result = subprocess.run(args, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn(sentinel, result.stdout + result.stderr)
            self.assertEqual(json.loads(result.stdout)["selectionCount"], 1)
            path.write_text(sentinel)
            result = subprocess.run(args, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn(sentinel, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()

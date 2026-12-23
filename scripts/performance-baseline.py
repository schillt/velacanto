#!/usr/bin/env python3
"""Summarize bounded private DEBUG journals; native playing never proves audible output.

Capture one identified process and one fixed workload per journal. Retain the raw
journal privately. This tool neither launches an app nor accesses a server.
"""

import argparse
import collections
import hashlib
import json
import math
import pathlib
import re
import statistics
import sys

MAX_BYTES = 8 * 1024 * 1024
MAX_EVENTS = 100_000
DELIVERIES = {"unknown", "localFile", "directPreferred", "directOriginal", "hlsAAC", "hlsCopy"}
TIMING_STAGES = {
    "cacheReadStarted", "cacheReadFinished", "requestStarted", "responseReceived",
    "decodeStarted", "decodeFinished", "published", "persistStarted", "persistFinished",
}
STARTUP_POLICY = "uninterruptedSelectionV1"
COMPARABLE = (
    "platform", "osVersion", "configuration", "condition", "route", "network",
    "deliveryClass", "libraryItems", "queueOccurrences", "readyDownloads", "workloadSHA256",
)


def distribution(values):
    """Nearest-rank p95, with sample size and range; no implied acceptance budget."""
    if not values:
        return {"count": 0}
    values = sorted(values)
    return {
        "count": len(values), "minimumMs": values[0],
        "medianMs": statistics.median(values),
        "p95Ms": values[math.ceil(len(values) * 0.95) - 1],
        "maximumMs": values[-1],
    }


def bounded_bytes(path):
    with path.open("rb") as stream:
        data = stream.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise ValueError("journal exceeds the fixed 8 MiB input bound")
    return data


def fields(line):
    return dict(re.findall(r"(?:^|\s)([A-Za-z][A-Za-z0-9]*)=([^\s]+)", line))


def milliseconds(value):
    if value is None or not re.fullmatch(r"\d+", value):
        raise ValueError("missing or invalid monotonic timing")
    result = int(value)
    if result > 24 * 60 * 60 * 1000:
        raise ValueError("timing exceeds the 24-hour capture bound")
    return result


def summarize(data, identity):
    text = data.decode("utf-8", errors="strict")
    if text.count("\n") > MAX_EVENTS:
        raise ValueError("journal exceeds the fixed event bound")
    samples = []
    active = None
    operations = {}
    ignored_prefix_events = 0
    playback_events = 0
    for line in text.splitlines():
        values = fields(line)
        event_match = re.search(r"(?:^|\s)(player\.[^\s]+)(?:\s|$)", line)
        if event_match and "generation" in values and "selectionMs" in values:
            playback_events += 1
            event = event_match.group(1)
            generation = values["generation"]
            if not generation.isdecimal():
                raise ValueError("invalid selection generation")
            if event == "player.selection.started":
                if active is not None and active["outcome"] == "incomplete":
                    active["outcome"] = "superseded"
                active = {"generation": generation, "outcome": "incomplete", "milestones": {},
                          "delivery": "unknown", "lastMs": 0}
                samples.append(active)
                if milliseconds(values["selectionMs"]) > 10:
                    raise ValueError("selection start is not the beginning of a capture interval")
            if active is None or active["generation"] != generation:
                ignored_prefix_events += 1
                continue
            elapsed = milliseconds(values["selectionMs"])
            if elapsed < active["lastMs"]:
                raise ValueError("selection timing moved backwards; capture is mixed or corrupt")
            active["lastMs"] = elapsed
            if event == "player.item.installed":
                active["milestones"].setdefault("selectionToItemInstalled", elapsed)
                # Natural transitions keep the previous resource until installation.
                delivery = values.get("requestedDelivery")
                if delivery in DELIVERIES:
                    active["delivery"] = delivery
            # The previously installed item may still be ready during selection.
            if "selectionToItemInstalled" in active["milestones"]:
                if values.get("item") == "ready":
                    active["milestones"].setdefault("selectionToNativeReady", elapsed)
                if (values.get("item") == "ready" and values.get("control") == "playing"
                        and values.get("intent") == "1" and values.get("state") == "playing"):
                    active["milestones"].setdefault("selectionToNativePlaying", elapsed)
                    if active["outcome"] == "incomplete":
                        active["outcome"] = "nativePlayingObserved"
            # Explicit Play can resume the same generation minutes later. End the
            # startup sample when autoplay intent ends, even if the item survives.
            if active["outcome"] == "incomplete":
                if event.startswith("player.failure."):
                    active["outcome"] = "failedBeforePlaying"
                elif (event in {"player.command.pause", "player.start.rejected"}
                      or (event == "player.selection.started" and values.get("intent") == "0")):
                    active["outcome"] = "interruptedBeforePlaying"
        if "timing category=" in line:
            category, operation, stage = (values.get(k) for k in ("category", "operation", "stage"))
            if category not in {"catalog", "artwork", "snapshot"} or stage not in TIMING_STAGES:
                raise ValueError("unknown timing category or stage")
            if not operation or not re.fullmatch(r"[A-Fa-f0-9-]{36}", operation):
                raise ValueError("invalid timing operation")
            elapsed = milliseconds(values.get("elapsedMs"))
            key = (category, operation)
            # Artwork decodes a cached candidate and may decode a fetched image
            # under the same operation. Retain each stage instead of overwriting.
            stages = operations.setdefault(key, [])
            stages.append((stage, elapsed))
    if not samples and not operations:
        raise ValueError("no complete-start selection or load timing events in journal")
    native = [sample for sample in samples if sample["outcome"] == "nativePlayingObserved"]
    startup = {}
    for delivery in sorted({sample["delivery"] for sample in samples}):
        group = [sample for sample in samples if sample["delivery"] == delivery]
        startup[delivery] = {
            "outcomes": {outcome: sum(sample["outcome"] == outcome for sample in group)
                         for outcome in ("nativePlayingObserved", "failedBeforePlaying",
                                         "interruptedBeforePlaying", "superseded", "incomplete")},
            "milestones": {stage: distribution([sample["milestones"][stage] for sample in group
                                               if sample["outcome"] == "nativePlayingObserved"
                                               and stage in sample["milestones"]])
                           for stage in ("selectionToItemInstalled", "selectionToNativeReady", "selectionToNativePlaying")},
        }
    durations = {}
    incomplete_operations = {}
    for (category, _), stages in operations.items():
        for name, begin, end in (
            ("cacheRead", "cacheReadStarted", "cacheReadFinished"),
            ("request", "requestStarted", "responseReceived"),
            ("decode", "decodeStarted", "decodeFinished"),
            ("persist", "persistStarted", "persistFinished"),
        ):
            pending = collections.deque()
            for stage, elapsed in stages:
                if stage == begin:
                    pending.append(elapsed)
                elif stage == end:
                    if pending:
                        started = pending.popleft()
                        if elapsed < started:
                            raise ValueError("operation timing moved backwards")
                        durations.setdefault(category + "." + name, []).append(elapsed - started)
                    else:
                        key = category + "." + name
                        incomplete_operations[key] = incomplete_operations.get(key, 0) + 1
            if pending:
                key = category + "." + name
                incomplete_operations[key] = incomplete_operations.get(key, 0) + len(pending)
        for stage, elapsed in stages:
            if stage == "published":
                durations.setdefault(category + ".toPublication", []).append(elapsed)
    return {
        "schemaVersion": 1, "identity": identity, "startupPolicy": STARTUP_POLICY,
        "journalSHA256": hashlib.sha256(data).hexdigest(),
        "nativePlayingIsAudibleEvidence": False,
        "startup": startup,
        "selectionCount": len(samples), "nativePlayingCount": len(native),
        "unmatchedPlaybackEvents": ignored_prefix_events,
        "loadTimings": {key: distribution(value) for key, value in sorted(durations.items())},
        "incompleteLoadTimings": incomplete_operations,
        "limitations": [
            "DEBUG timing includes instrumentation overhead; do not compare with Release captures.",
            "Source/artifact identity and workload are operator declarations; verify their private manifests before accepting evidence.",
            "Selection begins inside the player after queue preparation and synchronous session persistence; this is not tap-to-audio.",
            "Native readiness/playing does not establish first audible output or uninterrupted sound.",
            "Failed, interrupted, superseded and incomplete starts are reported separately from successful-start distributions.",
            "Cold/warm describes the declared client workload; no server cache reset is inferred.",
        ],
    }


def compare(before, after):
    for report in (before, after):
        if not isinstance(report, dict) or any(
                not isinstance(report.get(key), dict) for key in ("identity", "startup", "loadTimings")):
            raise ValueError("comparison requires generated report objects")
    if before.get("schemaVersion") != 1 or after.get("schemaVersion") != 1:
        raise ValueError("unsupported report schema")
    if before.get("startupPolicy") != after.get("startupPolicy"):
        raise ValueError("comparison requires the same startup policy for both reports")
    if any(before["identity"].get(key) != after["identity"].get(key) for key in COMPARABLE):
        raise ValueError("comparison requires identical platform/configuration and declared workload/context")
    if set(before["startup"]) != set(after["startup"]):
        raise ValueError("comparison requires identical observed delivery groups")
    deltas = {}
    for delivery in before["startup"]:
        for stage in before["startup"][delivery]["milestones"]:
            left = before["startup"][delivery]["milestones"][stage]
            right = after["startup"][delivery]["milestones"][stage]
            if left["count"] and right["count"]:
                deltas[delivery + "." + stage] = {
                    "beforeCount": left["count"], "afterCount": right["count"],
                    "medianDeltaMs": right["medianMs"] - left["medianMs"],
                    "p95DeltaMs": right["p95Ms"] - left["p95Ms"],
                }
    load_deltas = {}
    for stage in sorted(set(before["loadTimings"]) | set(after["loadTimings"])):
        left = before["loadTimings"].get(stage, {"count": 0})
        right = after["loadTimings"].get(stage, {"count": 0})
        value = {"beforeCount": left["count"], "afterCount": right["count"]}
        if left["count"] and right["count"]:
            value["medianDeltaMs"] = right["medianMs"] - left["medianMs"]
            value["p95DeltaMs"] = right["p95Ms"] - left["p95Ms"]
        load_deltas[stage] = value
    return {"schemaVersion": 1, "comparable": True, "acceptanceClaimed": False,
            "nativePlayingIsAudibleEvidence": False, "startupDeltas": deltas,
            "loadTimingDeltas": load_deltas,
            "before": before, "after": after}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    capture = commands.add_parser("summarize")
    capture.add_argument("journal", type=pathlib.Path)
    capture.add_argument("--source-sha", required=True)
    capture.add_argument("--artifact-sha256", required=True)
    capture.add_argument("--workload-sha256", required=True,
                         help="SHA-256 of the frozen private workload manifest, including media/server/route identity")
    capture.add_argument("--build-number", required=True)
    capture.add_argument("--marketing-version", required=True)
    capture.add_argument("--platform", required=True, choices=("macOS", "iOS", "iPadOS"))
    capture.add_argument("--os-version", required=True)
    capture.add_argument("--configuration", required=True, choices=("Debug",))
    capture.add_argument("--condition", required=True, choices=("cold", "warm"))
    capture.add_argument("--route", required=True, choices=("speaker", "wired", "bluetooth", "airplay", "other"))
    capture.add_argument("--network", required=True, choices=("lan", "wifi", "cellular", "offline"))
    capture.add_argument("--delivery-class", required=True, choices=("direct", "converted", "downloaded", "mixed"))
    for name in ("library-items", "queue-occurrences", "ready-downloads"):
        capture.add_argument("--" + name, required=True, type=int)
    comparison = commands.add_parser("compare")
    comparison.add_argument("before", type=pathlib.Path)
    comparison.add_argument("after", type=pathlib.Path)
    args = parser.parse_args()
    try:
        if args.command == "summarize":
            if not re.fullmatch(r"[a-f0-9]{40}", args.source_sha):
                raise ValueError("source SHA must be a full lowercase Git SHA-1")
            if not re.fullmatch(r"[a-f0-9]{64}", args.artifact_sha256):
                raise ValueError("artifact SHA-256 must identify the measured executable")
            if not re.fullmatch(r"[a-f0-9]{64}", args.workload_sha256):
                raise ValueError("workload SHA-256 must identify the private frozen workload")
            if not re.fullmatch(r"\d+(?:\.\d+){0,2}", args.build_number):
                raise ValueError("build number must be numeric")
            if not re.fullmatch(r"\d+\.\d+(?:\.\d+)?", args.marketing_version):
                raise ValueError("marketing version must be numeric")
            if not re.fullmatch(r"\d+(?:\.\d+){0,3}", args.os_version):
                raise ValueError("OS version must be numeric")
            counts = (args.library_items, args.queue_occurrences, args.ready_downloads)
            if any(value < 0 or value > 10_000_000 for value in counts):
                raise ValueError("workload counts must be between zero and ten million")
            identity = dict(sourceSHA=args.source_sha, executableSHA256=args.artifact_sha256,
                            workloadSHA256=args.workload_sha256, buildNumber=args.build_number,
                            marketingVersion=args.marketing_version,
                            platform=args.platform, osVersion=args.os_version,
                            configuration=args.configuration, condition=args.condition,
                            route=args.route, network=args.network, deliveryClass=args.delivery_class,
                            libraryItems=args.library_items, queueOccurrences=args.queue_occurrences,
                            readyDownloads=args.ready_downloads)
            report = summarize(bounded_bytes(args.journal), identity)
        else:
            report = compare(json.loads(bounded_bytes(args.before)), json.loads(bounded_bytes(args.after)))
        print(json.dumps(report, indent=2, sort_keys=True))
    except (ValueError, KeyError, TypeError, OSError) as error:
        # Never echo a raw journal, path or JSON payload on failure.
        print("Performance analysis rejected: " + type(error).__name__, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

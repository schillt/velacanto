#!/usr/bin/env python3
"""Run one real ENOSPC test on a private 128 MiB APFS image, never the host disk.

Coordinator-only native lane. Build the existing Mac isolation scheme first.
This does not exercise physical-iOS system pressure or native asset eviction.
"""

import argparse
import functools
import json
import os
import pathlib
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import uuid

HOST_ID = "com.chameleonenterprise.velacanto.isolationtesting"
SELECTOR = "FoundationDownloadsTests/testActualAPFSOutOfSpacePreservesDownloadsAndRecoversAfterFreeingSpace"
LIMIT = 128 * 1024 * 1024
FLOOR = 2 * 1024 * 1024 * 1024


def run(arguments, timeout=30, failure_log=None):
    try:
        return subprocess.run(arguments, check=True, capture_output=True, timeout=timeout).stdout
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        stderr = (error.stderr or b"").decode("utf-8", errors="replace")[:8192]
        stderr = stderr.replace(str(pathlib.Path.home()), "<home>")
        stderr = re.sub(r"/private/tmp/velacanto-pressure-[^/\s]+", "<fixture>", stderr)
        event = {
            "tool": pathlib.Path(arguments[0]).name,
            "operation": arguments[1] if len(arguments) > 1 else "",
            "returnCode": getattr(error, "returncode", None),
            "timedOut": isinstance(error, subprocess.TimeoutExpired),
            "stderr": stderr,
        }
        line = json.dumps(event, sort_keys=True)
        if failure_log is not None:
            descriptor = os.open(failure_log, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
            with os.fdopen(descriptor, "a", encoding="utf-8") as output:
                output.write(line + "\n")
        print(line, file=sys.stderr, flush=True)
        raise


def expand(value, products):
    if isinstance(value, str):
        return value.replace("__TESTROOT__", str(products))
    if isinstance(value, list):
        return [expand(item, products) for item in value]
    if isinstance(value, dict):
        return {key: expand(item, products) for key, item in value.items()}
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xctestrun", required=True, type=pathlib.Path)
    parser.add_argument("--result-bundle", required=True, type=pathlib.Path)
    args = parser.parse_args()
    os.umask(0o077)
    source = args.xctestrun.resolve(strict=True)
    result = args.result_bundle.absolute()
    failure_log = pathlib.Path(str(result) + ".fixture-failures.jsonl")
    if result.exists() or failure_log.exists():
        raise SystemExit("Result or fixture evidence already exists; preserve prior evidence")
    command = functools.partial(run, failure_log=failure_log)
    configuration = expand(plistlib.loads(source.read_bytes()), source.parent)
    target = configuration.get("VelacantoIsolationTests")
    if not isinstance(target, dict):
        raise SystemExit("Requires the existing single Mac isolation test target")
    host = pathlib.Path(target["TestHostPath"])
    info = plistlib.loads((host / "Contents/Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != HOST_ID:
        raise SystemExit("Unexpected test host identity")
    if info.get("CFBundleSupportedPlatforms") != ["MacOSX"]:
        raise SystemExit("Requires Mac isolation host; no phone or simulator destination")
    container = pathlib.Path.home() / "Library/Containers" / HOST_ID / "Data"
    if not container.is_dir():
        raise SystemExit("Run the ordinary isolation gate first to establish its sandbox container")
    if shutil.disk_usage(container).free < FLOOR + LIMIT:
        raise SystemExit("Insufficient host headroom: require 2 GiB plus the complete image size")
    token = uuid.uuid4().hex
    scratch = pathlib.Path(tempfile.mkdtemp(prefix="velacanto-pressure-", dir="/private/tmp"))
    private = container / "tmp" / ("VelaCantoPressure-" + token)
    private.mkdir(mode=0o700)
    mount = private / "volume"
    mount.mkdir(mode=0o700)
    image = scratch / "bounded.dmg"
    attached = False
    cleanup_ok = False
    try:
        # Blank images default to UDIF/UDRW; -format only supports populated images.
        command(["hdiutil", "create", "-size", "127m", "-fs", "APFS", "-volname", "VelaCantoPressure", str(image)])
        if image.stat().st_size > LIMIT:
            raise RuntimeError("Image exceeded the fixed 128 MiB bound")
        command(["hdiutil", "attach", "-nobrowse", "-owners", "on", "-mountpoint", str(mount), str(image)])
        attached = True
        volume = plistlib.loads(command(["diskutil", "info", "-plist", str(mount)]))
        volume_id = volume.get("VolumeUUID")
        size = os.statvfs(mount).f_blocks * os.statvfs(mount).f_frsize
        if not volume_id or size > LIMIT or os.stat(mount).st_dev == os.stat(private).st_dev:
            raise RuntimeError("Mounted fixture is not the distinct bounded volume")
        if shutil.disk_usage(container).free < FLOOR:
            raise RuntimeError("Host free-space floor was not preserved")
        (mount / "fixture-token").write_text(token, encoding="utf-8")
        environment = target.setdefault("EnvironmentVariables", {})
        environment.update({
            "VELACANTO_PRESSURE_VOLUME": str(mount),
            "VELACANTO_PRESSURE_TOKEN": token,
            "VELACANTO_PRESSURE_UUID": volume_id,
        })
        target["OnlyTestIdentifiers"] = [SELECTOR]
        target.pop("SkipTestIdentifiers", None)
        configuration = {"VelacantoIsolationTests": target, "__xctestrun_metadata__": configuration["__xctestrun_metadata__"]}
        test_run = scratch / "Pressure.xctestrun"
        test_run.write_bytes(plistlib.dumps(configuration))
        print(json.dumps({"kind": "macOS-isolated-APFS", "imageLimitBytes": LIMIT, "hostFreeFloorBytes": FLOOR, "fillerDeadlineSeconds": 60, "physicalIOSPressure": False}), flush=True)
        subprocess.run([
            "xcodebuild", "test-without-building", "-xctestrun", str(test_run),
            "-destination", "platform=macOS", "-parallel-testing-enabled", "NO",
            "-only-testing:VelacantoIsolationTests/" + SELECTOR,
            "-resultBundlePath", str(result),
        ], check=True, timeout=240)
        tests = json.loads(command(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", str(result)]))
        seen = []

        def visit(node):
            if node.get("nodeType") == "Test Case" and node.get("nodeIdentifier", "").removesuffix("()") == SELECTOR:
                seen.append(node.get("result"))
            for child in node.get("children", []):
                visit(child)

        for node in tests.get("testNodes", []):
            visit(node)
        if seen != ["Passed"]:
            raise RuntimeError(f"Pressure test must execute once and pass, never silently skip: {seen}")
    finally:
        if attached:
            # No forced detach and no recursive cleanup across a still-mounted device.
            command(["hdiutil", "detach", str(mount)])
            attached = False
        if not attached:
            mount.rmdir()
            private.rmdir()
            shutil.rmtree(scratch)
            cleanup_ok = True
        if not cleanup_ok:
            print("Pressure fixture retained for safe coordinator cleanup", flush=True)


if __name__ == "__main__":
    main()

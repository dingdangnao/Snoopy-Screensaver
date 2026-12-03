#!/usr/bin/env python3
"""Verify cross-process sync under the actual macOS App Sandbox.

With --bundle /path/SNOOPY.saver, additionally display two isolated sandboxed
saver hosts. User preferences, login items and the installed app are untouched.
"""
import argparse
import json
import os
from pathlib import Path
import platform
import plistlib
import selectors
import shutil
import subprocess
import time
import uuid

parser = argparse.ArgumentParser()
parser.add_argument("--bundle", type=Path)
args = parser.parse_args()
root = Path(__file__).resolve().parents[1]
work = root / ".tmp" / "sandbox-unified"
app = work / "SandboxSaverHost.app"
macos = app / "Contents" / "MacOS"
macos.mkdir(parents=True, exist_ok=True)
binary = macos / "SandboxSaverHost"
identifier = "com.dingdangnao.snoopy.test.sandbox-unified"
suite = "com.dingdangnao.snoopy.test.sandbox." + str(uuid.uuid4())
group = "test-" + str(uuid.uuid4())
preference = Path.home() / "Library" / "Preferences" / (suite + ".plist")
forbidden = work / "outside-container"
forbidden.mkdir(exist_ok=True)
info = {"CFBundleIdentifier": identifier, "CFBundleExecutable": binary.name,
        "CFBundlePackageType": "APPL", "LSUIElement": True}
(app / "Contents" / "Info.plist").write_bytes(plistlib.dumps(info))
entitlements = work / "entitlements.plist"
entitlements.write_bytes(plistlib.dumps({
    "com.apple.security.app-sandbox": True,
    "com.apple.security.temporary-exception.files.absolute-path.read-only": ["/"],
    "com.apple.security.cs.disable-library-validation": True,
    "com.apple.security.network.client": True,
    "com.apple.security.network.server": True,
}))
target = "arm64e-apple-macos14.0" if platform.machine() == "arm64" else "x86_64-apple-macos14.0"
subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-target", target, "-module-cache-path", str(work / "ModuleCache"),
                "-framework", "AppKit", "-framework", "ScreenSaver",
                *map(str, sorted((root / "Sources" / "SnoopyTVCore").glob("*.swift"))),
                str(root / "Tools" / "SandboxUnifiedDisplaysSmoke.swift"), "-o", str(binary)], check=True)
subprocess.run(["codesign", "--force", "--sign", "-", "--entitlements", str(entitlements), str(app)], check=True)
records = [[], []]
processes = []
streams = []
selector = selectors.DefaultSelector()


def setting(value):
    temporary = preference.with_suffix(".tmp")
    temporary.write_bytes(plistlib.dumps({"SnoopyUnifiedDisplaysEnabled": value}))
    temporary.chmod(0o600)
    temporary.replace(preference)


def start(index, duration):
    stderr = (work / f"{'render' if args.bundle else 'coordinate'}-{index}.log").open("w")
    streams.append(stderr)
    command = [str(binary), suite, str(forbidden), group, str(duration), str(index)]
    if args.bundle:
        command.append(str(args.bundle.resolve()))
    child = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=stderr, bufsize=0)
    processes.append(child)
    selector.register(child.stdout, selectors.EVENT_READ, [index, bytearray()])


def poll(seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        for key, _ in selector.select(min(0.1, max(0, deadline - time.monotonic()))):
            data = os.read(key.fileobj.fileno(), 65536)
            if not data:
                selector.unregister(key.fileobj)
                continue
            index, buffer = key.data
            buffer.extend(data)
            while b"\n" in buffer:
                line, _, rest = buffer.partition(b"\n")
                buffer[:] = rest
                records[index].append(json.loads(line))


try:
    setting(True)
    start(0, 26 if args.bundle else 8)
    deadline = time.monotonic() + 15
    expected = "render" if args.bundle else "snapshot"
    while not any(row["kind"] == expected for row in records[0]) and time.monotonic() < deadline:
        poll(0.1)
    assert any(row["kind"] == expected for row in records[0]), "first sandbox host did not start"
    poll(0.5)
    start(1, 24 if args.bundle else 8)
    if args.bundle:
        poll(22)
        assert all(process.poll() is None for process in processes), "a rendering host exited early"
    else:
        poll(1)
        setting(False)
        poll(0.5)
        setting(True)
        poll(0.5)
        processes[0].kill()
        processes[0].wait(timeout=3)
        poll(1)
    for rows in records:
        environment = next(row for row in rows if row["kind"] == "environment")
        assert environment["container"] == identifier
        assert environment["externalWritable"] is False
        assert environment["containerSetting"] is False
        assert environment["effectiveSetting"] is True
    report = {"passed": True, "actualAppSandbox": True, "separateProcesses": True,
              "containerSettingFalseExternalSettingTrue": True, "outsideContainerWriteDenied": True}
    if args.bundle:
        for rows in records:
            preview = next(row for row in rows if row["kind"] == "preview")
            assert preview == {"kind": "preview", "role": "independent", "unified": False}
        first = [row for row in records[0] if row["kind"] == "render"]
        second = [row for row in records[1] if row["kind"] == "render"]
        matches, phases = [], set()
        for row in second:
            if not first:
                continue
            other = min(first, key=lambda candidate: abs(row["time"] - candidate["time"]))
            if abs(row["time"] - other["time"]) > 0.25:
                continue
            a, b = row["state"], other["state"]
            keys = ["displaySyncRevision", "currentAssetID", "idleSceneID", "paletteID"]
            if a["displaySyncRevision"] and a["currentAssetID"] and all(a[key] == b[key] for key in keys):
                assert {a["displaySyncRole"], b["displaySyncRole"]} == {"leader", "follower"}
                assert a["unifiedDisplaysEnabled"] and b["unifiedDisplaysEnabled"]
                assert a["displaySyncDirectory"] == b["displaySyncDirectory"]
                assert "/Library/Containers/" in a["displaySyncDirectory"]
                matches.append(row["time"])
                phases.add("idle" if a["idleSceneID"] else "active")
        assert len(matches) >= 40, f"too few matching render samples: {len(matches)}"
        assert phases == {"active", "idle"}, f"missing render phases: {phases}"
        screenshots = []
        for index, rows in enumerate(records):
            latest = next(row for row in reversed(rows) if row["kind"] == "render")
            image = work / f"sandbox-display-{index + 1}.png"
            subprocess.run(["/usr/sbin/screencapture", "-x", "-o", "-l", str(latest["windowNumber"]), str(image)], check=True)
            screenshots.append(str(image))
        report.update(bundle=str(args.bundle.resolve()), matchingSamples=len(matches),
                      matchingSpanSeconds=round(max(matches)-min(matches), 2),
                      matchingPhases=sorted(phases), previewExcluded=True, screenshots=screenshots)
    else:
        first = {row["revision"]: row["payload"] for row in records[0] if row["kind"] == "snapshot" and row["role"] == "leader"}
        second = [row for row in records[1] if row["kind"] == "snapshot"]
        received = [row for row in second if row["role"] == "follower" and first.get(row["revision"]) == row["payload"]]
        assert len(received) >= 3
        assert any(row["role"] == "leader" for row in second), "no takeover after first process was killed"
        for rows in records:
            states = [row["enabled"] for row in rows if row["kind"] == "setting"]
            assert states[:3] == [True, False, True], states
        report.update(matchedSnapshots=len(received), leaderCrashTakeover=True, settingChangesPropagate=True)
    (work / ("render-verification.json" if args.bundle else "verification.json")).write_text(json.dumps(report, indent=2))
    print(json.dumps(report, indent=2))
finally:
    for process in processes:
        if process.poll() is None:
            process.terminate()
        process.wait(timeout=5)
    poll(0.1)
    preference.unlink(missing_ok=True)
    container = Path.home() / "Library" / "Containers" / identifier / "Data" / "Library"
    (container / "Preferences" / (suite + ".plist")).unlink(missing_ok=True)
    shutil.rmtree(container / "Caches" / "SNOOPY" / "DisplayPlayback" / ("screensaver" if args.bundle else group), ignore_errors=True)
    for stream in streams:
        stream.close()
    (work / ("render-observations.json" if args.bundle else "observations.json")).write_text(json.dumps(records, indent=2))

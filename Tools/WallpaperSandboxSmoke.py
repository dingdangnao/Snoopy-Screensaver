#!/usr/bin/env python3
"""Verify what the wallpaper extension relies on under the actual App Sandbox.

A test app signed with the extension's kind of entitlements (sandboxed, one
shared preference domain readable) must see a setting as soon as it is saved,
not when the preference file is rewritten seconds later, and must keep the
scenes it played in its own container, because it may not write the domain.
The user's preferences and the installed programs are untouched.
"""
import json
from pathlib import Path
import platform
import plistlib
import shutil
import subprocess
import time
import uuid

root = Path(__file__).resolve().parents[1]
work = root / ".tmp" / "wallpaper-sandbox"
app = work / "WallpaperSandboxHost.app"
macos = app / "Contents" / "MacOS"
macos.mkdir(parents=True, exist_ok=True)
binary = macos / "WallpaperSandboxHost"
unsandboxed = work / "WallpaperSandboxWriter"
identifier = "com.dingdangnao.snoopy.test.wallpaper-sandbox"
suite = "com.dingdangnao.snoopy.test.wallpaper." + str(uuid.uuid4())
preference = Path.home() / "Library" / "Preferences" / (suite + ".plist")
container = Path.home() / "Library" / "Containers" / identifier / "Data" / "Library"
memory_file = container / "Application Support" / "Snoopy" / "SelectionMemory.json"
info = {"CFBundleIdentifier": identifier, "CFBundleExecutable": binary.name,
        "CFBundlePackageType": "APPL", "LSUIElement": True}
(app / "Contents" / "Info.plist").write_bytes(plistlib.dumps(info))
entitlements = work / "entitlements.plist"
entitlements.write_bytes(plistlib.dumps({
    "com.apple.security.app-sandbox": True,
    "com.apple.security.temporary-exception.shared-preference.read-only": [suite],
}))
target = "arm64-apple-macos14.0" if platform.machine() == "arm64" else "x86_64-apple-macos14.0"
subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", "-target", target,
                "-module-cache-path", str(work / "ModuleCache"),
                *map(str, sorted((root / "Sources" / "SnoopyTVCore").glob("*.swift"))),
                str(root / "Tools" / "WallpaperSandboxSmoke.swift"), "-o", str(unsandboxed)], check=True)
shutil.copy2(unsandboxed, binary)
subprocess.run(["codesign", "--force", "--sign", "-", "--entitlements", str(entitlements), str(app)], check=True)


def defaults(*arguments):
    return subprocess.run(["/usr/bin/defaults", *arguments], check=True, capture_output=True, text=True).stdout


def run(*arguments):
    output = subprocess.run([str(binary), suite, *arguments], check=True, capture_output=True, text=True, timeout=30).stdout
    return [json.loads(line) for line in output.splitlines()]


def recent(memory):
    return memory["recentIDsByPool"]["smoke"]


processes = []
seeded = json.dumps({"recentIDs": ["outside"], "playCounts": {"outside": 1}, "lastSelectedIDByPool": {"smoke": "outside"},
                     "recentIDsByPool": {"smoke": ["outside"]}, "playCountsByPool": {"smoke": {"outside": 1}}}).encode()
try:
    memory_file.unlink(missing_ok=True)
    defaults("write", suite, "SnoopySelectionMemory", "-data", seeded.hex())
    defaults("write", suite, "SnoopySoundVolume", "-float", "0.5")

    # The scenes played: taken over from the shared domain once, then kept
    # in the container across processes.
    first = run("memory", "inside-1")
    environment = first[0]
    assert environment["container"] == identifier, environment
    assert environment["sharedDomain"] == "readOnly", environment
    assert environment["memoryFile"] == str(memory_file), environment
    assert first[1] == {"kind": "loaded", "recent": ["outside"]}, first
    assert recent(json.loads(memory_file.read_text())) == ["inside-1", "outside"]
    second = run("memory", "inside-2")
    assert second[1] == {"kind": "loaded", "recent": ["inside-1", "outside"]}, second
    assert recent(json.loads(memory_file.read_text())) == ["inside-2", "inside-1", "outside"]
    shared = plistlib.loads(subprocess.run(["/usr/bin/defaults", "export", suite, "-"], check=True, capture_output=True).stdout)
    assert shared["SnoopySelectionMemory"] == seeded and "SnoopySmokeWrite" not in shared, shared.keys()

    # A setting saved by a running process, as the companion saves it, is
    # read at once. The file on disk follows seconds later; its lag is
    # reported for comparison.
    watcher = subprocess.Popen([str(binary), suite, "watch", "60"], stdout=subprocess.PIPE, text=True)
    writer = subprocess.Popen([str(unsandboxed), suite, "write", "-"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    processes += [watcher, writer]
    assert json.loads(watcher.stdout.readline())["kind"] == "environment"
    assert json.loads(watcher.stdout.readline())["volume"] == 0.5
    assert json.loads(writer.stdout.readline())["sharedDomain"] == "own"
    delays, file_lags = [], []
    for volume in (0.25, 0.75, 0.125):
        writer.stdin.write(f"{volume}\n")
        writer.stdin.flush()
        written = json.loads(writer.stdout.readline())["time"]
        row = json.loads(watcher.stdout.readline())
        assert row["volume"] == volume, row
        delays.append(round(row["time"] - written, 3))
        deadline = time.time() + 15
        while time.time() < deadline and plistlib.loads(preference.read_bytes()).get("SnoopySoundVolume") != volume:
            time.sleep(0.02)
        on_disk = plistlib.loads(preference.read_bytes()).get("SnoopySoundVolume") == volume
        file_lags.append(round(time.time() - written, 3) if on_disk else None)
    assert max(delays) < 0.5, delays
    report = {"passed": True, "actualAppSandbox": True, "sharedDomainReadOnly": True,
              "memoryKeptInContainer": True, "memoryInheritedFromSharedDomain": True,
              "settingSeenAfterSeconds": delays, "fileRewrittenAfterSeconds": file_lags}
    (work / "verification.json").write_text(json.dumps(report, indent=2))
    print(json.dumps(report, indent=2))
finally:
    for process in processes:
        process.kill()
        process.wait(timeout=5)
    subprocess.run(["/usr/bin/defaults", "delete", suite], capture_output=True)
    preference.unlink(missing_ok=True)
    memory_file.unlink(missing_ok=True)

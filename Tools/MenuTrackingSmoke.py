#!/usr/bin/env python3
"""Run the production menu delegate with isolated state and real AppKit menus.

Add --popups to also exercise AppKit's own menu tracking/closing callbacks.
Those brief test menus do not select actions or touch the installed app.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid


root = Path(__file__).resolve().parents[1]
work = root / ".tmp" / "menu-tracking"
work.mkdir(parents=True, exist_ok=True)
source = (root / "App" / "main.swift").read_text()
marker = "// Keep one UI process even when separate saver hosts ask for it simultaneously."
assert source.count(marker) == 1
test_main = work / "main.swift"
test_main.write_text(source.split(marker)[0] + (root / "Tools" / "MenuTrackingSmoke.swift").read_text())
executable = work / "MenuTrackingSmoke"
sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
subprocess.run([
    "xcrun", "swiftc", "-swift-version", "5", "-sdk", sdk,
    "-module-cache-path", str(work / "ModuleCache"),
    "-framework", "AppKit", "-framework", "ScreenSaver",
    *map(str, sorted((root / "Sources" / "SnoopyTVCore").glob("*.swift"))),
    str(root / "App" / "SoundMenu.swift"), str(test_main), "-o", str(executable),
], check=True)
with tempfile.TemporaryDirectory(prefix="snoopy-menu-weather-") as cache:
    environment = dict(os.environ)
    environment.update(
        SNOOPY_PREFERENCES_SUITE=f"com.dingdangnao.snoopy.test.menu.{uuid.uuid4()}",
        SNOOPY_WEATHER_CACHE_ROOT=cache,
        SNOOPY_DISABLE_COMPANION="1",
    )
    result = subprocess.run([str(executable), *sys.argv[1:]], env=environment, text=True,
                            capture_output=True, timeout=60)
    sys.stdout.write(result.stdout)
    sys.stderr.write(result.stderr)
    if result.returncode == 0:
        (work / ("popups.json" if "--popups" in sys.argv else "verification.json")).write_text(result.stdout)
    raise SystemExit(result.returncode)

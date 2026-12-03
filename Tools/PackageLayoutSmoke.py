#!/usr/bin/env python3
"""Check the release archive and its launcher without installing anything."""
import json
import os
from pathlib import Path
import subprocess
import stat
import sys
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parents[1]
if len(sys.argv) != 2:
    raise SystemExit("usage: PackageLayoutSmoke.py /path/to/Snoopy.saver")
product = Path(sys.argv[1]).resolve()
(ROOT / ".tmp").mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(prefix="package-layout-", dir=ROOT / ".tmp") as temporary:
    work = Path(temporary)
    assets = work / "asset source with spaces"
    (assets / "SnoopyAssets").mkdir(parents=True)
    (assets / "asset-index.json").write_text('{"assetRoot":"SnoopyAssets"}')
    (assets / "SnoopyAssets/frame.heic").write_bytes(b"media fixture")
    (assets / "DerivedMedia").mkdir()
    (assets / "DerivedMedia/derived-media-index.json").write_text("{}")
    (assets / "DerivedMedia/proxy.mov").write_bytes(b"proxy fixture")
    (assets / "Runtime").mkdir()
    (assets / "Runtime/do-not-package").write_bytes(b"excluded fixture")
    for full in (False, True):
        output = work / ("full.zip" if full else "program.zip")
        arguments = ["/bin/bash", str(ROOT / "scripts/package_release.sh"), str(product), str(output)]
        if full:
            arguments += ["--include-assets", str(assets)]
        subprocess.run(arguments, check=True, stdout=subprocess.DEVNULL)
        extracted = work / ("full unpack with spaces" if full else "program unpack with spaces")
        with zipfile.ZipFile(output) as archive:
            assert archive.testzip() is None
            names = archive.namelist()
            assert not any("Runtime" in name or "do-not-package" in name for name in names)
            assert ("Snoopy/AssetPack/SnoopyAssets/frame.heic" in names) == full
            assert ("Snoopy/AssetPack/DerivedMedia/proxy.mov" in names) == full
        subprocess.run(["/usr/bin/ditto", "-x", "-k", str(output), str(extracted)], check=True)
        package = extracted / "Snoopy"
        for relative in ("Install Snoopy.command", "install_saver.sh", "Snoopy.saver/Contents/Helpers/SnoopyCompanion.app/Contents/MacOS/SnoopyCompanion"):
            assert (package / relative).stat().st_mode & stat.S_IXUSR, relative
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(package / "Snoopy.saver")], check=True)
        for original in product.rglob("*"):
            if original.is_file():
                assert original.read_bytes() == (package / "Snoopy.saver" / original.relative_to(product)).read_bytes(), str(original)
        installer = package / "install_saver.sh"
        assert installer.read_bytes() == (ROOT / "scripts/install_saver.sh").read_bytes()
        installer.write_text('#!/bin/bash\nprintf "%s\\n" "$@" > "$SNOOPY_PACKAGE_TEST_ARGUMENTS"\n')
        log = work / ("full-args" if full else "program-args")
        env = os.environ.copy()
        env["SNOOPY_PACKAGE_TEST_ARGUMENTS"] = str(log)
        subprocess.run(["/bin/bash", str(package / "Install Snoopy.command")], env=env, check=True)
        expected = [str(package / "Snoopy.saver")]
        if full:
            expected += ["--assets-source", str(package / "AssetPack"), "--derived-source", str(package / "AssetPack/DerivedMedia")]
        assert log.read_text().splitlines() == expected
        print("PASS", "full package with asset paths" if full else "program package without assets")

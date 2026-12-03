#!/usr/bin/env python3
"""Verify the PKG builder rejects asset inputs before signing or packaging."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
builder = ROOT / "scripts/package_pkg.sh"
(ROOT / ".tmp").mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(prefix="pkg-program-only-", dir=ROOT / ".tmp") as temporary:
    work = Path(temporary)
    output = work / "forbidden.pkg"
    included = subprocess.run(["/bin/bash", str(builder), str(work / "absent.saver"), str(output),
                               "--include-assets", str(work / "AssetPack")], capture_output=True, text=True)
    assert included.returncode == 2 and "不支持 --include-assets" in included.stderr, included.stderr
    assert not output.exists()
    print("PASS explicit --include-assets rejection")
    for asset_path in ["Contents/Resources/SnoopyAssets", "Contents/Resources/DerivedMedia",
                       "Contents/Helpers/Extra/AssetPack", "Contents/Resources/extra/example.icasset"]:
        with tempfile.TemporaryDirectory(dir=work) as fixture:
            saver = Path(fixture) / "Snoopy.saver"
            helper = saver / "Contents/Helpers/SnoopyCompanion.app/Contents/MacOS/SnoopyCompanion"
            helper.parent.mkdir(parents=True)
            helper.write_text("#!/bin/bash\nexit 0\n")
            helper.chmod(0o755)
            (saver / asset_path).mkdir(parents=True)
            result = subprocess.run(["/bin/bash", str(builder), str(saver), str(output)], capture_output=True, text=True)
            assert result.returncode != 0 and "构建产物中仍有素材" in result.stderr, result.stderr
            assert not output.exists()
            print("PASS reject embedded", asset_path)

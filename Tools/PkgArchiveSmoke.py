#!/usr/bin/env python3
"""Inspect and extract a small native pkg; never install it into a user domain."""
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[1]
if len(sys.argv) != 3:
    raise SystemExit("usage: PkgArchiveSmoke.py SOURCE.saver OUTPUT.pkg")
source, package = map(lambda value: Path(value).resolve(), sys.argv[1:])
subprocess.run([sys.executable, str(ROOT / "scripts/pkg/verify_archive.py"), str(package)], check=True)
with tempfile.TemporaryDirectory(prefix="pkg-archive-", dir=ROOT / ".tmp") as temporary:
    extracted = Path(temporary) / "expanded"
    subprocess.run(["/usr/sbin/pkgutil", "--expand-full", str(package), str(extracted)], check=True)
    distribution = ET.parse(extracted / "Distribution").getroot()
    assert distribution.find("domains").attrib == {"enable_anywhere": "false", "enable_currentUserHome": "true", "enable_localSystem": "false"}
    info = ET.parse(extracted / "SnoopyInstaller.pkg/PackageInfo").getroot()
    assert info.attrib["relocatable"] == "false"
    assert int(info.find("payload").attrib["installKBytes"]) > 0
    assert not info.findall(".//bundle"), "staging payload must not relocate installed bundles"
    payload_saver, = extracted.rglob("SNOOPY.saver")
    assert [item.name for item in payload_saver.parent.iterdir()] == ["SNOOPY.saver"], "PKG payload must contain only the program"
    assert not any(item.name in {"SnoopyAssets", "DerivedMedia", "AssetPack"} or item.suffix == ".icasset"
                   for item in payload_saver.rglob("*")), "PKG must not contain media packs"
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(payload_saver)], check=True)
    for original in source.rglob("*"):
        if original.is_file():
            copy = payload_saver / original.relative_to(source)
            assert copy.read_bytes() == original.read_bytes(), str(original)
            assert stat.S_IMODE(copy.stat().st_mode) == stat.S_IMODE(original.stat().st_mode), str(original)
    scripts = extracted / "SnoopyInstaller.pkg/Scripts"
    assert (scripts / "install_saver.sh").read_bytes() == (ROOT / "scripts/install_saver.sh").read_bytes()
    for name in ("preinstall", "postinstall"):
        assert (scripts / name).stat().st_mode & stat.S_IXUSR
        subprocess.run(["/bin/bash", "-n", str(scripts / name)], check=True)
    domains = subprocess.run(["/usr/sbin/installer", "-dominfo", "-pkg", str(package)], check=True, capture_output=True, text=True).stdout.strip()
    assert domains == "CurrentUserHomeDirectory", domains
print("PASS native package: current-user-only, nonrelocatable staged payload, signatures, exact bytes and modes, bundled transaction")

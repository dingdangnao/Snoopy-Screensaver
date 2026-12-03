#!/usr/bin/env python3
"""Verify the release writer and >4 GiB offsets without allocating gigabytes."""
import importlib.util
from pathlib import Path
import os
import stat
import subprocess
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("release_zip", ROOT / "scripts/create_release_zip.py")
writer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(writer)
(ROOT / ".tmp").mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(prefix="zip64-smoke-", dir=ROOT / ".tmp") as temporary:
    work = Path(temporary)
    package = work / "Snoopy"
    package.mkdir()
    payload = os.urandom(32 * 1024)
    (package / "media.heic").write_bytes(payload)
    script = package / "Install Snoopy.command"
    script.write_text("#!/bin/bash\nexit 0\n")
    script.chmod(0o755)
    (package / "link").symlink_to("media.heic")
    archive_path = work / "forced-zip64.zip"
    original_limit = zipfile.ZIP64_LIMIT
    try:
        # Run the actual production writer through the ZIP64 member and offset
        # branches with small fixtures rather than constructing a second writer.
        zipfile.ZIP64_LIMIT = 1024
        writer.archive_directory(package, archive_path)
    finally:
        zipfile.ZIP64_LIMIT = original_limit
    with zipfile.ZipFile(archive_path) as archive:
        assert archive.infolist()[0].header_offset == 0
        assert archive.read("Snoopy/media.heic") == payload
        assert archive.getinfo("Snoopy/Install Snoopy.command").external_attr >> 16 & stat.S_IXUSR
        assert stat.S_ISLNK(archive.getinfo("Snoopy/link").external_attr >> 16)
        assert archive.testzip() is None
    subprocess.run(["/usr/bin/unzip", "-tqq", str(archive_path)], check=True)
    print("PASS production writer with forced ZIP64 members, modes, symlink and CRC")

    sparse_path = work / "sparse-over-4g.zip"
    with zipfile.ZipFile(sparse_path, "w", compression=zipfile.ZIP_STORED, allowZip64=True) as archive:
        archive.writestr("Snoopy/", b"")
        archive.writestr("Snoopy/first", b"before the 4 GiB boundary")
        # ZIP permits padding between members. A sparse hole tests the exact
        # 64-bit offsets while consuming only a few filesystem blocks.
        archive.start_dir = (1 << 32) + 4096
        archive.writestr("Snoopy/last", b"after the 4 GiB boundary")
    with zipfile.ZipFile(sparse_path) as archive:
        assert archive.getinfo("Snoopy/").header_offset == 0
        assert archive.getinfo("Snoopy/last").header_offset == (1 << 32) + 4096
        assert archive.testzip() is None
    subprocess.run(["/usr/bin/unzip", "-tqq", str(sparse_path)], check=True)
    assert sparse_path.stat().st_size > (1 << 32)
    assert sparse_path.stat().st_blocks * 512 < 1024 * 1024
    print("PASS sparse archive beyond 4 GiB; early offset 0, late offset 4294971392, Python and system unzip")

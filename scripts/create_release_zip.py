#!/usr/bin/env python3
"""Create a ZIP64 release with Unix modes and unchanged bundle file bytes."""
import os
from pathlib import Path
import stat
import sys
import zipfile


PRECOMPRESSED_EXTENSIONS = frozenset({
    ".mov", ".mp4", ".m4v", ".m4a", ".aac", ".mp3",
    ".heic", ".heif", ".png", ".jpg", ".jpeg", ".webp",
    ".zip", ".gz", ".bz2", ".xz", ".zst", ".car",
})


def archive_directory(directory: Path, output: Path) -> None:
    directory = directory.resolve(strict=True)
    if not directory.is_dir():
        raise ValueError("the release source must be a directory")
    # Python emits ZIP64 fields for both large members and large central-directory
    # offsets. In particular, an early member keeps offset 0 in a >4 GiB archive.
    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED,
                         compresslevel=6, allowZip64=True, strict_timestamps=False) as archive:
        entries = [directory, *sorted(directory.rglob("*"))]
        for path in entries:
            name = path.relative_to(directory.parent).as_posix()
            mode = path.lstat().st_mode
            if stat.S_ISLNK(mode):
                item = zipfile.ZipInfo(name)
                item.create_system = 3
                item.external_attr = (mode & 0xFFFF) << 16
                archive.writestr(item, os.readlink(path).encode("utf-8"))
            elif stat.S_ISREG(mode) or stat.S_ISDIR(mode):
                # Store already-compressed media without re-deflating gigabytes
                # of HEVC/HEIC/PNG/M4A data (~10x faster packaging with ~0%
                # size penalty). ZipInfo.from_file records st_mode cleanly.
                compress_type = (
                    zipfile.ZIP_STORED
                    if stat.S_ISREG(mode) and path.suffix.lower() in PRECOMPRESSED_EXTENSIONS
                    else zipfile.ZIP_DEFLATED
                )
                archive.write(path, name, compress_type=compress_type)
            else:
                raise ValueError(f"unsupported release entry: {name}")
    # Validate every member before the shell installer publishes the final name.
    # This also rejects central-directory offsets that cannot locate a member.
    with zipfile.ZipFile(output) as archive:
        damaged = archive.testzip()
        if damaged is not None:
            raise zipfile.BadZipFile(f"release verification failed: {damaged}")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("usage: create_release_zip.py DIRECTORY OUTPUT.zip")
    archive_directory(Path(sys.argv[1]), Path(sys.argv[2]))

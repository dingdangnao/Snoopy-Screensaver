#!/usr/bin/env python3
"""Stream-check every XAR member without duplicating a multi-GB pkg on disk."""
import hashlib
from pathlib import Path
import struct
import sys
import xml.etree.ElementTree as ET
import zlib


def verify_archive(path):
    path = Path(path)
    with path.open("rb") as stream:
        header = stream.read(28)
        if len(header) != 28:
            raise ValueError("truncated XAR header")
        magic, header_size, version, compressed_size, xml_size, _ = struct.unpack(">4sHHQQI", header)
        if magic != b"xar!" or version != 1 or header_size < 28:
            raise ValueError("invalid XAR header")
        if compressed_size > 32 * 1024 * 1024 or xml_size > 128 * 1024 * 1024:
            raise ValueError("unexpectedly large XAR table")
        stream.seek(header_size)
        compressed = stream.read(compressed_size)
        document = zlib.decompress(compressed)
        if len(document) != xml_size:
            raise ValueError("XAR table size mismatch")
        root = ET.fromstring(document)
        heap = header_size + compressed_size
        archive_size = path.stat().st_size

        def check_range(offset, length, expected, algorithm):
            if offset < 0 or length < 0 or heap + offset + length > archive_size:
                raise ValueError("XAR member is outside archive")
            digest = hashlib.new(algorithm)
            stream.seek(heap + offset)
            remaining = length
            while remaining:
                chunk = stream.read(min(8 * 1024 * 1024, remaining))
                if not chunk:
                    raise ValueError("truncated XAR member")
                digest.update(chunk)
                remaining -= len(chunk)
            if digest.hexdigest().lower() != expected.lower():
                raise ValueError("XAR member checksum mismatch")

        checksum = root.find("toc/checksum")
        if checksum is None:
            raise ValueError("XAR table checksum missing")
        checksum_offset_text = checksum.findtext("offset")
        checksum_size_text = checksum.findtext("size")
        checksum_style = checksum.attrib.get("style")
        if checksum_offset_text is None or checksum_size_text is None or not checksum_style:
            raise ValueError("XAR table checksum metadata missing")
        checksum_offset = int(checksum_offset_text)
        checksum_size = int(checksum_size_text)
        if checksum_offset < 0 or checksum_size <= 0 or heap + checksum_offset + checksum_size > archive_size:
            raise ValueError("XAR table checksum is outside archive")
        stream.seek(heap + checksum_offset)
        saved = stream.read(checksum_size)
        if hashlib.new(checksum_style, compressed).digest() != saved:
            raise ValueError("XAR table checksum mismatch")
        checked = 0
        for data in root.findall(".//file/data"):
            digest = data.find("archived-checksum")
            if digest is None or not digest.text:
                raise ValueError("XAR member checksum missing")
            check_range(int(data.findtext("offset")), int(data.findtext("length")),
                        digest.text.strip(), digest.attrib["style"])
            checked += 1
        if checked == 0:
            raise ValueError("XAR contains no files")
        return checked


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: verify_archive.py installer.pkg")
    print(f"Verified {verify_archive(sys.argv[1])} package members")

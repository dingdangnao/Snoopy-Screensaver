#!/usr/bin/env python3
"""Check 64-bit native-package offsets and corruption detection with sparse XAR."""
import hashlib
import importlib.util
from pathlib import Path
import struct
import subprocess
import tempfile
import xml.etree.ElementTree as ET
import zlib


ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("verify_pkg", ROOT / "scripts/pkg/verify_archive.py")
verifier = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verifier)
with tempfile.TemporaryDirectory(prefix="pkg-large-offset-", dir=ROOT / ".tmp") as temporary:
    archive = Path(temporary) / "sparse.pkg"
    content = b"payload after the 4 GiB boundary"
    offset = (1 << 32) + 4096
    document = ET.Element("xar")
    toc = ET.SubElement(document, "toc")
    checksum = ET.SubElement(toc, "checksum", style="sha1")
    ET.SubElement(checksum, "offset").text = "0"
    ET.SubElement(checksum, "size").text = "20"
    item = ET.SubElement(toc, "file", id="1")
    ET.SubElement(item, "name").text = "LargeSegmentedPayload"
    ET.SubElement(item, "type").text = "file"
    data = ET.SubElement(item, "data")
    ET.SubElement(data, "offset").text = str(offset)
    ET.SubElement(data, "length").text = str(len(content))
    ET.SubElement(data, "size").text = str(len(content))
    ET.SubElement(data, "encoding", style="application/octet-stream")
    for kind in ("archived-checksum", "extracted-checksum"):
        ET.SubElement(data, kind, style="sha1").text = hashlib.sha1(content).hexdigest()
    xml = ET.tostring(document, encoding="utf-8")
    compressed = zlib.compress(xml)
    heap = 28 + len(compressed)
    with archive.open("wb") as stream:
        stream.write(struct.pack(">4sHHQQI", b"xar!", 28, 1, len(compressed), len(xml), 1))
        stream.write(compressed)
        stream.write(hashlib.sha1(compressed).digest())
        stream.seek(heap + offset)
        stream.write(content)
    assert archive.stat().st_size > (1 << 32)
    assert archive.stat().st_blocks * 512 < 1024 * 1024
    assert verifier.verify_archive(archive) == 1
    listing = subprocess.run(["/usr/bin/xar", "-tf", str(archive)], check=True, capture_output=True, text=True)
    assert listing.stdout.strip() == "LargeSegmentedPayload"
    with archive.open("r+b") as stream:
        stream.seek(heap + offset)
        stream.write(b"X")
    try:
        verifier.verify_archive(archive)
        raise AssertionError("corrupt package was accepted")
    except ValueError as error:
        assert "checksum mismatch" in str(error)
print("PASS native XAR beyond 4 GiB and corrupted-payload rejection without extra disk allocation")

"""NPVT table cipher recovered from the local Android package.

The package supplies the white-box tables at runtime; they are never written to
this project. JADX is required to obtain its Java representation.
"""

import functools
import re
import struct
import subprocess
import sys
import tempfile
from pathlib import Path


class DecoderError(ValueError):
    """The decoder cannot load or process the supplied package."""


@functools.lru_cache(maxsize=2)
def _tables(apk: str):
    if getattr(sys, "frozen", False):
        blob = (Path(sys._MEIPASS) / "npvt_tables.bin").read_bytes()
        if len(blob) != 36864:
            raise DecoderError("Invalid embedded cipher tables")
        byte_table = tuple(tuple(blob[i * 256:(i + 1) * 256]) for i in range(16))
        words = struct.unpack(">8192I", blob[4096:])
        return (byte_table, *(tuple(tuple(words[n * 4096 + i * 256:n * 4096 + (i + 1) * 256])
                                      for i in range(16)) for n in range(2)))
    path = Path(apk).resolve(strict=True)
    results = []
    with tempfile.TemporaryDirectory(prefix="npvt-tables-") as temp:
        for name, kind in (("wh.a", "byte"), ("wh.b", "int"), ("wh.c", "int")):
            output = Path(temp) / (name + ".java")
            try:
                subprocess.run(
                    ["jadx", "-q", "--single-class", name,
                     "--single-class-output", str(output), str(path)],
                    check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                    timeout=120,
                )
                source = output.read_text(encoding="utf-8")
            except (OSError, subprocess.SubprocessError) as exc:
                raise DecoderError("Unable to extract cipher tables from APK") from exc
            matches = re.findall(r"new " + kind + r"\[\]\{([^}]*)\}", source)
            if len(matches) != 16:
                raise DecoderError("APK has an unsupported cipher table layout")
            try:
                rows = tuple(tuple(int(x.strip()) & (255 if kind == "byte" else 0xffffffff)
                                   for x in row.split(",")) for row in matches)
            except ValueError as exc:
                raise DecoderError("Invalid cipher table") from exc
            if any(len(row) != 256 for row in rows):
                raise DecoderError("APK has an unsupported cipher table size")
            results.append(rows)
    return tuple(results)


_SHIFT = (0, 5, 10, 15, 4, 9, 14, 3, 8, 13, 2, 7, 12, 1, 6, 11)


def _block(counter, tables):
    last, mbl, ty = tables
    state = [counter[i] for i in _SHIFT]
    for column in range(4):
        start = column * 4
        for table in (ty, mbl):
            words = [table[start + i][state[start + i]] for i in range(4)]
            combined = words[0] ^ words[1] ^ words[2] ^ words[3]
            for i in range(4):
                state[start + i] = (combined >> (24 - 8 * i)) & 255
    return bytes(last[i][state[_SHIFT[i]]] for i in range(16))


def decrypt(data: bytes, apk: str | Path) -> bytes:
    """Decrypt one IV-prefixed ciphertext using tables from the supplied APK."""
    if not isinstance(data, bytes):
        raise TypeError("data must be bytes")
    if len(data) < 16:
        raise DecoderError("ciphertext must include a 16-byte counter")
    tables = _tables(str(Path(apk).resolve()))
    counter = int.from_bytes(data[:16], "big")
    result = bytearray(len(data) - 16)
    payload = memoryview(data)[16:]
    for offset in range(0, len(payload), 16):
        stream = _block(counter.to_bytes(16, "big"), tables)
        chunk = payload[offset:offset + 16]
        for i, value in enumerate(chunk):
            result[offset + i] = value ^ stream[i]
        counter = (counter + 1) & ((1 << 128) - 1)
    return bytes(result)

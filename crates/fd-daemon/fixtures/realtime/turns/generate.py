"""Regenerate the offline moving-button fixtures with Python 3."""
from pathlib import Path
from struct import pack
from zlib import compress, crc32


def chunk(kind, data):
    return pack(">I", len(data)) + kind + data + pack(">I", crc32(kind + data))


for state, (x, y) in enumerate([(60, 80), (780, 420), (600, 80), (60, 420)]):
    rows = bytearray()
    for row in range(540):
        pixels = bytearray(960)
        if y <= row < y + 56:
            pixels[x:x + 140] = bytes([1]) * 140
        rows.extend(b"\x00" + pixels)
    png = (b"\x89PNG\r\n\x1a\n"
           + chunk(b"IHDR", pack(">IIBBBBB", 960, 540, 8, 3, 0, 0, 0))
           + chunk(b"PLTE", bytes([245, 245, 245, 0, 80, 230]))
           + chunk(b"IDAT", compress(rows, 9)) + chunk(b"IEND", b""))
    Path(__file__).with_name(f"{state}.png").write_bytes(png)

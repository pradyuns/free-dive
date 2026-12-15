#!/usr/bin/python3
"""Test-only session peer. Keep only frame identifiers and PNG filter types."""
import base64
import json
import os
import struct
import sys
import zlib


def filters(png):
    if png[:8] != b"\x89PNG\r\n\x1a\n" or png[12:16] != b"IHDR":
        raise ValueError("expected PNG")
    width, height, depth, color, compression, method, interlace = struct.unpack_from(">IIBBBBB", png, 16)
    if (width, height, depth, color, compression, method, interlace) != (1728, 1132, 8, 6, 0, 0, 0):
        raise ValueError("expected non-interlaced RGBA fixture")
    data = bytearray()
    pos = 8
    while pos < len(png):
        length, kind = struct.unpack_from(">I4s", png, pos)
        if kind == b"IDAT":
            data.extend(png[pos + 8:pos + 8 + length])
        pos += length + 12
    rows = zlib.decompress(data)
    stride = 1 + width * 4
    if len(rows) != height * stride:
        raise ValueError("incomplete scanlines")
    return sorted(set(rows[::stride]))


if __name__ == "__main__":
    with open(os.environ["PNG_WIRE_TRACE"], "x") as trace:
        for line in sys.stdin.buffer:
            request = json.loads(line)
            types = filters(base64.b64decode(request["png"], validate=True))
            print(json.dumps([request["run_id"], request["frame_id"], types]), file=trace, flush=True)
            print(json.dumps(dict(token=request["token"], action="arrow", direction="left")), flush=True)

"""Prints an MP4's box tree with each elst entry (docs/27). Usage: mp4_boxes.py <file>"""
import struct
import sys

CONTAINERS = {b"moov", b"trak", b"mdia", b"minf", b"stbl", b"edts", b"udta"}


def walk(b, start, end, depth, timescales):
    i = start
    while i + 8 <= end:
        size, typ = struct.unpack(">I4s", b[i:i + 8])
        hdr = 8
        if size == 1:
            size = struct.unpack(">Q", b[i + 8:i + 16])[0]
            hdr = 16
        elif size == 0:
            size = end - i
        name = typ.decode("latin1")
        line = "  " * depth + f"{name} {size}"
        body = b[i + hdr:i + size]
        if typ == b"mvhd":
            v = body[0]
            ts = struct.unpack(">I", body[12:16] if v == 0 else body[20:24])[0]
            timescales["movie"] = ts
            line += f" timescale={ts}"
        if typ == b"mdhd":
            v = body[0]
            ts = struct.unpack(">I", body[12:16] if v == 0 else body[20:24])[0]
            line += f" media_timescale={ts}"
        if typ == b"elst":
            v = body[0]
            n = struct.unpack(">I", body[4:8])[0]
            p = 8
            for _ in range(n):
                if v == 1:
                    dur, mt = struct.unpack(">Qq", body[p:p + 16]); p += 16
                else:
                    dur, mt = struct.unpack(">Ii", body[p:p + 8]); p += 8
                rate = struct.unpack(">h", body[p:p + 2])[0]; p += 4
                line += f"\n{'  ' * (depth + 1)}entry duration={dur} media_time={mt} rate={rate}"
        print(line)
        if typ in CONTAINERS:
            walk(b, i + hdr, i + size, depth + 1, timescales)
        i += size


data = open(sys.argv[1], "rb").read()
walk(data, 0, len(data), 0, {})

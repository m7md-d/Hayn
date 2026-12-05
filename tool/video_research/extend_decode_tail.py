"""Give a test fixture an oversized last sample in decode order."""

import struct
import sys
from pathlib import Path


def child(data, parent, name):
    start = parent[0] + 8
    while start < parent[1]:
        size, kind = struct.unpack_from(">I4s", data, start)
        assert 8 <= size <= parent[1] - start
        if kind == name:
            return start, start + size
        start += size
    raise ValueError(f"Missing box {name!r}")


def extend(path):
    data = bytearray(path.read_bytes())
    root = (-8, len(data))
    moov = child(data, root, b"moov")
    # The fixture uses mdat before moov, so changing the moov length does
    # not move media data or invalidate chunk offsets.
    assert moov[1] == len(data)
    trak = child(data, moov, b"trak")
    mdia = child(data, trak, b"mdia")
    minf = child(data, mdia, b"minf")
    stbl = child(data, minf, b"stbl")
    stts = child(data, stbl, b"stts")
    mvhd = child(data, moov, b"mvhd")[0]
    tkhd = child(data, trak, b"tkhd")[0]
    mdhd = child(data, mdia, b"mdhd")[0]
    elst = child(data, child(data, trak, b"edts"), b"elst")[0]
    hdlr = child(data, mdia, b"hdlr")[0]
    assert data[hdlr + 16:hdlr + 20] == b"vide"
    assert all(data[i + 8] == 0 for i in (mvhd, tkhd, mdhd, elst, stts[0]))
    assert all(struct.unpack_from(">I", data, i + 20)[0] == 15360 for i in (mvhd, mdhd))
    run_count, frames, delta = struct.unpack_from(">III", data, stts[0] + 12)
    assert (run_count, frames, delta) == (1, 180, 256)
    extra = frames * delta
    for field in (mvhd + 24, tkhd + 28, mdhd + 24, elst + 16):
        duration = struct.unpack_from(">I", data, field)[0]
        struct.pack_into(">I", data, field, duration + extra)
    for start, end in (moov, trak, mdia, minf, stbl, stts):
        struct.pack_into(">I", data, start, end - start + 8)
    struct.pack_into(">III", data, stts[0] + 12, 2, frames - 1, delta)
    data[stts[1]:stts[1]] = struct.pack(">II", 1, delta + extra)
    path.write_bytes(data)


if __name__ == "__main__":
    extend(Path(sys.argv[1]))

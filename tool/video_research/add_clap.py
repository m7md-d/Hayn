"""Adds a QuickTime clean aperture ('clap') to the video sample entry and sets
the track size to it (docs/27): a container-level crop, the stream untouched.
moov must come after mdat (ffmpeg's default), so no chunk offset moves.
Usage: add_clap.py <in> <out> <left> <top> <width> <height>
(full-frame coordinates of the kept rectangle)."""
import struct
import sys

src, dst = sys.argv[1], sys.argv[2]
left, top, cw, ch = (int(v) for v in sys.argv[3:7])
b = bytearray(open(src, "rb").read())
assert b.find(b"mdat") < b.find(b"moov"), "moov must follow mdat"


def find_path(buf, start, end, path):
    """(offset, size) of each box along path, from the outermost."""
    out = []
    i = start
    for name in path:
        while i + 8 <= end:
            size, typ = struct.unpack(">I4s", buf[i:i + 8])
            if typ == name:
                out.append((i, size))
                skip = 8
                if name == b"stsd":
                    skip = 16
                elif name in (b"avc1", b"hvc1", b"hev1"):
                    skip = 8 + 78
                start, end = i + skip, i + size
                i = start
                break
            i += size
        else:
            raise SystemExit(f"no {name}")
    return out


moov = b.find(b"moov") - 4
entry_name = b"avc1" if b.find(b"avc1") > 0 else b"hvc1"
chain = find_path(b, moov, len(b), [b"moov", b"trak", b"mdia", b"minf", b"stbl", b"stsd", entry_name])
entry_off, entry_size = chain[-1]
fw, fh = struct.unpack(">HH", b[entry_off + 8 + 24:entry_off + 8 + 28])
# Offsets of the aperture's centre from the frame's centre, as fractions.
hoff = (left + cw / 2) - fw / 2
voff = (top + ch / 2) - fh / 2
clap = struct.pack(">I4s8i", 40, b"clap", cw, 1, ch, 1, int(hoff * 2), 2, int(voff * 2), 2)
insert_at = entry_off + entry_size
b[insert_at:insert_at] = clap
for off, size in chain:
    b[off:off + 4] = struct.pack(">I", size + len(clap))
t = b.find(b"tkhd") + 4
assert b[t] == 0
b[t + 76:t + 84] = struct.pack(">II", cw << 16, ch << 16)
open(dst, "wb").write(b)
print(f"clap {cw}x{ch} at ({left},{top}) in {fw}x{fh}")

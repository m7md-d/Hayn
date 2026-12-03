"""Exact trim without re-encoding, for the docs/27 experiments.

ffmpeg copies from the keyframe before <start> and writes an edit list that
starts display at <start>; its end is cut by packets and runs a few frames
long, so the edit list's duration (and mvhd/tkhd's) is set to exactly
<end> - <start>. Single video track, version-0 boxes only (what ffmpeg
writes for these files). Usage: exact_trim.py <in> <out> <start> <end>
"""
import struct
import subprocess
import sys

src, dst, start, end = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4])
subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-ss", str(start),
                "-to", str(end), "-i", src, "-c", "copy", "-an", dst], check=True)
b = bytearray(open(dst, "rb").read())
m = b.find(b"mvhd") + 4
assert b[m] == 0, "mvhd version 1"
timescale = struct.unpack(">I", b[m + 12:m + 16])[0]
want = round((end - start) * timescale)
e = b.find(b"elst") + 4
assert b[e] == 0 and struct.unpack(">I", b[e + 4:e + 8])[0] == 1, "one v0 elst entry"
old = struct.unpack(">I", b[e + 8:e + 12])[0]
b[e + 8:e + 12] = struct.pack(">I", want)
b[m + 16:m + 20] = struct.pack(">I", want)
t = b.find(b"tkhd") + 4
assert b[t] == 0
b[t + 20:t + 24] = struct.pack(">I", want)
open(dst, "wb").write(b)
print(f"edit list duration {old} -> {want} (timescale {timescale})")

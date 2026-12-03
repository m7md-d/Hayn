"""Reads the frame number painted into the research videos (docs/27).

Each frame is grey in two halves: left = (n % 16) * 12 + 22, right =
(n // 16) * 12 + 22 (inside video range 16..235, so nothing clips), and
n = left_step + 16 * right_step survives compression. The frame is read as
full-range grey, so it is mapped back to video range first.
Usage: frame_index.py <video> [<seconds> ...]  (first displayed frame when no
time is given). Decodes with ffmpeg, which applies MP4 edit lists.
"""
import subprocess
import sys


def size(path):
    out = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
         "stream=width,height", "-of", "csv=p=0", path],
        capture_output=True, text=True, check=True).stdout.strip()
    w, h = out.split(",")[:2]
    return int(w), int(h)


def index_of(gray, w, h):
    def step(x):
        v = gray[(h // 2) * w + x] * 219 / 255 + 16
        return round((v - 22) / 12)
    return step(w // 4) + 16 * step(3 * w // 4)


def frame_at(path, t=None):
    w, h = size(path)
    cmd = ["ffmpeg", "-v", "error"]
    if t is not None:
        cmd += ["-ss", str(t)]
    cmd += ["-i", path, "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "gray", "-"]
    raw = subprocess.run(cmd, capture_output=True, check=True).stdout
    return index_of(raw, w, h)


if __name__ == "__main__":
    path = sys.argv[1]
    times = [float(t) for t in sys.argv[2:]] or [None]
    print(" ".join(str(frame_at(path, t)) for t in times))

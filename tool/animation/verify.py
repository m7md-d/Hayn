"""Verify gallery exports from integration_test/photo_animation_test.dart."""
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def run(*args):
    return subprocess.check_output(args)


def rgba(path):
    return run("ffmpeg", "-v", "error", "-i", str(path), "-fps_mode", "passthrough",
               "-pix_fmt", "rgba", "-f", "rawvideo", "-")


def verify(root, temp, fmt, looping, compressed=False):
    name = ("compressed" if compressed else "loop" if looping else "once") + "." + fmt
    path = root / name
    width, height = (48, 36) if compressed else (64, 48)
    size = width * height * 4
    if fmt == "gif":
        packets = json.loads(run("ffprobe", "-v", "error", "-show_entries",
                                 "packet=duration_time", "-of", "json", path))["packets"]
        delays = [round(float(p["duration_time"]) * 1000) for p in packets]
        signature = b"NETSCAPE2.0\x03\x01\x00\x00"
        assert (signature in path.read_bytes()) == looping, name
        data = rgba(path)
        frames = [data[i:i + size] for i in range(0, len(data), size)]
    elif fmt == "webp":
        info = run("webpmux", "-info", path).decode()
        assert f"Loop Count : {0 if looping else 1}" in info, info
        rows = [line.split() for line in info.splitlines() if re.match(r"\s*\d+:", line)]
        delays = [int(row[6]) for row in rows]
        frames = []
        for index, row in enumerate(rows, 1):
            assert row[1:3] == [str(width), str(height)] and row[8] == "no", row
            still = temp / "frame.webp"
            subprocess.run(["webpmux", "-get", "frame", str(index), path, "-o", still],
                           capture_output=True, check=True)
            frames.append(rgba(still))
    else:
        info = run("avifdec", "--info", path).decode()
        timescale = int(re.search(r"(\d+) timescales per second", info)[1])
        ticks = re.findall(r"\[duration [\d.]+ \((\d+) timescales\)\]", info)
        delays = [round(int(t) * 1000 / timescale) for t in ticks]
        repeat = re.search(r"Repeat Count\s*:\s*(\w+)", info)[1]
        assert repeat in (("Infinite", "infinite") if looping else ("0",)), repeat
        frames = []
        for index in range(len(ticks)):
            still = temp / "frame.png"
            run("avifdec", "--index", str(index), path, still)
            frames.append(rgba(still))
    expected = [120, 380, 810] if fmt == "gif" else [121, 375, 809]
    assert delays == expected and len(frames) == 3, (name, delays)
    for index, frame in enumerate(frames):
        assert len(frame) == size, (name, len(frame))
        def pixel(x):
            start = ((height // 2) * width + x) * 4
            return list(frame[start:start + 4])
        center = pixel(width // 2)
        assert center[index] > 235 and center[3] == 255, (name, index, center)
        assert max(center[j] for j in range(3) if j != index) < 20, (name, center)
        # The narrower second image clears pixels from the previous wide image.
        assert pixel(10)[3] == (0 if index == 1 else 255), (name, index, pixel(10))
        assert pixel(1)[3] == 0, (name, index, pixel(1))
    print(f"{name}: {width}×{height}, {delays} ms, RGB order, transparent margins and loop verified")


def verify_position(root, temp):
    output = root / "positioned.webp"
    if not output.exists():
        return  # Older runs contain only the six timing fixtures.
    still = temp / "positioned-frame.webp"
    subprocess.run(["webpmux", "-get", "frame", "2", output, "-o", still],
                   capture_output=True, check=True)
    frame = rgba(still)
    assert len(frame) == 64 * 48 * 4
    row = frame[24 * 64 * 4:25 * 64 * 4]
    assert all(row[x * 4 + 3] == 0 for x in range(52))
    assert all(row[x * 4 + 1] >= 235 and row[x * 4 + 3] == 255
               for x in range(52, 64))
    print("positioned.webp: the 12-pixel crop is aligned at x=52–63")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        for fmt in ("gif", "webp", "avif"):
            for repeat in (False, True):
                verify(Path(sys.argv[1]), Path(tmp), fmt, repeat)
            if (Path(sys.argv[1]) / f"compressed.{fmt}").exists():
                verify(Path(sys.argv[1]), Path(tmp), fmt, False, compressed=True)
        verify_position(Path(sys.argv[1]), Path(tmp))

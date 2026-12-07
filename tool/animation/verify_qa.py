"""Check album screenshots and compare exported files to independent host decodes."""

import argparse
import json
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory


def run(*args):
    return subprocess.check_output([str(arg) for arg in args])


def rgb(path, filters):
    return run("ffmpeg", "-v", "error", "-i", path, "-vf", filters,
               "-frames:v", "1", "-pix_fmt", "rgb24", "-f", "rawvideo", "-",
               "-y")


def color(path):
    pixels = rgb(path, "crop=48:48:(iw-48)/2:(ih-48)/2,scale=1:1")
    if len(pixels) != 3 or max(pixels) <= 145 or max(pixels) - min(pixels) <= 90:
        return None
    return "RGB"[pixels.index(max(pixels))]


def mean_error(left, right):
    assert len(left) == len(right) and left
    return sum(abs(a - b) for a, b in zip(left, right)) / len(left)


def viewer_error(path, expected):
    # The 16:9 media fills the width. Search vertically around the center
    # because each gallery has different top and bottom controls.
    row_width = 96 * 3
    pixels = rgb(path, "scale=96:-1")
    height = len(pixels) // row_width
    center = (height - 54) // 2
    offsets = range(max(0, center - 22), min(center + 23, height - 53))
    return min(mean_error(expected, pixels[y * row_width:(y + 54) * row_width])
               for y in offsets)


def dimensions(path):
    return run("ffprobe", "-v", "error", "-select_streams", "v:0",
               "-show_entries", "stream=width,height", "-of", "csv=p=0:s=x",
               path).decode().strip()


def motion_properties(path):
    if path.suffix == ".webp":
        info = run("webpmux", "-info", path).decode()
        width, height = re.search(r"Canvas size: (\d+) x (\d+)", info).groups()
        return f"{width}x{height}", [int(line.split()[6]) for line in info.splitlines()
                                    if re.match(r"\s*\d+:", line)]
    if path.suffix == ".avif":
        info = run("avifdec", "--info", path).decode()
        scale = int(re.search(r"(\d+) timescales per second", info)[1])
        size = re.search(r"Resolution\s+: (\d+x\d+)", info)[1]
        return size, [round(int(ticks) * 1000 / scale) for ticks in re.findall(
            r"\[duration [\d.]+ \((\d+) timescales\)\]", info)]
    data = json.loads(run(
        "ffprobe", "-v", "error", "-select_streams", "v:0",
        "-show_entries", "packet=duration_time", "-of", "json", path,
    ))
    return dimensions(path), [round(float(pkt["duration_time"]) * 1000) for pkt in data["packets"]]


def ios_screens(root):
    groups = json.loads((root / "manifest.json").read_text())
    names = {}
    for group in groups:
        for record in group["attachments"]:
            title, _, index = record["suggestedHumanReadableName"].partition("--")
            if index:
                # xcresulttool inserts its identifier before the first dot
                # of a suggested name, even when that dot belongs to the asset.
                title = re.sub(r"_\d+_[0-9A-Fa-f-]{36}(?=\.[^.]+$)", "", title)
                names.setdefault(title, []).append(root / record["exportedFileName"])
    return names


def mixed_avif_alpha(root):
    path = root / "mixed.avif"
    assert motion_properties(path) == ("64x64", [120, 240, 360, 480])
    with TemporaryDirectory() as work:
        png = Path(work) / "alpha.png"
        run("avifdec", "--index", "2", path, png)
        rgba = run("ffmpeg", "-v", "error", "-i", png,
                   "-frames:v", "1", "-pix_fmt", "rgba", "-f", "rawvideo", "-")
    assert len(rgba) == 64 * 64 * 4
    samples = []
    for x, opacity in zip((8, 24, 40, 56), (32, 112, 200, 255)):
        offset = (32 * 64 + x) * 4
        sample = tuple(rgba[offset:offset + 4])
        assert all(abs(a - b) <= 18 for a, b in zip(sample, (180, 48, 170, opacity))), sample
        samples.append(sample)
    return samples


def verify(report, shots, source, platform, hayn_only):
    root = report.parent
    data = json.loads(report.read_text())
    assert data["measurements"]["videoFrames"] == 1800
    ios = ios_screens(shots) if platform == "ios" and not hayn_only else None
    observed = {"mixed.avif": {"rgba": mixed_avif_alpha(root)}}
    for item in data["album"]:
        name, kind = item["name"], item["kind"]
        path = root / name
        captures = ios.get(name, []) if ios is not None else list(shots.glob(f"{name}--*.png"))
        if not hayn_only:
            assert captures, f"No system album capture of {name}"
        if kind in ("animation", "batch"):
            expected = [500] * 3 if kind == "animation" else list(range(100, 340, 10))
            size, actual = motion_properties(path)
            assert size == ("96x72" if kind == "animation" else "1080x1080"), (name, size)
            assert actual == expected, (name, actual, expected)
            if kind == "animation" and hayn_only:
                seen = sorted({sample for shot in root.glob(f"hayn-{name}-*.png")
                               if (sample := color(shot))})
                assert seen == ["B", "G", "R"], (name, seen)
                observed[name] = seen
            elif kind == "animation":
                seen = sorted({sample for shot in captures if (sample := color(shot))})
                # On Photos the tested WebP and AVIF render as posters. The
                # required animation for both formats is in Hayn.
                required_motion = path.suffix == ".gif" or (
                    platform == "android" and path.suffix == ".webp"
                )
                if required_motion:
                    assert seen == ["B", "G", "R"], (name, seen)
                else:
                    assert seen in (["R"], ["B", "G", "R"]), (name, seen)
                observed[name] = seen
            elif not hayn_only:
                assert color(captures[0]), (name, "album didn't render the batch")
        else:
            dims = dimensions(path)
            assert dims == f"{item['width']}x{item['height']}", (name, dims)
            if kind == "green":
                assert color(path) == "G", name
                shot = root / f"hayn-{name}-1.png" if hayn_only else captures[0]
                assert color(shot) == "G", (name, "viewer did not show the selected frame")
                observed[name] = ["G"]
            else:
                index = item["frameIndex"]
                assert abs(item["timestampUs"] - round(index * 1_000_000 / 60)) <= 1, item
                expected = rgb(source, f"select=eq(n\\,{index}),scale=96:54")
                actual = rgb(path, "scale=96:54")
                assert len(expected) == len(actual) == 96 * 54 * 3, name
                mae = mean_error(actual, expected)
                limit = 3.0 if path.suffix == ".png" else 5.0
                assert mae <= limit, (name, mae, limit)
                nearby = [
                    mean_error(actual, rgb(source, f"select=eq(n\\,{other}),scale=96:54"))
                    for other in (index - 1, index + 1)
                ]
                assert mae <= min(nearby) + 0.02, (name, mae, nearby)
                hayn_error = viewer_error(root / f"hayn-{name}.png", actual)
                assert hayn_error <= 15, (name, hayn_error)
                observed[name] = {
                    "meanRgbError": round(mae, 3),
                    "haynViewerError": round(hayn_error, 3),
                }
                if not hayn_only:
                    album_error = viewer_error(captures[0], actual)
                    assert album_error <= 15, (name, album_error)
                    observed[name]["systemAlbumError"] = round(album_error, 3)
    assert len(data["album"]) == 12, "Incomplete artifact set"
    print(json.dumps(observed, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path)
    parser.add_argument("shots", type=Path)
    parser.add_argument("source", type=Path)
    parser.add_argument("platform", choices=("ios", "android"))
    parser.add_argument("--hayn-only", action="store_true")
    verify(**vars(parser.parse_args()))

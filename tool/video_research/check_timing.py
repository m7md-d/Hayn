"""Create numbered crop fixtures and independently verify saved MP4 exports."""

import argparse
from bisect import bisect_right
from collections import defaultdict
from fractions import Fraction
import json
from pathlib import Path
import subprocess


# The asymmetric crop is (80, 92, 320, 230).
# The centre strip encodes the source frame ID in nine bits.
CASES = (("cfr", 24, 5426), ("cfr", 15, 5417), ("vfr", 24, 5417), ("vfr", 0, 5471))
START_MS = 417
CROP = "320:230:80:92"


def generate(folder):
    folder.mkdir(parents=True, exist_ok=True)
    painted = (
        "geq=lum='if(between(Y,176,224)*between(X,80,399),"
        "if(mod(floor(N/pow(2,floor((X-80)*9/320))),2),220,30),"
        "26+mod(floor(X/29)*29+floor(Y/23)*31,194))':cb=128:cr=128"
    )
    for name, rate in (("cfr", 30), ("vfr", 60)):
        frames = painted
        if name == "vfr":
            frames += ",select='lt(t,2)+between(t,2,3.999)*not(mod(n,5))+gte(t,4)*not(mod(n,2))'"
        subprocess.run([
            "ffmpeg", "-v", "error", "-y",
            "-f", "lavfi", "-i", f"color=gray:s=640x368:r={rate}:d=6,{frames}",
            "-f", "lavfi", "-i", "sine=frequency=441:sample_rate=48000:duration=6",
            "-c:v", "libx264", "-crf", "14", "-g", str(rate),
            "-keyint_min", str(rate), "-sc_threshold", "0", "-bf", "3",
            "-fps_mode", "passthrough", "-c:a", "aac", "-b:a", "64k",
            str(folder / f"timing-{name}.mp4"),
        ], check=True)


def probe(path, args):
    return json.loads(subprocess.check_output(
        ["ffprobe", "-v", "error", *args, "-of", "json", str(path)]
    ))


def video(path):
    data = probe(path, [
        "-select_streams", "v:0", "-show_frames", "-show_streams",
        "-show_entries", "frame=best_effort_timestamp:stream=width,height,start_pts,duration_ts,time_base",
    ])
    stream = data["streams"][0]
    tick = Fraction(stream["time_base"])
    pts = [int(frame["best_effort_timestamp"]) * tick for frame in data["frames"]]
    return stream, pts, (int(stream["start_pts"]) + int(stream["duration_ts"])) * tick


def pixels(path, crop=False):
    filters = f"crop={CROP}," if crop else ""
    raw = subprocess.check_output([
        "ffmpeg", "-v", "error", "-i", str(path), "-map", "0:v:0", "-vf",
        filters + "scale=160:116:flags=area,format=gray",
        "-fps_mode", "passthrough", "-f", "rawvideo", "-",
    ])
    size = 160 * 116
    return [raw[i:i + size] for i in range(0, len(raw), size)]


def frame_id(frame):
    return sum((frame[52 * 160 + int((bit + .5) * 160 / 9)] > 125) << bit
               for bit in range(9))


def picture_offset(actual, expected):
    # The stationary background has both horizontal and vertical edges.
    # Exclude the frame-number strip when estimating a spatial translation.
    points = [y * 160 + x for y in (*range(8, 38, 2), *range(80, 108, 2))
              for x in range(8, 152, 2)]

    def error(offset):
        x, y = offset
        return sum(abs(actual[p] - expected[p + y * 160 + x]) for p in points)

    offsets = [(x, y) for x in range(-3, 4) for y in range(-3, 4)]
    return min(offsets, key=error)


def reordered_tail(path, start, end):
    data = probe(path, [
        "-select_streams", "v:0", "-show_packets", "-show_streams",
        "-show_entries", "packet=pts:stream=time_base",
    ])
    tick = Fraction(data["streams"][0]["time_base"])
    furthest = start
    for packet in data["packets"]:
        pts = int(packet["pts"]) * tick
        if start <= pts < end <= furthest:
            return True
        furthest = max(furthest, pts)
    return False


def audio(path):
    data = probe(path, [
        "-select_streams", "a:0", "-show_packets", "-show_data_hash", "sha256",
        "-show_entries", "packet=pts_time,data_hash",
    ])
    return [(Fraction(packet["pts_time"]), packet["data_hash"]) for packet in data["packets"]]


def check(fixtures, output):
    failures = []
    start = Fraction(START_MS, 1000)
    for label, fps, end_ms in CASES:
        source = fixtures / f"timing-{label}.mp4"
        target = output / f"timing-{label}-{fps}.mp4"
        end = Fraction(end_ms, 1000)
        need = end - start
        stream, out_pts, actual_end = video(target)
        _, source_pts, _ = video(source)
        tick = Fraction(stream["time_base"])
        if fps:
            frame_count = -(-need * fps // 1)
            expected_pts = [Fraction(i, fps) for i in range(frame_count)]
        else:
            if not reordered_tail(source, start, end):
                raise AssertionError("VFR fixture must cross a reference picture in decode order")
            expected_pts = [Fraction(0), *(p - start for p in source_pts if start < p < end)]
        problems = []
        if abs(actual_end - need) > tick:
            problems.append(f"video end {float(actual_end):.6f} vs {float(need):.6f}")
        container_end = Fraction(probe(target, ["-show_entries", "format=duration"])["format"]["duration"])
        if abs(container_end - need) > max(tick, Fraction(1, 10_000)):
            problems.append(f"movie end {float(container_end):.6f} vs {float(need):.6f}")
        if len(out_pts) != len(expected_pts):
            problems.append(f"{len(out_pts)} frames vs {len(expected_pts)}")
        mismatch = sum(abs(a - b) > tick for a, b in zip(out_pts, expected_pts))
        if mismatch:
            problems.append(f"{mismatch} presentation timestamps differ from schedule")
        reference = pixels(source, crop=True)
        rendered = pixels(target)
        if len(rendered) != len(out_pts):
            problems.append("decoded pixels and presentation timestamps have different frame counts")
        # Independently select the source image active at each output time.
        wanted = [reference[bisect_right(source_pts, start + pts + tick / 2) - 1]
                  for pts in out_pts]
        shifts = []
        errors = []
        for pts, actual, expected in zip(out_pts, rendered, wanted):
            actual_id, expected_id = frame_id(actual), frame_id(expected)
            if actual_id != expected_id:
                shifts.append((float(pts), actual_id, expected_id))
            else:
                errors.append(sum(abs(a - b) for a, b in zip(actual, expected)) / len(actual))
        if shifts:
            problems.append(f"{len(shifts)} shifted pictures (time, actual, expected) {shifts[:5]}")
        mae = max(errors, default=float("inf"))
        if mae > 8:
            problems.append(f"asymmetric crop does not match source pixels (max MAE={mae})")
        pair_count = min(len(rendered), len(wanted))
        if pair_count:
            offsets = [picture_offset(rendered[i], wanted[i])
                       for i in (0, pair_count // 2, pair_count - 1)]
            if any(offset != (0, 0) for offset in offsets):
                problems.append(f"spatial crop moved (start, middle, end) {offsets}")
        source_audio = defaultdict(list)
        for pts, digest in audio(source):
            source_audio[digest].append(pts)
        audio_pts = audio(target)
        if not audio_pts or any(
            not any(abs(pts - original + start) <= Fraction(1, 1000)
                    for original in source_audio[digest])
            for pts, digest in audio_pts
        ):
            problems.append("AAC bytes or presentation alignment changed")
        measured = (
            f"{len(out_pts)} frames, video {float(actual_end):.6f} s, "
            f"movie {float(container_end):.6f} s, max crop MAE {mae:.2f}"
        )
        print(f"{target.name}: " + ("; ".join(problems) if problems else f"pass ({measured})"))
        if problems:
            failures.extend(problems)
    return bool(failures)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixtures", type=Path)
    parser.add_argument("output", type=Path, nargs="?")
    options = parser.parse_args()
    if options.output is None:
        generate(options.fixtures)
    else:
        raise SystemExit(check(options.fixtures, options.output))

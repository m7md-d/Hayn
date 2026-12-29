#!/usr/bin/env python3
"""Does FFprobe's packet list give the frame times that decoding gives (VID-47)?

  python3 tool/video_research/check_packet_times.py <work-dir> [video ...]

For each video, two FFprobe runs as FfmpegRunner.stillFrameTimes makes them:
  decoded: -show_frames, best_effort_timestamp_time less format start_time,
           every frame the decoder outputs, sorted, duplicates dropped;
  packets: -show_packets, pts_time less start_time for packets not flagged D
           (discarded by an edit list), sorted, duplicates dropped.
Both in microseconds, rounded as the app rounds. Prints, per file, a match or
the first difference, and the time each run took. The work dir gets extra
samples made here (containers and cuts a phone library may hold).
"""

import json
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def ffprobe(path, *args):
    start = time.monotonic()
    out = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "V:0", *args,
         "-of", "json", str(path)],
        check=True, capture_output=True,
    ).stdout
    return json.loads(out), time.monotonic() - start


def us(seconds, start):
    return round((seconds - start) * 1_000_000)


def decoded(path):
    data, took = ffprobe(
        path, "-show_frames", "-show_entries",
        "frame=best_effort_timestamp_time:format=start_time")
    start = float(data.get("format", {}).get("start_time", 0) or 0)
    times = set()
    for frame in data.get("frames", []):
        try:
            t = us(float(frame["best_effort_timestamp_time"]), start)
        except (KeyError, ValueError):
            continue
        if t >= 0:
            times.add(t)
    return sorted(times), took


def packets(path):
    data, took = ffprobe(
        path, "-show_packets", "-show_entries",
        "packet=pts_time,flags:format=start_time")
    start = float(data.get("format", {}).get("start_time", 0) or 0)
    times, missing = set(), 0
    for packet in data.get("packets", []):
        if "D" in packet.get("flags", ""):
            continue
        try:
            t = us(float(packet["pts_time"]), start)
        except (KeyError, ValueError):
            missing += 1
            continue
        if t >= 0:
            times.add(t)
    return sorted(times), took, missing


def make_samples(work):
    work.mkdir(parents=True, exist_ok=True)
    src = ROOT / "native/darkvid/tests/fixtures/video_x264_bf.mp4"
    lavfi = ["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30", "-t", "4"]
    jobs = {
        "mkv_x264_bframes.mkv": [*lavfi, "-c:v", "libx264", "-bf", "3"],
        "webm_vp9.webm": [*lavfi, "-c:v", "libvpx-vp9", "-b:v", "500k"],
        "3gp_h264.3gp": [*lavfi, "-c:v", "libx264", "-profile:v", "baseline"],
        "avi_mpeg4_bframes.avi": [*lavfi, "-c:v", "mpeg4", "-bf", "2"],
        "mov_hevc_10bit.mov": [*lavfi, "-c:v", "libx265", "-pix_fmt", "yuv420p10le",
                               "-tag:v", "hvc1", "-x265-params", "log-level=error"],
        "vfr_mkv.mkv": ["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=30", "-t", "4",
                        "-vf", "select='not(mod(n\\,3))+gt(n\\,60)'", "-fps_mode", "vfr",
                        "-c:v", "libx264"],
        # A cut without re-encoding, from mid-GOP: an edit list whose first
        # packets are decoded but not shown (flag D).
        "copy_cut_midgop.mp4": ["-ss", "1.3", "-i", str(src), "-c", "copy"],
        "copy_cut_midgop.mov": ["-ss", "0.7", "-i", str(src), "-c", "copy"],
    }
    made = []
    for name, args in jobs.items():
        out = work / name
        if not out.exists():
            subprocess.run(["ffmpeg", "-v", "error", "-y", *args, str(out)], check=True)
        made.append(out)
    return made


def main():
    work = Path(sys.argv[1]).resolve()
    files = make_samples(work) + [Path(p).resolve() for p in sys.argv[2:]]
    bad = 0
    for path in files:
        ref, t_dec = decoded(path)
        got, t_pkt, missing = packets(path)
        if ref == got and not missing:
            print(f"{path.name}: match, {len(ref)} frames; decode {t_dec*1000:.0f} ms, "
                  f"packets {t_pkt*1000:.0f} ms")
            continue
        bad += 1
        first = next((i for i, (a, b) in enumerate(zip(ref, got)) if a != b),
                     min(len(ref), len(got)))
        print(f"{path.name}: DIFFER, decoded {len(ref)} vs packets {len(got)} "
              f"({missing} without pts); first at {first}: "
              f"{ref[first:first + 3]} vs {got[first:first + 3]}")
    print(f"{len(files) - bad} of {len(files)} match")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

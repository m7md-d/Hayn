"""Compares DarkVid's frame times with ffprobe's (T1, docs/perf-audit-handoff.md).

DarkVid reads presentation times from the sample tables; the reference is
what the app used before, ffprobe decoding every frame
(`FfmpegRunner.stillFrameTimes`): best_effort_timestamp_time less the
format's start_time, in microseconds, kept when >= 0 and increasing. Where
DarkVid answers, every time must match to the microsecond; where it says
`none`, the app falls back to ffprobe, so only the reason is recorded.

Usage: check_frame_times.py <work-dir> [<extra video> ...]
Builds the corpus in <work-dir> with ffmpeg, runs the darkvid example
`frame_times`, and exits non-zero on any mismatch.
"""

import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
DARKVID = ROOT / "native" / "darkvid"


def ff(*args):
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", *args], check=True)


SRC = "testsrc2=size=320x180:rate={rate}:duration={d}"
TONE = "sine=frequency=441:sample_rate=48000:duration={d}"
X264 = ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "30", "-bf", "3"]


def corpus(work):
    work.mkdir(parents=True, exist_ok=True)
    out = {}

    def make(name, *args):
        path = work / name
        if not path.exists():
            ff(*args, str(path))
        out[name] = path

    make("cfr_bframes_aac.mp4", "-f", "lavfi", "-i", SRC.format(rate=30, d=4),
         "-f", "lavfi", "-i", TONE.format(d=4), *X264, "-c:a", "aac")
    make("ntsc_29_97.mp4", "-f", "lavfi", "-i", SRC.format(rate="30000/1001", d=4),
         *X264)
    make("vfr_select.mp4", "-f", "lavfi", "-i",
         SRC.format(rate=60, d=6)
         + ",select='lt(t,2)+between(t,2,3.999)*not(mod(n,5))+gte(t,4)*not(mod(n,2))'",
         "-f", "lavfi", "-i", TONE.format(d=6), *X264, "-fps_mode", "passthrough",
         "-c:a", "aac")
    make("vfr_setpts.mov", "-f", "lavfi", "-i",
         SRC.format(rate=30, d=3) + ",setpts='N/30/TB+if(gt(N,20),0.37/TB,0)'",
         *X264, "-fps_mode", "passthrough")
    make("no_editlist_bframes.mp4", "-f", "lavfi", "-i", SRC.format(rate=30, d=3),
         *X264, "-use_editlist", "0")
    make("video_delayed.mp4", "-f", "lavfi", "-i", TONE.format(d=4),
         "-itsoffset", "0.5", "-f", "lavfi", "-i", SRC.format(rate=30, d=3),
         "-map", "1:v", "-map", "0:a", *X264, "-c:a", "aac")
    make("fragmented.mp4", "-f", "lavfi", "-i", SRC.format(rate=30, d=3), *X264,
         "-movflags", "+empty_moov+frag_keyframe")
    make("two_video_tracks.mp4", "-f", "lavfi", "-i", SRC.format(rate=30, d=2),
         "-f", "lavfi", "-i", SRC.format(rate=25, d=2), "-map", "0:v", "-map", "1:v",
         *X264)
    # DarkVid's own trim: an edit list with a media time and a length.
    trimmed = work / "darkvid_trim.mp4"
    if not trimmed.exists():
        subprocess.run(["cargo", "run", "-q", "--locked", "--example", "video_edit", "--",
                        str(out["cfr_bframes_aac.mp4"]), str(trimmed), "trim", "1.3", "3.1"],
                       cwd=DARKVID, check=True)
    out["darkvid_trim.mp4"] = trimmed
    return out


def reference(path):
    """The app's former index: FfmpegRunner.stillFrameTimes."""
    data = json.loads(subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "V:0", "-show_frames",
         "-show_entries", "frame=best_effort_timestamp_time:format=start_time",
         "-of", "json", str(path)],
        capture_output=True, text=True, check=True).stdout)
    start = float(data.get("format", {}).get("start_time", 0) or 0)
    times = []
    for frame in data.get("frames", []):
        try:
            t = float(frame["best_effort_timestamp_time"])
        except (KeyError, ValueError):
            continue
        us = round((t - start) * 1_000_000)
        if us >= 0 and (not times or us > times[-1]):
            times.append(us)
    return times


def darkvid(path):
    out = subprocess.run(
        ["cargo", "run", "-q", "--locked", "--example", "frame_times", "--", str(path)],
        cwd=DARKVID, capture_output=True, text=True, check=True).stdout.split()
    return None if out == ["none"] else [int(t) for t in out]


def main():
    work = Path(sys.argv[1]).resolve()
    files = corpus(work)
    for extra in sys.argv[2:]:
        files[Path(extra).name] = Path(extra).resolve()
    failed = False
    for name, path in files.items():
        ref = reference(path)
        got = darkvid(path)
        if got is None:
            print(f"{name}: none (ffprobe fallback), {len(ref)} frames")
            continue
        worst = max((abs(a - b) for a, b in zip(got, ref)), default=0)
        ok = len(got) == len(ref) and worst <= 1
        failed |= not ok
        print(f"{name}: {'match' if ok else 'MISMATCH'}, {len(got)} vs {len(ref)} frames, "
              f"largest difference {worst} us")
        if not ok:
            for i, (a, b) in enumerate(zip(got, ref)):
                if abs(a - b) > 1:
                    print(f"  first difference at frame {i}: darkvid {a}, ffprobe {b}")
                    break
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()

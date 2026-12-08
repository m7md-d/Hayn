"""Check video packet identity and audio-event timing after the app remuxes."""
from array import array
import json
import math
import operator
from pathlib import Path
import subprocess
import sys

SAMPLE_RATE = 8000
MARKERS = {
    "equal": (1, 4, 7),
    "equal-warm": (1, 4, 7),
    "short": (1,),
    "delayed": (4, 7),
}


def probe(path, *options):
    data = subprocess.check_output(["ffprobe", "-v", "error", *options, "-of", "json", str(path)])
    return json.loads(data)


def streams(path):
    result = probe(path, "-show_entries", "stream=codec_type,start_time,duration,nb_frames")
    return {stream["codec_type"]: stream for stream in result["streams"]}


def video_packets(path):
    result = probe(
        path, "-select_streams", "v:0", "-show_packets",
        "-show_entries", "packet=pts_time,dts_time,duration_time,data_hash",
        "-show_data_hash", "sha256",
    )
    return result["packets"]


def waveform(path):
    samples = array("f")
    samples.frombytes(subprocess.check_output([
        "ffmpeg", "-v", "error", "-copyts", "-i", str(path), "-map", "0:a:0", "-ac", "1",
        "-af", f"aresample={SAMPLE_RATE}:async=1:first_pts=0", "-f", "f32le", "-",
    ]))
    if sys.byteorder == "big":
        samples.byteswap()
    return samples


def correlate(target, result, lower, upper, stride):
    mean = sum(target) / len(target)
    centered = [sample - mean for sample in target]
    target_norm = math.sqrt(sum(map(operator.mul, centered, centered)))
    best = (float("-inf"), lower)
    width = len(target) * stride
    for at in range(lower, upper + 1, stride):
        samples = result[at:at + width:stride]
        total = sum(samples)
        energy = sum(map(operator.mul, samples, samples)) - total * total / len(samples)
        if energy > 0:
            score = sum(map(operator.mul, samples, centered)) / (math.sqrt(energy) * target_norm)
            best = max(best, (score, at))
    return best


def peaks(source, result, name):
    # Match each chirp independently to detect a constant delay and drift.
    radius = round((2.3 if name == "delayed" else 0.08) * SAMPLE_RATE)
    width = round(0.12 * SAMPLE_RATE)
    items = []
    for event in MARKERS[name]:
        start = round((event + 0.05) * SAMPLE_RATE)
        target = source[start:start + width]
        lower = max(0, start - radius)
        upper = min(len(result) - width, start + radius)
        if upper < lower or len(target) != width:
            continue
        _, coarse = correlate(target[::4], result, lower, upper, stride=4)
        correlation, at = correlate(target, result, max(lower, coarse - 4), min(upper, coarse + 4), stride=1)
        shift_ms = 1000 * (at - start) / SAMPLE_RATE
        items.append({"flashSec": event, "lagMs": round(shift_ms, 3), "correlation": round(correlation, 3)})
    return items


def main(path):
    report = {}
    for name in MARKERS:
        source = path / f"{name}-original.mp4"
        output = path / f"{name}-output.mp4"
        cleaned = path / f"{name}-cleaned.m4a"
        original_samples, output_samples, clean_samples = map(waveform, (source, output, cleaned))
        original_video, output_video = map(video_packets, (source, output))
        keys = ("pts_time", "dts_time", "duration_time")
        report[name] = {
            "source": streams(source),
            "output": streams(output),
            "cleaned": streams(cleaned),
            "sameVideoPacketHash": [p["data_hash"] for p in original_video] == [p["data_hash"] for p in output_video],
            "sameVideoPacketTimes": [tuple(p.get(k) for k in keys) for p in original_video]
            == [tuple(p.get(k) for k in keys) for p in output_video],
            "sourceVsOutput": peaks(original_samples, output_samples, name),
            "sourceVsCleaned": peaks(original_samples, clean_samples, name),
        }
    print(json.dumps(report, indent=2))
    for name, item in report.items():
        video = item["output"]["video"]
        if not item["sameVideoPacketHash"] or not item["sameVideoPacketTimes"] or float(video["duration"]) != 8.0:
            raise SystemExit(f"{name}: video packets or duration changed")
        measurements = item["sourceVsOutput"]
        if len(measurements) != len(MARKERS[name]) or any(abs(x["lagMs"]) > 25 or x["correlation"] < 0.85 for x in measurements):
            raise SystemExit(f"{name}: audio event timing failed: {measurements}")


if __name__ == "__main__":
    main(Path(sys.argv[1]))

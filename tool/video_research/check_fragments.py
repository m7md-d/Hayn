"""Compare fragment editing artifacts against the independently decoded sources."""

import argparse
from fractions import Fraction
from pathlib import Path
import subprocess

from check_timing import audio, probe, video


def frame_hashes(path):
    output = subprocess.check_output([
        "ffmpeg", "-nostdin", "-v", "error", "-i", str(path), "-map", "0:v:0",
        "-fps_mode", "passthrough", "-f", "framemd5", "-",
    ], text=True)
    return [line.rsplit(",", 1)[1].strip() for line in output.splitlines()
            if line and not line.startswith("#")]


def duration(path):
    return Fraction(probe(path, ["-show_entries", "format=duration"])["format"]["duration"])


def video_packets(path):
    return [packet["data_hash"] for packet in probe(path, [
        "-select_streams", "v:0", "-show_packets", "-show_data_hash", "sha256",
        "-show_entries", "packet=data_hash",
    ])["packets"]]


def verify(fixture_dir, result_dir, start, end):
    timestamp_tolerance = Fraction(2, 1_000_000)
    movie_tolerance = Fraction(2, 1000)
    for name in ("audio.mov", "silent.mp4"):
        source = fixture_dir / name
        compressed = result_dir / f"{name}-compressed.mp4"
        trimmed = result_dir / f"{name}-trimmed.mp4"
        assert abs(duration(source) - duration(compressed)) <= movie_tolerance, name
        assert abs(duration(trimmed) - (end - start)) <= movie_tolerance, name
        _, source_pts, _ = video(source)
        _, compressed_pts, _ = video(compressed)
        assert len(source_pts) == len(compressed_pts), name
        assert all(abs(a - b) <= timestamp_tolerance
                   for a, b in zip(source_pts, compressed_pts)), name

        original_frames = frame_hashes(source)
        expected_frames = [digest for time, digest in zip(source_pts, original_frames)
                           if start <= time < end]
        assert frame_hashes(trimmed) == expected_frames, name
        kept_packets = video_packets(trimmed)
        assert kept_packets and set(kept_packets) <= set(video_packets(source)), name

        if name == "audio.mov":
            original_audio = audio(source)
            copied_audio = audio(compressed)
            assert original_audio == copied_audio, (name, len(original_audio), len(copied_audio))
            packet_times = {}
            for pts, digest in original_audio:
                packet_times.setdefault(digest, []).append(pts)
            trimmed_audio = audio(trimmed)
            assert trimmed_audio, name
            for pts, digest in trimmed_audio:
                assert any(abs(pts + start - original) <= timestamp_tolerance
                           for original in packet_times.get(digest, [])), (name, pts, digest)
        print(f"{name}: {len(source_pts)} frame timestamps, {len(expected_frames)} trimmed pictures, duration and copied packets verified")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixtures", type=Path)
    parser.add_argument("results", type=Path)
    parser.add_argument("--trim", nargs=2, type=Fraction, default=(Fraction("0.2"), Fraction("1.7")))
    args = parser.parse_args()
    verify(args.fixtures, args.results, *args.trim)

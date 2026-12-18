#!/usr/bin/env python3
"""Prepare generated test images and run a command with them.

HAYN_HDR_FIXTURES names the HDR images. The `rust` suite also gets
HAYN_AVIF_ARSENAL, the files of tool/avif_arsenal.py.
"""
import argparse
import fcntl
import hashlib
import os
from pathlib import Path
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
import zlib

import avif_arsenal

ROOT = Path(__file__).resolve().parents[1]
ORIGINALS = ROOT / "native/darklib/tests/fixtures"
BUILD = ROOT / "build/hdr-fixtures"
CACHE_SECONDS = 3
ARSENAL = ("manifest.tsv",)
PQ = (
    "pq_chart_limited_10.avif", "pq_chart_rgb_12.avif", "pq_flat_rgb_12.avif",
    "pq_grid_rgb_12.avif", "pq_rotated_rgb_12.avif", "pq_alpha_12.avif",
    "pq_premultiplied_12.avif",
)
HLG = ("android_hlg_chart.heic", "android_hlg_grid.heic")
REFERENCE = ("pq_seine_imageio_sdr.png",)
APPLE = HLG + REFERENCE
HLG_SCRIPT = ROOT / "test_native/make_android_hlg_charts.swift"
REFERENCE_SCRIPT = ROOT / "test_native/make_pq_sdr_reference.swift"
LEVELS = (.005, .02, .05, .1, .18, .35, .6, .85, 1, 1.3, 1.7, 2.2, 3, 4, 6, 9)
PALETTE = ((1, .05, .05), (.05, 1, .05), (.05, .05, 1), (1, 1, .05),
           (.05, 1, 1), (1, .05, 1), (.8, .36, .2), (.18, .18, .18))


def pq_code(linear):
    # ST 2084 normalized to 10,000 nits. A linear value of 1 is 100 nits.
    power = (linear / 100) ** (2610 / 16384)
    return round(65535 * ((3424 / 4096 + 2413 / 128 * power) /
                          (1 + 2392 / 128 * power)) ** (2523 / 32))


def write_chart(path, scale=1, alpha=False):
    width, height = 768 * scale, 256 * scale

    def row(colors):
        pixels = bytearray(b"\0")
        for x in range(768):
            color = colors[x // 96]
            values = [pq_code(LEVELS[x // 48] * component) for component in color]
            if alpha:
                values.append((0, 64, 128, 255)[x // 192] * 257)
            pixels.extend(struct.pack(">" + "H" * len(values), *values) * scale)
        return pixels

    def chunk(tag, payload):
        return struct.pack(">I", len(payload)) + tag + payload + struct.pack(">I", zlib.crc32(tag + payload))

    scanlines = row(((1, 1, 1),) * 8) * (height // 2) + row(PALETTE) * (height // 2)
    header = struct.pack(">IIBBBBB", width, height, 16, 6 if alpha else 2, 0, 0, 0)
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) +
                     chunk(b"IDAT", zlib.compress(scanlines, 1)) + chunk(b"IEND", b""))


def make_pq(out):
    with tempfile.TemporaryDirectory(dir=out) as scratch:
        scratch = Path(scratch)
        small = scratch / "chart.png"
        big = scratch / "large.png"
        alpha = scratch / "alpha.png"
        write_chart(small)
        write_chart(big, scale=5)
        write_chart(alpha, alpha=True)

        def encode(name, source, *options):
            subprocess.run(["avifenc", "--jobs", "2", "--speed", "8", *options,
                            str(source), str(out / name)], check=True, stdout=subprocess.DEVNULL)

        rgb = ("--lossless", "--depth", "12", "--yuv", "444", "--cicp", "9/16/0")
        encode(PQ[0], big, "--depth", "10", "--yuv", "420", "--range", "limited", "--cicp", "9/16/9")
        encode(PQ[1], small, *rgb)
        encode(PQ[2], big, *rgb)
        encode(PQ[3], big, *rgb, "--grid", "4x2")
        encode(PQ[4], small, *rgb, "--irot", "1", "--imir", "1")
        encode(PQ[5], alpha, *rgb)
        encode(PQ[6], alpha, *rgb, "--premultiply")


def run_swift(script, *args):
    subprocess.run(["swift", "-module-cache-path", str(BUILD / "swift-modules"),
                    str(script), *map(str, args)], check=True)


def make_hlg(out):
    run_swift(HLG_SCRIPT, out)


def make_reference(out):
    run_swift(REFERENCE_SCRIPT, ORIGINALS / "seine_hdr_rec2020.avif", out / REFERENCE[0])


def key(group):
    digest = hashlib.sha256(Path(__file__).read_bytes())
    if group in ("pq", "arsenal"):
        digest.update(subprocess.check_output(["avifenc", "--version"]))
    if group == "arsenal":
        digest.update(Path(avif_arsenal.__file__).read_bytes())
        for path in sorted(avif_arsenal.FIXTURES.glob("*.avif")):
            digest.update(path.read_bytes())
    elif group != "pq":
        digest.update(subprocess.check_output(["sw_vers", "-buildVersion"]))
        inputs = (HLG_SCRIPT,) if group == "hlg" else (
            REFERENCE_SCRIPT, ORIGINALS / "seine_hdr_rec2020.avif",
        )
        for path in inputs:
            digest.update(path.read_bytes())
    return f"{group}-{digest.hexdigest()[:16]}"


def complete(directory, names):
    return all((directory / name).is_file() and (directory / name).stat().st_size for name in names)


def prepare(group, staging, names, generate):
    destination = BUILD / key(group)
    with (BUILD / ".lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if complete(destination, names):
            print(f"HDR fixtures: reusing {destination.name}", file=sys.stderr)
            return destination
        work = staging / group
        work.mkdir()
        start = time.monotonic()
        generate(work)
        elapsed = time.monotonic() - start
        if not complete(work, names):
            raise RuntimeError(f"Fixture generator did not produce all {group} files")
        print(f"HDR fixtures: generated {group} in {elapsed:.2f}s", file=sys.stderr)
        if elapsed < CACHE_SECONDS:
            return work
        if destination.exists():
            shutil.rmtree(destination)
        work.rename(destination)
        return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suite", choices=("rust", "android", "apple", "reference"))
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if not args.command:
        parser.error("provide a test command")
    BUILD.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="run-", dir=BUILD) as temp:
        staging = Path(temp)
        sources = {}
        if args.suite in ("rust", "android"):
            pq = prepare("pq", staging, PQ, make_pq)
            sources.update({name: pq / name for name in PQ})
        if sys.platform == "darwin":
            reference = prepare("reference", staging, REFERENCE, make_reference)
            sources[REFERENCE[0]] = reference / REFERENCE[0]
            if args.suite in ("android", "apple"):
                hlg = prepare("hlg", staging, HLG, make_hlg)
                sources.update({name: hlg / name for name in HLG})
        elif args.suite == "reference":
            parser.error("ImageIO reference generation requires macOS")
        elif args.suite != "rust":
            provided = os.environ.get("HAYN_APPLE_HDR_FIXTURES")
            if not provided or not complete(Path(provided), APPLE):
                parser.error("generate the Apple fixtures on macOS and set HAYN_APPLE_HDR_FIXTURES")
            sources.update({name: Path(provided).resolve() / name for name in APPLE})
        for name in ("meta_rich.jpg", "seine_hdr_rec2020.avif", "apple_heic_hlg.heic"):
            sources[name] = ORIGINALS / name
        for name, source in sources.items():
            (staging / name).symlink_to(source)
        env = dict(os.environ, HAYN_HDR_FIXTURES=str(staging))
        if args.suite == "rust":
            env["HAYN_AVIF_ARSENAL"] = str(
                prepare("arsenal", staging, ARSENAL, avif_arsenal.generate))
        return subprocess.run(args.command, env=env).returncode


if __name__ == "__main__":
    def interrupted(_signal, _frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, interrupted)
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        sys.exit(f"HDR fixture preparation failed: {error}")

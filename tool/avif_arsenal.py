#!/usr/bin/env python3
"""Generate the AVIF arsenal: unusual sound files and damaged ones (Hayn IMG-55).

Sound files must be shown and converted as libavif reads them; damaged ones
must never become a black picture. Everything is made from scratch here with
avifenc (libavif), plus SVT-AV1 through ffmpeg and Apple's encoder where
present, and from the licensed fixtures in native/darklib/tests/fixtures.

Output directory (default test-data/avif-arsenal):
  sound/NAME.avif, damaged/NAME.avif
  reference/NAME.png   libavif's picture of a sound file, 8 bits a channel
  manifest.tsv         name, sound|damaged, libavif reads it, reference, tags
  bundle.json          what integration_test/avif_arsenal_test.dart loads

`tool/hdr_fixtures.py rust` runs this for the Rust tests, and
tool/test_avif_arsenal.sh for the devices.
"""
import argparse
import base64
import json
import math
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "native/darklib/tests/fixtures"
# How far into the coded data the damage starts, in percent.
DAMAGE_FROM = (0, 10, 50, 90)
# What the devices get of the damaged ones: the app shows each on screen.
BUNDLED = ("zero10", "cut10", "zero50", "cut50")


def write_png(path, width, height, pixel, channels=3, depth=8):
    """An 8 or 16-bit PNG of `pixel(x, y)`, channels in 0..1."""
    top = (1 << depth) - 1
    code = ">H" if depth == 16 else ">B"
    rows = bytearray()
    for y in range(height):
        rows.append(0)
        for x in range(width):
            for value in pixel(x, y)[:channels]:
                rows += struct.pack(code, round(min(max(value, 0), 1) * top))

    def chunk(tag, payload):
        return (struct.pack(">I", len(payload)) + tag + payload
                + struct.pack(">I", zlib.crc32(tag + payload)))

    header = struct.pack(">IIBBBBB", width, height, depth, 6 if channels == 4 else 2, 0, 0, 0)
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
                     + chunk(b"IDAT", zlib.compress(bytes(rows), 6)) + chunk(b"IEND", b""))


def chart(width, height):
    """Smooth and bright everywhere: nothing in it can pass for black."""
    def pixel(x, y):
        wave = .5 + .5 * math.sin(x / 11) * math.cos(y / 13)
        return (.35 + .6 * x / width, .35 + .6 * y / height, .35 + .6 * wave,
                .25 + .75 * x / width)
    return pixel


def turned(width, height):
    """Unlike `chart`, so that the wrong layer of a file cannot pass."""
    plain = chart(width, height)
    return lambda x, y: tuple(1.3 - c for c in plain(x, y)[:3]) + (1,)


class Arsenal:
    def __init__(self, out):
        self.out = out
        self.rows = []
        self.skipped = []
        for name in ("sound", "damaged", "reference"):
            (out / name).mkdir(parents=True)

    def reads(self, path, png):
        """libavif's own verdict, and its picture in `png`."""
        return subprocess.run(["avifdec", "-d", "8", str(path), str(png)],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0

    def sound(self, name, data, *tags, scratch):
        path = self.out / "sound" / f"{name}.avif"
        path.write_bytes(data)
        png = scratch / "read.png"
        reads = self.reads(path, png)
        # avifdec writes the stored pixels; DarkLib turns and crops them.
        stored = any(box in data for box in (b"irot", b"imir", b"clap"))
        # It writes limited-range grey without expanding it (black comes out
        # as 16), as ImageIO and FFmpeg do; DarkLib gives the encoded values.
        reference = reads and not stored and "grey_limited" not in tags
        if reference:
            shutil.copy(png, self.out / "reference" / f"{name}.png")
        self.rows.append((name, "sound", reads, reference, tags))
        return reads

    def damaged(self, name, data, scratch):
        path = self.out / "damaged" / f"{name}.avif"
        path.write_bytes(data)
        self.rows.append((name, "damaged", self.reads(path, scratch / "read.png"), False, ()))

    def encode(self, name, command, *tags, scratch):
        """One encoder run. An option this machine's encoder lacks is listed
        as skipped, never passed over in silence."""
        made = scratch / "made.avif"
        made.unlink(missing_ok=True)
        run = subprocess.run([*map(str, command), str(made)], capture_output=True, text=True)
        if run.returncode or not made.is_file() or not made.stat().st_size:
            lines = (run.stderr or run.stdout).strip().splitlines()
            self.skipped.append((name, lines[-1] if lines else f"exit {run.returncode}"))
            return
        self.sound(name, made.read_bytes(), *tags, scratch=scratch)


def boxes(data):
    at = 0
    while at + 8 <= len(data):
        size = struct.unpack(">I", data[at:at + 4])[0] or len(data) - at
        yield at, size, data[at + 4:at + 8]
        at += size


def encoders(arsenal, scratch):
    small, other, square, alpha, deep, thin, pixel, wide = (
        scratch / f"{n}.png"
        for n in ("small", "other", "square", "alpha", "deep", "thin", "pixel", "wide"))
    write_png(small, 320, 240, chart(320, 240))
    write_png(other, 320, 240, turned(320, 240))
    write_png(square, 512, 512, chart(512, 512))
    write_png(alpha, 320, 240, chart(320, 240), channels=4)
    write_png(deep, 320, 240, chart(320, 240), depth=16)
    write_png(thin, 3, 401, chart(3, 401))
    write_png(pixel, 1, 1, chart(1, 1))
    write_png(wide, 4608, 64, chart(4608, 64))

    def aom(name, *options, tags=()):
        arsenal.encode(name, ["avifenc", "--jobs", "2", "--speed", "8", *options],
                       *tags, scratch=scratch)

    for depth in (8, 10, 12):
        for yuv in ("444", "422", "420", "400"):
            aom(f"d{depth}_y{yuv}", "-d", depth, "-y", yuv, small)
        aom(f"alpha{depth}", "-d", depth, alpha)
    aom("alpha_premultiplied", "--premultiply", alpha)
    aom("alpha_mono", "-y", "400", alpha)
    aom("alpha_lowest_quality", "--qalpha", "1", alpha)
    aom("lossless", "--lossless", small)
    aom("limited_range", "-r", "limited", small)
    aom("lowest_quality", "-q", "1", small)
    aom("identity_matrix", "--cicp", "1/13/0", "-y", "444", small)
    for matrix in (1, 4, 5, 6, 7, 8, 9, 12):
        aom(f"matrix{matrix}", "--cicp", f"1/13/{matrix}", "-y", "444", small)
    aom("display_p3", "--cicp", "12/13/6", small)
    aom("bt2020_sdr", "-d", "10", "--cicp", "9/14/9", small)
    aom("pq", "-d", "10", "--cicp", "9/16/9", small, tags=("hdr",))
    aom("hlg", "-d", "10", "--cicp", "9/18/9", small, tags=("hdr",))
    aom("bits16", "-d", "8,8", deep)
    aom("grid", "-g", "2x2", square)
    aom("grid10", "-g", "2x1", "-d", "10", square)
    aom("tiles", "--tilerowslog2", "2", "--tilecolslog2", "2", square)
    aom("film_grain", "-a", "film-grain-test=5", small)
    aom("screen_content", "-a", "tune-content=screen", "-a", "enable-palette=1",
        "-a", "enable-intrabc=1", small)
    for turn in (1, 2, 3):
        aom(f"irot{turn}", "--irot", turn, small)
    for axis in (0, 1):
        aom(f"imir{axis}", "--imir", axis, small)
    aom("clean_aperture", "--crop", "10,10,200,100", small)
    aom("sequence", small, other, small)
    aom("sequence_alpha", alpha, alpha)
    aom("thin", thin)
    aom("one_pixel", pixel)
    # Android's decoder refuses the first (IMG-91); DarkLib writes the second.
    aom("wide", wide)
    aom("wide_grid", "-g", "2x1", wide)
    # The last layer is the picture. Layers of one size, and of two.
    aom("layers2", "--layered", other, small, tags=("layers",))
    aom("layers4", "--layered", other, small, other, small, tags=("layers",))
    aom("layers_scaled", "--layered", "--scaling-mode:u", "1/2", other,
        "--scaling-mode:u", "1", small, tags=("layers",))
    aom("progressive", "--progressive", small, tags=("layers",))
    aom("progressive10", "--progressive", "-d", "10", small, tags=("layers",))
    aom("progressive_alpha", "--progressive", alpha, tags=("layers",))
    for fmt in ("yuv420p", "yuv420p10le"):
        if shutil.which("ffmpeg"):
            arsenal.encode(f"svt_{fmt}", [
                "ffmpeg", "-nostdin", "-y", "-v", "error", "-i", small, "-c:v", "libsvtav1",
                "-pix_fmt", fmt, "-frames:v", "1"], scratch=scratch)
        else:
            arsenal.skipped.append((f"svt_{fmt}", "no ffmpeg"))
    for name, source in (("apple", small), ("apple_alpha", alpha), ("apple_deep", deep)):
        if sys.platform == "darwin":
            arsenal.encode(name, ["sips", "-s", "format", "avif", source, "--out"], scratch=scratch)
        else:
            arsenal.skipped.append((name, "needs macOS"))


def containers(arsenal, scratch):
    """The picture is whole and the boxes around it are not as they should be."""
    for source in ("d8_y420", "alpha10", "grid"):
        path = arsenal.out / "sound" / f"{source}.avif"
        data = path.read_bytes()
        at, size, kind = list(boxes(data))[-1]
        if kind != b"mdat" or at + size != len(data):
            raise RuntimeError(f"{source}: mdat is not the last box")

        def resized(value):
            return data[:at] + struct.pack(">I", value) + data[at + 4:]

        def unfinished(box):
            return data + struct.pack(">I4s", 5000, box) + bytes(100)

        for name, made, tags in (
            ("mdat_past_end_by_1", resized(size + 1), ("short_box",)),
            ("mdat_past_end_by_100", resized(size + 100), ("short_box",)),
            ("mdat_past_end_by_1m", resized(size + 10 ** 6), ("short_box",)),
            ("mdat_to_end", resized(0), ()),
            ("unfinished_mdat_after", unfinished(b"mdat"), ("short_box",)),
            ("unfinished_free_after", unfinished(b"free"), ("short_box",)),
            ("unfinished_moov_after", unfinished(b"moov"), ("short_box",)),
            ("zeros_after", data + bytes(64), ()),
            ("trailer_after", data + b"\x7f\0\0\0" + b"SEFT" * 20, ("short_box",)),
        ):
            arsenal.sound(f"{source}__{name}", made, *tags, scratch=scratch)


def container_colour(arsenal, scratch):
    """The container's `colr` governs over the AV1 stream (ISO/IEC 23000-22):
    sound files whose `nclx` says something else than their stream, or says
    what the stream leaves out, as libavif 1.3.0 writes them."""
    def recoloured(data, matrix=None, full=None, cicp=None):
        data = bytearray(data)
        at = data.index(b"nclx") + 4
        if cicp:
            data[at:at + 6] = struct.pack(">HHH", *cicp)
        if matrix is not None:
            data[at + 4:at + 6] = struct.pack(">H", matrix)
        if full is not None:
            data[at + 6] = 0x80 if full else 0
        return bytes(data)

    # An SDR image from the PQ ones, whose streams carry no colour.
    for name, matrix in (("rgb", 0), ("yuv", 9)):
        data = (FIXTURES / f"libavif130_pq_{name}_unspecified_stream.avif").read_bytes()
        arsenal.sound(f"colour_only_in_container_{name}", recoloured(data, cicp=(1, 13, matrix)),
                      scratch=scratch)
    for source in ("d8_y444", "d10_y420", "d8_y400", "grid", "matrix1"):
        data = (arsenal.out / "sound" / f"{source}.avif").read_bytes()
        for name, change in (("matrix_709", {"matrix": 1}), ("matrix_2020", {"matrix": 9}),
                             ("limited", {"full": False}), ("unspecified", {"matrix": 2})):
            tags = ("grey_limited",) if (source, name) == ("d8_y400", "limited") else ()
            arsenal.sound(f"{source}__container_{name}", recoloured(data, **change), *tags,
                          scratch=scratch)


def damage(arsenal, scratch):
    """Coded data overwritten or missing from some point on, as an unfinished
    download or a failing card leaves it."""
    names = [r[0] for r in arsenal.rows if r[1] == "sound" and "__" not in r[0]]
    generated = ("d8_y420", "d10_y420", "alpha10", "grid", "layers2", "layers_scaled",
                 "progressive", "progressive_alpha")
    for name in names:
        if name not in generated and not (FIXTURES / f"{name}.avif").is_file():
            continue
        data = (arsenal.out / "sound" / f"{name}.avif").read_bytes()
        start = data.index(b"mdat") + 4
        for percent in DAMAGE_FROM:
            at = start + (len(data) - start) * percent // 100
            arsenal.damaged(f"{name}__zero{percent}", data[:at] + bytes(len(data) - at), scratch)
            arsenal.damaged(f"{name}__ones{percent}", data[:at] + b"\xff" * (len(data) - at), scratch)
            arsenal.damaged(f"{name}__cut{percent}", data[:at], scratch)


def generate(out):
    """Fills the existing, empty directory `out`."""
    arsenal = Arsenal(out)
    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        encoders(arsenal, scratch)
        for path in sorted(FIXTURES.glob("*.avif")):
            arsenal.sound(path.stem, path.read_bytes(), "fixture", scratch=scratch)
        containers(arsenal, scratch)
        container_colour(arsenal, scratch)
        damage(arsenal, scratch)
    bundle = {"sound": {}, "damaged": {}}
    for name, kind, *_ in arsenal.rows:
        if kind == "sound" or name.endswith(BUNDLED):
            data = (out / kind / f"{name}.avif").read_bytes()
            bundle[kind][name] = base64.b64encode(data).decode()
    (out / "bundle.json").write_text(json.dumps(bundle))
    # Last: its presence says the directory is complete.
    (out / "manifest.tsv").write_text("".join(
        f"{name}\t{kind}\t{int(reads)}\t{int(reference)}\t{','.join(tags)}\n"
        for name, kind, reads, reference, tags in arsenal.rows))
    sound = sum(r[1] == "sound" for r in arsenal.rows)
    print(f"AVIF arsenal: {sound} sound, {len(arsenal.rows) - sound} damaged", file=sys.stderr)
    for name, why in arsenal.skipped:
        print(f"AVIF arsenal: skipped {name}: {why}", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("out", nargs="?", type=Path, default=ROOT / "test-data/avif-arsenal")
    out = parser.parse_args().out.resolve()
    # Only a directory this script made before is replaced.
    if out.exists() and any(out.iterdir()) and not (out / "manifest.tsv").is_file():
        parser.error(f"{out} holds something else")
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent, prefix="avif-arsenal-") as temp:
        made = Path(temp) / "arsenal"
        made.mkdir()
        generate(made)
        if out.exists():
            shutil.rmtree(out)
        made.rename(out)
    print(out)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        sys.exit(f"AVIF arsenal failed: {error}")

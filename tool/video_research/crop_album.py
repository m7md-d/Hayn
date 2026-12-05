"""Prepare matched lossless crops and measure frames from system album tests."""

import argparse
import json
import struct
import subprocess
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
WIDTH_SAMPLES = 100
SIZE = (640, 368)
CROP = (224, 104, 320, 224)
METHODS = ("original", "clap", "clap-mirrored", "sps", "sps-stream", "reference")
VIEWS = {
    "full": (0, 0, *SIZE),
    "crop": CROP,
    "flipped-y": (CROP[0], SIZE[1] - CROP[1] - CROP[3], *CROP[2:]),
    "top-left": (0, 0, *CROP[2:]),
    "right-bottom-only": (0, 0, CROP[0] + CROP[2], CROP[1] + CROP[3]),
}


def run(*args):
    return subprocess.check_output(args, cwd=ROOT)


def boxes(data, start, end):
    while start + 8 <= end:
        size, tag = struct.unpack_from(">I4s", data, start)
        header = 8
        if size == 1 and start + 16 <= end:
            size = struct.unpack_from(">Q", data, start + 8)[0]
            header = 16
        elif size == 0:
            size = end - start
        if size < header or size > end - start:
            raise ValueError(f"Invalid fixture box at offset {start}")
        yield tag, start + header, start + size
        start += size


def field(data, parent, tag):
    return next((start, end) for kind, start, end in boxes(data, *parent) if kind == tag)


def geometry(data):
    trak = field(data, field(data, (0, len(data)), b"moov"), b"trak")
    tkhd = field(data, trak, b"tkhd")
    stbl = field(data, field(data, field(data, trak, b"mdia"), b"minf"), b"stbl")
    stsd = field(data, stbl, b"stsd")
    tag, entry, end = next(boxes(data, stsd[0] + 8, stsd[1]))
    assert tag in (b"avc1", b"hvc1")
    children = {kind: (start, stop) for kind, start, stop in boxes(data, entry + 78, end)}
    return tkhd[1] - 8, entry + 24, children


def packet_hashes(path, stream="v:0"):
    result = json.loads(run(
        "ffprobe", "-v", "error", "-select_streams", stream, "-show_packets",
        "-show_data_hash", "sha256", "-show_entries", "packet=data_hash",
        "-of", "json", str(path),
    ))
    return [packet["data_hash"] for packet in result.get("packets", [])]


def prepare(output, codec):
    output.mkdir(parents=True, exist_ok=True)
    w, h = SIZE
    x, y, cw, ch = CROP
    encoder = ["-c:v", "libx264", "-x264-params", "repeat-headers=0"]
    config = b"avcC"
    if codec == "hevc":
        encoder = ["-c:v", "libx265", "-tag:v", "hvc1", "-x265-params",
                   "pools=1:frame-threads=1:log-level=error:repeat-headers=0"]
        config = b"hvcC"
    colors = (
        f"drawbox=x={w // 2}:y=0:w={w // 2}:h={h // 2}:color=lime:t=fill,"
        f"drawbox=x=0:y={h // 2}:w={w // 2}:h={h // 2}:color=blue:t=fill,"
        f"drawbox=x={w // 2}:y={h // 2}:w={w // 2}:h={h // 2}:color=yellow:t=fill"
    )
    for name, filters in (("original", colors), ("reference", f"{colors},crop={cw}:{ch}:{x}:{y}")):
        run(
            "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i",
            f"color=red:s={w}x{h}:r=30:d=5", "-vf", f"{filters},setsar=1",
            "-pix_fmt", "yuv420p", *encoder, str(output / f"{name}.mp4"),
        )
    source = output / "original.mp4"
    for name, method, top in (("clap", "clap", y),
                              ("clap-mirrored", "clap", h - y - ch), ("sps", "sps", y)):
        run(
            "cargo", "run", "--quiet", "--release", "--locked", "--manifest-path",
            "native/darkvid/Cargo.toml", "--example", "video_edit", "--",
            str(source), str(output / f"{name}.mp4"), method,
            str(x), str(top), str(cw), str(ch),
        )
    stream = bytearray((output / "sps.mp4").read_bytes())
    track, entry, _ = geometry(stream)
    struct.pack_into(">II", stream, track, w << 16, h << 16)
    struct.pack_into(">HH", stream, entry, w, h)
    (output / "sps-stream.mp4").write_bytes(stream)

    # The synthetic input keeps SPS in the configuration record. Neither
    # approach is supposed to alter any encoded slice in these fixtures.
    original = source.read_bytes()
    _, _, source_children = geometry(original)
    a, b = source_children[config]
    source_config = original[a:b]
    source_packets = packet_hashes(source)
    assert len(source_packets) == 150
    manifest = {"video_packets": len(source_packets)}
    for name in METHODS:
        path = output / f"{name}.mp4"
        data = path.read_bytes()
        track, entry, children = geometry(data)
        a, b = children[config]
        changed = data[a:b] != source_config
        aperture = b"clap" in children
        packed = struct.unpack_from(">II", data, track)
        track_size = tuple(v >> 16 for v in packed)
        entry_size = struct.unpack_from(">HH", data, entry)
        assert track_size == ((cw, ch) if name in ("clap", "clap-mirrored", "sps", "reference") else SIZE)
        assert entry_size == ((cw, ch) if name in ("sps", "reference") else SIZE)
        assert aperture == (name in ("clap", "clap-mirrored"))
        assert changed == (name in ("sps", "sps-stream", "reference"))
        packet_match = packet_hashes(path) == source_packets
        assert packet_match == (name != "reference")
        manifest[name] = dict(track=track_size, sample_entry=entry_size, clap=aperture,
                              codec_config_changed=changed, packets_identical=packet_match)
    (output / "structure.json").write_text(json.dumps(manifest, indent=2) + "\n")


def image(path, rect=None):
    filters = ["format=rgb24"]
    if rect:
        x, y, w, h = rect
        filters.append(f"crop={w}:{h}:{x}:{y}")
    filters.append(f"scale={WIDTH_SAMPLES}:{WIDTH_SAMPLES}:flags=neighbor")
    return run("ffmpeg", "-v", "error", "-i", str(path), "-vf",
               ",".join(filters),
               "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1")


def quadrant(rgb):
    r, g, b = rgb
    if r > max(g, b) + 55:
        return "R"
    if g > max(r, b) + 55:
        return "G"
    if b > max(r, g) + 55:
        return "B"
    if min(r, g) > b + 55:
        return "Y"
    return "?"


def dimensions(path):
    wh = run("ffprobe", "-v", "error", "-select_streams", "v:0",
             "-show_entries", "stream=width,height", "-of", "csv=p=0:s=x", str(path))
    return tuple(map(int, wh.decode().strip().split("x")))


def playback_rect(path):
    # Find the video rather than assuming the same player layout across OS versions.
    screen_w, screen_h = dimensions(path)
    raw = run("ffmpeg", "-v", "error", "-i", str(path), "-vf",
              f"format=rgb24,scale={WIDTH_SAMPLES}:{screen_h}:flags=neighbor",
              "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1")
    rows = []
    for y in range(screen_h):
        start = y * WIDTH_SAMPLES * 3
        colors = [quadrant(raw[i:i + 3])
                  for i in range(start, start + WIDTH_SAMPLES * 3, 3)]
        rows.append(colors)
    active = [y for y, colors in enumerate(rows)
              if y in range(screen_h // 8, 7 * screen_h // 8)
              and sum(color != "?" for color in colors) >= WIDTH_SAMPLES // 2]
    runs = []
    for y in active:
        # Allow a few blended rows at a color boundary while excluding the filmstrip.
        if not runs or y - runs[-1][-1] > 6:
            runs.append([])
        runs[-1].append(y)
    longest = max(runs, key=len, default=[])
    if len(longest) < screen_h // 10:
        raise ValueError(f"Could not locate playback viewport in {path}")
    top, bottom = longest[0], longest[-1] + 1
    columns = [x for x in range(WIDTH_SAMPLES)
               if sum(rows[y][x] != "?" for y in range(top, bottom)) > (bottom - top) / 2]
    left = round(columns[0] * screen_w / WIDTH_SAMPLES)
    right = round((columns[-1] + 1) * screen_w / WIDTH_SAMPLES)
    return left, top, right - left, bottom - top


def expected(view, thumbnail, width, height, display):
    x, y, w, h = VIEWS[view]
    if thumbnail:
        # Photos and the album grid use a centered aspect-fill preview.
        dw, dh = display or (w, h)
        scale = max(width / dw, height / dh)
        visible_w = w * width / (dw * scale)
        visible_h = h * height / (dh * scale)
        x, y = x + (w - visible_w) / 2, y + (h - visible_h) / 2
        w, h = visible_w, visible_h
    return [
        ("Y" if right else "B") if bottom else ("G" if right else "R")
        for v in range(100) for u in range(100)
        for right, bottom in [(x + w * (u + .5) / 100 >= SIZE[0] / 2,
                              y + h * (v + .5) / 100 >= SIZE[1] / 2)]
    ]


def measure(path, rect, thumbnail, want, display=None, uniform=None):
    width, height = rect[2:] if rect else dimensions(path)
    raw = image(path, rect)
    if len(raw) != 30000:
        raise ValueError(f"Could not decode {path}")
    sampled = [quadrant(raw[i:i + 3]) for i in range(0, len(raw), 3)]
    # Ignore borders and overlays, but require enough visible color samples.
    mask = [y * 100 + x for y in range(8, 90) for x in range(8, 92)
            if sampled[y * 100 + x] != "?"]
    if len(mask) < 4000:
        raise ValueError(f"{path} does not show enough of the fixture")
    scores = {}
    for view in VIEWS:
        crop = expected(view, thumbnail, width, height, display if view == want else None)
        scores[view] = sum(sampled[i] == crop[i] for i in mask) / len(mask)
    winner = max(scores, key=scores.get)
    print(f"{path.name}: {winner} " + " ".join(f"{k}={v:.3f}" for k, v in scores.items()))
    if want and (winner != want or scores[want] < .90):
        raise ValueError(f"{path}: expected {want}, measured {winner} ({scores[winner]:.3f})")
    if want and rect and not thumbnail:
        expected_width, expected_height = display or VIEWS[want][2:]
        if abs(width / height / (expected_width / expected_height) - 1) > .02:
            raise ValueError(f"{path}: {width}×{height} changes the aspect ratio of {want}")
    if uniform is not None:
        # Both patches lie inside the same yellow quadrant, away from the duration badge.
        levels = [sum(raw[(y * 100 + x) * 3 + channel]
                      for y in range(55, 65) for x in range(start, start + 8)
                      for channel in (0, 1)) / 160 for start in (32, 62)]
        contrast = abs(levels[0] - levels[1])
        print(f"  Yellow quadrant brightness difference: {contrast:.1f}/255")
        if (uniform and contrast > 12) or (not uniform and contrast < 40):
            raise ValueError(f"{path}: expected uniform={uniform}, brightness difference {contrast:.1f}/255")


def attachments(folder):
    manifest = json.loads((folder / "manifest.json").read_text())
    return {
        item["suggestedHumanReadableName"].split("_", 1)[0]: folder / item["exportedFileName"]
        for test in manifest for item in test["attachments"]
    }


def verify(profile, output):
    profiles = json.loads(Path(__file__).with_name("crop_album_expectations.json").read_text())
    expectations = profiles[profile]
    errors = []
    for method, expected_views in expectations.items():
        case = output / method
        if profile == "ffmpeg":
            paths = {"frame": output / f"{method}.mp4"}
        elif (case / "manifest.json").is_file():
            paths = attachments(case)
        else:
            paths = {view: case / f"{view}.png" for view in expected_views}
        for view, want in expected_views.items():
            print(f"{profile}/{method}/{view}", end=" ")
            path = paths[view]
            try:
                rect = playback_rect(path) if view in ("playback", "reverted") else None
                outcome = want if isinstance(want, dict) else {"pixels": want}
                measure(path, rect, view == "thumbnail", outcome["pixels"],
                        outcome.get("display"), outcome.get("uniform"))
            except (ValueError, subprocess.CalledProcessError) as error:
                errors.append(str(error))
    if errors:
        raise SystemExit("\n".join(errors))


def verify_rendered_crop(source, output):
    data = output.read_bytes()
    track, entry, children = geometry(data)
    width, height = CROP[2:]
    if struct.unpack_from(">HH", data, entry) != (width, height):
        raise ValueError(f"{output}: crop is not the coded frame size")
    if struct.unpack_from(">II", data, track) != (width << 16, height << 16):
        raise ValueError(f"{output}: crop is not the track display size")
    if aperture := children.get(b"clap"):
        cw, cws, ch, chs, ox, _, oy, _ = struct.unpack_from(">IIIIiIiI", data, aperture[0])
        if (cw, ch, ox, oy) != (width * cws, height * chs, 0, 0):
            raise ValueError(f"{output}: contains a crop in its clean aperture")
    if packet_hashes(source) == packet_hashes(output):
        raise ValueError(f"{output}: video packets were copied instead of rendering the crop")
    measure(output, None, False, "crop")


def verify_copied_stream(source, output, stream, partial):
    before = packet_hashes(source, stream)
    after = packet_hashes(output, stream)
    match = before == after
    if partial and after:
        match = any(before[offset:offset + len(after)] == after
                    for offset in range(len(before) - len(after) + 1))
    if not after or not match:
        raise ValueError(f"{output}: {stream} packet hashes do not match the source")
    print(f"{output.name}: {len(after)}/{len(before)} matching {stream} packets in order")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    make = sub.add_parser("prepare")
    make.add_argument("output", type=Path)
    make.add_argument("--codec", choices=["h264", "hevc"], default="h264")
    check = sub.add_parser("measure")
    check.add_argument("path", type=Path)
    check.add_argument("--rect", type=int, nargs=4, metavar=("X", "Y", "W", "H"))
    check.add_argument("--thumbnail", action="store_true")
    check.add_argument("--playback-screen", action="store_true")
    check.add_argument("--expect", choices=VIEWS)
    verify_profile = sub.add_parser("verify")
    verify_profile.add_argument("profile")
    verify_profile.add_argument("output", type=Path)
    rendered = sub.add_parser("verify-rendered")
    rendered.add_argument("source", type=Path)
    rendered.add_argument("output", type=Path)
    copied = sub.add_parser("verify-copy")
    copied.add_argument("source", type=Path)
    copied.add_argument("output", type=Path)
    copied.add_argument("stream")
    copied.add_argument("--partial", action="store_true")
    args = parser.parse_args()
    if args.command == "prepare":
        prepare(args.output.resolve(), args.codec)
    elif args.command == "verify":
        verify(args.profile, args.output.resolve())
    elif args.command == "verify-rendered":
        verify_rendered_crop(args.source.resolve(), args.output.resolve())
    elif args.command == "verify-copy":
        verify_copied_stream(args.source.resolve(), args.output.resolve(), args.stream, args.partial)
    else:
        path = args.path.resolve()
        rect = playback_rect(path) if args.playback_screen else args.rect
        measure(path, rect, args.thumbnail, args.expect)


if __name__ == "__main__":
    main()

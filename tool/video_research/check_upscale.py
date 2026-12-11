"""Verify timestamps, audio and alignment on the saved upscale regression clip."""
import argparse
import json
import subprocess


def probe(path, selector, section, fields, *extra):
    result = subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", selector,
        "-show_" + section, "-show_entries", fields, *extra, "-of", "json", path,
    ])
    return json.loads(result)[section]


def geometry(path, width, height):
    frame = subprocess.check_output([
        "ffmpeg", "-v", "error", "-i", path, "-frames:v", "1",
        "-f", "rawvideo", "-pix_fmt", "rgb24", "-",
    ])
    assert len(frame) == width * height * 3
    return frame


def rgb(frame, width, x, y):
    offset = 3 * (y * width + x)
    return frame[offset:offset + 3]


def verify_preserved_timeline(source, output):
    fields = "frame=best_effort_timestamp_time"
    before = probe(source, "v:0", "frames", fields)
    after = probe(output, "v:0", "frames", fields)
    assert len(before) == len(after) > 0, (len(before), len(after))
    for a, b in zip(before, after):
        key = "best_effort_timestamp_time"
        assert abs(float(a[key]) - float(b[key])) <= 0.000002, (a, b)

    fields = "packet=pts_time,data_hash"
    original = probe(source, "a:0", "packets", fields, "-show_data_hash", "sha256")
    copied = probe(output, "a:0", "packets", fields, "-show_data_hash", "sha256")
    assert len(original) == len(copied) > 0, (len(original), len(copied))
    for a, b in zip(original, copied):
        assert a["data_hash"] == b["data_hash"], (a, b)
        assert abs(float(a["pts_time"]) - float(b["pts_time"])) <= 0.000002, (a, b)
    print(f"Preserved {len(after)} frame timestamps and {len(copied)} AAC packet hashes and timestamps")


def verify(source, output, output_size):
    fields = "frame=best_effort_timestamp_time,duration_time"
    before = probe(source, "v:0", "frames", fields)
    after = probe(output, "v:0", "frames", fields)
    assert len(before) == len(after) == 7, (before, after)
    for a, b in zip(before, after):
        for key in ("best_effort_timestamp_time", "duration_time"):
            assert abs(float(a[key]) - float(b[key])) <= .002, (key, a, b)

    fields = "packet=pts_time,data_hash"
    a = probe(source, "a:0", "packets", fields, "-show_data_hash", "sha256")
    b = probe(output, "a:0", "packets", fields, "-show_data_hash", "sha256")
    original = {packet["data_hash"]: float(packet["pts_time"]) for packet in a}
    assert len(b) >= len(a) - 2, (len(a), len(b))
    for packet in b:
        assert abs(original[packet["data_hash"]] - float(packet["pts_time"])) <= .002, packet

    # Work in displayed coordinates (ffmpeg auto-orients the source).
    w, h = 304, 640
    out_w, out_h = output_size
    a = geometry(source, w, h)
    b = geometry(output, out_w, out_h)
    for x, y in [(w//4, h//4), (3*w//4, h//4), (w//4, 3*h//4), (3*w//4, 3*h//4)]:
        color = rgb(a, w, x, y)
        scaled = rgb(b, out_w, round(x * out_w / w), round(y * out_h / h))
        assert sum(abs(i-j) for i, j in zip(color, scaled)) < 60, (x, y, color, scaled)

    # Detect a displaced horizontal or vertical edge even if corners match.
    def edge(frame, width, low, high, sample):
        return max(range(low, high), key=lambda i: sum(
            abs(a-b) for a, b in zip(sample(frame, width, i-1), sample(frame, width, i))
        ))

    for side, out_side, get_pixel in [
        (w, out_w, lambda pixels, width, i: rgb(pixels, width, i, width//4)),
        (h, out_h, lambda pixels, width, i: rgb(pixels, width, width//4, i)),
    ]:
        mid = side // 2
        out_mid = out_side // 2
        original_edge = edge(a, w, mid-8, mid+8, get_pixel)
        scaled_edge = edge(b, out_w, out_mid-16, out_mid+16, get_pixel)
        assert abs(round(original_edge * out_side / side) - scaled_edge) <= 3, (original_edge, scaled_edge)
    print("7 frame timestamps and durations, copied AAC payload/timing, and both seams verified")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("source")
    parser.add_argument("output")
    parser.add_argument("--size", type=int, nargs=2, default=(608, 1280))
    parser.add_argument("--preserve-timeline", action="store_true")
    args = parser.parse_args()
    if args.preserve_timeline:
        verify_preserved_timeline(args.source, args.output)
    else:
        verify(args.source, args.output, args.size)

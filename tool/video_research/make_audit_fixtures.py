#!/usr/bin/env python3
"""Video samples for integration_test/audit_group1_device_test.dart (REV-03,
REV-04, REV-05 in docs/37-DEV-AUDIT-REVIEW.md), into one served folder.

  python3 tool/video_research/make_audit_fixtures.py <out-dir> <long-run.mp4> <dv.mov>

- neg_pts_no_elst.mp4: video_x264_bf.mp4 without its edit list and with
  ctts v1 putting the first frame 1 frame before 0 (REV-04). moov follows
  mdat, so its new size moves no sample.
- frac_rate_elst.mp4: the same file, edit list rate 1 + 0x8000/0x10000.
- long_frag.mp4: long-run.mp4 remuxed fragmented: DarkVid leaves it to
  FFprobe, whose packet index must not decode it (VID-47).
- long_avi.avi: long-run.mp4 played three times, 60 s of 1080p MPEG-4 with
  B-frames: AVI keeps no presentation time for them, so FFprobe decodes
  every frame, the one slow index left (REV-05's window: about 1 s on the
  Mac, where 20 s of 720p was gone before the test could close).
- other containers a library may hold, DarkVid leaving them to FFprobe:
  mkv_x264_bframes.mkv, webm_vp9.webm, avi_mpeg4_bframes.avi; and
  copy_cut_midgop.mp4, a cut without re-encoding from mid-GOP (an edit list
  whose first packets are decoded, not shown).
- dolby_vision.mov: an iPhone Dolby Vision (HLG base) recording, copied.
- heavy_twice.gif: 8 frames of 1600x1600 noise, 20 ms each, played twice
  (loop count 1); frame f carries colour (f&1?0:255, f&2?0:255, f&4?0:255)
  in its centre half; heavy_twice.avif the same frames from SVT-AV1, as
  the compression screen sets an original against its AVIF: decoding them
  takes longer than showing them (REV-13).
- the DarkVid fixtures as they are, and one iPhone recording from the
  README library.
"""

import shutil
import struct
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FIXTURES = ROOT / "native/darkvid/tests/fixtures"
CONTAINERS = {b"moov", b"trak", b"mdia", b"minf", b"stbl", b"edts"}


def parse(data):
    boxes, p = [], 0
    while p + 8 <= len(data):
        size, typ = struct.unpack(">I4s", data[p : p + 8])
        if size < 8 or p + size > len(data):
            raise ValueError("box size")
        body = data[p + 8 : p + size]
        boxes.append([typ, parse(body) if typ in CONTAINERS else body])
        p += size
    return boxes


def encode(boxes):
    out = b""
    for typ, body in boxes:
        payload = encode(body) if isinstance(body, list) else body
        out += struct.pack(">I4s", 8 + len(payload), typ) + payload
    return out


def child(boxes, typ):
    return next(b for b in boxes if b[0] == typ)


def video_trak(moov):
    for typ, body in moov:
        if typ != b"trak":
            continue
        hdlr = child(child(body, b"mdia")[1], b"hdlr")[1]
        if hdlr[8:12] == b"vide":
            return body
    raise ValueError("no video track")


def stbl_of(trak):
    return child(child(child(trak, b"mdia")[1], b"minf")[1], b"stbl")[1]


def patched(src, change):
    data = src.read_bytes()
    top = parse(data)
    names = [t for t, _ in top]
    if names.index(b"moov") < names.index(b"mdat"):
        raise ValueError("moov before mdat: offsets would move")
    change(video_trak(child(top, b"moov")[1]))
    return encode(top)


def negative_first_frame(trak):
    trak[:] = [b for b in trak if b[0] != b"edts"]
    stbl = stbl_of(trak)
    stts = child(stbl, b"stts")[1]
    entries = struct.unpack(">I", stts[4:8])[0]
    runs = [struct.unpack(">II", stts[8 + i * 8 : 16 + i * 8]) for i in range(entries)]
    count, first = sum(c for c, _ in runs), runs[0][1]
    ctts = bytes([1, 0, 0, 0]) + struct.pack(">I", 1) + struct.pack(">Ii", count, -first)
    stbl[:] = [b for b in stbl if b[0] != b"ctts"] + [[b"ctts", ctts]]


def fractional_rate(trak):
    elst = child(child(trak, b"edts")[1], b"elst")
    body = bytearray(elst[1])
    assert body[0] == 0 and body[16:18] == b"\x00\x01"
    body[18:20] = b"\x80\x00"
    elst[1] = bytes(body)


def heavy_gif(path):
    tmp = path.parent / "heavy-frames"
    tmp.mkdir(exist_ok=True)
    for f in range(8):
        colour = "0x%02X%02X%02X" % tuple(0 if f & bit else 255 for bit in (1, 2, 4))
        subprocess.run(
            ["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i",
             f"nullsrc=s=1600x1600,geq=lum='random({f * 3 + 1})*255'"
             f":cb='random({f * 3 + 2})*255':cr='random({f * 3 + 3})*255',"
             f"drawbox=x=400:y=400:w=800:h=800:color={colour}:t=fill",
             "-frames:v", "1", str(tmp / f"{f}.png")],
            check=True,
        )
    subprocess.run(
        ["ffmpeg", "-v", "error", "-y", "-framerate", "50", "-i", str(tmp / "%d.png"),
         "-filter_complex",
         "split[a][b];[a]palettegen=stats_mode=single[p];[b][p]paletteuse=new=1",
         "-loop", "1", str(path)],
        check=True,
    )
    subprocess.run(
        ["ffmpeg", "-v", "error", "-y", "-framerate", "50", "-i", str(tmp / "%d.png"),
         "-c:v", "libsvtav1", "-preset", "8", "-crf", "30", "-pix_fmt", "yuv420p",
         "-loop", "1", str(path.with_suffix(".avif"))],
        check=True,
    )
    shutil.rmtree(tmp)


def main():
    out, long_run, dv = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
    data = dv.read_bytes()
    if b"dvcC" not in data and b"dvvC" not in data:
        raise ValueError("not a Dolby Vision file")
    out.mkdir(parents=True, exist_ok=True)
    shutil.copy(dv, out / "dolby_vision.mov")
    base = FIXTURES / "video_x264_bf.mp4"
    (out / "neg_pts_no_elst.mp4").write_bytes(patched(base, negative_first_frame))
    (out / "frac_rate_elst.mp4").write_bytes(patched(base, fractional_rate))
    subprocess.run(
        ["ffmpeg", "-v", "error", "-y", "-i", str(long_run), "-c", "copy",
         "-movflags", "frag_keyframe+empty_moov", str(out / "long_frag.mp4")],
        check=True,
    )
    heavy_gif(out / "heavy_twice.gif")
    lavfi = ["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30", "-t", "4"]
    for name, args in {
        "long_avi.avi": ["-stream_loop", "2", "-i", str(long_run), "-an",
                         "-c:v", "mpeg4", "-q:v", "6", "-bf", "2"],
        "avi_mpeg4_bframes.avi": [*lavfi, "-c:v", "mpeg4", "-bf", "2"],
        "mkv_x264_bframes.mkv": [*lavfi, "-c:v", "libx264", "-bf", "3"],
        "webm_vp9.webm": [*lavfi, "-c:v", "libvpx-vp9", "-b:v", "500k"],
        "copy_cut_midgop.mp4": ["-ss", "1.3", "-i", str(FIXTURES / "video_x264_bf.mp4"),
                                "-c", "copy"],
    }.items():
        subprocess.run(["ffmpeg", "-v", "error", "-y", *args, str(out / name)], check=True)
    for name in ["video_x264_bf.mp4", "video_vt_hevc_rot90.mov",
                 "hevc_pq_colr_unspecified.mp4", "avc_pq_no_colr.mp4"]:
        shutil.copy(FIXTURES / name, out / name)
    shutil.copy(
        ROOT / "tool/screenshots/photos/E1C2DC76-5286-4FAA-B407-4377C2D20132.MP4",
        out / "iphone_recording.mp4",
    )
    for f in sorted(out.iterdir()):
        print(f"{f.name}: {f.stat().st_size} bytes")


if __name__ == "__main__":
    main()

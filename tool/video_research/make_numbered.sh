#!/usr/bin/env bash
# Frame-numbered test videos for docs/27 (each frame's number painted in two
# grey halves, read back by frame_index.py). 1280x720, 30 fps, 10 s, a
# keyframe every second. Usage: make_numbered.sh <out-dir>
set -euo pipefail
OUT="${1:?out dir}"; mkdir -p "$OUT"
G="geq=lum='if(lt(X\,W/2)\,mod(N\,16)*12+22\,floor(N/16)*12+22)':cb=128:cr=128"
SRC="color=gray:s=1280x720:r=30:d=10,format=yuv420p,$G"
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "$SRC" -c:v libx264 -g 30 \
  -keyint_min 30 -sc_threshold 0 -bf 3 -crf 18 -tag:v avc1 "$OUT/x264_gop30.mp4"
ffmpeg -hide_banner -loglevel error -y -display_rotation 90 -i "$OUT/x264_gop30.mp4" \
  -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=10" \
  -c:v copy -c:a aac "$OUT/x264_gop30_rot90.mov"
# Distinct corners and seams for comparing an asymmetric aperture to playback.
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "color=red:s=640x368:r=30:d=3" \
  -vf "drawbox=x=320:y=0:w=320:h=184:color=lime:t=fill,drawbox=x=0:y=184:w=320:h=184:color=blue:t=fill,drawbox=x=320:y=184:w=320:h=184:color=yellow:t=fill" \
  -c:v libx264 -pix_fmt yuv420p "$OUT/quadrants.mp4"
for rotation in 90 180 270; do
  ffmpeg -hide_banner -loglevel error -y -display_rotation "$rotation" -i "$OUT/quadrants.mp4" \
    -c copy "$OUT/quadrants-rot$rotation.mov"
done
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "testsrc2=s=640x360:r=60:d=2.45" \
  -c:v libx264 -pix_fmt yuv420p "$OUT/fast-source.mp4"
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "testsrc2=s=1280x720:r=60:d=2" \
  -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=2" \
  -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac -b:a 160k \
  "$OUT/settings-source.mp4"
# 180 frames at 60 fps, with an overlapping duration on the reordered tail.
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "testsrc2=s=320x240:r=60" \
  -f lavfi -i "sine=frequency=550:sample_rate=44100:duration=3" \
  -frames:v 180 -c:v libx264 -x264-params 'b-adapt=0:b-pyramid=none' \
  -g 120 -bf 2 -c:a aac -video_track_timescale 15360 -movie_timescale 15360 \
  "$OUT/reordered-tail.mp4"
python3 tool/video_research/extend_decode_tail.py "$OUT/reordered-tail.mp4"
# 560 frames at 30 fps. Only the movie header claims twice that duration.
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "color=blue:s=320x240:r=30" \
  -vf "drawbox=c=lime:t=fill:enable='gte(t,17)'" -frames:v 560 \
  -c:v libx264 -g 30 -pix_fmt yuv420p -movie_timescale 15360 "$OUT/stale-duration.mp4"
python3 - "$OUT/stale-duration.mp4" <<'PY'
import struct
import sys
from pathlib import Path

path = Path(sys.argv[1])
data = bytearray(path.read_bytes())
header = data.index(b"mvhd") + 4
assert data[header] == 0
scale, duration = struct.unpack_from(">II", data, header + 12)
assert scale == 15360 and duration == 286720
struct.pack_into(">I", data, header + 16, duration * 2)
path.write_bytes(data)
PY
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "$SRC" -c:v hevc_videotoolbox \
  -g 30 -q:v 70 -tag:v hvc1 "$OUT/vt_hevc.mp4"
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "$SRC" -c:v h264_videotoolbox \
  -g 30 -q:v 70 "$OUT/vt_h264.mp4"
# Compression samples (docs/27 §5): HLG 10-bit HEVC at 60 fps, turned 90°
# like an iPhone portrait clip, with AAC audio, 6 s.
G60="geq=lum='if(lt(X\,W/2)\,mod(N\,16)*12+22\,floor(N/16)*12+22)':cb=128:cr=128"
TMP="$(mktemp -d)"
ffmpeg -hide_banner -loglevel error -y -f lavfi \
  -i "color=gray:s=1280x720:r=60:d=6,format=yuv420p,$G60,format=p010le,setparams=color_primaries=bt2020:color_trc=arib-std-b67:colorspace=bt2020nc" \
  -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=6" \
  -c:v hevc_videotoolbox -profile:v main10 -g 60 -q:v 70 -tag:v hvc1 \
  -color_primaries bt2020 -color_trc arib-std-b67 -colorspace bt2020nc \
  -c:a aac -b:a 128k "$TMP/hlg.mov"
ffmpeg -hide_banner -loglevel error -y -display_rotation 270 -i "$TMP/hlg.mov" \
  -c copy -tag:v hvc1 "$OUT/hlg60_rot90.mov"
rm -rf "$TMP"
# 4K and 8K samples cropped by DarkVid's parameter-set window (VID-01:
# Android's MediaMetadataRetriever on a synthetic 8K crop, docs/27 §4).
for s in 3840x2160 7680x4320; do
  ffmpeg -hide_banner -loglevel error -y -f lavfi \
    -i "color=gray:s=${s}:r=30:d=3,format=yuv420p,$G" -c:v hevc_videotoolbox \
    -g 30 -q:v 50 -tag:v hvc1 "$OUT/src_${s%x*}.mp4"
done
EDIT=(cargo run -q --release --manifest-path native/darkvid/Cargo.toml --example video_edit --)
"${EDIT[@]}" "$OUT/src_3840.mp4" "$OUT/sps4k.mp4" sps 960 0 1920 2160 >/dev/null
"${EDIT[@]}" "$OUT/src_7680.mp4" "$OUT/sps8k.mp4" sps 1920 0 3840 4320 >/dev/null

#!/usr/bin/env bash
# Small frame-numbered videos for the lossless editor's tests
# (native/darkvid/tests/edit.rs, docs/27). Same painting as
# make_numbered.sh: 320x240, 30 fps, 3 s, a keyframe every second, with AAC
# audio (a sine) so the trim of a second track is covered.
#   video_x264_bf.mp4      x264 with B-frames (composition offsets), MP4.
#   video_x264_ms.mp4      one second of it, silent, its edits counted in
#                          milliseconds, as most MP4 files of FFmpeg's are.
#   video_vt_hevc_rot90.mov  VideoToolbox HEVC in a MOV turned 90° (as an
#                            iPhone writes portrait video). macOS only.
#   video_x265_opengop_pcm.mov  x265 with open GOPs (frames shown before a
#                            keyframe but stored after it) and PCM audio.
# Usage: make_fixtures.sh <out-dir>
set -euo pipefail
OUT="${1:?out dir}"; mkdir -p "$OUT"
G="geq=lum='if(lt(X\,W/2)\,mod(N\,16)*12+22\,floor(N/16)*12+22)':cb=128:cr=128"
SRC="color=gray:s=320x240:r=30:d=3,format=yuv420p,$G"
AUD="sine=frequency=440:sample_rate=48000:duration=3"
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "$SRC" -f lavfi -i "$AUD" \
  -c:v libx264 -g 30 -keyint_min 30 -sc_threshold 0 -bf 3 -crf 30 -tag:v avc1 \
  -c:a aac -b:a 32k -map_metadata -1 -fflags +bitexact "$OUT/video_x264_bf.mp4"
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "$SRC" -t 1 \
  -c:v libx264 -g 30 -bf 3 -crf 30 -tag:v avc1 -movie_timescale 1000 \
  -map_metadata -1 -fflags +bitexact "$OUT/video_x264_ms.mp4"
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "$SRC" \
  -f lavfi -i "sine=frequency=440:sample_rate=8000:duration=3" \
  -c:v libx265 -crf 34 -tag:v hvc1 -c:a pcm_s16le \
  -x265-params "log-level=error:open-gop=1:keyint=30:min-keyint=30:bframes=4:scenecut=0" \
  -map_metadata -1 -fflags +bitexact "$OUT/video_x265_opengop_pcm.mov"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "$SRC" -f lavfi -i "$AUD" \
  -c:v hevc_videotoolbox -g 30 -q:v 40 -tag:v hvc1 -c:a aac -b:a 32k \
  -map_metadata -1 "$TMP/flat.mov"
# Rotation on the copy (as an input option it would turn the pixels).
ffmpeg -hide_banner -loglevel error -y -display_rotation 270 -i "$TMP/flat.mov" \
  -c copy -tag:v hvc1 -map_metadata -1 "$OUT/video_vt_hevc_rot90.mov"

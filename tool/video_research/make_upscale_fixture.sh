#!/usr/bin/env bash
# Asymmetric colors, rotation, irregular frame intervals and an AAC track.
set -euo pipefail
out="${1:?Path for the fixture MOV}"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
ffmpeg -nostdin -hide_banner -loglevel error -y \
  -f lavfi -i 'color=black:s=640x304:r=10:d=1,drawbox=0:0:320:152:red:t=fill,drawbox=320:0:320:152:green:t=fill,drawbox=0:152:320:152:blue:t=fill,drawbox=320:152:320:152:yellow:t=fill' \
  -f lavfi -i 'sine=frequency=431:sample_rate=48000:duration=1' \
  -vf "select='not(eq(n,1)+eq(n,4)+eq(n,7))'" -fps_mode vfr \
  -c:v libx264 -pix_fmt yuv420p -c:a aac -b:a 96k "$scratch/source.mov"
ffmpeg -nostdin -hide_banner -loglevel error -y \
  -display_rotation 90 -i "$scratch/source.mov" -map 0 -c copy "$out"
if [ "$#" -ge 2 ]; then
  ffmpeg -nostdin -hide_banner -loglevel error -y \
    -f lavfi -i 'color=navy:s=1280x768:r=10:d=1' \
    -c:v libx264 -pix_fmt yuv420p "$2"
fi

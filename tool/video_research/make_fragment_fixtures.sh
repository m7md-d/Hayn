#!/usr/bin/env bash
set -euo pipefail
out="${1:?Set the video-fragments fixture directory}"
if [ "$#" != 1 ] && [ "$#" != 3 ]; then
  echo "Usage: $0 <fixture-directory> [<fragmented-mov> <fragmented-mp4>]" >&2
  exit 2
fi
mkdir -p "$out"
if [ "$#" = 3 ]; then
  cp "$2" "$out/audio.mov"
  cp "$3" "$out/silent.mp4"
else
  ffmpeg -nostdin -v error -y \
    -f lavfi -i 'testsrc2=size=160x96:rate=30:duration=2.4' \
    -f lavfi -i 'sine=frequency=431:sample_rate=44100:duration=2.611' \
    -c:v libx264 -pix_fmt yuv420p -g 15 -sc_threshold 0 -bf 0 -c:a aac \
    -movflags +empty_moov+frag_keyframe "$out/audio.mov"
  ffmpeg -nostdin -v error -y \
    -f lavfi -i 'testsrc2=size=160x96:rate=30:duration=2.4' \
    -c:v libx264 -pix_fmt yuv420p -g 15 -sc_threshold 0 -bf 0 \
    -movflags +empty_moov+frag_keyframe+default_base_moof+global_sidx "$out/silent.mp4"
fi
for name in audio.mov silent.mp4; do
  ffprobe -v error -show_entries format=duration -of csv=p=0 \
    "$out/$name" > "$out/$name.duration"
done

#!/usr/bin/env bash
# Runs real platform tests on an isolated device using the installed runtime.
# Only this script's simulator is removed; build products stay on the project disk.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
BUNDLE_ID="app.naqaa.hayn"
# Other suites on the same throwaway device: integration_test/ios_region_test.dart,
# and integration_test/orientation_album_test.dart (needs the quadrant images in
# test-data/orientation-quadrants/orientation-fixtures, docs/26-ORIENTATION-TESTS.md). HAYN_KEEP_SIMULATOR=1 leaves the device booted
# afterwards so its Photos album can be looked at; delete it by hand then.
TARGET="${1:-integration_test/ios_preservation_test.dart}"
if [ "$#" -gt 0 ]; then shift; fi
# Pick the latest standard iOS runtime (excluding device-specific runtimes such
# as iOS-27-2-iPhone19-4 which reject general simulator device types).
RUNTIME=$(xcrun simctl list runtimes available | awk '/^iOS/ && $NF ~ /SimRuntime\.iOS-[0-9]+-[0-9]+$/ { id = $NF } END { print id }')
if [ -z "$RUNTIME" ]; then
  echo "Install an iOS simulator runtime in Xcode first." >&2
  exit 1
fi
# The bootstrap bundle only establishes a data container and Photos permission.
# flutter test always rebuilds the actual test target below.
if [ ! -d "$ROOT/build/ios/iphonesimulator/Runner.app" ]; then
  flutter build ios --simulator --debug --no-pub -t "$TARGET"
fi
UDID=$(xcrun simctl create "Hayn preservation tests" \
  "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro" "$RUNTIME")
cleanup() {
  local container
  container=$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data 2>/dev/null) || container=""
  local stamp
  stamp=$(date +%Y%m%d-%H%M%S)
  for kind in preservation orientation video-editor photo-animation animation-qa; do
    if [ -n "$container" ] && [ -d "$container/Documents/$kind-results" ]; then
      local out="$ROOT/build/ios-$kind/$stamp"
      mkdir -p "$out"
      "$ROOT/tool/keep_last_runs.sh" "$ROOT/build/ios-$kind"
      if cp -R "$container/Documents/$kind-results/." "$out/"; then
        echo "Synthetic test artifacts: $out"
      else
        echo "Failed to export simulator test artifacts." >&2
      fi
    fi
  done
  if [ "${HAYN_KEEP_SIMULATOR:-0}" = 1 ]; then
    echo "Simulator kept for inspection: $UDID (xcrun simctl delete $UDID when done)"
    return
  fi
  xcrun simctl shutdown "$UDID" >/dev/null 2>&1 || true
  xcrun simctl delete "$UDID" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
boot() {
  xcrun simctl boot "$UDID"
  xcrun simctl bootstatus "$UDID" -b
}
boot
xcrun simctl install "$UDID" "$ROOT/build/ios/iphonesimulator/Runner.app"
xcrun simctl privacy "$UDID" grant photos "$BUNDLE_ID"
CONTAINER=$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)
mkdir -p "$CONTAINER/Documents/preservation-fixtures"
cp native/darklib/tests/fixtures/*.avif "$CONTAINER/Documents/preservation-fixtures/"
cp native/darklib/tests/fixtures/meta_*.{jpg,png} "$CONTAINER/Documents/preservation-fixtures/"
cp native/darklib/tests/fixtures/apple_gainmap_new.jpg native/darklib/tests/fixtures/apple_heic_hlg.heic \
  "$CONTAINER/Documents/preservation-fixtures/"
if [[ "$TARGET" == *avif_arsenal_test.dart ]]; then
  cp test-data/avif-arsenal/bundle.json "$CONTAINER/Documents/avif-arsenal.json"
fi
if [[ "$TARGET" == *video_hdr_test.dart ]]; then
  cp native/darkvid/tests/fixtures/hevc_pq_colr_unspecified.mp4 "$CONTAINER/Documents/"
fi
if [[ "$TARGET" == *video_fragments_test.dart ]]; then
  : "${HAYN_FRAGMENT_FIXTURES:?Set HAYN_FRAGMENT_FIXTURES to the generated video-fragments directory}"
  cp -R "$HAYN_FRAGMENT_FIXTURES" "$CONTAINER/Documents/video-fragments"
fi
# Orientation quadrant images, when made (orientation_album_test.dart).
if [ -d test-data/orientation-quadrants/orientation-fixtures ]; then
  cp -R test-data/orientation-quadrants/orientation-fixtures "$CONTAINER/Documents/"
fi
if [ -f test-data/video-research/x264_gop30.mp4 ]; then
  mkdir -p "$CONTAINER/Documents/video-research"
  cp test-data/video-research/x264_gop30.mp4 "$CONTAINER/Documents/video-research/"
fi
if [ -f test-data/video-research/x264_gop30_rot90.mov ]; then
  mkdir -p "$CONTAINER/Documents/video-research"
  cp test-data/video-research/x264_gop30_rot90.mov "$CONTAINER/Documents/video-research/"
fi
for fixture in quadrants.mp4 quadrants-rot90.mov quadrants-rot180.mov quadrants-rot270.mov hlg60_rot90.mov fast-source.mp4 stale-duration.mp4 settings-source.mp4 reordered-tail.mp4 clap_x264.mp4; do
  if [ -f "test-data/video-research/$fixture" ]; then
    mkdir -p "$CONTAINER/Documents/video-research"
    cp "test-data/video-research/$fixture" "$CONTAINER/Documents/video-research/"
  fi
done
# A Live Photo's still and paired video, when made (ios_in_place_test.dart;
# tool/make_live_video.swift makes the video from a still with Apple's
# ContentIdentifier, docs/17-TODO T-18).
if [[ "$TARGET" == *ios_in_place_test.dart && -d test-data/live-photo ]]; then
  cp -R test-data/live-photo "$CONTAINER/Documents/"
fi
if [[ "$TARGET" == *image_upscale_test.dart ]]; then
  FIXTURE_DIR="$CONTAINER/Documents/upscale-live"
  mkdir -p "$FIXTURE_DIR"
  swift tool/make_live_video.swift "$FIXTURE_DIR/still.heic" "$FIXTURE_DIR/paired.mov" --synthetic
fi
# The performance photo (tool/test_performance.sh fetches it), for the region
# suite and the replace-original case of ios_in_place_test.dart.
if [ -f test-data/perf-fixtures/photo-12mp.jpg ]; then
  cp test-data/perf-fixtures/photo-12mp.jpg "$CONTAINER/Documents/preservation-fixtures/"
fi
if [ -n "${HAYN_ANIMATION_QA_FIXTURE:-}" ]; then
  cp "$HAYN_ANIMATION_QA_FIXTURE" "$CONTAINER/Documents/animation-qa-source.mp4"
fi
if [ -n "${HAYN_UI_FOLLOWUP_VIDEO:-}" ]; then
  cp "$HAYN_UI_FOLLOWUP_VIDEO" "$CONTAINER/Documents/ui-followup-long.mp4"
fi
if [[ "$TARGET" == *video_upscale_test.dart ]]; then
  : "${HAYN_VIDEO_UPSCALE_FIXTURE:?Set HAYN_VIDEO_UPSCALE_FIXTURE to the generated video fixture}"
  cp "$HAYN_VIDEO_UPSCALE_FIXTURE" "$CONTAINER/Documents/video-upscale-input.mov"
  cp "$(dirname "$HAYN_VIDEO_UPSCALE_FIXTURE")/video-upscale-large.mov" \
    "$CONTAINER/Documents/video-upscale-large.mov"
  # FFmpeg's AAC priming edit and audio ending after the last picture.
  ffmpeg -nostdin -v error -y \
    -f lavfi -i 'testsrc2=size=160x96:rate=30:duration=0.9' \
    -f lavfi -i 'sine=frequency=431:sample_rate=48000:duration=1.001' \
    -c:v libx264 -pix_fmt yuv420p -c:a aac -movflags +faststart \
    "$CONTAINER/Documents/video-upscale-aac-tail.mp4"
fi
case "$TARGET" in
  *animation_qa_test.dart|*animation_editor_test.dart)
    cp native/darklib/tests/fixtures/android_heifwriter_grid.heic \
      "$CONTAINER/Documents/animation-qa-input.heic"
    ;;
esac
xcrun simctl shutdown "$UDID"
# iOS 26 ignores simctl's legacy auth_version=1. Patch only our throwaway
# device, while offline, as in the existing screenshot runner.
TCC="$HOME/Library/Developer/CoreSimulator/Devices/$UDID/data/Library/TCC/TCC.db"
sqlite3 "$TCC" "UPDATE access SET auth_value=2, auth_reason=2, auth_version=2 WHERE service='kTCCServicePhotos' AND client='$BUNDLE_ID';"
boot
echo "Running preservation tests on $UDID ($RUNTIME)"
flutter test "$TARGET" --no-pub -d "$UDID" --reporter expanded --no-uninstall \
  --dart-define=HAYN_TEST_SIMULATOR=true "$@"
CONTAINER=$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)
RESULTS="$CONTAINER/Documents/video-editor-results"
if [[ "$TARGET" == *video_upscale_test.dart && -f "$RESULTS/aac-tail-full.mp4" ]]; then
  python3 tool/video_research/check_upscale.py \
    "$RESULTS/aac-tail-source.mp4" "$RESULTS/aac-tail-full.mp4" --preserve-timeline
fi
if [[ "$TARGET" == *video_fragments_test.dart ]]; then
  PYTHONDONTWRITEBYTECODE=1 python3 tool/video_research/check_fragments.py "$HAYN_FRAGMENT_FIXTURES" "$RESULTS"
  swift tool/video_research/check_fragment_audio.swift "$RESULTS/audio.mov-trimmed.mp4" 1.5
fi

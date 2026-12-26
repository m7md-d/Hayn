#!/usr/bin/env bash
# Runs an integration test on a connected iPhone, as
# tool/test_performance.sh does: the fixtures go into the app's Documents
# (preservation-fixtures, and orientation-fixtures when made, docs/26), the
# test runs in profile mode with the app kept, its result folders come back to
# build/ios-device/<stamp>/, and a normal release build is installed over the
# test build afterwards (HAYN_RESTORE_APP=0 skips that).
# The orientation and preservation tests save images to the phone's Photos
# library and leave them there (the "Hayn Orientation" album groups them).
# Photos access must already be granted to the app (or answered on the phone).
# Usage: tool/test_ios_device.sh <integration_test/x.dart> [device-udid]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
BUNDLE_ID="app.naqaa.hayn"
TARGET="${1:?integration test path}"
# A paired iPhone shows as "available (paired)" or, once in use, "connected".
DEVICE="${2:-$(xcrun devicectl list devices 2>/dev/null \
  | awk '(/available \(paired\)/ || /connected/) && /physical/ && /iPhone|iPad/' \
  | grep -oE '[0-9A-F]{8}-[0-9A-F]{16}|[0-9A-F-]{36}' | head -1 || true)}"
if [ -z "$DEVICE" ]; then
  echo "Connect and pair an iPhone first." >&2
  exit 1
fi
OUT="$ROOT/build/ios-device/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
"$ROOT/tool/keep_last_runs.sh" "$ROOT/build/ios-device"

installed() {
  xcrun devicectl device info apps --device "$DEVICE" --bundle-id "$BUNDLE_ID" \
    2>/dev/null | grep -q "$BUNDLE_ID"
}
# Files go into an existing app container, so install first when missing.
if ! installed; then
  flutter build ios --profile --no-pub
  xcrun devicectl device install app --device "$DEVICE" build/ios/iphoneos/Runner.app
fi
copy_dir() {
  local src="$1" dest="$2"
  for f in "$src"/*; do
    xcrun devicectl device copy to --device "$DEVICE" \
      --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
      --source "$f" --destination "Documents/$dest/$(basename "$f")" >/dev/null
  done
}
if [[ "$TARGET" == *avif_arsenal_test.dart ]]; then
  xcrun devicectl device copy to --device "$DEVICE" \
    --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
    --source test-data/avif-arsenal/bundle.json \
    --destination Documents/avif-arsenal.json >/dev/null
elif [[ "$TARGET" == *video_hdr_test.dart ]]; then
  xcrun devicectl device copy to --device "$DEVICE" \
    --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
    --source native/darkvid/tests/fixtures/hevc_pq_colr_unspecified.mp4 \
    --destination Documents/hevc_pq_colr_unspecified.mp4 >/dev/null
elif [ -n "${HAYN_EXTRA_FIXTURES:-}" ]; then
  # A folder of the test's own, by its name; left there for later runs.
  copy_dir "$HAYN_EXTRA_FIXTURES" "$(basename "$HAYN_EXTRA_FIXTURES")"
elif [ -n "${HAYN_VIDEO_FIXTURE_DIR:-}" ]; then
  copy_dir "$HAYN_VIDEO_FIXTURE_DIR" video-research
else
STAGE="$OUT/preservation-fixtures"
mkdir -p "$STAGE"
cp native/darklib/tests/fixtures/*.avif native/darklib/tests/fixtures/meta_*.{jpg,png} "$STAGE/"
cp native/darklib/tests/fixtures/apple_gainmap_new.jpg native/darklib/tests/fixtures/apple_heic_hlg.heic "$STAGE/"
# Fallin Soft's tile and ONNX Runtime's result (tool/upscale/convert_fallin.py).
if [ -d test-data/upscale-fixtures ]; then
  cp test-data/upscale-fixtures/tile_608_*.bin "$STAGE/"
fi
# The performance photo (tool/test_performance.sh fetches it), for the
# replace-original case in ios_in_place_test.dart.
if [ -f test-data/perf-fixtures/photo-12mp.jpg ]; then
  cp test-data/perf-fixtures/photo-12mp.jpg "$STAGE/"
fi
copy_dir "$STAGE" preservation-fixtures
if [ -d test-data/orientation-quadrants/orientation-fixtures ]; then
  copy_dir test-data/orientation-quadrants/orientation-fixtures orientation-fixtures
fi
if [ -d test-data/live-photo ]; then
  copy_dir test-data/live-photo live-photo
fi
# A real iPhone video the user provided for testing (docs/17 T-19), when
# placed there; never committed.
if [ -d test-data/video-real-ios ]; then
  copy_dir test-data/video-real-ios video-real
fi
# The frame-numbered research videos, when made (docs/27).
if [ -d test-data/video-research ]; then
  copy_dir test-data/video-research video-research
fi
fi

cleanup() {
  local status=$?
  for kind in preservation orientation video-editor; do
    xcrun devicectl device copy from --device "$DEVICE" \
      --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
      --source "Documents/$kind-results" --destination "$OUT/$kind-results" \
      >/dev/null 2>&1 && echo "Artifacts: $OUT/$kind-results" || true
  done
  if [ "${HAYN_RESTORE_APP:-1}" = 1 ]; then
    echo "Installing a normal release build over the test build..."
    flutter build ios --release --no-pub >/dev/null \
      && xcrun devicectl device install app --device "$DEVICE" build/ios/iphoneos/Runner.app >/dev/null \
      || echo "Could not reinstall the release build." >&2
  fi
  exit "$status"
}
trap cleanup EXIT
echo "Running $TARGET on $DEVICE"
flutter drive --profile --no-pub --keep-app-running -d "$DEVICE" \
  --driver test_driver/integration_test.dart --target "$TARGET"

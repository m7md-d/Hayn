#!/usr/bin/env bash
# Run only on a throwaway simulator made by tool/test_ios_preservation.sh.
# Album starts on Library or its first-run screen. XCTest checks the filename.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
device="${1:?disposable simulator UUID}"
fixtures="$(cd "${2:?fixture directory}" && pwd)"
output="${3:?evidence directory}"
shift 3
if [ "$#" -eq 0 ]; then set -- original clap clap-mirrored sps sps-stream reference; fi
mkdir -p "$output"
output="$(cd "$output" && pwd)"
xcrun simctl list devices booted -j | python3 -c '
import json, sys
assert any(d["udid"] == sys.argv[1] and d["name"] == "Hayn preservation tests"
           for devices in json.load(sys.stdin)["devices"].values() for d in devices)
' "$device"
cp -R "$here/ios_album_capture/." "$output/"
(cd "$output" && xcodegen generate)
xcodebuild build-for-testing -project "$output/CropAlbum.xcodeproj" -scheme CropAlbum \
  -destination "id=$device" -derivedDataPath "$output/derived" > "$output/build.log" 2>&1
capture() {
  local variant="$1" filename="$2"
  TEST_RUNNER_HAYN_ALBUM_FILENAME="$filename" TEST_RUNNER_HAYN_ALBUM_REVERT="${HAYN_ALBUM_REVERT:-0}" \
    xcodebuild test-without-building -project "$output/CropAlbum.xcodeproj" -scheme CropAlbum \
    -destination "id=$device" -parallel-testing-enabled NO \
    -derivedDataPath "$output/derived" -resultBundlePath "$output/$variant.xcresult" \
    > "$output/$variant.log" 2>&1
  xcrun xcresulttool export attachments --path "$output/$variant.xcresult" \
    --output-path "$output/$variant"
}
if [ "$1" = --existing ]; then
  capture "$2" "$2"
else
  for variant in "$@"; do
    filename="hayn-crop-$(basename "$fixtures")-$variant"
    cp "$fixtures/$variant.mp4" "$output/$filename.mp4"
    xcrun simctl addmedia "$device" "$output/$filename.mp4"
    capture "$variant" "$filename"
  done
fi

#!/usr/bin/env bash
# Uses the same minimal XCTest host as the crop album suite.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
device="${1:?device UUID}"
report="${2:?report.json}"
output="${3:?output directory}"
mode="${4:-simulator}"
title="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("albumTitle", ""))' "$report")"
case "$mode" in
  simulator)
    xcrun simctl list devices booted -j | python3 -c '
import json, sys
devices = json.load(sys.stdin)["devices"].values()
if not any(d["udid"] == sys.argv[1] and d["name"] == "Hayn preservation tests"
           for runtime in devices for d in runtime):
    sys.exit("Photos capture requires a disposable Hayn preservation simulator.")
' "$device"
    title=""
    ;;
  device)
    if [[ "$title" != "Hayn QA "* ]]; then
      echo "The report does not identify a dedicated Hayn QA album." >&2
      exit 2
    fi
    ;;
  *) echo "Expected simulator or device mode." >&2; exit 2 ;;
esac
mkdir -p "$output/Tests"
output="$(cd "$output" && pwd)"
host="$here/../video_research/ios_album_capture"
cp "$host/project.yml" "$output/"
cp -R "$host/Host" "$output/"
cp "$here/PhotosAnimationTests.swift" "$output/Tests/"
(cd "$output" && xcodegen generate)
command=(xcodebuild test
  -project "$output/CropAlbum.xcodeproj" -scheme CropAlbum -destination "id=$device"
  -parallel-testing-enabled NO -derivedDataPath "$output/derived"
  -resultBundlePath "$output/Photos.xcresult")
if [ "$mode" = device ]; then
  command+=(CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Automatic
           "DEVELOPMENT_TEAM=${HAYN_IOS_TEAM:?Set HAYN_IOS_TEAM for the XCTest runner}"
           -allowProvisioningUpdates)
fi
items="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["album"], ensure_ascii=False))' "$report")"
TEST_RUNNER_HAYN_ALBUM_ITEMS="$items" TEST_RUNNER_HAYN_ALBUM_TITLE="$title" \
  "${command[@]}" >"$output/photos.log" 2>&1
xcrun xcresulttool export attachments --path "$output/Photos.xcresult" \
  --output-path "$output/attachments"

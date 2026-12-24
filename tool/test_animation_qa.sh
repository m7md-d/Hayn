#!/usr/bin/env bash
# Default: use disposable simulators. Select a physical device explicitly.
set -euo pipefail
cd "$(cd "$(dirname "$0")/.." && pwd)"
target=integration_test/animation_qa_test.dart
bundle=app.naqaa.hayn
if [ "${1:-}" = devices ]; then
  [ "$#" -eq 3 ] || { echo "Usage: $0 devices <iPhone UDID> <Android serial>" >&2; exit 2; }
  status=0
  bash "$PWD/tool/test_animation_qa.sh" ios "$2" || status=$?
  bash "$PWD/tool/test_animation_qa.sh" android "$3" || {
    android_status=$?
    if [ "$status" -eq 0 ]; then status=$android_status; fi
  }
  exit "$status"
fi
platform="${1:-both}"
device="${2:-}"
case "$platform" in
  both|ios|android) ;;
  *) echo "Usage: bash tool/test_animation_qa.sh [ios|android [device-id]]" >&2; exit 2 ;;
esac
if [ "$platform" = both ] && [ -n "$device" ]; then
  echo "Select ios or android before supplying a physical device ID." >&2
  exit 2
fi
if [ "$#" -gt 2 ]; then exit 2; fi

mkdir -p build/animation-qa
base="$PWD/build/animation-qa"
out="$(mktemp -d "$base/run.XXXXXX")"
tool/keep_last_runs.sh "$base"
source="$base/big-buck-bunny.mp4"
heic="$PWD/native/darklib/tests/fixtures/android_heifwriter_grid.heic"
digest=badb5340b91a89f7b9910dc42f507bb2afdf857e054012c100d56ea3bde775a6
if [ ! -f "$source" ]; then
  # Big Buck Bunny (c) 2008 Blender Foundation, CC BY 3.0.
  curl -fsSL --retry 2 --max-time 120 \
    'https://raw.githubusercontent.com/bower-media-samples/big-buck-bunny-1080p-60fps-30s/master/video.mp4' \
    -o "$out/download.mp4"
  echo "$digest  $out/download.mp4" | shasum -a 256 -c
  mv "$out/download.mp4" "$source"
fi
echo "$digest  $source" | shasum -a 256 -c
echo "Animation QA evidence: $out"
if [ -z "$device" ]; then
  echo "Target mode: disposable simulators."
else
  echo "Target mode: physical $platform device."
fi

ios_sim=""
android_sim=""
android_pid=""
restore=""
cleanup() {
  status=$?
  if [ -n "$ios_sim" ]; then
    xcrun simctl shutdown "$ios_sim" 2>/dev/null || true
    xcrun simctl delete "$ios_sim" 2>/dev/null || true
  fi
  if [ -n "$android_sim" ]; then
    adb -s "$android_sim" emu kill >/dev/null 2>&1 || true
  fi
  if [ -n "$android_pid" ]; then
    kill "$android_pid" 2>/dev/null || true
    wait "$android_pid" 2>/dev/null || true
  fi
  if [ -n "$android_sim" ]; then
    rm -rf "$out/android/avd"
  fi
  if [ "$restore" = ios ]; then
    (flutter build ios --release --no-pub &&
      xcrun devicectl device install app --device "$device" build/ios/iphoneos/Runner.app) \
      >"$out/restore.log" 2>&1 || status=1
  elif [ "$restore" = android ]; then
    (flutter build apk --release --no-pub &&
      adb -s "$device" install -r build/app/outputs/flutter-apk/app-release.apk) \
      >"$out/restore.log" 2>&1 || status=1
  fi
  echo "Animation QA evidence: $out"
  exit "$status"
}
trap cleanup EXIT

ios() {
  local dir="$out/ios" container
  mkdir -p "$dir/results"
  echo "Running the Hayn suite on iOS."
  if [ -z "$device" ]; then
    local test_status=0
    HAYN_KEEP_SIMULATOR=1 HAYN_ANIMATION_QA_FIXTURE="$source" \
      bash tool/test_ios_preservation.sh "$target" >"$dir/flutter.log" 2>&1 || test_status=$?
    ios_sim="$(sed -n 's/^Simulator kept for inspection: \([^ ]*\).*/\1/p' "$dir/flutter.log" | tail -1)"
    [ "$test_status" -eq 0 ] || { tail -50 "$dir/flutter.log"; return "$test_status"; }
    container="$(xcrun simctl get_app_container "$ios_sim" "$bundle" data)"
    cp -R "$container/Documents/animation-qa-results/." "$dir/results/"
  else
    flutter build ios --debug --no-pub -t "$target" >"$dir/bootstrap.log" 2>&1
    restore=ios
    xcrun devicectl device install app --device "$device" build/ios/iphoneos/Runner.app
    xcrun devicectl device copy to --device "$device" --domain-type appDataContainer \
      --domain-identifier "$bundle" --source "$source" --destination Documents/animation-qa-source.mp4
    xcrun devicectl device copy to --device "$device" --domain-type appDataContainer \
      --domain-identifier "$bundle" --source "$heic" --destination Documents/animation-qa-input.heic
    flutter test "$target" --no-pub --no-uninstall -d "$device" --reporter expanded \
      --dart-define=HAYN_ANIMATION_QA_PRIVATE_ALBUM=true \
      --dart-define=HAYN_ANIMATION_QA_PHYSICAL=true \
      >"$dir/flutter.log" 2>&1
    xcrun devicectl device copy from --device "$device" --domain-type appDataContainer \
      --domain-identifier "$bundle" --source Documents/animation-qa-results --destination "$dir/device-results"
    cp -R "$dir/device-results/." "$dir/results/"
    python3 tool/animation/verify_qa.py "$dir/results/report.json" \
      "$dir/results" "$source" ios --hayn-only | tee "$dir/verified.json"
    echo "Verified the saved assets in Hayn on the iPhone."
    return
  fi
  echo "Checking the saved assets in Apple Photos."
  bash tool/animation/capture_ios.sh "$ios_sim" "$dir/results/report.json" "$dir/system" simulator
  python3 tool/animation/verify_qa.py "$dir/results/report.json" \
    "$dir/system/attachments" "$source" ios | tee "$dir/verified.json"
}

android() {
  local dir="$out/android" serial="$device" album="${HAYN_ANDROID_ALBUM:-}" physical=false
  local sdk="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}"
  mkdir -p "$dir/results"
  echo "Running the Hayn suite on Android."
  if [ -z "$serial" ]; then
    local port="${HAYN_ANDROID_EMULATOR_PORT:-5582}"
    serial="emulator-$port"
    if adb devices | awk '{print $1}' | grep -qx "$serial"; then
      echo "Use a free HAYN_ANDROID_EMULATOR_PORT instead of $port." >&2
      return 1
    fi
    android_sim="$serial"
    mkdir -p "$dir/avd"
    export ANDROID_AVD_HOME="$dir/avd"
    export ANDROID_HOME="$sdk"
    printf 'no\n' | "$sdk/cmdline-tools/latest/bin/avdmanager" create avd \
      --name HaynAnimationQA --package 'system-images;android-35;google_apis;arm64-v8a' \
      --device pixel_7 >"$dir/avd.log" 2>&1
    "$sdk/emulator/emulator" -avd HaynAnimationQA -port "$port" -no-window \
      -no-audio -no-snapshot -gpu swiftshader_indirect >"$dir/emulator.log" 2>&1 &
    android_pid=$!
    for _ in $(seq 1 100); do
      if [ "$(adb -s "$serial" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then break; fi
      if ! kill -0 "$android_pid" 2>/dev/null; then tail -30 "$dir/emulator.log"; return 1; fi
      sleep 2
    done
    [ "$(adb -s "$serial" shell getprop sys.boot_completed | tr -d '\r')" = 1 ]
  fi
  if [ -z "$album" ]; then
    if adb -s "$serial" shell pm path com.sec.android.gallery3d | grep -q '^package:'; then
      album=com.sec.android.gallery3d
    else
      album=com.google.android.apps.photos
    fi
  fi
  flutter build apk --debug --no-pub -t "$target" >"$dir/bootstrap.log" 2>&1
  adb -s "$serial" install -r -g build/app/outputs/flutter-apk/app-debug.apk
  if [ -n "$device" ]; then
    restore=android
    physical=true
  fi
  adb -s "$serial" shell run-as "$bundle" mkdir -p app_flutter
  adb -s "$serial" shell -T 'run-as app.naqaa.hayn sh -c "cat > app_flutter/animation-qa-source.mp4"' <"$source"
  adb -s "$serial" shell -T 'run-as app.naqaa.hayn sh -c "cat > app_flutter/animation-qa-input.heic"' <"$heic"
  flutter test "$target" --no-pub --no-uninstall -d "$serial" --reporter expanded \
    --dart-define=HAYN_ANIMATION_QA_PHYSICAL="$physical" \
    >"$dir/flutter.log" 2>&1
  adb -s "$serial" exec-out run-as "$bundle" tar -C app_flutter/animation-qa-results -cf - . \
    | tar -xf - -C "$dir/results"
  if [ -z "$device" ]; then
    adb -s "$serial" shell pm grant "$album" android.permission.READ_MEDIA_IMAGES
    adb -s "$serial" shell pm grant "$album" android.permission.READ_MEDIA_VIDEO
  fi
  echo "Checking the saved assets in $album."
  python3 tool/animation/capture_android.py "$serial" "$album" \
    "$dir/results/report.json" "$dir/system" | tee "$dir/album.log"
  python3 tool/animation/verify_qa.py "$dir/results/report.json" \
    "$dir/system" "$source" android | tee "$dir/verified.json"
}

if [ "$platform" != android ]; then ios; fi
if [ "$platform" != ios ]; then android; fi

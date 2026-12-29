#!/usr/bin/env bash
# The AVIF arsenal (tool/avif_arsenal.py) through the app's real viewer, on one
# device. Nothing is read from or written to its photo library.
#   ios-simulator     a throwaway simulator (tool/test_ios_preservation.sh)
#   iphone [udid]     the connected iPhone: the test build goes over Hayn with
#                     its data kept, then a release build (HAYN_RESTORE_APP=0
#                     skips that), as tool/test_ios_device.sh does
#   android <serial>  a phone or emulator, as a package of its own
#                     (app.naqaa.hayn.upscaleqa), removed afterwards; Hayn
#                     itself is not touched
# Usage: tool/test_avif_arsenal.sh ios-simulator | iphone [udid] | android <serial>
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
KIND="${1:?ios-simulator, iphone or android}"
TARGET=integration_test/avif_arsenal_test.dart
ARSENAL="$(python3 tool/avif_arsenal.py)"

case "$KIND" in
ios-simulator)
  exec bash tool/test_ios_preservation.sh "$TARGET"
  ;;
iphone)
  exec bash tool/test_ios_device.sh "$TARGET" ${2:+"$2"}
  ;;
android) ;;
*)
  echo "Unknown device kind: $KIND" >&2
  exit 2
  ;;
esac

SERIAL="${2:?adb serial}"
ADB=(adb -s "$SERIAL")
QA_PACKAGE=app.naqaa.hayn.upscaleqa
PORT=18767
OUT="$ROOT/build/avif-arsenal-run/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
"$ROOT/tool/keep_last_runs.sh" "$ROOT/build/avif-arsenal-run"
DEFINES=(--dart-define="HAYN_FIXTURES=http://127.0.0.1:$PORT")
if [ "$("${ADB[@]}" shell getprop ro.build.version.sdk | tr -d '\r')" -le 35 ]; then
  DEFINES+=(--dart-define=HAYN_OLD_ANDROID=true)
fi
ORG_GRADLE_PROJECT_haynUpscaleQa=true \
  flutter build apk --profile --target="$TARGET" "${DEFINES[@]}" >"$OUT/build.log" 2>&1 \
  || { tail -20 "$OUT/build.log" >&2; exit 1; }
APK="$OUT/hayn-qa.apk"
cp build/app/outputs/flutter-apk/app-profile.apk "$APK"
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$(sed -n 's/^sdk.dir=//p' android/local.properties)}}"
AAPT="$(find "$SDK/build-tools" -name aapt -type f | sort | tail -n 1)"
PACKAGE="$("$AAPT" dump badging "$APK" | sed -n "s/^package: name='\([^']*\)'.*/\1/p")"
if [ "$PACKAGE" != "$QA_PACKAGE" ]; then
  echo "Expected package $QA_PACKAGE, found $PACKAGE" >&2
  exit 1
fi
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$ARSENAL" >"$OUT/server.log" 2>&1 &
SERVER=$!
cleanup() {
  kill "$SERVER" 2>/dev/null || true
  wait "$SERVER" 2>/dev/null || true
  "${ADB[@]}" reverse --remove "tcp:$PORT" 2>/dev/null || true
  if "${ADB[@]}" shell pm path "$QA_PACKAGE" | grep -q '^package:'; then
    "${ADB[@]}" uninstall "$QA_PACKAGE" >/dev/null || true
  fi
}
trap cleanup EXIT
"${ADB[@]}" reverse "tcp:$PORT" "tcp:$PORT" >/dev/null
# With the screen off the app draws no frames and the test stops where it is
# (it did on the Galaxy, 2026-12-17). Keep it on for the run.
"${ADB[@]}" shell input keyevent KEYCODE_WAKEUP
flutter drive --profile --no-pub --keep-app-running -d "$SERIAL" \
  --driver=test_driver/integration_test.dart --target="$TARGET" \
  --use-application-binary "$APK" 2>&1 | tee "$OUT/test.log"
# flutter drive can end with 0 when the app is gone mid-test.
grep -q 'All tests passed' "$OUT/test.log" || { echo "The test did not finish." >&2; exit 1; }

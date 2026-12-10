#!/usr/bin/env bash
# Test the real backend on one Android device using fixtures, without opening Photos.
# Usage: bash tool/test_android_upscale_backend.sh <adb serial> <qnn_npu|litert_gpu>
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SERIAL="${1:?Android device serial is required}"
EXPECTED="${2:?Expected backend is required}"
case "$EXPECTED" in qnn_npu|litert_gpu) ;; *) exit 2 ;; esac
ADB=(adb -s "$SERIAL")
QA_PACKAGE=app.naqaa.hayn.upscaleqa
FIXTURES="${HAYN_UPSCALE_FIXTURES:-$ROOT/build/upscale-fixtures}"
PORT="${HAYN_UPSCALE_PORT:-18765}"
test -s "$FIXTURES/tile_608_rgb.bin"
test -s "$FIXTURES/tile_608_onnxruntime_rgb.bin"
OUT="$ROOT/build/upscale-backend/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
ORG_GRADLE_PROJECT_haynUpscaleQa=true ORG_GRADLE_PROJECT_haynPlayDelivery=false \
flutter build apk --profile --no-pub --target=integration_test/upscale_backend_test.dart \
  --dart-define="HAYN_FIXTURES=http://127.0.0.1:$PORT" | tee "$OUT/build.log"
APK="$OUT/hayn-upscale-qa.apk"
cp build/app/outputs/flutter-apk/app-profile.apk "$APK"
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$(sed -n 's/^sdk.dir=//p' android/local.properties)}}"
AAPT="$(find "$SDK/build-tools" -name aapt -type f | sort | tail -n 1)"
PACKAGE="$("$AAPT" dump badging "$APK" | sed -n "s/^package: name='\([^']*\)'.*/\1/p")"
if [[ "$PACKAGE" != "$QA_PACKAGE" ]]; then
  printf 'Expected package %s, found %s\n' "$QA_PACKAGE" "$PACKAGE" >&2
  exit 1
fi
START="$("${ADB[@]}" shell "date '+%m-%d %H:%M:%S.000'" | tr -d '\r')"
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$FIXTURES" >"$OUT/server.log" 2>&1 &
SERVER=$!
cleanup() {
  kill "$SERVER" 2>/dev/null || true
  wait "$SERVER" 2>/dev/null || true
  "${ADB[@]}" reverse --remove "tcp:$PORT" || true
  "${ADB[@]}" logcat -d -v threadtime -T "$START" -s HaynUpscale:I qnn:I tflite:I > "$OUT/backend.log"
  if "${ADB[@]}" shell pm path "$QA_PACKAGE" | grep '^package:' >/dev/null; then
    "${ADB[@]}" uninstall "$QA_PACKAGE"
  fi
}
trap cleanup EXIT
"${ADB[@]}" reverse "tcp:$PORT" "tcp:$PORT"
flutter drive --profile --no-pub --keep-app-running -d "$SERIAL" \
  --driver=test_driver/integration_test.dart \
  --target=integration_test/upscale_backend_test.dart \
  --use-application-binary "$APK" | tee "$OUT/test.log"
trap - EXIT
cleanup
grep -Fq "Fallin Soft tile backend=$EXPECTED" "$OUT/backend.log"
if [[ "$EXPECTED" == qnn_npu ]]; then
  grep -Fq 'QnnGraph_execute done. status 0x0' "$OUT/backend.log"
fi
printf 'Verified %s. Logs in %s\n' "$EXPECTED" "$OUT"

#!/usr/bin/env bash
# Uses the isolated media test APK and does not request gallery access.
# Usage: bash tool/test_android_hdr_sdr.sh <adb serial>
# Set HAYN_TEST_HLG_DECODER=false on a device without HEIC Main10.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SERIAL="${1:?Android serial required}"
if [[ -z "${HAYN_HDR_FIXTURES:-}" ]]; then
  exec python3 tool/hdr_fixtures.py android bash "$ROOT/tool/test_android_hdr_sdr.sh" "$@"
fi
ADB=(adb -s "$SERIAL")
QA_PACKAGE=app.naqaa.hayn.upscaleqa
PORT=18772
TARGET=integration_test/android_hdr_sdr_test.dart
OUT="build/android-hdr/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"

ORG_GRADLE_PROJECT_haynUpscaleQa=true ORG_GRADLE_PROJECT_haynPlayDelivery=false \
  flutter build apk --profile --no-pub --target="$TARGET" \
  --dart-define="HAYN_FIXTURES=http://127.0.0.1:$PORT" \
  --dart-define="HAYN_TEST_HLG_DECODER=${HAYN_TEST_HLG_DECODER:-true}" 2>&1 | tee "$OUT/build.log"
APK="$OUT/hayn-hdr-qa.apk"
cp build/app/outputs/flutter-apk/app-profile.apk "$APK"
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$(sed -n 's/^sdk.dir=//p' android/local.properties)}}"
AAPT="$(find "$SDK/build-tools" -name aapt -type f | sort | tail -n 1)"
PACKAGE="$("$AAPT" dump badging "$APK" | sed -n "s/^package: name='\([^']*\)'.*/\1/p")"
if [[ "$PACKAGE" != "$QA_PACKAGE" ]]; then
  printf 'Expected package %s, found %s\n' "$QA_PACKAGE" "$PACKAGE" >&2
  exit 1
fi

python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$HAYN_HDR_FIXTURES" > "$OUT/server.log" 2>&1 &
SERVER=$!
cleanup() {
  kill "$SERVER" 2>/dev/null || true
  wait "$SERVER" 2>/dev/null || true
  "${ADB[@]}" reverse --remove "tcp:$PORT" || true
  if "${ADB[@]}" shell pm path "$QA_PACKAGE" | grep '^package:' >/dev/null; then
    "${ADB[@]}" uninstall "$QA_PACKAGE"
  fi
}
trap cleanup EXIT
"${ADB[@]}" reverse "tcp:$PORT" "tcp:$PORT"
flutter drive --profile --no-pub --keep-app-running -d "$SERIAL" \
  --driver=test_driver/integration_test.dart --target="$TARGET" \
  --use-application-binary "$APK" 2>&1 | tee "$OUT/test.log"

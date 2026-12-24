#!/usr/bin/env bash
# Run the UI and audio-timeline regression fixtures on a simulator.
set -euo pipefail
cd "$(dirname "$0")/.."
target=integration_test/ui_followup_test.dart
mkdir -p build/ui-followup
out=$(mktemp -d "$PWD/build/ui-followup/run.XXXXXX")
tool/keep_last_runs.sh build/ui-followup
python3 tool/ui_followup/make_fixtures.py "$out/fixtures"
options=(--dart-define=HAYN_EXPECT_FULLSCREEN_LANDSCAPE=true)
if [ -n "${HAYN_UI_FOLLOWUP_VIDEO:-}" ]; then
  options+=(--dart-define=HAYN_TEST_LONG_VIDEO=true)
fi

case "${1:-ios}" in
  ios)
    HAYN_ANIMATION_QA_FIXTURE="$out/fixtures/fixtures.bin" \
      bash tool/test_ios_preservation.sh "$target" "${options[@]}" | tee "$out/flutter.log"
    results=$(sed -n 's/^Synthetic test artifacts: //p' "$out/flutter.log" | tail -1)
    ;;
  android)
    serial="${2:-}"
    if [[ ! "$serial" =~ ^emulator-[0-9]+$ ]]; then
      echo "Usage: $0 android emulator-PORT" >&2
      exit 2
    fi
    flutter build apk --debug --no-pub -t "$target"
    adb -s "$serial" install -r -g build/app/outputs/flutter-apk/app-debug.apk
    adb -s "$serial" shell run-as app.naqaa.hayn mkdir -p app_flutter
    adb -s "$serial" shell -T 'run-as app.naqaa.hayn sh -c "cat > app_flutter/animation-qa-source.mp4"' \
      < "$out/fixtures/fixtures.bin"
    if [ -n "${HAYN_UI_FOLLOWUP_VIDEO:-}" ]; then
      adb -s "$serial" shell -T 'run-as app.naqaa.hayn sh -c "cat > app_flutter/ui-followup-long.mp4"' \
        < "$HAYN_UI_FOLLOWUP_VIDEO"
    fi
    flutter test "$target" --no-pub --no-uninstall -d "$serial" \
      --dart-define=HAYN_NATIVE_MUSIC_TEST=false --reporter expanded "${options[@]}" | tee "$out/flutter.log"
    results="$out/android"
    mkdir -p "$results"
    adb -s "$serial" exec-out run-as app.naqaa.hayn tar -c -C app_flutter/preservation-results . \
      | tar -x -C "$results"
    ;;
  *)
    echo "Usage: $0 [ios | android emulator-PORT]" >&2
    exit 2
    ;;
esac

python3 tool/ui_followup/measure_sync.py "$results" > "$out/sync.json"
echo "Synthetic test results: $out"

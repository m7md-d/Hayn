#!/usr/bin/env bash
# Cold-launch a built APK on a test emulator and verify Flutter drew its UI.
set -euo pipefail

serial=${1:-}
apk=${2:-build/app/outputs/flutter-apk/app-release.apk}
if [[ ! "$serial" =~ ^emulator-[0-9]+$ || ! -f "$apk" ]]; then
  echo "Usage: bash $0 emulator-PORT [release.apk]" >&2
  exit 2
fi

# R8 removes this unless kept, and LiteRT then aborts the app where a model
# fails to load instead of falling back (VID-55). Only a release build shows it.
if ! unzip -p "$apk" 'classes*.dex' | LC_ALL=C grep -a 'Lcom/google/ai/edge/litert/LiteRtException;' >/dev/null; then
  echo 'LiteRtException is missing from the APK (android/app/proguard-rules.pro).' >&2
  exit 1
fi

adb_target=(adb -s "$serial")
package=app.naqaa.hayn
mkdir -p build/android-release-startup
out=$(mktemp -d build/android-release-startup/run.XXXXXX)
tool/keep_last_runs.sh build/android-release-startup
echo "Startup evidence: $out"
"${adb_target[@]}" install -r "$apk"
since=$("${adb_target[@]}" shell "date '+%m-%d %H:%M:%S.000'" | tr -d '\r')
if ! "${adb_target[@]}" shell am start -S -W -n "$package/.MainActivity" > "$out/launch.txt"; then
  cat "$out/launch.txt" >&2
fi

ui=/data/local/tmp/hayn-release-startup.xml
for attempt in {1..6}; do
  "${adb_target[@]}" logcat -d -b crash -T "$since" > "$out/crash.log"
  if grep -Fq "Process: $package," "$out/crash.log"; then
    cat "$out/crash.log" >&2
    exit 1
  fi
  if "${adb_target[@]}" shell pidof "$package" > "$out/pid.txt" &&
     "${adb_target[@]}" shell uiautomator dump "$ui" | grep -Fq "$ui" &&
     "${adb_target[@]}" exec-out cat "$ui" > "$out/window.xml" &&
     python3 - "$out/window.xml" "$package" <<'PY'
import sys
import xml.etree.ElementTree as ET

screens = {'Welcome to Hayn', 'أهلًا بك في هين', 'Library', 'المكتبة'}
for node in ET.parse(sys.argv[1]).iter('node'):
    if node.get('package') != sys.argv[2]:
        continue
    for attribute in ('text', 'content-desc'):
        if screens.intersection(node.get(attribute, '').splitlines()):
            print(f'Flutter screen visible: {node.get(attribute)}')
            sys.exit(0)
sys.exit(1)
PY
  then
    "${adb_target[@]}" exec-out screencap -p > "$out/screen.png"
    exit 0
  fi
  sleep 1
done

cat "$out/launch.txt" >&2
echo 'Hayn did not display onboarding or the library.' >&2
exit 1

"""Open the exact saved MediaStore row in the Android album and capture it."""

import argparse
import json
from pathlib import Path
import re
import subprocess
import time
from xml.etree import ElementTree


def capture(serial, package, report, output):
    def adb(*args):
        return subprocess.check_output(["adb", "-s", serial, *args])

    def shell(*args):
        return adb("shell", *args).decode()

    output.mkdir(parents=True, exist_ok=True)
    (output / "album-app.txt").write_text(
        shell("dumpsys", "package", package)
    )
    for item in json.loads(report.read_text())["album"]:
        name = item["name"]
        asset_id = item["assetId"]
        if not asset_id.isdecimal():
            raise ValueError(f"Unexpected MediaStore ID: {asset_id}")
        uri = f"content://media/external/images/media/{asset_id}"
        row = shell("content", "query", "--uri", uri,
                    "--projection", "_id:_display_name")
        if f"_display_name={item['filename']}" not in row:
            raise ValueError(f"MediaStore row for {name} doesn't match: {row}")
        opened = shell("am", "start", "-W", "--grant-read-uri-permission",
                       "-a", "android.intent.action.VIEW", "-d", uri,
                       "-t", "'image/*'", "-p", package)
        if "Status: ok" not in opened:
            raise ValueError(f"Android album couldn't open {name}: {opened}")
        for _ in range(4):
            shell("uiautomator", "dump", "/data/local/tmp/hayn-animation-ui.xml")
            xml = adb("exec-out", "cat", "/data/local/tmp/hayn-animation-ui.xml")
            nodes = list(ElementTree.fromstring(xml).iter("node"))
            if not any(n.get("package") == package for n in nodes):
                raise ValueError(f"Expected the system album {package} for {name}")
            skip = next((n for n in nodes if n.get("text") in {
                "Not now", "Skip", "Use without an account", "No thanks",
            }), None)
            if skip is None:
                break
            left, top, right, bottom = map(int, re.findall(r"\d+", skip.attrib["bounds"]))
            shell("input", "tap", str((left + right) // 2), str((top + bottom) // 2))
        (output / f"{name}.xml").write_bytes(xml)
        count = 12 if item["kind"] == "animation" else 1
        for index in range(count):
            (output / f"{name}--{index}.png").write_bytes(adb("exec-out", "screencap", "-p"))
            if count > 1:
                time.sleep(0.16)
        print(f"ANDROID_ALBUM_QA {name} {item['filename']}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("serial")
    parser.add_argument("package")
    parser.add_argument("report", type=Path)
    parser.add_argument("output", type=Path)
    capture(**vars(parser.parse_args()))

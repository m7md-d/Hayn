"""Capture app-local Google Photos playback on the disposable HaynCropAlbum35 AVD."""

import argparse
import re
import subprocess
import time
from pathlib import Path
from xml.etree import ElementTree

from crop_album import METHODS


PHOTOS = "com.google.android.apps.photos"
MEDIA = "content://media/external/video/media"
FOLDER = "/sdcard/DCIM/HaynCropProbe"


def capture(serial, fixtures, output):
    def adb(*args):
        return subprocess.check_output(["adb", "-s", serial, *args])

    def shell(*args):
        return adb("shell", *args).decode()

    def media():
        return shell("content", "query", "--uri", MEDIA,
                     "--projection", "_id:_display_name")

    def grid():
        shell("uiautomator", "dump", "/sdcard/hayn-crop-ui.xml")
        return ElementTree.fromstring(adb("exec-out", "cat", "/sdcard/hayn-crop-ui.xml"))

    if not serial.startswith("emulator-") or adb("emu", "avd", "name").splitlines()[0] != b"HaynCropAlbum35":
        raise ValueError("Use the disposable HaynCropAlbum35 emulator")
    if "Row:" in media():
        raise ValueError("The disposable emulator must start without local videos")
    output.mkdir(parents=True, exist_ok=True)
    shell("mkdir", "-p", FOLDER)
    shell("pm", "grant", PHOTOS, "android.permission.READ_MEDIA_VIDEO")
    shell("pm", "grant", PHOTOS, "android.permission.READ_MEDIA_IMAGES")
    shell("settings", "put", "secure", "immersive_mode_confirmations", "confirmed")
    (output / "photos-version.txt").write_text(shell("dumpsys", "package", PHOTOS))
    for name in METHODS:
        case = output / name
        case.mkdir(exist_ok=True)
        filename = f"{name}.mp4"
        remote = f"{FOLDER}/{filename}"
        adb("push", str(fixtures / filename), remote)
        shell("am", "broadcast", "-a", "android.intent.action.MEDIA_SCANNER_SCAN_FILE",
              "-d", f"file://{remote}")
        try:
            row = None
            for _ in range(10):
                row = re.fullmatch(rf"Row: 0 _id=(\d+), _display_name={re.escape(filename)}\s*", media())
                if row:
                    break
                time.sleep(.25)
            if not row:
                raise ValueError(f"MediaStore did not index exactly one video named {filename}")
            shell("am", "start", "-W", "-a", "android.intent.action.MAIN",
                  "-c", "android.intent.category.LAUNCHER", "-p", PHOTOS)
            videos = []
            for _ in range(4):
                nodes = grid()
                ElementTree.ElementTree(nodes).write(case / "grid.xml")
                skip_update = next((n for n in nodes.iter("node")
                                    if n.get("text") == "Not now"), None)
                if skip_update is not None:
                    left, top, right, bottom = map(int, re.findall(r"\d+", skip_update.attrib["bounds"]))
                    shell("input", "tap", str((left + right) // 2), str((top + bottom) // 2))
                    continue
                sheet = next((n for n in nodes.iter("node") if
                              n.get("resource-id", "").endswith(":id/device_setup_header_title")), None)
                if sheet is not None:
                    # Dismiss the optional backup sheet without signing in.
                    left, top, right, _ = map(int, re.findall(r"\d+", sheet.attrib["bounds"]))
                    shell("input", "tap", str((left + right) // 2), str(top // 2))
                    continue
                videos = [node for node in nodes.iter("node")
                          if node.get("content-desc", "").startswith("Video taken on ")]
                if videos:
                    break
            if len(videos) != 1:
                raise ValueError(f"Google Photos showed {len(videos)} visible videos for {filename}")
            x1, y1, x2, y2 = map(int, re.findall(r"\d+", videos[0].attrib["bounds"]))
            (case / "grid.png").write_bytes(adb("exec-out", "screencap", "-p"))
            screenshot = subprocess.check_output([
                "ffmpeg", "-v", "error", "-i", str(case / "grid.png"), "-vf",
                f"crop={x2 - x1}:{y2 - y1}:{x1}:{y1}", "-frames:v", "1", "-f", "image2pipe",
                "-c:v", "png", "pipe:1",
            ])
            (case / "thumbnail.png").write_bytes(screenshot)
            shell("input", "tap", str((x1 + x2) // 2), str((y1 + y2) // 2))
            time.sleep(1.5)
            (case / "playback.png").write_bytes(adb("exec-out", "screencap", "-p"))
            (case / "codecs.txt").write_text(shell("dumpsys", "media.resource_manager"))
            playback = grid()
            if not any(node.get("resource-id", "").endswith(":id/photos_videoplayer_videolayout")
                       for node in playback.iter("node")):
                raise ValueError(f"Google Photos did not open the video player for {filename}")
            print(f"Captured {filename}", flush=True)
        finally:
            shell("am", "force-stop", PHOTOS)
            shell("rm", "-f", remote)
            match = re.search(rf"_id=(\d+), _display_name={re.escape(filename)}\s*$", media())
            if match:
                shell("content", "delete", "--uri", f"{MEDIA}/{match[1]}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("serial")
    parser.add_argument("fixtures", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    capture(args.serial, args.fixtures, args.output)

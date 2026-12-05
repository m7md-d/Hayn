"""Capture fixtures from an open, dedicated Samsung Gallery test album."""

import argparse
import re
import subprocess
import time
from pathlib import Path
from xml.etree import ElementTree

from crop_album import METHODS


def capture(serial, album, output, rendered=False, codecs=("h264", "hevc"), extension="mp4"):
    def adb(*args):
        return subprocess.check_output(["adb", "-s", serial, *args])

    def shell(*args):
        return adb("shell", *map(str, args))

    def hierarchy():
        shell("uiautomator", "dump", "/data/local/tmp/hayn-crop-samsung.xml")
        return ElementTree.fromstring(adb("exec-out", "cat", "/data/local/tmp/hayn-crop-samsung.xml"))

    def node(tree, key):
        return next((n for n in tree.iter("node")
                     if n.get("resource-id") == f"com.sec.android.gallery3d:id/{key}"), None)

    def in_album(tree):
        title = node(tree, "toolbar_title")
        return title is not None and title.get("text") == album

    def bounds(item):
        return tuple(map(int, re.findall(r"\d+", item.attrib["bounds"])))

    def tap(rect):
        x1, y1, x2, y2 = rect
        shell("input", "tap", (x1 + x2) // 2, (y1 + y2) // 2)

    def thumbnail(frame, rect):
        x1, y1, x2, y2 = rect
        return subprocess.check_output([
            "ffmpeg", "-v", "error", "-i", "pipe:0", "-vf",
            f"crop={x2 - x1}:{y2 - y1}:{x1}:{y1}", "-frames:v", "1",
            "-f", "image2pipe", "-c:v", "png", "pipe:1",
        ], input=frame)

    methods = ("rendered",) if rendered else METHODS
    expected = {f"{codec}-{method}.{extension}": (codec, method)
                for codec in codecs for method in methods}
    if serial.startswith("emulator-") or not album.startswith("HaynCropTest"):
        raise ValueError("Use a connected Samsung device and a dedicated HaynCropTest album")
    grid = hierarchy()
    if not in_album(grid):
        raise ValueError(f"Open the {album} album in Samsung Gallery")
    cells = []
    for item in grid.iter("node"):
        if item.get("resource-id") != "com.sec.android.gallery3d:id/recycler_view_item":
            continue
        rect = bounds(item)
        if rect[2] - rect[0] == rect[3] - rect[1] and rect[2] - rect[0] > 100:
            cells.append(rect)
    if len(cells) != len(expected):
        raise ValueError(f"Display all {len(expected)} fixture tiles at once; found {len(cells)}")
    grid_frame = adb("exec-out", "screencap", "-p")
    screen = bounds(grid.find("node"))
    width, height = screen[2:]
    for cell in cells:
        tap(cell)
        player = hierarchy()
        controller = node(player, "video_controller_view")
        action = controller.get("content-desc", "")
        if "Pause" not in action and "إيقاف" not in action:
            tap(bounds(node(player, "play_pause_button")))
            time.sleep(.55)
        frame = adb("exec-out", "screencap", "-p")
        active_codecs = shell("dumpsys", "media.resource_manager")
        shell("input", "swipe", width // 2, height * 2 // 3, width // 2, height // 4, 320)
        details = hierarchy()
        filename = node(details, "moreinfo_title").get("text")
        if filename not in expected or album not in node(details, "moreinfo_path").get("text", ""):
            raise ValueError(f"Unexpected filename in {album}: {filename}")
        codec, method = expected.pop(filename)
        case = output / codec / method
        case.mkdir(parents=True, exist_ok=True)
        (case / "thumbnail.png").write_bytes(thumbnail(grid_frame, cell))
        (case / "playback.png").write_bytes(frame)
        (case / "codecs.txt").write_bytes(active_codecs)
        values = [n.get("text") for n in details.iter("node")
                  if n.get("resource-id", "").endswith(":id/normal_value") and n.get("text")]
        (case / "file-info.txt").write_text("\n".join([filename, *values]) + "\n")
        print(f"Captured {filename}", flush=True)
        for _ in range(3):
            shell("input", "keyevent", "KEYCODE_BACK")
            if in_album(hierarchy()):
                break
        else:
            raise ValueError(f"Could not return to {album} after opening {filename}")
    shell("rm", "-f", "/data/local/tmp/hayn-crop-samsung.xml")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("serial")
    parser.add_argument("album")
    parser.add_argument("output", type=Path)
    parser.add_argument("--rendered", action="store_true")
    parser.add_argument("--codec", choices=("h264", "hevc"))
    parser.add_argument("--extension", choices=("mp4", "mov"), default="mp4")
    args = parser.parse_args()
    capture(args.serial, args.album, args.output, args.rendered,
            (args.codec,) if args.codec else ("h264", "hevc"), args.extension)

"""Generate the audio/video timeline fixtures for the mobile regression suite."""
import math
from pathlib import Path
import struct
import subprocess
import sys
import wave

SAMPLE_RATE = 44100
CHIRPS = [(1, 500), (4, 780), (7, 1170)]
CASES = [("equal", 0, 8), ("short", 0, 2), ("delayed", 2, 6)]
VFR_FRAMES = [0, 1, 3, 6, 7, 9, 12, 13, 15, 18, 19, 21, 24, 25, 27, 29]


def write_audio(path, start, duration):
    samples = bytearray()
    for index in range(duration * SAMPLE_RATE):
        time = start + index / SAMPLE_RATE
        sample = 0.025 * math.sin(2 * math.pi * 110 * time)
        for marker, frequency in CHIRPS:
            since_marker = time - marker
            phase = since_marker / 0.22
            if 0 <= phase <= 1:
                chirp = 2 * math.pi * frequency * since_marker + 1000 * since_marker**2
                sample += 0.6 * math.sin(math.pi * phase)**2 * math.sin(chirp)
        samples += struct.pack("<h", round(sample * 32767))
    with wave.open(str(path), "wb") as audio:
        audio.setparams((1, 2, SAMPLE_RATE, 0, "NONE", "not compressed"))
        audio.writeframes(samples)


def main(root):
    root.mkdir(parents=True, exist_ok=True)
    flashes = "+".join(f"between(t,{second},{second + 0.219})" for second, _ in CHIRPS)
    video = f"color=c=0x304867:s=320x180:r=30:d=8,drawbox=color=white:t=fill:enable='{flashes}'"
    with (root / "fixtures.bin").open("wb") as packed:
        for name, start, duration in CASES:
            audio = root / f"{name}.wav"
            output = root / f"{name}.mp4"
            write_audio(audio, start, duration)
            offset = ["-itsoffset", str(start)] if start else []
            subprocess.run([
                "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", video,
                *offset, "-i", str(audio), "-map", "0:v", "-map", "1:a",
                "-c:v", "libx264", "-pix_fmt", "yuv420p",
                "-c:a", "aac", "-b:a", "160k", str(output),
            ], check=True)
            pack_video(packed, output)

        vfr = root / "variable.mp4"
        select = "+".join(f"eq(n,{index})" for index in VFR_FRAMES)
        # Give neighbouring presentation frames different colours so a seek to
        # the wrong frame fails the still-export check even if the count agrees.
        marks = ",".join(
            f"drawbox=c={colour}:t=fill:enable='eq(n,{frame})'"
            for frame, colour in [(0, "yellow"), (1, "red"), (3, "green"),
                                  (6, "blue"), (7, "magenta")]
        )
        subprocess.run([
            "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=s=320x180:r=10:d=3",
            "-vf", f"{marks},select='{select}'", "-fps_mode", "vfr", "-c:v", "libx264",
            "-bf", "0", "-pix_fmt", "yuv420p", str(vfr),
        ], check=True)
        pack_video(packed, vfr)


def pack_video(packed, path):
    data = path.read_bytes()
    packed.write(struct.pack("<I", len(data)))
    packed.write(data)


if __name__ == "__main__":
    main(Path(sys.argv[1]))

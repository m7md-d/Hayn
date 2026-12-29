<p align="center">
  <img src="docs/brand/hayn-icon.png" width="92" alt="">
</p>

<h1 align="center">Hayn</h1>

<p align="center">A lightweight app alongside your photo library, with versatile tools to compress, upscale, and edit your photos and videos.</p>

<p align="center">
  <img alt="Version 1.1.1" src="https://img.shields.io/badge/version-1.1.1-1D4ED8">
  <img alt="Flutter 3.50" src="https://img.shields.io/badge/Flutter-3.50-02569B?logo=flutter&logoColor=white">
  <img alt="Dart 3.13+" src="https://img.shields.io/badge/Dart-3.13%2B-0175C2?logo=dart&logoColor=white">
  <img alt="Rust media core" src="https://img.shields.io/badge/media%20core-Rust-B7410E?logo=rust&logoColor=white">
  <img alt="iOS 15+ and Android 7+" src="https://img.shields.io/badge/platforms-iOS%2015%2B%20%C2%B7%20Android%207%2B-111111">
  <img alt="GPL-3.0" src="https://img.shields.io/badge/licence-GPL--3.0-4F86F7">
</p>

## What it is

Hayn is a free app for iOS and Android that works on the photos and videos
already in the phone's library. All processing runs on the device, with no
account, ads, subscription or analytics.

[App Store](https://apps.apple.com/sa/app/hayn-%D9%87%D9%8A%D9%86/id6846841615)
· Privacy policy: [English](PRIVACY/PRIVACY.en.md), [العربية](PRIVACY/PRIVACY.ar.md)

## Features

### Library

The device's photos and videos in one grid, filtered by album, type or sort
order. Each item shows its size, and each video its length.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/library-dark.png">
    <img src="docs/screenshots/library-light.png" width="300" alt="The library grid">
  </picture>
</p>

Select several items and the bar at the bottom offers the tools for them, with
the expected saving before anything runs.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/selection-dark.png">
    <img src="docs/screenshots/selection-light.png" width="300" alt="Four photos selected, with the tools for them and the expected saving">
  </picture>
</p>

### Photos

- **Compress and convert** to AVIF, HEIC (HEIF on Android), WebP, JPEG or PNG,
  next to the original for comparison.
- **Reduce the dimensions**.
- **Upscale** to twice the width and height.
- **Crop**, rotate and flip, with a free or fixed aspect ratio.
- **Clean data**: remove EXIF, location and other metadata.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/compress-dark.png">
    <img src="docs/screenshots/compress-light.png" width="300" alt="A photo compared with its compressed version">
  </picture>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dimensions-dark.png">
    <img src="docs/screenshots/dimensions-light.png" width="300" alt="Advanced compression, with the quality and dimensions sliders">
  </picture>
</p>

### Videos

- **Trim and crop** without re-encoding.
- **Compress** to HEVC or H.264, and compare the result before saving.
- **Upscale** to twice the width and height.
- **Remove music** and keep the voices and other sounds, from a video or an
  audio file.
- **Remove sound**.
- **Extract images** from any frame.
- **Several videos at once**: compress them, or remove their music or sound.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/video-dark.png">
    <img src="docs/screenshots/video-light.png" width="300" alt="The video editor">
  </picture>
</p>

### Animated images

Make a GIF, WebP or AVIF from a video or from photos, and compress or crop
existing ones.

### Tasks and settings

Long jobs run in a queue, with progress and cancel. A job of several files can
be paused, and resumes after the last finished file, even if the app was closed.

Settings cover the language (Arabic or English), light or dark appearance, the
default format and quality, and the tools on the bar.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/settings-dark.png">
    <img src="docs/screenshots/settings-light.png" width="300" alt="Settings">
  </picture>
</p>

## Building

Hayn is a Flutter app. Building it needs a Rust toolchain (1.88 or later), and
macOS with Xcode for iOS.

```bash
flutter pub get
flutter run                           # on a connected device or simulator
flutter build apk --release
flutter build ios --release
```

## Licence

```
Hayn
Copyright (C) 2026  m7md-d
```

Free software under the **GNU General Public License, version 3**. Full text in
[`LICENSE`](LICENSE).

### Contributing

Contributions are accepted under the [Contributor License Agreement](CLA.md):
you keep your copyright, and the maintainer may relicense your contribution and
distribute it through any channel, app stores included. Agree to it in your
first pull request.

### Third party

| | Licence |
|---|---|
| **IBM Plex Sans Arabic**, bundled typeface | SIL Open Font License 1.1, text in [`assets/fonts/OFL.txt`](assets/fonts/OFL.txt) |
| **FFmpeg**, through `ffmpeg_kit_flutter_new_min` | LGPL-3.0 |
| **Fallin Soft ×2**, by renarchi | CC BY 4.0, converted for Core ML and LiteRT; details in [`tool/upscale/NOTICE.txt`](tool/upscale/NOTICE.txt) |
| **QuickSRNet-Small ×2**, from AIMET Model Zoo | BSD 3-Clause, text in [`tool/upscale/QUICKSRNET-NOTICE.txt`](tool/upscale/QUICKSRNET-NOTICE.txt) |
| **TIGER-DnR**, by Mohan Xu, Kai Li, Guo Chen and Xiaolin Hu | Apache-2.0 (weights) and MIT (code); details in [`tool/music_removal/NOTICE.txt`](tool/music_removal/NOTICE.txt) |
| Rust crates and the C libraries they bundle (libjpeg-turbo, libwebp, dav1d via rav1d) | MIT, BSD, Apache-2.0 and others; texts in [`tool/licenses/RUST-NOTICES.txt`](tool/licenses/RUST-NOTICES.txt) |
| Dart and Flutter packages, and the models and Rust crates above | Listed in the app under Settings → About → Open-source licenses |

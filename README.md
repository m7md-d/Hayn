<p align="center">
  <img src="docs/brand/hayn-icon.png" width="92" alt="">
</p>

<h1 align="center">Hayn</h1>

<p align="center">A lightweight app alongside your photo library, with versatile tools to compress, upscale, and edit your photos and videos.</p>

<p align="center">
  <img alt="Version 1.1.0" src="https://img.shields.io/badge/version-1.1.0-1D4ED8">
  <img alt="Flutter 3.50" src="https://img.shields.io/badge/Flutter-3.50-02569B?logo=flutter&logoColor=white">
  <img alt="Dart 3.13+" src="https://img.shields.io/badge/Dart-3.13%2B-0175C2?logo=dart&logoColor=white">
  <img alt="Rust media core" src="https://img.shields.io/badge/media%20core-Rust-B7410E?logo=rust&logoColor=white">
  <img alt="iOS 15+ and Android 7+" src="https://img.shields.io/badge/platforms-iOS%2015%2B%20%C2%B7%20Android%207%2B-111111">
  <img alt="GPL-3.0" src="https://img.shields.io/badge/licence-GPL--3.0-4F86F7">
</p>

## What it is

Hayn is a free app for iOS and Android that works on the photos and videos
already in the phone's library. All processing runs on the device. Every
feature is free, with no account, ads, subscription or analytics.

The app has no network code, and the release Android build does not request
the internet permission. Links open in the system's own apps. The
[privacy policy](PRIVACY/PRIVACY.en.md) is also available
[in Arabic](PRIVACY/PRIVACY.ar.md).

Tools that can change the original offer the choice on screen: edit or replace
it, or save a copy. The rest save a new item.

## Status

[Hayn on the App Store](https://apps.apple.com/sa/app/hayn-%D9%87%D9%8A%D9%86/id6846841615).
There is no Android store release; it builds from source, for arm64 phones.

Open defects and their state are in [docs/14-ISSUES.md](docs/14-ISSUES.md) (in
Arabic).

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
  next to the original for comparison. **Auto** picks HEIC on iPhone and HEIF
  on Android; **Advanced** sets the format, quality and dimensions.
- **Reduce the dimensions** with a slider that shows the resulting size and
  settles on common ones such as 1080 and 720.
- **Upscale** to twice the width and height. Photos above 24 megapixels need a
  switch in Advanced settings.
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
- **Compress** to HEVC or H.264 with the phone's hardware encoder, and compare
  the result before saving.
- **Upscale** to twice the width and height.
- **Remove music** and keep the voices and other sounds, from a video or an
  audio file.
- **Remove sound** without re-encoding the picture.
- **Extract images** from any frame.
- **Several videos at once**: compress them, remove their music or remove
  their sound, with a choice for each video.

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

Settings cover language (Arabic or English, with the matching layout
direction), light or dark appearance, and the default format and quality.
Advanced settings choose the tools on the bar and their order, lower the
minimum quality and dimensions to 1%, set how hard AVIF compresses, and can
upscale videos with the photo model: cleaner, and 6 to 15 times slower.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/settings-dark.png">
    <img src="docs/screenshots/settings-light.png" width="300" alt="Settings">
  </picture>
</p>

## Built with

| | |
|---|---|
| Image core | DarkLib, Rust (`native/darklib`), bound with `flutter_rust_bridge` 2.12 and built by Cargokit |
| Video core | DarkVid, Rust (`native/darkvid`): trim and crop without re-encoding |
| Video encoding | AVFoundation and VideoToolbox on iOS, Media3 and MediaCodec on Android |
| Models | Fallin Soft (photo upscaling), QuickSRNet-Small (video upscaling), TIGER-DnR (music removal), on Core ML and LiteRT |
| Audio, frames and GIF | `ffmpeg_kit_flutter_new_min` 3.6.2: the LGPL build, without x264 or x265 |
| Other codecs | `flutter_image_compress`, `flutter_avif`, platform HEIC bridges |
| Library access | `photo_manager` |
| State and routing | Riverpod 2, `go_router` |
| Storage | Drift (media index), `shared_preferences` |
| Localisation | `flutter_localizations`, `intl`, ARB |
| Typeface | IBM Plex Sans Arabic, bundled |

## Layout

```
lib/app/              Bootstrap, theme, localisation, routing, tab shell
lib/core/             Capabilities, isolates, batches, diagnostics, storage
lib/data/             Media index (Drift)
lib/features/         One folder per feature: library, image_ops, video_ops, …
lib/shared/           Widgets used across features
lib/src/rust/         Generated Dart bindings for DarkLib
native/darklib/       DarkLib, the Rust image core
native/darkvid/       DarkVid, the Rust video core
rust_builder/         Cargokit plugin that builds DarkLib for each platform
ios/  android/        Platform projects, native bridges and models
integration_test/     Tests that run on a device or simulator
test_native/          Independent checks of the output files
tool/                 Icon and screenshot generators, device tests, model conversion
docs/                 Product, architecture and status documents
```

## Running

```bash
flutter pub get
flutter run                           # on a connected device or simulator
flutter build apk --release
flutter build ios --release
```

Building needs a Rust toolchain (1.88 or later); Cargokit adds each platform's
target. iOS builds need macOS, with the iOS platform installed in Xcode
(Settings → Components). Everything else also runs on Linux; setup, tests and
tools are in [docs/20-LINUX-WORKFLOW.md](docs/20-LINUX-WORKFLOW.md).

Documentation and project rules are in Arabic; code is in English. Start with
[CLAUDE.md](CLAUDE.md).

## Licence

```
Hayn
Copyright (C) 2026  m7md-d
```

Free software under the **GNU General Public License, version 3**, including
DarkLib (`native/darklib`). Distributed in the hope that it will be useful, but
**with no warranty** — without even the implied warranty of merchantability or
fitness for a particular purpose. Full text in [`LICENSE`](LICENSE).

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
| Rust crates and the C libraries they bundle (libjpeg-turbo, libwebp, dav1d via rav1d) | MIT, BSD, Apache-2.0 and others; texts in [`tool/licenses/RUST-NOTICES.txt`](tool/licenses/RUST-NOTICES.txt), regenerated by `tool/licenses/rust_notices.py` |
| Dart and Flutter packages, and the models and Rust crates above | Listed in the app under Settings → About → Open-source licenses |

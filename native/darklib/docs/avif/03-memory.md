# Memory

Since Hayn ANIM-20 (2026-12-22, rav1e 0.8.1, four tiles, both streams at once)
the peaks are a little lower: the 1280×720 preview 480 MB on the iPhone 13 Pro
and 466 MB on the Galaxy S25 Edge, and the encoder alone at 1920×1080 947 and
954 MB. What follows was measured before.

Measured 2026-12-13: peak process RSS above its start, sampled every 10 ms,
one case per fresh process (see [04-defects.md](04-defects.md) for why a shared
process lies).

## Where the peak is

The animated preview against DarkLib's encoder alone on the Galaxy S25 Edge
(profile):

| Case | Whole preview | Encoder alone (`AVIF_ENCODER_ONLY`) |
|---|---|---|
| 900×450, 30 frames | 347 MB | 339 MB |
| 480×480, alpha, 20 frames | 159 MB | 169 MB |
| 1280×720, 20 frames | 543 MB | 539 MB |

**The peak is rav1e itself.** Frame preparation, FFmpeg and the checks add
nothing that shows at this level. DarkLib holds one source frame and its YUV
planes, about 15 MB at 720p.

On the host, the colour stream alone at 720p peaks at about 400 MB (453 MB
minus the bench's 52 MB of source frames). Alpha (4:0:0) adds less than colour.

## Why rav1e needs that much

- It keeps `rdo_lookahead_frames` (10 at speed 8) future frames, each with its
  analysis data, plus the reference frames (up to 7) and the frame being coded.
- At 4:4:4 every frame has three full-size planes, in two encoders.
- Lowering the lookahead with `low_latency` saved 90 MB on the host (−20%) but
  grew files 45%.
- Tiles hardly change it: +10 MB at 8 tiles.

## Against flutter_avif

Same machine, one encoder per process:

| Case | iPhone 13 Pro: flutter_avif / DarkLib | Galaxy S25 Edge |
|---|---|---|
| 900×450 | 560 / 334 MB | 448 / 313 MB |
| 480×480 alpha | 257 / 173 MB | 209 / 158 MB |
| 1280×720 | 869 / 525 MB | 692 / 491 MB |

The 30–40% saved is flutter_avif's copies of every frame: Dart list,
serialized message, Rust `Vec`s and libavif images, all at once.

## Bounding it further

- **Hayn's memory gate (ANIM-12, fixed 2026-12-13):** the estimate was
  `frameBytes × 6 + width × height × 24`, sized for flutter_avif's copies of
  every frame: about 3.3 GB for 148 frames at 720×1280, five times the
  measured peak. It is now **160 MB + 640 bytes a pixel**, independent of
  frame count (`animationEncodeEstimate`), 7–53% over the highest peaks below.
  Content past it is caught while the encode runs: see
  [Past the estimate](#past-the-estimate).
- 4:2:0 would roughly halve the chroma planes (a product decision; see
  [02-speed.md](02-speed.md)).

## Real video, both phones

The encoder alone on frames from three real videos (`tool/screenshots/photos`,
15 fps; `--dart-define=AVIF_REAL=…` in
`integration_test/avif_sequence_encode_test.dart`), MiB:

| Size | Frames | iPhone 13 Pro | Galaxy S25 Edge |
|---|---|---|---|
| 720×1280 | 148 | 655 | 648 |
| 720×1280 | 20 | 525 | 525 |
| 576×1024 | 150 | 477 | 485 |
| 360×640 | 148 | 182 | 196 |

Generated frames on the iPhone: 668 MiB at 1280×720 with 60 frames, 964 MiB
at 1920×1080 with 20.

- **Length raises the peak, then levels off:** +25% from 20 to 148 frames of
  the same video. On the host most of it came between 20 and 60 frames.
- **Content moves it as much:** the generated test frames build their motion
  from the frame count, so on the host they peaked at 403, 536, 601 and
  451 MiB for 20, 40, 60 and 120 frames (colour only). It is not a leak:
  rav1e frees each frame once its packet is out (`garbage_collect`).
- The two phones agree within 8%.

## Past the estimate

No formula bounds every content, so Hayn follows the encode
(`HeavyWork.watch`):

- Every 250 ms it reads what the process gained since the encode began.
- Past 80% of the estimate the job asks the gate to `grow` to what it holds
  plus a quarter, so no other job is admitted into memory it has taken.
- When the platform reports less available than its reserve (Android's
  low-memory threshold, 100 MB on iOS), Hayn closes the progress stream. The
  encoder stops at its next packet (`encode_avif_sequence` returns without an
  error when its listener has gone), the task fails with
  `InsufficientMemory`, and the temporary files are removed, instead of the
  system killing the app.
- Both events are logged in Hayn's diagnostics, in release builds too.
- Forced with a gate that runs out as the encode starts (profile), the
  encode stopped after 0.8 s of 13.8 on the iPhone and 1.0 s of 11.7 on the
  Galaxy, saved nothing, left no temporary files, and the next one ran.

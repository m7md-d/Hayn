# Memory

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

- **The gate's estimate is stale (open):** Hayn runs the encode under
  `HeavyWork` with `frameBytes × 6 + width × height × 24`
  (`_encodeFrames` in `photo_animation_task.dart`), sized for flutter_avif's
  copies of every frame.
  - DarkLib's peak follows frame area, not frame count: about 590–840 bytes
    per pixel of one frame on the Galaxy (539 MB at 720p, 339 MB at 900×450,
    169 MB at 480×480 with alpha).
  - So the estimate is low for few frames (≈ 464 MB for 20 frames at 720p
    against 539 MB) and far too high for many (≈ 1.35 GB for 60 frames
    against ≈ 540 MB). A long animation can wait or be refused for memory it
    does not need.
  - Proposed: for AVIF, about 900 bytes × width × height, independent of
    frame count, checked against the encoder-alone measurement on both
    phones.
- 4:2:0 would roughly halve the chroma planes (a product decision; see
  [02-speed.md](02-speed.md)).
- Very long or very large animations: the peak does not grow with frame count
  past the lookahead window, only with frame area.

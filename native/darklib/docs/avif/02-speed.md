# Speed: where the time goes and how to cut it

## Done on 2026-12-22 (Hayn ANIM-20)

Four of the options below were taken: rav1e 0.8.1, four tiles, colour and alpha
at once, and speed 10. Speed 8 stays as a user setting, off by default: 10 to
25% smaller files on real clips for 2.3 to 3 times the time.

The preview of the 20-frame 1280×720 GIF, end to end, both phones at once:

| | Before | Now, speed 8 (the setting) | Now, speed 10 (the default) |
|---|---|---|---|
| iPhone 13 Pro | 80.3 s | 27.0 s | 9.9 s |
| Galaxy S25 Edge | 65.9 s | 25.5 s | 7.8 s |
| File | 7079 KB | 7086 KB | 7246 KB |

The encoder alone on 20 frames of a real 720×1280 video, quality 75:

| | iPhone 13 Pro | Galaxy S25 Edge | Size | SSIM |
|---|---|---|---|---|
| Before | 32.6 s | 25.8 s | 270 KB | 0.99504 |
| rav1e 0.8.1 alone | 18.1 s | 15.4 s | the same bytes | |
| Now, speed 8 | 8.9 s | 6.7 s | 274 KB | 0.99502 |
| Now, speed 10 | 3.0 s | 3.5 s | 321 KB | 0.99371 |

- **rav1e 0.8.1:** 0.6.6 has no arm64 assembly for the forward transforms and
  SATD, which led the profile. 0.8 does, with the same output.
- **Four tiles at every size:** 1 to 3% larger on real video from 180×320 to
  1080×1920, 5% on a smooth synthetic picture. Eight gained another 2 to 17% in
  time on the phones.

The rest of this page is the study from before, on rav1e 0.6.6.

Measured 2026-12-13. Phone numbers are Hayn's profile builds; host numbers are
an Apple Silicon Mac running a stand-alone rav1e 0.6.6 bench (release, `asm`)
with DarkLib's settings, colour stream only. The host shows the *shape* of
each trade-off. Phones are slower in absolute terms.

## How rav1e uses threads

From rav1e 0.6.6's source:

- Parallel work happens **per tile**: `encode_tile_group` and
  `compute_motion_vectors` run `into_par_iter()` over the frame's tiles.
  Deblocking runs per plane.
- With one tile, which is what `tiles: 0` gives below 4096 px wide, there is
  almost nothing to share. More threads change nothing.
- Frames are not encoded in parallel. One `Context` codes one frame at a time.
- `rdo_lookahead_frames` is 10 at speed 8 (20 at 6, 30 at 3). The encoder
  holds that many future frames and their analysis.

The animated path runs colour and alpha in **one** caller thread, in turn.
`ravif` (stills) runs them in parallel with `rayon::join`, and sets
`tiles = threads` (no tile under 128×128 at speed 8).

## Today's animated encode on the phones

The preview, end to end (frames, encode, mux, checks), 2 threads, no tiles:

| Case | iPhone 13 Pro | Galaxy S25 Edge |
|---|---|---|
| 900×450, 30 frames | 60.0 s | 45.4 s |
| 480×480, alpha, 20 frames | 23.4 s | 17.8 s |
| 1280×720, 20 frames | 89.9 s | 65.7 s |

The encoder alone, from raw frames on the Galaxy (`AVIF_ENCODER_ONLY`):
- 900×450: 22.7 s;
- 480×480: 9.3 s;
- 1280×720: 27.6 s.

The gap is not all frame preparation. The preview starts from a GIF, whose
256-colour dithered frames are harder to code than the bench's raw frames of
the same picture. Splitting preparation, the checks and content cost apart is
still open.

6 and 8 threads with no tiles were no faster on either phone (see
[04-defects.md](04-defects.md) and Hayn's ANIM-11).

## Options measured on the host

1280×720, 20 frames, quantizer 16 (quality 75), YUV PSNR against the source.
Two pictures:
- **noisy:** the test's gradients plus per-pixel noise;
- **smooth:** the same without the noise.

| Setting | Noisy: time | size | PSNR | Smooth: time | size | PSNR |
|---|---|---|---|---|---|---|
| Today: speed 8, 2 threads, no tiles | 18.3 s | 2584 KB | 29.647 | 7.4 s | 111 KB | 29.893 |
| 1 / 4 / 8 threads, no tiles | 18.4 / 18.1 / 18.5 s | same | same | | | |
| 2 tiles, 2 threads | 10.1 s | 2586 KB | 29.646 | | | |
| 4 tiles, 4 threads | 6.0 s | 2588 KB | 29.647 | 2.7 s | 117 KB (+5%) | 29.887 |
| 8 tiles, 8 threads | 3.9 s | 2592 KB (+0.3%) | 29.646 | 1.9 s | 121 KB (+9%) | 29.886 |
| speed 9 | 18.3 s | 2610 KB | 29.651 | | | |
| speed 10 | 9.2 s | 2661 KB (+3%) | 29.645 | 3.2 s | 190 KB (+71%) | 29.875 |
| speed 10, 8 tiles, 8 threads | 1.9 s | 2669 KB | 29.645 | 0.8 s | 198 KB (+78%) | 29.846 |
| `low_latency` | 14.2 s | 3749 KB (+45%) | 29.906 | | | |

## What each option costs

### Tiles (the big one)

- **Gain:** close to linear with cores. 4.7× with 8 tiles on noisy frames, 4×
  on smooth ones.
- **Cost:**
  - Each tile is predicted and entropy-coded on its own, so the edges cost
    bits: +0.3% on noisy frames, +5–9% on smooth ones (4–8 tiles). Quality
    barely moves.
  - Memory: +10 MB on the host at 8 tiles (see [03-memory.md](03-memory.md)).
- **Breaks:** the byte-for-byte match with flutter_avif, and the pinned
  fingerprint in `integration_test/avif_sequence_encode_test.dart` must be
  re-pinned.
- **Phones:** not measured. The iPhone 13 Pro has 2 performance + 4
  efficiency cores, the S25 Edge 8 cores. Expect less than the host's 4.7×.
  Thermal limits on long encodes are also unmeasured.
- **How:** set `tiles` (or `tile_cols`/`tile_rows`) in `EncoderConfig` and
  `threads` to match, like `ravif`. The tile count should depend on the frame
  size, since small frames make tiny, wasteful tiles.

### Colour and alpha at the same time

- **Gain:** up to the alpha encode's time. Alpha is 4:0:0 and lossless, cheaper
  than colour; not measured separately yet.
- **Cost:** both encoders' peaks overlap in time. The memory is already
  allocated for both, so little extra.
- **Breaks:** nothing in the output, which stays byte-identical. Progress
  events would come from two threads.
- **How:** run each stream's send/receive loop on its own thread, with frames
  shared read-only.

### A faster speed preset

- speed 9 gains nothing at 720p.
- speed 10 is twice as fast, but on smooth content the file grows 71%. Not
  worth it for an app that compresses.

### `low_latency`

- Smaller lookahead: 23% faster and −90 MB peak. But files grow 45%, because
  it drops backward references. Not worth it.

### Others, not measured

- **4:2:0 instead of 4:4:4:** a third of the chroma work and memory. But it
  changes the look of saturated edges, breaks the match and changes quality.
  It is a product decision.
- **Hardware AV1 encoders:** where present, much faster. None on iPhone 13, and
  no promise across Android devices (DEV-01/DEV-02 in Hayn). Not a general
  path.
- **Another software encoder (SVT-AV1, libaom):** a new large C dependency.
  Hayn's rule is to measure size, speed and quality, and name what it
  replaces, before adding one.

## Suggested order

1. Colour and alpha in parallel: no output change.
2. Tiles by frame size and core count, measured on both phones (time, size,
   quality, heat), re-pinning the fingerprint once the user accepts the change
   in output.

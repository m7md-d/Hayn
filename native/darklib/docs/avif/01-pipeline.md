# How AVIF encoding works in DarkLib

DarkLib has two AVIF encode paths, both on rav1e 0.8.1: still images through
`ravif`, and animated images frame by frame (Hayn ANIM-11).

## Still images (`ravif`)

- Where: `encode_avif`, `encode_avif_single` and `encode_avif_grid` in
  [codec/mod.rs](../../src/engine/codec/mod.rs).
- `ravif` 0.11.3 at speed 9 (`Target::AvifAt` takes another; Hayn's strength
  slider offers 10 and 4, IMG-74), 10-bit unless 8 is asked for. It is vendored to
  run on rav1e 0.8.1 and, at one speed, writes the bytes it wrote on 0.6.6
  ([HAYN.md](../../vendor/ravif/HAYN.md)).
- **Huge images:** above 16 MP and fully opaque, the image is split into an
  ImageGrid of 1024×1024 cells, each encoded on its own, so the peak is the
  source plus one cell.
- **A side past 4096** (Hayn IMG-94), up to 16 MP and fully opaque: an ImageGrid
  too, of the fewest equal cells with no side past 4096, because Android's
  decoder refuses one larger picture.
- **Parallelism, done by `ravif` itself:**
  - it sets rav1e's `tiles` to the rayon thread count, but no tile smaller
    than 128×128 at speed 5 and up, 256×256 at 4 (`min_tile_size`);
  - it encodes colour and alpha at the same time (`rayon::join`).

## Animated images (`avif_sequence`)

Where: [avif_sequence.rs](../../src/api/avif_sequence.rs), called by
`_encodeAvifDarkLib` in `lib/features/animated/data/photo_animation_task.dart`.

### Stages

1. **Dart** writes each prepared frame to a raw straight-alpha RGBA file.
2. **DarkLib** reads one frame at a time:
   - converts it to 8-bit full-range YUV 4:4:4;
   - splits the alpha channel into a 4:0:0 plane;
   - sends both to two separate rav1e encoders, colour and alpha, each on its
     own thread and at most one frame behind the reading.
3. Each packet an encoder returns is appended to that stream's IVF file,
   timestamped in milliseconds from the frame durations.
4. **FFmpeg** muxes both IVF files into an animated AVIF without re-encoding
   (`-c copy`):
   - adds the repetition count (`-loop`);
   - sets the last frame's duration, which IVF cannot carry. A `setts` filter
     scales the last timestamp gap by the ratio of the last duration to the one
     before it.
5. **Dart** checks the dimensions and durations with
   `FfmpegRunner.animationTiming` before accepting the file.

### Matching flutter_avif

With one tile the path writes, byte for byte, what flutter_avif (libavif
0.11.1 + rav1e) wrote. Since Hayn ANIM-20 (user decision 2026-12-22) a frame
is split into four tiles, which changes the bytes and nothing else below:

| Item | Value | Source in libavif |
|---|---|---|
| RGB→YUV | `float` maths then `roundf`, BT.601 coefficients (Kr 0.299, Kb 0.114) | `reformat.c`; libyuv is not built into flutter_avif |
| Multiply-adds | Fused (`fmadd`) in clang's order: `fma(kb, b, fma(kr, r, kg·g))`, then `fma(v, 255, bias)` | clang on arm64, `-ffp-contract=on` |
| Colour description in the stream | Matrix, primaries and transfer all unspecified (2) | `avifImageSetDefaults` |
| Range | Full, both streams | `codec_rav1e.c` |
| Chroma sample position | Unknown (0) | |
| Quantizers | 0..63 → 0..255 as `q × 255 / 63` (integer division) | `codec_rav1e.c` |
| Alpha | A stream for every sequence, opaque or not, lossless (quantizers 0) | `write.c`: a later frame may fade |
| Speed, threads | 10 (9 or 8 with Hayn's strength slider) and 4, one tile a thread | Dart (`_avifThreads`): fixed, so every phone writes the same bytes |

The settings come from Dart (`_avifQuantizers`):

- Compressing an animation, or converting from video, at quality q gives
  quantizers `(0, round((100 − q) × 0.63))`.
- Building from photos gives `(20, 28)`.

### Progress

- rav1e holds a window of upcoming frames before it codes any: 10 frames at
  speed 8 (`rdo_lookahead_frames`). For short animations most of the work
  therefore happens in the final `flush`.
- So DarkLib sends one progress event per packet out of either encoder, twice
  the frame count in all.
- The two encoders advance at once; the reading thread reports for both.
- Closing the listener in Dart cancels the encode.
- In Dart:
  - `trackEncode` places progress between where the bar was and 95%, with the
    time left (`encodeRemaining`) measured from the rate since the first coded
    frame;
  - the preview screen uses the same function.

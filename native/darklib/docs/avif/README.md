# AVIF encoding in DarkLib

How DarkLib encodes AVIF, what makes it slow or heavy, what has gone wrong, and
the options for speeding it up. Measured on iPhone 13 Pro, Galaxy S25 Edge and
an Apple Silicon Mac, December 2026.

| File | Covers |
|---|---|
| [01-pipeline.md](01-pipeline.md) | The two paths (still through `ravif`, animated frame by frame), each stage, the byte-for-byte match with flutter_avif, progress |
| [02-speed.md](02-speed.md) | How rav1e uses threads, today's times, measured options (tiles, threads, speed presets, `low_latency`) with their size and quality cost, and a suggested order |
| [03-memory.md](03-memory.md) | Where the peak is (rav1e itself), why, against flutter_avif, real video on both phones, Hayn's estimate and what happens past it |
| [04-defects.md](04-defects.md) | Defects found in the encoder and mistakes in the measurements, with causes and fixes |

## In short

- The animated encoder writes exactly what flutter_avif wrote, pinned by
  `integration_test/avif_sequence_encode_test.dart`.
- Extra threads do nothing without tiles. Tiles are the large speed-up (4–4.7×
  on 8 cores on the host) at +0.3–9% size, but they change the output.
- Encoding colour and alpha in parallel is the speed-up that keeps the output
  identical.
- The peak memory is rav1e's (about 525–670 MB at 720p 4:4:4). It follows
  frame area and content, and grows somewhat with length before levelling
  off.

## Related

- Hayn issues: ANIM-10 (comparison sync) and ANIM-11 (this encoder) in
  `docs/14-ISSUES.md`.
- [../API.md](../API.md) `api::avif_sequence`, [../FORMATS.md](../FORMATS.md),
  [../BUILD.md](../BUILD.md) (rav1e's arm64 assembly).

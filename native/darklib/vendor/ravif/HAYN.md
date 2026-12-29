# ravif 0.11.3 on rav1e 0.8

The crate as published, with these changes:

- `Cargo.toml` asks for `rav1e` 0.8.1, the copy in `../rav1e`, instead of 0.6.6
  (Hayn ANIM-20), and quiets `rgb`'s deprecation warnings.
- `av1encoder.rs`, speeds 9 and 10 only: rav1e's `fast_still` and quantization
  matrices, with the settings measured for them (EXP-002, EXP-005, EXP-006 in
  `docs/avif-research/EXPERIMENTS.md`). Other speeds write what they did.
- `av1encoder.rs`, every speed, the same bytes: rows are converted on all
  threads (EXP-007), and `encode_rgba` takes the pixels and drops them once
  converted (EXP-010).

- **Why:** rav1e 0.8 has arm64 assembly for the forward transforms and SATD
  that 0.6 runs in plain Rust. Two rav1e versions cannot be linked together:
  their assembly exports the same symbols.
- **Why not a newer ravif:** 0.13 maps quality differently, and a photo at
  quality 95 came out 6 to 14% larger. This one writes the same bytes at speed 8
  (`still_avif_bytes_are_pinned` in `tests/avif_sequence.rs`).
- **Remove when** a published ravif on rav1e 0.8 keeps 0.11's quality mapping,
  or Hayn accepts new still-image output.
- `av1encoder.rs` (EXP-022): three tiles a thread instead of one, while they
  stay 512×512 or larger, so that no thread waits for the slowest core.

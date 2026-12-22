# ravif 0.11.3 on rav1e 0.8

The crate as published, with one change: `Cargo.toml` asks for `rav1e` 0.8.1
instead of 0.6.6 (Hayn ANIM-20), and quiets `rgb`'s deprecation warnings.

- **Why:** rav1e 0.8 has arm64 assembly for the forward transforms and SATD
  that 0.6 runs in plain Rust. Two rav1e versions cannot be linked together:
  their assembly exports the same symbols.
- **Why not a newer ravif:** 0.13 maps quality differently, and a photo at
  quality 95 came out 6 to 14% larger. This one writes the same bytes as before
  (`still_avif_bytes_are_pinned` in `tests/avif_sequence.rs`).
- **Remove when** a published ravif on rav1e 0.8 keeps 0.11's quality mapping,
  or Hayn accepts new still-image output.

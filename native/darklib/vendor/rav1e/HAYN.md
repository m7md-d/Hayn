# rav1e 0.8.1, Hayn's copy

The crate as published, with the changes listed here. Every changed place in
`src/` names its Hayn issue or experiment (`docs/avif-research/EXPERIMENTS.md`),
so `grep -rn Hayn src` lists them.

**Left out**, because nothing here builds them: `src/x86` and `src/arm/32`
(DarkLib asks for `asm` on aarch64 only), `src/bin` and its `[[bin]]` entries,
`Cargo.lock`, `Cargo.toml.orig` and `cbindgen.toml`.

**Changes:**

- `encoder.rs`: the estimated rate of a 10-bit block is looked up at the 8-bit
  scale of its table (IMG-79).
- `still.rs` (new file, EXP-002): the modes and block sizes of a key frame
  chosen by prediction error, each block coded once. Off unless
  `speed_settings.prediction.fast_still` is set, which ravif does at speeds 9
  and 10 and `avif_sequence.rs` at 10; the call is in `encode_tile_group`.
- `rdo.rs` (EXP-011): under `speed_settings.prediction.fast_inter`, which
  `avif_sequence.rs` sets, a frame with references codes two motions and the
  intra modes of `still.rs`' `intra_choices` to compare, not all there are.
  Motions are ranked with the price of naming them, the second is coded only
  when close to the first, and a block is tried whole before it is split,
  which a block that motion alone describes never is (EXP-016). A block equal
  to what its nearest motion finds is searched no further, nor is an exact
  match in `me.rs` (EXP-018).
- `rate.rs` (EXP-016): with `low_latency`, P frames take a coarser step, for
  the B frames that are not there to take it.
- `quantize/mod.rs`: the last coefficient is found many at a time (EXP-015).
- `asm/aarch64/transform/forward_narrow.rs` (new file, EXP-017): the forward
  transforms of 8-bit pictures from 8×8 to 32×32 in 16-bit lanes; the call is
  in `forward.rs` beside it.
- Work whose result nothing read (EXP-003): the loop filters are not applied to
  a still picture's reconstruction, which `Packet::rec` then leaves out, and no
  smaller planes or motion statistics are made for it; `rdo_loop_decision`
  returns when there is one CDEF strength and no loop restoration.
- `quantize/qm.rs` (new file, EXP-006): quantization matrices, written in
  `header.rs` and applied in `encode_tx_block`, with every step worked out once
  (EXP-019). Off unless `speed_settings.transform.quant_matrices` is set, which
  ravif does for color at speeds 9 and 10 and `avif_sequence.rs` for color.
- `me.rs` (EXP-021): the search before a frame is coded stops at the smallest
  block there is, and no search measures a vector twice.
- `asm/aarch64/predict.rs` (EXP-023): 8-bit directional prediction uses the
  assembly that 10-bit did, and the left edge of blocks that are not square has
  its full length.
- `asm/aarch64/ec.rs` (new file, EXP-024): four probabilities adapted at once.
- `cdef.rs`, `encoder.rs` and `activity.rs` (EXP-025): CDEF runs on all tiles
  at once and passes over superblocks with nothing coded; the variances of a
  picture are counted on all threads. Same pixels.
- `deblock.rs`, `asm/aarch64/deblock.rs` (new file) and `build.rs` (EXP-020):
  edges are filtered sixteen pixels at a time, with dav1d's assembly on arm64
  for 8-bit pictures, and the units inside a transform are stepped over. The
  scalar filters stay for the rest. Same pixels.
- `encoder.rs` (EXP-019): under `fast_inter`, blocks at a tile's edge are
  decided like the others, and one that crosses the edge is always split.
- `ec.rs`: the range encoder's window holds up to four whole bytes;
  `cdf_context.rs`: `CDFContextLog::stop`, for a writer that never rolls back,
  as `still.rs`, and copies nothing then (EXP-012, EXP-027).
- `deblock.rs`: `sse_plane` counts bands of rows on all threads (EXP-004).

**Upstream's own tests** run in this directory with
`cargo test --release --no-default-features --features asm,threading`.

**Remove when** a published rav1e has these changes, or none is needed.

# Changelog

All notable changes to DarkLib are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); this project aims to
adopt [Semantic Versioning](https://semver.org/) from 1.0.0 onward. While pre-1.0
the engine API may change between minor versions.

## [Unreleased]

### Added
- `upscale::to_planes` / `from_planes` (Hayn VID-54): 8-bit RGB to the
  upscale model's planes and back, and on Android the JNI entry points Hayn's
  Kotlin calls for these and for `darkvid::upscale`.
- `Target::AvifAt` and `CodecFormat::AvifFastest` / `AvifStrongest` (Hayn
  IMG-74): a still AVIF at another rav1e preset, 10 and 4. `Target::Avif` moved
  from 8 to 9: photos keep their size in about 40% of the time.
- `codec::avif_damaged` / `avif_damaged` (Hayn IMG-55): whether an AVIF's
  coded data is damaged or cut short, the image and its alpha, apart from what
  this library does not support. Rows are dropped, not collected.
- `avif_sequence::encode_avif_sequence` (Hayn ANIM-11): animated AVIF frames
  through rav1e one at a time from raw straight-RGBA files, with an event per
  coded frame on a stream, into two IVF files (colour, alpha) for FFmpeg to mux. Byte for byte
  what flutter_avif (libavif 0.11.1 + rav1e) wrote, fused multiply-adds in the
  YUV conversion included. `rav1e` is now a direct dependency, with
  `threading`, and `asm` on aarch64 (also used by `ravif`).
- `heif_alpha::join_alpha` / `heif_join_alpha` (Hayn IMG-19): joins two HEIF
  grids of the same tiling, colour and alpha-as-luma, into one HEIF in
  Apple's layout (hidden alpha grid with `auxC` and `auxl`). Grids that
  differ in canvas, tiling, tile size or orientation, or files holding more
  than the grid, are refused. `isobmff::items` lists a file's items.

### Changed
- Opaque AVIFs with a side past 4096 are written in the fewest cells that fit
  it (Hayn IMG-94): Android's decoder refuses one larger picture. The region
  reader decodes such a grid once, on open, as it does one item.
- `rav1e` 0.6.6 → 0.8.1, whose arm64 assembly covers the forward transforms and
  SATD (Hayn ANIM-20). `ravif` 0.11.3 is vendored to use it, and still images
  keep their bytes. 42 fewer crates in the lock file.
- `encode_avif_sequence` and `encode_avif_sequence_pipe` split each frame into
  `threads` tiles and encode colour and alpha at once: about a third of the
  time on phones, and no longer flutter_avif's bytes above one tile.

### Fixed
- AVIF samples are converted with the matrix and range of the container's
  `nclx`, which governs over the AV1 stream (Hayn IMG-57). The stream's were
  used, so files that leave its colour out, as libavif 1.3.0 writes them,
  decoded in wrong colours. FCC, SMPTE 240M, YCgCo and primaries-derived
  matrices are converted too; others are refused instead of read as BT.601.
- A layered AVIF (progressive) decodes to its last layer (Hayn IMG-56). The
  first and coarsest was taken: refused when its size differed, or used
  without a word. A file whose last layer is lost is refused as damaged.
- An AVIF with damaged picture data is refused instead of ending the process
  (Hayn IMG-54). `rav1d` 1.1.0 panicked inside its C entry point; it is now
  pinned to a later commit of its repository with the fix. Decoded pixels of
  every fixture are unchanged.
- `encode_avif_sequence` returns without an error when its progress listener
  has gone (Hayn ANIM-12). The bridge does not await the function's result,
  so the cancel error surfaced as an unhandled error on every cancel. The
  encode still stops at once; other failures are still errors.
- `init_app` logs at `Warn` outside debug builds (Hayn ANIM-11). FRB's
  default, `Trace`, sent every dependency's debug lines to logcat and os_log
  in release too (rav1e: one per frame). `log` is now a direct dependency.
- PQ AVIF whose AV1 sequence header carries no colour description (CICP
  2/2/2, as libavif 1.3.0 writes) was refused as "container and stream colour
  differ"; it now follows the container's `colr`, decoding with the
  container's matrix (Hayn IMG-50).
- Upscaling an opaque image now writes an RGB PNG instead of RGBA with
  every pixel opaque (Hayn UI-44). The alpha channel made `inspect` report
  transparency, and Android's HEIC encoder refuses transparent sources. The
  RGBA buffer is compacted in place, so no second buffer is allocated.

### Added
- Offline still-image upscaling (Fallin Soft ×2) by tiles: DarkLib plans,
  decodes and cuts the image into fixed 608×608 tiles and joins the enlarged
  tiles into a PNG; the app runs the model on the phone's accelerator
  between `tile` and `put`. RTen and the embedded model were removed.
- **One intermediate form for metadata** (Hayn IMG-26): every writer goes
  through `metadata::carry::for_target`, so a conversion between any two
  containers loses only what the target cannot hold at all. JPEG's Extended
  XMP is read (`Canonical::xmp_extended`, joined by GUID and offset) and
  written, split from one packet when it does not fit a segment (`xmp_carry`,
  with an in-crate MD5 for the GUID, RFC 1321 vectors); IPTC-IIM goes into
  XMP by IPTC Core where the container has no IIM (`iptc`, the Metadata
  Working Group's IPTCDigest rule for conflicts); EXIF loses its old
  thumbnail (`exif::without_thumbnail`, `for_new_pixels`); a PNG's compressed
  `iTXt` XMP is inflated and the model holds the bare packet; continued
  APP13 segments are joined. `codec::Transcoded::dropped` reports what a
  transcode could not carry (FFI change). Fixtures from ExifTool and Pillow,
  `tests/metadata_model.rs`; Hayn's `test_native/check_metadata_model.py`
  reads the outputs with ExifTool.
- **Streaming JPEG re-encode** (Hayn RUN-01 step 6): `api::codec::jpeg_reencode`
  over `engine::codec::jpeg_stream`. JPEG → JPEG a band of rows at a time with
  libjpeg-turbo's code (new dependency `mozjpeg-sys` 2.2.3, v6 profile), then
  a lossless, multi-threaded Huffman re-coding (`codec::huffman`) to the
  tables libjpeg's `optimize_coding` builds, without its whole-image
  coefficient buffer: a 200 MP photo in 0.8 s and +66 MB on a Galaxy S25 Edge.
  Stored orientation and all metadata kept as they are; an MPF gain map is
  carried with its index moved (`metadata::jpeg::relocate_mpf`).
- **`DarkError::Unsupported(&str)`** (`unsupported:<why>`): a valid source a
  path does not take, so the caller uses another.
- **Apple's JPEG gain map recognised** (Hayn IMG-25): `inspect` follows the MPF
  index to the images after the primary (`metadata::jpeg::mpf_secondaries`,
  read only) and finds `urn:com:apple:photo:2020:aux:hdrgainmap` in their XMP;
  it reported Unknown before.
- **`tests/cpu_paths.rs`**: every rav1d CPU-feature mask (NEON, +dotprod,
  +i8mm, all) decodes the AVIF samples to the same pixels, one process per
  mask; run on an arm64 phone by Hayn's `tool/test_darklib_on_phone.sh`.
- **AVIF bit depth by choice** (Hayn IMG-23): `Target::Avif { quality, depth }`
  and `api::codec::transcode(…, bit_depth)`. 8 or 10; anything else keeps
  rav1e's default, 10 (smaller and closer than 8 on a Galaxy S25 Edge test,
  and the user's decision). Reaches the single item, grid tiles and a kept
  gain map.
- **`Facts.bit_depth`** from `inspect`: the source's bits per channel from its
  container (`pixi`/`av1C`/`hvcC`, PNG `IHDR`, JPEG `SOF`; WebP 8), 0 when
  unknown; new `isobmff::primary_bit_depth`.
- **`engine::codec::region` and `api::region::RegionReader`**: an AVIF read by
  regions for display (Hayn PERF-03). A grid decodes only the cells a request
  covers, in parallel; one item is decoded once into raw RGBA files (a pyramid
  of halves) in a cache directory, deleted with the reader. Tiles come
  upright, with alpha, in sRGB, premultiplied, a row at a time. PQ/HLG and
  non-matrix profiles are refused.
- **`color::ToSrgb`**: 8-bit RGB in a matrix/TRC space to sRGB (D50 colorants,
  clipped), for display.
- **`color::rgb_space` and `api::inspect::profile_space`**: a matrix/TRC ICC
  profile (embedded, or built from `nclx`/`cICP`) as an RGB space — the D50
  RGB→XYZ matrix and the transfer in Android's `TransferParameters` form.
  LUT profiles and sampled curves give `None`. Hayn's Android bridge names a
  HEIC's values with it, since Android's decoder returns them unconverted.
- **`Facts.orientation`** from `inspect`: the EXIF code (1..=8) that turns the
  stored pixels upright, from `irot`/`imir` (new `isobmff::exif_orientation`)
  or the EXIF tag; 0 when none is named. Hayn's tiled HEIC encoder on Android
  keeps the stored pixels and writes this into the container (RUN-01).
- **Metadata `inject` into `idat` grids**: AVIF/HEIF whose grid descriptor is
  in `idat` (construction method 1) and whose `mdat` precedes `meta` — the
  shape `MediaMuxer`/`HeifWriter` write — now receive EXIF/XMP/ICC; before,
  the file came back unchanged. Validation compares every pre-existing item,
  `idat` ones included. The ICC property is associated with a grid's tiles as
  well as the grid (Android reads a grid's colour from its first tile).
- **AVIF software decode** via `rav1d` (the pure-Rust dav1d port) behind
  `engine::codec::decode`. Extracts the primary item's AV1 OBUs from the ISO-BMFF
  container (prepending the `av1C` sequence header) and converts planar YUV →
  RGBA for I400/I420/I422/I444, 8/10/12-bit, full/limited range, BT.601/709/2020
  and MC-identity. The whole `unsafe` dav1d lifecycle is contained in one module
  and fails closed (never returns a torn buffer).
- **AVIF alpha (transparency) decode**: the alpha auxiliary item is identified by
  its `auxC` aux-type URN mapped through `ipma` — so it is never confused with an
  HDR gain map (also an `auxl` auxiliary) — and decoded into the RGBA alpha
  channel. Failure or a size mismatch leaves the image opaque (never corrupts the
  colour decode).
- **AVIF orientation** (`irot`/`imir`): the primary image's rotation/mirror item
  properties (read via `ipma`→`ipco`) are baked into the decoded pixels, so AVIF
  is handled upright like every other format. Completes AVIF decode correctness.
- **AVIF ImageGrid (tiled) decode**: a `grid` primary — how large AVIF/HEIFs are
  commonly stored — is assembled from its `dimg` tiles (descriptor read from
  `idat` or `mdat`, construction methods 0 and 1). Tiles decode **one at a time**
  with their own per-item `av1C` config, so peak memory ≈ canvas + one tile; the
  canvas size is capped (256 MP) against malicious descriptors. A grid *alpha*
  auxiliary is assembled the same way. New `isobmff` readers: `primary_item_id`,
  `alpha_item_id`, `item_type`, `read_grid`/`GridInfo`, `extract_item_av1`,
  `av1c_for_item` (replacing `extract_alpha_av1`).
- **Tiled (ImageGrid) AVIF encode** — the "never downscale" answer to huge
  images: opaque images above 16 MP encode tile-by-tile (1024² tiles, edges
  replicated then cropped by the canvas) into a spec-shaped grid container
  (`isobmff::build_grid_avif` + `GridSpec` + `av1c_raw`: hidden tile items,
  essential `av1C`, `ispe`/`pixi`, descriptor in `idat`). Peak memory ≈ source +
  one tile, at full output resolution. Any grid failure falls back to the proven
  single-item encode; transparent images keep the single-item path for now.
- **HDR gain-map carry through convert** (AVIF→AVIF, full resolution):
  `engine::codec::transcode_keep_metadata` re-encodes the base AND the ISO
  21496-1 gain-map image, copies the `tmap` curve metadata verbatim, and rebuilds
  the container from scratch (`isobmff::read_tmap`/`TmapInfo`,
  `build_hdr_avif`/`CodedItem`: tmap derived item + `dimg`, `altr` fallback group,
  hidden gain-map item, essential `av1C`, EXIF/XMP/ICC included in the same
  build). Self-checks the output still reads as HDR with the identical curve; any
  failure falls back to the SDR convert. The FFI `transcode_keep_metadata` now
  delegates to this engine function.
- **Colour management** (`engine::color`): ICC profile extract/inject, plus
  synthesis of an ICC profile from CICP/`nclx` code points (primaries → D50
  colorants via Bradford adaptation + sRGB TRC), so a profile-less AVIF/HEIF
  keeps its gamut on convert.
- **Metadata carry through encode** (`engine::metadata::inject`) for JPEG, PNG,
  WebP and AVIF/HEIF, including WebP `VP8X` muxing and PNG `iCCP`.
- **HDR strip-safety**: a privacy strip preserves HDR gain maps — by construction
  for ISO-BMFF, and via XMP property surgery (`engine::metadata::xmp`) for
  Ultra-HDR JPEG.
- **Capability gate**: `FormatDescriptor` + `ConversionLoss` describe what each
  format can carry and what a conversion would lose.
- **Codec encode** for PNG/JPEG (`image`), WebP (`libwebp`) and AVIF (`rav1e`),
  with unified EXIF-orientation baking on decode.
- Lossless **metadata strip/extract** for JPEG, PNG, WebP and AVIF/HEIF
  (ISO-BMFF box rebuild with self-validation).
- Packaging for standalone reuse: crate metadata, `rlib` output, README and the
  `docs/` set.

### Changed
- **Metadata transplant reports what it could not carry** (Hayn RV-04):
  `metadata::inject_reporting` → `Injected { bytes, dropped: Vec<MetaKind> }`,
  and `api::metadata::transplant_metadata` returns `Transplanted { bytes,
  dropped }` (FFI change). In JPEG an ICC profile past one segment goes in
  numbered chunks (it was skipped while the target's own was removed, so the
  output named no profile), IPTC goes into APP13, and EXIF or XMP past 64 KB
  is reported and leaves the target's own. `extract` joins ICC chunks by
  their numbers and takes a gap, a repeat or a disagreeing count as no
  profile. `isobmff::try_inject` returns `None` outside the supported subset.
- **`metadata::inject` replaces in JPEG and PNG** (Hayn IMG-24): each kind it
  carries (EXIF, XMP, ICC) replaces the target's own instead of being added
  beside it; a kind it lacks stays; JFIF stays the first segment. Before, a
  JPEG from Android's `Bitmap.compress` came out with two "chunk 1 of 1"
  profiles, which LittleCMS rejects.
- **AV1 decode uses up to four threads** (was one) and converts YUV → RGBA in
  bands on the same number of threads; `avif_dav1d::decode_item_rows` hands
  the rows out band by band. On a Galaxy S25 Edge a 12 MP still decoded in
  375 ms instead of 820, a 1024 px grid cell in 36 ms instead of 80.
- **dav1d's arm64 assembly is on** for every `aarch64` target (`asm`,
  `asm_arm64_dotprod`, `asm_arm64_i8mm`; the latter two chosen at run time
  from the CPU's features). `rav1d` now comes from its repository at tag
  `v1.1.0` (`[patch.crates-io]`), since the published 1.1.0 lacks
  `src/arm/asm-offsets.h`; same Rust and assembly sources. A new `build.rs`
  links the Android library with `-Wl,-Bsymbolic`. On the S25 Edge, opening
  a 12 MP AVIF for tiled display (a whole decode) takes 383 ms instead of
  537, AVIF → WebP 1057 ms instead of 1317; the stripped arm64 library grows
  by 0.30 MB.
- The crate now also builds as an `rlib` so the pure `engine` is consumable as a
  normal Rust dependency.

### Removed
- **32-bit ARM (`armeabi-v7a`) support.** `rav1d` requires nightly Rust on that
  target (unstable NEON feature detection); every other target builds on stable.
  The Android build now ships arm64-v8a + x86_64 only. See `docs/SUPPORT.md`.

### Notes
- HEIC/HEIF remain decode-by-hardware only — software HEVC is patent-encumbered
  and is intentionally never bundled.
- HDR carry *through a re-encode* (convert) and a future `darklib-core` /
  `darklib-frb` workspace split are tracked for upcoming work.

# Contributing to DarkLib

DarkLib touches users' irreplaceable photos, so correctness and safety come
before speed or cleverness.

Contributions are accepted under Hayn's
[Contributor License Agreement](../../CLA.md); agree to it in your first pull
request. A dependency change regenerates the app's licence notices with
`python3 tool/licenses/rust_notices.py` from the repository root.

## The green gate

Every change must pass, with no warnings:

```sh
cargo fmt --check
cargo clippy --all-targets --locked -- -D warnings
python3 ../../tool/hdr_fixtures.py rust cargo test --locked
```

Cross-compile sanity (`cargo ndk -t arm64-v8a build`) and, when embedded,
`flutter analyze` + `flutter build apk --debug` are part of the bar too. See
[docs/BUILD.md](docs/BUILD.md).

## Conventions

- **No panics on input.** Fallible work returns `Result<_, DarkError>`. Malformed
  data yields an error, never a panic and never a corrupted buffer. Don't
  `unwrap()` on parsed input.
- **Lossless means lossless.** Metadata operations (`strip`/`extract`/`inject`)
  must not re-encode pixels. If you can't do it as container surgery, it doesn't
  belong on that path.
- **Verify-or-bail for container rebuilds.** Anything that rewrites ISO-BMFF
  offsets must self-validate (re-parse + byte-compare kept items) and return an
  explicit error on any mismatch. Returning unchanged input must never count as
  successful privacy stripping. Validate structure with an independent reader too.
- **Royalty-free codecs only.** No patent-encumbered software codecs (no x264/
  x265/HEVC). See [docs/FORMATS.md](docs/FORMATS.md).
- **Contain `unsafe`.** FFI/`unsafe` lifecycles stay in one module with a
  `// SAFETY:` rationale; the safe API around them must be misuse-proof.
- **Test on real, awkward files.** HEIC from iPhones, HDR, transparency, odd
  dimensions, profile-less `nclx` images. Add a golden test with each feature.
- **Comments in English**, matching the existing code.
- **Stable Rust only, 1.88 or newer** (the verified MSRV, see
  [docs/SUPPORT.md](docs/SUPPORT.md)). A dependency change that needs a newer
  compiler raises it in `Cargo.toml` and the docs together, after
  `cargo +<version> test --locked` passes. Do not introduce nightly
  requirements; 32-bit ARM remains unsupported.

## Adding a format or codec

The engine is built to extend: add detection in `engine::format`, a capability
row to `FormatDescriptor`, metadata surgery under `engine::metadata`, and a
`codec::Target`/decode arm as needed — each behind the same interfaces, with
tests. Keep the pure `engine` free of FFI and platform assumptions.

## Current scope and completion evidence

Read [the bounded contract](../../docs/10-DARKLIB.md),
[HDR research](../../docs/11-HDR-RESEARCH.md), and
[stabilization plan](../../docs/12-STABILIZATION.md). These supersede older
completion claims. A round trip through our own reader is not a conformance
test. Keep documentation and regression tests with each behavior change;
remove superseded paths and dependencies when their transition criteria pass.

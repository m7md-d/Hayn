# Defects and mistakes found

What went wrong while building and measuring the animated AVIF encoder
(December 2026), why, and what fixed it. Hayn's issue log has the full entries
(ANIM-10, ANIM-11 in `docs/14-ISSUES.md`).

## In the encoder

### Unfused multiply-adds broke the match with flutter_avif

- **Symptom:** same settings, same rav1e version, yet decoded frames differed
  (up to 254 in one channel, PSNR 40–46 dB between the two outputs).
- **Cause:** flutter_avif's libavif is built by clang on arm64 with
  `-ffp-contract=on`, so the RGB→YUV sums are fused (`fmadd`, visible in its
  `reformat.c.o`). DarkLib's first Rust copy computed them unfused. 7,464 of
  the 50 million channel values (all 16.7M colours) landed one step off, and
  that was enough to change rav1e's decisions frame after frame.
- **Fix:** `mul_add` in clang's order. It matches clang's output on every
  colour. Test: `yuv_rounds_as_libavif_arm64_does`
  (`tests/avif_sequence.rs`), three colours where fused and unfused round
  differently.
- **Note:** an x86 build of libavif without FMA would round differently again.
  The match holds against the arm64 builds Hayn shipped, not against libavif
  everywhere.

### Wrong matrix in the sequence header

- **Symptom:** pixels identical, but the first sample of each stream differed:
  a single byte of its sequence header.
- **Cause:** libavif's images default to an *unspecified* matrix (2). It still
  uses BT.601 coefficients for the conversion, which is why the pixels agreed.
  DarkLib wrote BT.601 (6).
- **Fix:** signal unspecified. Caught by comparing samples byte for byte (FFmpeg
  `md5` per track), not by decoding.

### Opaque animations had no alpha track

- **Cause:** DarkLib skipped the alpha stream when the first frame was opaque.
  libavif writes one for every sequence from RGBA (`write.c`: a later frame
  may fade), so the outputs differed in structure.
- **Fix:** always write the alpha stream.

### The last frame lost its duration

- **Cause:** IVF stores start times only. FFmpeg gave the last frame the
  muxer's default, and Hayn's timing check refused the file.
- **Fix:** FFmpeg's `setts` bitstream filter. Attempts that failed on the
  phones' FFmpeg build first: `NEXT_PTS` (returned 10 ms), a fixed PTS or a
  seconds threshold (the output time base is the muxer's).
  `(PTS-PREV_INPTS)*last/previous` for the last packet works.

### Progress jumped from 0 to 100%

- **Cause:** progress was sent after each frame went in. rav1e emits nothing
  until its 10-frame lookahead fills, and codes the rest in `flush`.
- **Fix:** one event per packet out, interleaving the two encoders. Caught by
  the screen test (`AVIF compression shows its progress and time left`).

### The save task showed no encode progress

- **Cause:** the task list's bar stayed at 0% (compression, video) or 70%
  (photos) for the whole encode, then jumped to 95%.
- **Fix:** `trackEncode` forwards the encoder's progress, with time left.

### A cancel surfaced as an unhandled error

- **Cause:** when the listener went away, `encode_avif_sequence` returned
  "cancelled: progress listener closed" as an error. The generated bridge
  does not await the function's result (`unawaited(handler.executeNormal…)`),
  so every cancel raised an unhandled error. Seen when the memory watch first
  stopped an encode in a device test (ANIM-12).
- **Fix:** that one error returns `Ok(())` at the bridge (`left_unheard`);
  the encode still stops at the packet where the listener was found gone.

### Debug logs in release builds

- **Cause:** `init_app` used FRB's `setup_default_user_utils`, which logs at
  `Trace` in every build. rav1e writes one line per frame
  (`rav1e::scenechange`) to logcat and os_log.
- **Fix:** `Warn` outside debug builds. Measured: 30 lines → 0 in profile on
  both phones, 30 still in debug.

## In the measurements

### Memory of two encoders in one process

- The comparison ran flutter_avif, then DarkLib, in the same process. Pages the
  first freed stay resident in the allocator, and the second reuses them
  without RSS rising. This showed DarkLib at 10–19 MB against 340–560 MB.
- One encoder per fresh process (`--dart-define=AVIF_SOLO=…`) gave the real
  saving: 30–40%.

### Profile runs need `flutter drive`

- `flutter test` has no `--profile`. The project's TODO said it did. Phones
  run `flutter drive --profile --driver=test_driver/integration_test.dart`.

### Lost connections are not app failures

- "Service has disappeared" and "Dart VM Service was not discovered" came from
  the host losing the phone:
  - a locked screen (`Dozing`, keyguard showing), where Android pauses the app;
  - mDNS on the iPhone;
  - the iPhone's log stream dropping while the app ran on to "Test finished".
- Running the old code in the same state failed the same way. The device logs
  (`am_kill … from pid`, no crash report or Jetsam event) confirmed the cause.

### Simulator permissions

- Granting a permission with `simctl privacy` terminates the app if it is
  running. A loop that re-granted during a run killed the test at launch.
  Grant once before, or answer the prompt.

### Reading the iPhone's log

- `log collect --device-udid` needs root. The Console app reads a connected
  iPhone without it. Debug and Info messages must be turned on
  (Action menu), or rav1e's lines never show.
- A debug-build run proved the method sees them (30 lines) before trusting a
  zero.

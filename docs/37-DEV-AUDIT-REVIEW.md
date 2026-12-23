# 37 — مراجعة إصلاحات تدقيق كوديكس على فرع `dev`

تاريخ المراجعة: **2026-12-20**. هذا المستند مستقل عن [سجل العيوب](14-ISSUES.md) وعن [تسليم تدقيق كوديكس](perf-audit-handoff.md)، ويجمع نتائج مراجعة متخصصة بخمسة وكلاء للـ9 كوميتات التالية للكوميت `57c0385` (`a844809` حتى `83bdb18`، بإجمالي 73 ملفًا)، إضافةً إلى العيوب الحقيقية السابقة التي رُصدت أثناء الفحص ولم تكن مسجلة في السجل.

> **تنبيه منهجي:** التصنيف بين **«خطأ مرجّح»** و**«قد يكون قرارًا تصميميًا مقصودًا / مقايضة مقبولة»** مبني **على تحليلنا** للشفرة والوثائق القائمة ([14-ISSUES](14-ISSUES.md) و[perf-audit-handoff](perf-audit-handoff.md) و[36-RESUME-RECOVERY](36-RESUME-RECOVERY.md))، وليس قرارًا نهائيًا. القرار المعتمد للمستخدم وحده. لم يُعدَّل أي كود إنتاجي ضمن هذه الدفعة. **مجموعة الاختبارات المضافة مقتصرة حصريًا على 7 انحدارات حقيقية أُثبت عمليًا أنها تنجح GREEN على الكوميت `57c0385` وتفشل RED على `HEAD` بسبب الكسر الفعلي** (انظر §5).

---

## 1. النطاق وخط الأساس للاختبارات

- **النطاق المُراجَع:** حزم [perf-audit-handoff](perf-audit-handoff.md) المنفَّذة بعد `57c0385` (`H1`، `H2`، `D1`، `V1`، `V2`، `F1`، `F2`، `G1`، `G2` + `IMG-68`، `L1`، `B1`، `B2`، `C1`، `C2`، `C3`، `V4`، `N1`، `N2`، `N3`، `N4`، `W1`، `T1`، `T2`، `R1`، `R2`، `A1`، `M1`، `M2`)، بالإضافة إلى المسارات المجاورة في `TaskRunner`، والدفعات القابلة للاستكمال، و`MusicRemoverNative.swift`، و`darkvid::tables`، و`region.rs`.
- **نتائج خط الأساس التي شُغّلت على الماك أثناء المراجعة:**
  - `DarkVid` (Rust): **53 / 53** ناجحًا، مع `cargo fmt --check` و`clippy -D warnings` و`MSRV 1.88`.
  - `DarkLib` (Rust مع عينات HDR وترسانة AVIF): **278 / 278** ناجحًا، مع `cargo fmt --check` و`clippy -D warnings` و`MSRV 1.88`.
  - الجسر الحقيقي على الماك (`test_native/darklib_host_test.dart`): **22 / 22** ناجحًا.
  - اختبارات Flutter (`flutter test --no-pub`): **587 / 587** ناجحًا، و`flutter analyze`: 0 أخطاء و0 تحذيرات (`info` فقط لتقادم `material.dart` وبعض `unnecessary_import`).
  - بناء Android Kotlin (`:app:compileDebugKotlin`): **نجح**.
  - محاكي iOS المعزول (`tool/test_ios_preservation.sh`، F2): **16 / 16** ناجحًا، مع مصادقة قارئ **ImageIO المستقل (F3)**.
  - محاكي iOS `integration_test/animation_comparison_test.dart`: **4 / 5**؛ الفشل الوحيد في `ANIM-11` لتجاوز مهلة 3 دقائق بسبب بطء `rav1e` في بناء debug غير المحسّن (قيد معروف في [13-DEVELOPMENT](13-DEVELOPMENT.md)).
  - إعادة إنتاج عملية على الماك لـ`T1`: ملف H.264 PQ بلا صندوق `colr` قرأه `ffprobe` كـ`smpte2084`، بينما أعاد `darkvid::frame_times` الطوابع مع `transfer = 0` فتجاوز حارس منع استخراج إطار HDR ثابت.

---

## 2. معرّفات البنود الموحّدة وخريطة الاختبارات (`REV-01` .. `REV-28`)

### المجموعة أ — انحدارات وأخطاء مؤكدة أُدخلت في `57c0385..HEAD`

| المعرّف | الخطورة / الحزمة | التقييم (تحليل) | الموضع | الوصف والأثر | الاختبار (RED) |
|---|---|---|---|---|---|
| **REV-01** | **P0** · `G1` | خطأ مرجّح (تحليل) | [image_crop_task.dart](../lib/features/image_ops/data/image_crop_task.dart) (`memoryEstimate` مقابل `_crop`) | بعد استبدال الصفر بـ`plannedPixels` (`256 MP` عند جهل الأبعاد)، بقي `giant: outPixels >= ImageFormatPolicy.giantPixels` (`64 MP`). فأي صورة مجهولة الأبعاد بكسر قص `≥ 0.25` تتحوّل في التقدير إلى `heic` (`2 B/px`) مع أن `_crop` يبقي `estGiant = false` (خلاف نص `IMG-64`). عند استهداف WebP/AVIF ينفّذ `_crop` ترميزًا كاملًا (`17 B/px`) داخل `withinAdmission: true` بلا `grow`. | `test/dev_audit_defects_test.dart` (`REV-01`، RED) |
| **REV-02** | **P1** · `G1` | خطأ مرجّح (تحليل — **تحقّق `REV-02a` على `57c0385 → HEAD`**) | [source_facts.dart](../lib/features/image_ops/data/source_facts.dart) (`_headerSize`) | يستعمل `img.findDecoderForData(bytes)?.startDecode(bytes)` متزامنًا على UI isolate: (أ) `TgaDecoder` بلا magic bytes يقبل أي ملف `≥ 18` بايت يكون بايته رقم 16 في `{8,16,24,32}` (ومنها مسافة ASCII `0x20`) فيختلق أبعادًا صغيرة تهزم حماية `G1`. (ب) `TiffDecoder._readHeader` يدور في `while (offset != 0)` بلا فحص زيارات سابقة (**نتيجة الفحص على `57c0385`:** كان `ImageProbe.hasAlpha` يعلّق فعلًا في `Isolate.run` عند `57c0385`، والانحدار على `HEAD` أنه انتقل إلى خيط الواجهة). (ج) `GifDecoder`/`PngDecoder` يمسحان الملف كاملًا متزامنًا على خيط الواجهة. | `test/dev_audit_regressions_test.dart` (`REV-02a`: **GREEN @ 57c0385 → RED @ HEAD**)؛ `test/dev_audit_defects_test.dart` (`REV-02b`، RED) |
| **REV-03** | **P1** · `T1` | خطأ مرجّح (**مثبت عمليًا `57c0385 → HEAD`**) | [frame_times.dart](../lib/features/video_ops/data/frame_times.dart) و`transfer_of` في [edit.rs](../native/darkvid/src/edit.rs) | قبل `83bdb18` كان FFprobe يقرأ `color_transfer` من ترويسات كل المرمّزات ويرفض HDR عند `allowHdr: false`. الآن `transfer_of` لا يفحص إلا `colr` و`hvcC` SPS (لا VP9 `vpcC` ولا AV1 ولا H.264 VUI ولا `hev1` ولا `dolbyVision`). عينة H.264 PQ بلا `colr` مرّت في `StillFrameSource.open` بدل رفضها بـ`UnsupportedError`. | `test_native/dev_audit_regressions_host_test.dart` (`REV-03`: **GREEN @ 57c0385 → RED @ HEAD**)؛ `test/dev_audit_defects_test.dart` (`REV-03`) |
| **REV-04** | **P1** · `T1` | خطأ مرجّح (**مثبت عمليًا `57c0385 → HEAD`**) | [edit.rs](../native/darkvid/src/edit.rs) (`frame_times`, `edit_map`) | عند غياب `edts`/`elst` يعيد `edit_map` قيمة `media_time = 0` غير مميّزة عن قائمة تعديل صريحة. فإذا حوى ملف `ctts` v1 إطارًا أول بـPTS سالب وإطارًا ثانيًا بـPTS = 0، يُسقط `.filter(|&t| t >= 0)` الإطار الأول ثم يرى `times.first() == Some(&0)` فيعيد `89` بدل `90` إطارًا مزاحًا بإطار كامل عن FFprobe. | `test_native/dev_audit_regressions_host_test.dart` (`REV-04`: **GREEN @ 57c0385 → RED @ HEAD**)؛ `native/darkvid/tests/dev_audit_defects.rs` |
| **REV-05** | **P1** · `T1` | خطأ مرجّح (تحليل) | [still_frame_source.dart](../lib/features/animated/data/still_frame_source.dart) (`indexVideo`, `cancel`, `close`) | `StillFrameSource` يحفظ `_indexing` بعد استدعاء `onStarted` فقط، لا مستقبل عملية `indexVideo()` نفسها. إغلاق الشاشة أثناء `VideoFrameTimes.fromTables` أو قبل وصول `onStarted` يجعل `close()` ينادي `VideoSource.release(video)` ويحذف مجلد الفيديو المؤقت على iOS بينما Rust أو FFprobe ما زال يفتح الملف. | `test/dev_audit_defects_test.dart` (`REV-05`، RED) |
| **REV-06** | **P1** · `H2` | خطأ مرجّح (**مثبت عمليًا `57c0385 → HEAD`**) | [heif_alpha.rs](../native/darklib/src/engine/codec/heif_alpha.rs) (`extract_hevc_frames`)، ويستدعيه [heif_hlg.rs](../native/darklib/src/engine/codec/heif_hlg.rs) | يخصم من ميزانية واحدة `budget = b.len()` لكل خلية في `tiles` دون توحيد معرّفات البلاطات المتكررة. أي شبكة HEIF ألفا أو HLG سليمة تعيد الإشارة إلى نفس عنصر `hvc1` (مثل بلاطات ألفا معتمة أو شفافة موحّدة) يتجاوز مجموعها `b.len()` صارت تُرفض بـ`Malformed("HEIF: unreadable item")`. | `native/darklib/tests/dev_audit_regressions.rs` (`rev06_...`: **GREEN @ 57c0385 → RED @ HEAD**) |
| **REV-07** | **P1** · `M2` | خطأ مرجّح (تحليل — **تحقّق عملي على `HEAD`**) | [photo_animation_task.dart](../lib/features/animated/data/photo_animation_task.dart) (`cancel`, `_encodeAvifDarkLib`, `trackEncode`) | **نتيجة الاختبار العملي:** تحت `TaskRunner.cancel()`، يبقي `await for` داخل `async*` في `trackEncode` المجلد `_dir` حيًّا حتى يغلق `shares.close()`، لذا **لم يُعَد** حذف `_dir` المبكر أثناء `await for`. لكن **العيب القائم** أن `PhotoAnimationTask.cancel()` لا يُلغي بث `encodeAvifSequence` النشط مباشرةً (بل ينتظر وصول إطار `rav1e` التالي ليفحص `_cancelled`، بخلاف `watch.exhausted`)، كما لا يملك `muxPhotoWebp` أي علم إلغاء؛ فيتعلق `TaskRunner.cancel()` حتى ينتهي الإطار التالي أو يكتمل مزج WebP كله. | `test/dev_audit_defects_test.dart` (`REV-07`، RED) |
| **REV-08** | **P2** · `C2` | خطأ مرجّح (**مثبت عمليًا `57c0385 → HEAD`**) | [compress_screen.dart](../lib/features/image_ops/presentation/compress_screen.dart) (`_scheduleEncode`, `_runEncode`) و[preview_encodes.dart](../lib/features/image_ops/presentation/preview_encodes.dart) | عند انتهاء الترميز الأول مع `_waiting == true`، يُستدعى `_runEncode()` فورًا دون إلغاء مؤقت `_debounce` النشط. فينطلق ترميز الجودة `40` فورًا قبل انقضاء الـ`350 ms` ثم يعود `_debounce` ليُطلق ترميزًا مكررًا للإعدادات نفسها (`qualities: [80, 40, 40]`). | `test/dev_audit_regressions_test.dart` (`REV-08`: **GREEN @ 57c0385 → RED @ HEAD**) |

### المجموعة ب — إصلاحات غير مكتملة وثغرات متبقية في `57c0385..HEAD`

| المعرّف | الخطورة / الحزمة | التقييم (تحليل) | الموضع | الوصف والأثر | حالة التحقق / الاختبار |
|---|---|---|---|---|---|
| **REV-09** | **P1** · `D1` | خطأ مرجّح (تحليل) | [avif_dav1d.rs](../native/darklib/src/engine/codec/avif_dav1d.rs) (`is_damaged`, `grid_cell`) | لا يفحص `is_damaged` شرط `u64::from(grid.width) * u64::from(grid.height) <= MAX_DECODE_PIXELS` عندما يكون `ispe` الأساسي صغيرًا وواصف `grid` ضخمًا (يمرر `primary_extent` و`cells_fit` فيفك حتى تيرابكسل). ولا يقيّد مقاس `PrimaryAlpha::Item`. كما يعيد `grid_cell` استدعاء `isobmff::item_extent` (تحليل كامل لـ`meta`/`ipco`/`ipma`) لكل بلاطة بلا تصفية للمكرر (`O(N^2)`). | `native/darklib/tests/dev_audit_defects.rs` (`rev09_...` ×2، RED) |
| **REV-10** | **P1** · `H2` | خطأ مرجّح (تحليل) | [heif_alpha.rs](../native/darklib/src/engine/codec/heif_alpha.rs) (`extract_hevc_frames`, `layout`) و[isobmff.rs](../native/darklib/src/engine/metadata/isobmff.rs) (`validate_inject`) | `hvcc_parameter_sets(&hvcc, &mut hevc)` يُضاف لكل بلاطة بلا خصم من `budget`، و`layout` لا يطبّق `cells_fit`؛ فملف ~100 KiB بشبكة `256×256` بلاطات `1×1` يوسّع `hevc` إلى ~4 GiB. كذلك `validate_inject` ما زال يقرأ عناصر `method == 1` (`idat`) بميزانية جديدة لكل عنصر بدل المقارنة الموضعية. | `native/darklib/tests/dev_audit_defects.rs` (`rev10_...`، RED) |
| **REV-11** | **P2** · `IMG-68` | تنظيف وقائي (تحقق حي على محاكي iOS 27.2: **لم يُعَد**) | [AppDelegate.swift](../ios/Runner/AppDelegate.swift) (`ImageEncoderNative.encode`, حذف `kCGImagePropertyDepth`) | أُزيل `kCGImagePropertyDepth` عند `force10Bit` فقط؛ في `force8Bit` (مصدر 10-بت إلى HEIC 8-بت مع ميتاداتا ImageIO) يبقى `Depth = 10` في `props`. **نتيجة التجربة على محاكي iOS 27.2:** نجح الاختبار وأخرج ImageIO ملف HEIC بعمق 8 بت (على خلاف `force10Bit` في IMG-68). يبقى الحذف المتماثل تنظيفًا وقائيًا لإصدارات iOS الأقدم. | `integration_test/dev_audit_ios_guard_test.dart` (GREEN على محاكي iOS 27.2) |
| **REV-12** | **P1** · `G2` | خطأ مرجّح (تحليل) | [image_encoder.dart](../lib/features/image_ops/data/image_encoder.dart) (`memoryEstimate`, `tilesOnly`) و[AppDelegate.swift](../ios/Runner/AppDelegate.swift) (`debugFailure`) | مصدر HDR مباشر 10-بت (PQ/HLG) ← HEIC 10-بت على iOS: يحجز `memoryEstimate` `1 B/px` (أو `8 B/px` لـAVIF) لأن المصدر > 8 بت. ثم يخبز ImageIO نسخة SDR PNG بـ8 بت فتصير `tilesOnly == false` ويمر `fullFrame: true` إلى `redraw16Bit` (`16 B/px`) بلا `grow`. (وملاحظة ثانوية: `ImageEncoderNative.debugFailure` يُكتب على الخيط الرئيسي ويُقرأ خلفيًا بلا مزامنة في debug.) | `test/dev_audit_defects_test.dart` (`REV-12`، RED) |
| **REV-13** | **P2** · `B1` | خطأ مرجّح (تحليل) | [animation_comparison_player.dart](../lib/features/animated/presentation/animation_comparison_player.dart) (`_tick`, `_load`, `play`) | في التكرار المحدود (`_repetitions >= 0`) بوضع `stream` أو `png`: إذا بلغت الساعة نهاية الدورة بينما `_decoding != null` يوقف `_tick` المؤقت `_ticker?.stop()` ويتخطى `_load(lastFrame)`؛ فيبقى المعروض متجمدًا على إطار غير نهائي وتبقى `_codecs` مفتوحة حتى `dispose()`. كما أن استدعاء `play()` مرتين لا يفحص `_decoding == null`. | `test/dev_audit_defects_test.dart` (`REV-13`، RED) |
| **REV-14** | **P2** · `C1` | خطأ مرجّح (تحليل) | [video_edit_task.dart](../lib/features/video_ops/data/video_edit_task.dart) (`cancel`) | يستدعي `rust.videoEditCancel(job: id)` بلا شرط حتى قبل اكتمال `DarkLibCore.ensureReady()` أو قبل التسجيل، ما يرمي `StateError` داخل `cancel()` فيقلب `TaskRunner` حالة المهمة من `cancelled` إلى `failed`. | `test/dev_audit_defects_test.dart` (`REV-14`، RED) |
| **REV-15** | **P2** · `C3` | خطأ مرجّح (تحليل) | [ffmpeg_runner.dart](../lib/features/video_ops/data/ffmpeg_runner.dart) (`stillFrameTimes`, `FfmpegRun._cancel`) | لا يغلّف `stillFrameTimes` استدعاء `s.getReturnCode()` داخل `try/catch` (عكس `FfmpegRunner.run`)؛ فإن رمى `PlatformException` يُطلق `unawaited(_done.whenComplete(...))` خطأً غير ملتقط في Dart Zone. | `test/dev_audit_defects_test.dart` (`REV-15`، RED) |
| **REV-16** | **P2** · `N3` | خطأ مرجّح (تحليل) | [MusicRemover.kt](../android/app/src/main/kotlin/app/naqaa/hayn/MusicRemover.kt) (`pumpDecoder`, `StreamingWavWriter.finish`) | `getOutputBuffer` و`releaseOutputBuffer` و`outputFormat` خارج غلاف `source("decode")`، فأي `CodecException` فيها يخرج كـ`process` بدل `source` ويتخطى بديل FFmpeg. وفي `StreamingWavWriter.finish()` قد يرمي `out.close()` قبل تسجيل `MusicRemoverDebug.closed("wav")` ويخفي استثناء `flush`. | تحقق يدوي / حقن Kotlin (انظر §5) |
| **REV-17** | **P2** · `T1`/`T2`/`W1`/`V4` | خطأ مرجّح (**`أ` و`ب` مثبتان عمليًا `57c0385 → HEAD`؛ `ج` مثبت على محاكي Android API 35**) | [edit.rs](../native/darkvid/src/edit.rs)، [video_timeline.dart](../lib/features/video_ops/presentation/widgets/video_timeline.dart)، [InPlaceWriter.kt](../android/app/src/main/kotlin/app/naqaa/hayn/InPlaceWriter.kt)، [app_temp_cleanup.dart](../lib/core/storage/app_temp_cleanup.dart) | (أ) `edit_map` يفحص `media_rate_integer == 1` ويهمل `media_rate_fraction` (فـ1.5× يُقبل كـ1.0× بدل السقوط لـFFprobe). (ب) إلغاء FFprobe عند إغلاق `VideoTimeline` يسجل `MediaDiagnosticCode.exception` وهميًا لغياب `if (mounted)`. (ج) `InPlaceWriter.restore` يقبل نسخة احتياطية 0 بايت (`expected == 0`) ويكتب 0 بايت فوق الصورة الأصلية ثم يعيد `Restored`. (د) `AppTempCleanup` يلتقط `DateTime.now()` بعد `addPostFrameCallback` و`getTemporaryDirectory()` وتتعرض مقارنة `mtime` لانزياح `CLOCK_REALTIME_COARSE` على Linux/Android. | `(أ)`: `test_native/dev_audit_regressions_host_test.dart` و`native/darkvid/tests/dev_audit_defects.rs`؛ `(ب)`: `test/dev_audit_regressions_test.dart`؛ `(ج)`: `integration_test/dev_audit_android_defects_test.dart` (**RED** على `Pixel_API_35_arm64`)؛ `(د)`: تحقق يدوي |

### المجموعة ج — أخطاء حقيقية غير مكتشفة ولا مسجّلة في `14-ISSUES.md` (سابقة لـ`57c0385`)

| المعرّف | الخطورة / المجال | التقييم (تحليل) | الموضع | الوصف والأثر | الاختبار / التحقق |
|---|---|---|---|---|---|
| **REV-18** | **P0** · iOS Audio | خطأ مرجّح (تحليل) | [MusicRemoverNative.swift](../ios/Runner/MusicRemoverNative.swift) (`appendSamplesToWriter`, `finishWriting`, `readMoreFromReader`) | (1) تعليق أبدي في `while !writerInput.isReadyForMoreMediaData` لعدم فحص `writer.status != .writing` عند فشل الكاتب (امتلاء قرص مثلًا)، ما يحجز `MusicRemoverNative.queue`. (2) استدعاء `markAsFinished()` و`finishWriting` بلا التحقق من `writer.status == .writing` قد يرمي `NSInternalInconsistencyException` غير قابل للالتقاط، ومع غياب `defer` لإلغاء `reader`/`writer` في مسارات الخطأ (عكس N2 على Android). (3) إهمال `lengthAtOffset` عند `CMBlockBufferGetDataPointer` يسبب قراءة خارج الحدود (heap over-read) لأي `CMBlockBuffer` غير متصل. | تحقق يدوي / XCTest على iOS (انظر §5) |
| **REV-19** | **P1** · iOS / Batch | خطأ مرجّح (تحليل) | [image_compress_task.dart](../lib/features/image_ops/data/image_compress_task.dart) (`finally` و`cleanup`) و[image_upscale_task.dart](../lib/features/image_ops/data/image_upscale_task.dart) | إذا رفض المستخدم نافذة حذف أصول iOS («عدم السماح» / `InPlaceStatus.denied`) في `finally`، يُبقي `OriginalReplacement` القائمة غير فارغة، ثم ينادي `cleanup()` دالة `finish()` ثانيةً فتظهر نافذة التأكيد للنظام **مرتين** متتاليتين فورًا. | `test/dev_audit_defects_test.dart` (`REV-19`، RED) |
| **REV-20** | **P1** · Batch | خطأ مرجّح (تحليل) | [image_compress_task.dart](../lib/features/image_ops/data/image_compress_task.dart) (`irreversibleDone`) و[task_runner.dart](../lib/core/isolates/task_runner.dart) (`_stopAndClean`) | في دفعة «استبدال الأصل» لعدة صور، تُضبط `irreversibleDone = true` بعد الصورة الأولى. عند إلغاء المستخدم للدفعة أثناء الصورة الثانية، يقلب `_stopAndClean()` الحالة إلى `TaskStatus.completed` ويخفي زر الإعادة رغم أن بقية الصور لم تُعالَج (بعكس إلغاء الدفعة المتوقفة الذي يعيد `cancelled`). | `test/dev_audit_defects_test.dart` (`REV-20`، RED) |
| **REV-21** | **P1** · `TaskRunner` | خطأ مرجّح (تحليل) | [task_runner.dart](../lib/core/isolates/task_runner.dart) (`_pause`, `_finish`, `cancel`, `resume`, `enqueue`, `restoreJournal`) | عدة سباقات: (1) تداخل `_pause()` مع `cancel()` يترك المهمة `paused` بدل `cancelled` لأن `_finish` يعود بـ`existing.future` الخاصة بالإيقاف. (2) ضغط «استئناف» أو «إلغاء» مجددًا أثناء انتظار إلغاء دفعة متوقفة يعيد تشغيلها بـ`_cancelled == true` أو يشغّل `cleanup()` مرتين. (3) فجوة `await _save` في `enqueue()` قبل إدخال `_active`. (4) كتابات `onCheckpoint` بلا `await`. (5) عدم حفظ `PauseReason.noSpace` في السجل، فيختفي تنبيه «فرّغ المحذوفة مؤخرًا» بعد إعادة تشغيل التطبيق. | `test/dev_audit_defects_test.dart` (`REV-21`، RED) |
| **REV-22** | **P1** · Tasks UI | خطأ مرجّح (تحليل) | [task_detail_screen.dart](../lib/features/tasks/presentation/task_detail_screen.dart)، [tasks_tab_icon.dart](../lib/features/tasks/presentation/widgets/tasks_tab_icon.dart)، [tasks_screen.dart](../lib/features/tasks/presentation/tasks_screen.dart) | (أ) `TaskDetailScreen` يعرض زر «إزالة» معطّلًا (no-op) للدفعة المتوقفة بلا نواتج ويخلو من أزرار الإيقاف/الاستئناف/الإعادة وملاحظات المساحة. (ب) `TasksTabIcon` لا يُظهر أي شارة أو تلوين للدفعات المتوقفة. (ج) `TasksScreen` يعرض زر «إيقاف» لمهمة ضغط/تنظيف **صورة واحدة** (انظر أيضًا §3). | `test/dev_audit_defects_test.dart` (`REV-22a/b/c`، RED) |
| **REV-23** | **P1** · Rust `DarkLib` | خطأ مرجّح (تحليل) | [region.rs](../native/darklib/src/engine/codec/region.rs) (`AvifRegion::open_grid`, `alpha_plane`) | نفس فجوة اختلاف `ispe` عن `grid` في `REV-09`: يتخطى `open_grid` فحص `MAX_DECODE_PIXELS` على أبعاد واصف `grid`. مع `PrimaryAlpha::Item` ينفّذ `alpha_plane` مباشرةً `Vec::with_capacity(w * h)` (قد يطلب تيرابايت وينهار). | `native/darklib/tests/dev_audit_defects.rs` (`rev23_...`، RED) |
| **REV-24** | **P1** · Rust `DarkVid` | خطأ مرجّح (تحليل) | [tables.rs](../native/darkvid/src/tables.rs) (`walk`, `parse_csgm`) و[edit.rs](../native/darkvid/src/edit.rs) (`rescale`) | (1) `runs.get(r + 1).map(|x| x.0 - 1)` يسبب panic في debug عند `first_chunk == 0` في الإدخال التالي بـ`stsc`. (2) `off += size as u64` بلا فحص فيضان مع `co64` قريب من `u64::MAX`. (3) `parse_csgm` يحجز `Vec::with_capacity(n)` (حتى ~64 MiB) قبل التحقق من طول الصندوق. (4) `rescale` يقتطع `q as i64` صامتًا. | `native/darkvid/tests/dev_audit_defects.rs` (`rev24_...` ×2، RED) |
| **REV-25** | **P1** · Audio UI | خطأ مرجّح (تحليل) | [separate_audio_screen.dart](../lib/features/audio/presentation/separate_audio_screen.dart) (`dispose`) | عند الرجوع للخلف أثناء المعالجة، يحذف `dispose()` ملف الصوت المؤقت المختار فورًا (`unawaited(_cleanupPickedAudio(...))`) دون انتظار انتهاء إلغاء/تنظيف `MusicRemovalTask`، ما يسابق القارئ الأصلي أو FFmpeg. | `test/dev_audit_defects_test.dart` (`REV-25`، RED) |
| **REV-26** | **P2** · Android Security | خطأ مرجّح (تحليل) | [MainActivity.kt](../android/app/src/main/kotlin/app/naqaa/hayn/MainActivity.kt) (`debugInjectInPlaceFailure`, `debugMediaRow`, `debugVideoProbe`, `debugVideoEncoders`) | قنوات حقن الأعطال مفعّلة في بناء release بلا شرط `FLAG_DEBUGGABLE` (بعكس `debugMusicHooks` و`debugHeicTilesFailure`)، وأبرزها `debugInjectInPlaceFailure` الذي يفعّل حقن فشل الكتابة فوق صور المعرض. | تحقق يدوي / فحص APK (انظر §5) |
| **REV-27** | **P2** · Image Policy | خطأ مرجّح (تحليل) | [image_format_policy.dart](../lib/features/image_ops/domain/image_format_policy.dart) (`isGiant`) | يحسب `width * height > giantPixels` بلا تقليم أو فحص إيجابية؛ عند `0xFFFFFFFF × 0xFFFFFFFF` يلتف الضرب إلى عدد سالب فيعيد `false`. | `test/dev_audit_defects_test.dart` (`REV-27`، RED) |
| **REV-28** | **P2** · Audio Mux | خطأ مرجّح (تحليل) | [music_removal_task.dart](../lib/features/audio/data/music_removal_task.dart) (`finishCommands`, `run`) | (1) يمرر `-map 0:s? -c:s copy` إلى `.mp4` دائمًا، ما يُفشل مزج ملفات MKV/WebM/MOV التي تحمل ترجمات SRT/ASS/PGS. (2) لا يضبط `irreversibleDone = true` بعد نجاح `GallerySaver.saveVideo`؛ فإن وصل الإلغاء حينها ضاع `saved.id` من `outputAssetIds` وبقي فيديو يتيم في المعرض. | `test/dev_audit_defects_test.dart` (`REV-28b`، RED) |

*(ملاحظات إضافية منخفضة الخطورة رُصدت أثناء المراجعة: احتفاظ `cancelledIds` بلا إزالة عند الإلغاء قبل بدء المحرك الأصلي في `MusicRemover.kt`/`MusicRemoverNative.swift`؛ عدم إلغاء `StillFrameSource.open()` أثناء الفهرسة داخل `ExportStillFrameTask`؛ بقاء معرّف `video_edit_register` في خريطة `jobs()` إذا فشل/حدث panic قبل `video_edit`؛ `isobmff::cut_media_box` يفحص `size < 8` بدل `size < 16` لـ`largesize`؛ `avif_dav1d::kr_kb` يربط رمز المصفوفة المحجوز `3` بـBT.601 بدل `UnsupportedFormat`؛ `SeparateAudioScreen.dispose()` يستدعي `_ticker.stop()` بعد `dispose()` ولا يكمل `_settleCompleter`؛ `isobmff::parse_iloc` يقرأ من `b` لا `b[..iloc.end]`.)*

---

## 3. أمور يُرجّح أنها قرارات تصميمية مقصودة أو مقايضات مقبولة (قرارات المستخدم 2026-12-20 مسجلة بجانب كل بند)

1. **قرارات موثّقة مسبقًا (احترمتها المراجعة ولم تُعدّ عيوبًا):**
   - `B1` (`ANIM-14`): تجهيز الإطارات كلها قبل التشغيل، وحد العرض `2048` (`_maxEdge`)، والإطارات الجاهزة عند تعذّر قراءة ذاكرة النظام.
   - `M1` (`ANIM-16`): **قرار المستخدم:** لا فحص مساحة؛ صنع الصورة المتحركة من الفيديو يتدفق بحجز ثابت لا يتعلق بالمدة ([M1](perf-audit-handoff.md#m1)).
   - `T2` (`VID-44`): **قرار المستخدم:** مصغرات الشريط إطارات مفتاحية، ولا جمع في جلسة واحدة ([T2](perf-audit-handoff.md#t2)).
   - `V3`: **قرار المستخدم:** النسخة المطبّعة تعيش طوال جلسة المحرر ([V3](perf-audit-handoff.md#v3)).
   - `C3`/`D-END` و`D-RAM`/`D-GL`/`D-ML`/`D-CPU`: بنود موقوفة على قياس الهاتف الحقيقي.
   - إغلاق `IMG-05` و`IMG-11` و`IMG-29` بقرار المستخدم.
2. **مقايضات مقصودة في التنفيذ (تحليلنا):**
   - **`L1` — إبقاء `_precomputed` أثناء `paused`:** **قرار المستخدم:** يبقى إن كان 10 MB أو أقل، ويُحرَّر إن كان أكبر ([L1](perf-audit-handoff.md#l1)).
   - **`V2` — عدم خصم `sbgp`/`csgm` في `inspect` بينما يُخصم في `edit`:** يسمح بفتح ومعاينة/تحويل فيديوهات طويلة جدًا تتجاوز سقف القص بلا إعادة ترميز (`8M` صف)، لكنه يفتح المحرر لفيديو قد يرفضه `edit` لاحقًا بـ`TooLarge`. **قرار المستخدم:** عيب ([VID-48](14-ISSUES.md#vid-48--p2--حد-القص-بلا-إعادة-ترميز-يُعرف-بعد-التعديل-لا-عند-الفتح-v2)): يعدّ `inspect` كما يعدّ `edit`، ورسالة واضحة بنص المستخدم.
   - **`G2` — إعادة تشغيل بلاطات `HeicTilesNative` عند فشل نسخ الميتاداتا بعد نجاحها:** مسار فشل نادر وموثّق في `IMG-67`. **سأل المستخدم عن سببه وحله النظيف**؛ الجواب والحل الذي وافق عليه في [G2](perf-audit-handoff.md#g2).
   - **`C3` — نوم `50 ms` كامل في `FfmpegRun._cancel` حتى لو انتهى FFmpeg خلال `1 ms`:** مقايضة بساطة مقابل التخلص من تسرب المستمعين؛ لا يسبب عطلًا. **قرار المستخدم:** مؤقت دوري ([C3](perf-audit-handoff.md#c3)).
   - **`R1` — فتح `BufWriter(1 MiB)` لكل مستوى هرم بالتوازي:** كلفة مؤقتة ~5–6 MiB فقط؛ مقايضة بسيطة (وسهل تقليصها بسطر واحد). **قرار المستخدم:** مقبول، لا يُغيَّر.
3. **حالات حدودية (قرار المستخدم: كلاهما خطأ):**
   - **صورة واحدة في `ImageCompressTask` و`StripMetadataTask` تُنفّذ `ResumableBatch`:** يتعارض مع نص [36-RESUME-RECOVERY](36-RESUME-RECOVERY.md) (الذي قصر «إيقاف» على الدفعات ذات أكثر من ملف، كما فُعل للفيديو)، **عيب:** لا «إيقاف» لملف واحد ([UI-68](14-ISSUES.md#ui-68--p2--صورة-واحدة-في-الضغط-وحذف-الميتاداتا-تُعرض-بزر-إيقاف-rev-22c)).
   - **دفعة كل عناصرها مفقودة (`expectedSaves == 0`):** `VideoBatchTask` يعيد `succeeded`، بينما `ImageCompressTask` و`StripMetadataTask` يعيدان `failed` (`canRetry == false`). **عيب:** الثلاث تنتهي «نجحت» مع قائمة «تعذّر العثور على» ([UI-69](14-ISSUES.md#ui-69--p2--دفعة-كل-ملفاتها-مفقودة-فشلت-في-الصور-ونجحت-في-الفيديو)).

---

## 4. إصلاحات بسيطة (سطر إلى سطرين) — **طُبّقت الـ15 جميعًا وتحوّلت اختباراتها إلى GREEN**

طُبّقت الإصلاحات الموضعية الـ15 أدناه (مع سطر إضافي `if (_cancelled) return;` في `VideoEditTask.run()` بعد `AssetEntity.fromId` رصده اختبار `REV-14` المحسّن). **تحوّلت كل الاختبارات الـ14 المقابلة إلى GREEN، وبُني `MainActivity.kt` بنجاح مع تقييد دوال `debug*` بـ`FLAG_DEBUGGABLE`:**

| # | البند | الملف | التغيير المطبّق | الحالة بعد التطبيق |
|---|---|---|---|---|
| 1 | `REV-01` | [image_crop_task.dart](../lib/features/image_ops/data/image_crop_task.dart) | حساب `giant` في `memoryEstimate` من الأبعاد المعروفة فقط مع `>` بدل `>=`. | **GREEN** |
| 2 | `REV-27` | [image_format_policy.dart](../lib/features/image_ops/domain/image_format_policy.dart) | في `isGiant`: فحص `width > 0 && height > 0` واستعمال `plannedPixels(width, height) > giantPixels`. | **GREEN** |
| 3 | `REV-11` | [AppDelegate.swift](../ios/Runner/AppDelegate.swift) | تغيير `if force10Bit` إلى `if force10Bit || force8Bit` عند حذف `kCGImagePropertyDepth`. | **GREEN** (محاكي iOS 27.2) |
| 4 | `REV-14` | [video_edit_task.dart](../lib/features/video_ops/data/video_edit_task.dart) | إضافة `bool _registered = false;` قبل `videoEditCancel` + `if (_cancelled) return;` بعد `AssetEntity.fromId`. | **GREEN** |
| 5 | `REV-15` | [ffmpeg_runner.dart](../lib/features/video_ops/data/ffmpeg_runner.dart) | تغليف `await s.getReturnCode()` في `stillFrameTimes` بـ`try/catch` يعيد `false`. | **GREEN** |
| 6 | `REV-08` | [compress_screen.dart](../lib/features/image_ops/presentation/compress_screen.dart) | اشتراط `!(_debounce?.isActive ?? false)` قبل `_runEncode()` في فرع `_previews.end()`. | **GREEN** |
| 7 | `REV-17b` | [video_timeline.dart](../lib/features/video_ops/presentation/widgets/video_timeline.dart) | إضافة `if (!mounted) return;` داخل `catch (_)` في `_index` قبل تسجيل `MediaDiagnosticCode.exception`. | **GREEN** |
| 8 | `REV-17a` | [edit.rs](../native/darkvid/src/edit.rs) | التحقق من `media_rate_fraction == 0` بجانب `media_rate_integer == 1` في `edit_map`. | **GREEN** (DarkVid + Host) |
| 9 | `REV-24` | [tables.rs](../native/darkvid/src/tables.rs) | استعمال `checked_sub(1)` في `stsc` و`checked_add(...)` لإزاحات `co64`. | **GREEN** (×2) |
| 10 | `REV-23` | [region.rs](../native/darklib/src/engine/codec/region.rs) | فحص `MAX_DECODE_PIXELS` على `grid` في `open_grid` وإعادة `DarkError::TooLarge`. | **GREEN** |
| 11 | `REV-09a` | [avif_dav1d.rs](../native/darklib/src/engine/codec/avif_dav1d.rs) | فحص `MAX_DECODE_PIXELS` على `grid` داخل `is_damaged`. | **GREEN** |
| 12 | `REV-26` | [MainActivity.kt](../android/app/src/main/kotlin/app/naqaa/hayn/MainActivity.kt) | تقييد `debugVideoProbe` و`debugVideoEncoders` و`debugMediaRow` و`debugInjectInPlaceFailure` بشرط `FLAG_DEBUGGABLE`. | **Compile OK** (يحتاج فحص release يدويًا) |
| 13 | `REV-17c` | [InPlaceWriter.kt](../android/app/src/main/kotlin/app/naqaa/hayn/InPlaceWriter.kt) | رفض `if (expected <= 0L) return Outcome.Damaged(...)` في `restore`. | **GREEN** (محاكي Android API 35) |
| 14 | `REV-22c` | [tasks_screen.dart](../lib/features/tasks/presentation/tasks_screen.dart) | تغيير شرط زر «إيقاف» إلى `task is ResumableBatch && task.itemCount > 1`. | **GREEN** |
| 15 | `REV-28b` | [music_removal_task.dart](../lib/features/audio/data/music_removal_task.dart) | ضبط `irreversibleDone = true;` وحفظ `saved.id` في `outputAssetIds` فور نجاح `GallerySaver.saveVideo` قبل فحص `if (_cancelled)`. | **GREEN** |


### 4.1 المجموعة الأولى — أخطاء دفعات T1 وB1 وM2 (2026-12-20)

أُصلحت بعد فهم السبب، كلٌّ في المكان المسؤول عنه، وسُجلت في [14-ISSUES](14-ISSUES.md):

| البند | المعرّف في السجل | السبب الجذري | الإصلاح | الحالة |
|---|---|---|---|---|
| `REV-03` | VID-45 | قيمة 0 كانت تعني «لا HDR» و«لم يُقرأ شيء» معًا، وSPS لـH.264 لم يكن يُقرأ | قراءة VUI لـH.264 في DarkVid. القيمة 2 لتيار لا يصرّح بشيء، و0 لما لم يُقرأ ويذهب إلى FFprobe. Dolby Vision يُرفض للإطارات الثابتة | **GREEN** (Dart والجسر وRust) |
| `REV-04` | VID-46 | غياب قائمة التعديل لم يكن يتميز عن قائمة تبدأ من 0 | دون قائمة تعديل، أي وقت سالب يترك الفهرس لـFFprobe | **GREEN** (Rust والجسر) |
| `REV-05` | ANIM-17 | الإغلاق ينتظر الجلسات المسجلة لا العمليات الجارية | المصدر يسجل الفهرسة والقراءة، والإغلاق ينتظرهما ويُنفَّذ مرة واحدة | **GREEN** |
| `REV-13` | ANIM-18 | تخطي الإطار المتأخر يُفحص عند النبضة وحدها | الفك حين ينتهي يلحق بالساعة، وتُغلق الـcodecs بانتهاء التكرارات، و`play` لا يبدأ فكًا ثانيًا | **GREEN** |
| `REV-07` | ANIM-19 | الإلغاء لا يصل إلى اشتراك الترميز | الإلغاء يسلك طريق نفاد الذاكرة نفسه فيُلغى الاشتراك فورًا. تجميع WebP لم يُغيَّر، والسبب في السجل | **GREEN** |

**على الأجهزة الأربعة (2026-12-20):** محاكي iPhone 18 Pro، ومحاكي Android 15، وGalaxy S25 Edge، وiPhone 13 Pro. التفاصيل في كل بند من [14-ISSUES](14-ISSUES.md).
- [audit_group1_device_test.dart](../integration_test/audit_group1_device_test.dart): البنود الخمسة نجحت على كل جهاز، بملفات حقيقية وDarkLib وFFprobe وrav1e الحقيقية. عيناته من `tool/video_research/make_audit_fixtures.py`.
  - كشف أيضًا ثغرة في حارس FFprobe، وأُصلحت ضمن VID-45: قيمة الحاوية «غير محددة» كانت تُقرأ على أنها SDR.
  - وكشف أن FFprobe لا يتوقف عند الإلغاء ([VID-47](14-ISSUES.md)). أُصلح بقرار المستخدم: الفهرس يقرأ طوابع الحزم بلا فك، ونجح على الأجهزة الأربعة.
- **المجموعات القائمة المتأثرة:** نجحت كلها.

  | المجموعة | محاكي iOS | محاكي Android | Galaxy | iPhone |
  |---|---|---|---|---|
  | `animation_comparison_test` | 4/5 | 4/5 | 6/6 (profile) | 6/6 (profile) |
  | `photo_animation_test` | 13/13 | 13/13 | 15/15 (profile) | 15/15 (profile) |
  | `video_hdr_test` | نجح | نجح | نجح | نجح |
  | `animation_qa_test` (الفهرسة والاستخراج من 1080p60، والعرض، والإلغاء) | 4/4 | 4/4 | 4/4 | 4/4 |

  - الفشل الوحيد في المحاكيين ANIM-11: مهلة 3 دقائق يتجاوزها rav1e في نسخة debug، وهو قيد معروف. ونجح في profile على الهاتفين.
  - وفي `video_hdr_test` تخطى المحاكيان اختبار Main10 لغياب المرمّز العتادي، وعمل على الهاتفين.
  - واختبار «24 إطار AVIF» في `animation_qa_test` لم يُشغَّل: يتجاوز مهلته في debug دائمًا، ولا يمس هذه الإصلاحات.

اختبار الجسر `REV-03` كان يحاكي تيار PQ برد FFprobe مزيف على عينة لا يصرّح تيارها بشيء. بعد أن صار DarkVid يقرأ التيار، صار يستعمل عينة حقيقية `native/darkvid/tests/fixtures/avc_pq_no_colr.mp4`، ونيته كما هي.
---

## 5. ملفات الاختبارات (مجموعتان منفصلتان)

### 5.1 انحدارات `57c0385` GREEN ← `HEAD` RED (3 ملفات، 7 اختبارات)

شُغِّلت حرفيًا دون تعديل على نسخة نظيفة من `57c03850467d691ef0429da2a3029c36660379a0` وعلى `HEAD`؛ **كل اختبار نجح GREEN على `57c0385` وفشل RED على `HEAD`** بسبب الكسر الفعلي:

| البند | الملف | النتيجة على `57c0385` | النتيجة على `HEAD` |
|---|---|---|---|
| `REV-06` (`H2`) | [dev_audit_regressions.rs](../native/darklib/tests/dev_audit_regressions.rs) | **1 / 1 GREEN** | **RED** (`Malformed("HEIF: unreadable item")`) |
| `REV-02a` (`G1`) | [dev_audit_regressions_test.dart](../test/dev_audit_regressions_test.dart) | **GREEN** | **RED** (`Expected: null, Actual: <1>`) |
| `REV-08` (`C2`) | [dev_audit_regressions_test.dart](../test/dev_audit_regressions_test.dart) | **GREEN** | **RED** (`Actual: [80, 40]` قبل انقضاء `350 ms`) |
| `REV-17b` (`T1/T2`) | [dev_audit_regressions_test.dart](../test/dev_audit_regressions_test.dart) | **GREEN** | **RED** (`MediaDiagnostic:ffmpeg.probe.exception`) |
| `REV-03` (`T1`) | [dev_audit_regressions_host_test.dart](../test_native/dev_audit_regressions_host_test.dart) | **GREEN** | **RED** (أعاد `StillFrameSource` بدل `UnsupportedError`) |
| `REV-04` (`T1`) | [dev_audit_regressions_host_test.dart](../test_native/dev_audit_regressions_host_test.dart) | **GREEN** | **RED** (`Expected: <90>, Actual: <89>`) |
| `REV-17a` (`T1`) | [dev_audit_regressions_host_test.dart](../test_native/dev_audit_regressions_host_test.dart) | **GREEN** | **RED** (`Expected: <22222>, Actual: <33333>`) |

```sh
cargo test --manifest-path native/darklib/Cargo.toml --locked --test dev_audit_regressions
source ~/.config/hayn-development.zsh && flutter test --no-pub test/dev_audit_regressions_test.dart --reporter expanded --timeout 15s
cargo build --manifest-path native/darklib/Cargo.toml --locked
source ~/.config/hayn-development.zsh && flutter test --no-pub test_native/dev_audit_regressions_host_test.dart --dart-define=DARKLIB_TEST_LIBRARY=$PWD/native/darklib/target/debug/libdarklib.dylib --reporter expanded --timeout 15s
```

### 5.2 اختبارات عيوب سابقة / فجوات متبقية وحارس iOS (5 ملفات، 27 اختبار RED + 1 حارس GREEN)

حُفظت منفصلةً حتى لا تختلط بإثبات انحدار `57c0385 → HEAD`، وتبقى جاهزة لاستعمالها عند الإصلاح. رُفعت اختبارات `REV-01` و`REV-12` و`REV-14` و`REV-27` لقياس الأثر الفعلي عبر `HeavyWork` و`TaskRunner` و`ImageFormatPolicy.resolve`، وأُضيف اختبار MediaStore حقيقي لـ`REV-17c`:

1. **`DarkLib` (4 / 4 RED — `REV-09` ×2، `REV-10`، `REV-23`):** [dev_audit_defects.rs](../native/darklib/tests/dev_audit_defects.rs)
   ```sh
   cargo test --manifest-path native/darklib/Cargo.toml --locked --test dev_audit_defects
   ```
2. **`DarkVid` (4 / 4 RED — `REV-04`، `REV-17a`، `REV-24` ×2):** [dev_audit_defects.rs](../native/darkvid/tests/dev_audit_defects.rs)
   ```sh
   cargo test --manifest-path native/darkvid/Cargo.toml --locked --test dev_audit_defects
   ```
3. **Flutter / Dart (18 / 18 RED — `REV-01`، `REV-02b`، `REV-03`، `REV-05`، `REV-07`، `REV-12`، `REV-13`، `REV-14`، `REV-15`، `REV-19`، `REV-20`، `REV-21`، `REV-22a/b/c`، `REV-25`، `REV-27`، `REV-28b`):** [dev_audit_defects_test.dart](../test/dev_audit_defects_test.dart)
   ```sh
   source ~/.config/hayn-development.zsh && flutter test --no-pub test/dev_audit_defects_test.dart --reporter expanded --timeout 15s
   ```
4. **محاكي Android MediaStore (`REV-17c` — 1 / 1 RED على `Pixel_API_35_arm64`):** [dev_audit_android_defects_test.dart](../integration_test/dev_audit_android_defects_test.dart)
   ```sh
   source ~/.config/hayn-development.zsh && flutter test --no-pub integration_test/dev_audit_android_defects_test.dart -d emulator-5554 --reporter expanded
   ```
   *(أعاد `InPlaceStatus.restored` فعليًا بعد الكتابة فوق الصورة الأصلية بملف `0` بايت.)*
5. **حارس iOS (`REV-11` — 1 / 1 GREEN على محاكي iOS 27.2):** [dev_audit_ios_guard_test.dart](../integration_test/dev_audit_ios_guard_test.dart)
   ```sh
   source ~/.config/hayn-development.zsh && bash tool/test_ios_preservation.sh integration_test/dev_audit_ios_guard_test.dart
   ```

### 5.3 نتائج التشغيل بعد تطبيق الإصلاحات الـ15

- `DarkVid` (`dev_audit_defects.rs`): **3 passed** (`REV-17a`، `REV-24` ×2) / **1 failed** (`REV-04`)؛ الاختبارات القائمة **53 / 53** ناجحة (`lib` 29 + `edit` 18 + `fragments` 3 + `large` 3)؛ `fmt`/`clippy -D warnings`/`MSRV 1.88` نظيفة.
- `DarkLib` (`dev_audit_defects.rs`): **2 passed** (`REV-09a`، `REV-23`) / **2 failed** (`REV-09b`، `REV-10`)؛ اختبارات `lib` القائمة **159 / 159** ناجحة؛ `fmt`/`clippy -D warnings`/`MSRV 1.88` نظيفة.
- الجسر الحقيقي على الماك: `darklib_host_test.dart` **22 / 22** ناجحة؛ `dev_audit_regressions_host_test.dart` **1 passed** (`REV-17a`) / **2 failed** (`REV-03`، `REV-04`).
- Flutter (`dev_audit_regressions_test.dart`): **2 passed** (`REV-08`، `REV-17b`) / **1 failed** (`REV-02a`).
- Flutter (`dev_audit_defects_test.dart`): **6 passed** (`REV-01`، `REV-14`، `REV-15`، `REV-22c`، `REV-27`، `REV-28b`) / **12 failed** (البنود الأكبر غير المشمولة في الـ15).
- الاختبارات القائمة المتأثرة (9 ملفات): **94 / 94** ناجحة، و`video_edit_cancel_test.dart` أُعيد بعد تعديل `REV-14` ونجح **3 / 3**؛ `flutter analyze`: **0 أخطاء و0 تحذيرات** (`info` فقط لتقادم `material.dart` وبعض `unnecessary_import` السابقة).
- Android: `:app:compileDebugKotlin` **نجح**؛ `dev_audit_android_defects_test.dart` (`REV-17c`) **1 / 1 GREEN** على محاكي `Pixel_API_35_arm64`.
- iOS: `dev_audit_ios_guard_test.dart` (`REV-11`) **1 / 1 GREEN** على محاكي iOS 27.2.

### 5.4 المجموعة الثانية (2026-12-22)

أُصلحت `REV-06` و`REV-10` و`REV-09` و`REV-02` و`REV-12`، وتفاصيلها في [14-ISSUES](14-ISSUES.md): IMG-70 وIMG-71 وIMG-72 وIMG-73.

- `DarkLib`: كل اختبارات `cargo test --locked` ناجحة مع العينات (30 مجموعة، منها ترسانة AVIF 4/4 و`dev_audit_defects.rs` كاملًا)؛ `fmt` و`clippy -D warnings` نظيفان.
- `DarkVid`: كل الاختبارات ناجحة؛ `fmt` و`clippy` نظيفان.
- الجسر الحقيقي: `dev_audit_regressions_host_test.dart` **6 / 6** (ومنها `REV-03` و`REV-04` و`REV-17a` بعد إضافة `packets` إلى بيانات FFprobe الوهمية التي كسرها VID-47)، و`darklib_host_test.dart` **22 / 22**.
- Flutter: `REV-02a` و`REV-02b` و`REV-12` و`REV-22c` ناجحة. الباقي من `dev_audit_defects_test.dart` ستة بنود المجموعة الثالثة: `REV-19` و`REV-20` و`REV-21` و`REV-22a` و`REV-22b` و`REV-25`. والمجموعة الكاملة 626 ناجحة و6 فاشلة هي هذه.
- `hdr_plan_test.dart` كان يثبت قراءة Dart لأبعاد GIF وBMP وTIFF، وهي ما أزالته `REV-02`؛ صار يثبت أن ما لا تعطيه DarkLib يبقى مجهولًا، والقراءة نفسها في اختبار الجسر الحقيقي.

### 5.5 المجموعة الثالثة (2026-12-22)

أُصلحت `REV-19` و`REV-20` و`REV-21` و`REV-22` و`REV-25`، وتفاصيلها وقرارات المستخدم في [14-ISSUES](14-ISSUES.md): EDIT-18 وRUN-18 وRUN-19 وUI-70 وVID-52. الجزء (4) من `REV-21` لم يثبت عيبًا.

- Flutter: المجموعة كاملة **650 / 650**؛ لا اختبار فاشل باقٍ في `dev_audit_defects_test.dart`. و`flutter analyze` بلا أخطاء أو تحذيرات.
- الأجهزة: `batch_resume_device_test.dart` (الدفعات والسباقات) على Galaxy S25 Edge وiPhone 13 Pro ومحاكيي iOS 27.2 وAndroid 15؛ و`audio_close_test.dart` على الثلاثة الأولى؛ ونافذة الحذف الحقيقية على محاكي iOS.

### 5.6 الدفعة الأخيرة (2026-12-23)

لا بند مفتوح باقٍ من هذه المراجعة.

- **`REV-28a`:** أُصلح، [VID-56](14-ISSUES.md).
- **`REV-26`:** أُثبت على نسخة release لـAndroid على المحاكي: `debugInjectInPlaceFailure` و`debugMediaRow` و`debugVideoProbe` و`debugVideoEncoders` و`debugMusicHooks` كلها تُرفض، والقناة نفسها تجيب عن `memoryInfo`.
- **`REV-18`: لم يثبت، ولم يُغيَّر الكود.** على محاكي iOS 27.2 كتب المحرك على قرص يمتلئ فعلًا: مقطع 30 ثانية يمتلئ القرص أثناءه، ثم مقطعا ثانية وثانيتين بمساحة 24 و16 و12 و8 و4 و0 كيلوبايت. نجح أقصرها حيث وسعته المساحة، وكل ما سواه رجع بخطأ `process`، بلا تعليق ولا انهيار، والمحرك عمل بعده.
- **`REV-16`:** أُقفل بقرار المستخدم. أخطاء فك الصوت تصل من `dequeueInputBuffer` و`dequeueOutputBuffer`، وهما داخل الغلاف؛ والباقي لم يُشاهَد.
- **`REV-17d`:** أُقفل بقرار المستخدم. يحتاج مهمة تبدأ قبل تنظيف الإقلاع بأجزاء من الثانية.

### بنود أصلية (Swift / Kotlin / نظام ملفات) تحتاج تحققًا يدويًا أو أصليًا عند الإصلاح (سجل سابق، أُقفل كله في §5.6)
- **`REV-18` (`MusicRemoverNative.swift`):** اختبار على iOS لحالة فشل `AVAssetWriter` أثناء الكتابة (امتلاء قرص/خطأ كاتب) للتأكد من عدم التعليق أو انهيار `NSInternalInconsistencyException` وإغلاق `reader`/`writer` عبر `defer`، مع عينة `CMBlockBuffer` غير متصلة لاختبار `lengthAtOffset`.
- **`REV-16` (`MusicRemover.kt`):** توسيع `integration_test/music_resources_test.dart` بحقن فشل في `getOutputBuffer`/`outputFormat` (يجب أن يرجع `source`) وفشل `out.flush()` في `StreamingWavWriter.finish()` (يجب أن يسجل `closed("wav")` ويحافظ على الاستثناء الأصلي).
- **`REV-26` (`MainActivity.kt`):** بناء release لـAndroid ومحاولة استدعاء `debugInjectInPlaceFailure` على قناة `hayn/metadata` والتأكد من رفضه.
- **`REV-17d` (`AppTempCleanup`):** اختبار على Android يضبط `mtime` في نفس tick أو ينشئ مجلدًا قبل `getTemporaryDirectory()` للتأكد من عدم حذف مجلد حي.
- **`REV-28a` (`MusicRemovalTask`):** اختبار مزج فيديو MKV يحتوي على ترجمة SRT/ASS إلى `.mp4` والتأكد من عدم فشل العملية بسبب `-c:s copy`.

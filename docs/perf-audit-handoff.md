# Hayn — تسليم تدقيق أداء الميديا واستهلاك الموارد

## Atomic Work Packets & Coupling Map

اختر حزمة واحدة من العمود الثاني للجلسة. استعمل الشروط العامة واختبارات الحزمة عند التسليم. يحيل العمود الأول إلى ترقيم **تفاصيل** التدقيق السابق، بما فيه البندان اللذان غابا عن جدول الملخص. الرمز S يخص تزامن العمال والحرارة. ابدأ بسلسلة الاستدعاء عند الرمز، وأعد التحقق من الفرع الفعلي على المنصة المعنية. المسارات من جذر المشروع والأرقام تلميحات لمواضع القراءة فقط.

| بند التدقيق | الحزم القابلة للتسليم منفردة | التداخل وحدود الترتيب |
|---|---|---|
| P0-01 | [H1](#h1) سجلات iloc، [H2](#h2) تجميع النطاقات | كلاهما في isobmff.rs، مستقلان في الاختبار. يشتركان مع D1 في مدخلات AVIF |
| P0-02 | [V1](#v1) صناديق الفيلم، [V2](#v2) جداول العينات | V1 مستقل. V2 يشترك مع T1 وC1 في DarkVid. لا تنقل بناء الجدول الموسّع إلى الواجهة |
| P0-03 | [D1](#d1) حد فك AV1 | مستقل عن H1 وH2. راجع R1 وA2 بعد تغيير واجهة فك الصفوف |
| P0-04 | [G1](#g1) الحجم المجهول، [G2](#g2) سقوط HEIC، [G3](#g3) الحجز عبر المراحل | G1 وG2 مستقلان بالسياسة الحالية. G3 يقسم حسب المورد والمسار كما أدناه. يتداخل مع B1 وT1 وM1 وS1 |
| P1-01 | [B1](#b1) ذاكرة المقارنة، [B2](#b2) تحرير الأزواج الجزئية | ملف واحد. B2 معزول ويمكن إغلاقه أولًا |
| P1-02 | [T1](#t1) فهرس الوقت، [T2](#t2) المصغرات | يمكن فك انتظار المصغرات قبل تغيير الفهرس. يشتركان مع C3 في ffmpeg_runner.dart |
| P1-03 | [M1](#m1) تجهيز الإطارات، [M2](#m2) تجميع WebP، [M3](#m3) ألفا AVIF | M1 وM2 مستقلان عبر عقد الملفات الحالي. M3 موقوف عند عقد العينات |
| P1-04 | [A1](#a1) كلفة AVIF الثابت، [A2](#a2) عمال التحويل، [A3](#a3) ترميز التسلسل | A1 يتداخل مع G1 وP1، A2 مع D1 وS1، A3 مع M1 وM3 |
| P1-05 | [Q1](#q1) فيديو Android، [Q2](#q2) فيديو iOS | مستقلان، يشتركان في اختبارات المقاس والتوقيت فقط |
| P1-06 | [U1](#u1) نقل بلاطات الصورة | مستقل عن Q1 وQ2. يشترك مع P3 في ملكية الصورة ومع F2 في FRB |
| P1-07 | [C1](#c1) قص الفيديو، [C2](#c2) معاينة الصورة، [C3](#c3) إلغاء FFmpeg | مستقلة باختلاف المنتج. C1 يتداخل مع V2، C2 مع G3 وL1، C3 مع T1 وN1 وV3 |
| P1-08 | [N1](#n1) ترميز الصوت، [N2](#n2) التهيئة، [N3](#n3) إعادة المحاولة، [N4](#n4) ملفات النتيجة | N2 معزول في Kotlin. N1 وN3 وN4 تتشارك MusicRemovalTask. احفظ عقد cleanAudioPath |
| P2-01 | [F1](#f1) تكرار الفحص، [F2](#f2) نقل الملف | F1 معزول. F2 يشترك مع H2 وG3 في التنظيف، ومع U1 في الجسر |
| P2-02 | [R1](#r1) هرم العرض، [R2](#r2) فشل تفريغ الملف | R2 معزول. تتشارك الحزمتان PyramidWriter |
| P2-03 | [P1](#p1) الدمج، [P2](#p2) القص، [P3](#p3) إنهاء الرفع، [P4](#p4) جسر AVIF | كل مسار مستقل. لا تجمع تغييرات ImageEncoder في دفعة واحدة |
| P2-04 | [L1](#l1) مراجع سجل المهام | معزول عن آلية جدولة المهام. راجع C2 وP3 عند تغيير عمر البيانات |
| P2-05 | [V3](#v3) إعادة التغليف، [V4](#v4) بقايا التطبيع | V4 معزول. V3 يتداخل مع C3 وG3 وملكية VideoSource |
| P2-06 | [W1](#w1) استعادة النسخة | معزول في InPlaceWriter ويمس اختبار الاسترداد فقط |
| التزامن | [S1](#s1) المعالج والحرارة | قياس مستقل يسبق أي ضبط مشترك للعمال |

**التبعيات الصلبة** تخص النتيجة التالية فقط. كل صف بلا شرط يمكن بدء اختباره وإصلاحه بمعزل عن بقية الحزم.

- اعتماد فهرس DarkVid في T1 مشروط بإثبات حدود V2 إن أعاد استعمال جداولها الموسّعة. يمكن حذف الانتظار أو وقف الفحص القديم باستقلال.
- دمج حجز طويل العمر في B1 أو R1 مشروط بعقد حجز وإفراج G3. يمكن فرض حد محلي واختباره قبله. إنهاء حجز منتج منفصل عن تدفق Dart مشروط بإثبات توقفه في C1 أو C3 بحسب المنتج.
- حذف ملف أو تحرير ذاكرة مشتركة يتطلب انتهاء آخر قارئ وكاتب. عند دمج P3 مع U1 ثبّت مالك الناتج بعد انتهاء الاستدلال أولًا. لا يتطلب أيٌّ منهما دمج الآخر.
- إسقاط مسار الألفا في M3 مشروط بتسوية عقد ANIM-11 وإثبات قابلية التشغيل. تغيير توازي A2 أو A3 على مستوى العملية يتطلب قياس S1. بقية الشروط في الجدول التالي.

**طريقة إغلاق الحزمة.** راجع [CLAUDE.md](../CLAUDE.md) و[الاستلام](16-HANDOFF.md) و[العيوب](14-ISSUES.md) و[قواعد العمل](../.claude/rules/workflow.md) وفروع المسار. لا تعِد فتح عيب مغلق بسبب وصف تاريخي. سجّل قبل/بعد لنفس المدخل مع اسم المحرك والمسار الأساسي أو البديل، الاختبار الذي كشف السبب، ونتيجة كل منصة. طبّق بوابات المشروع بحسب التغيير، وسجّل المؤجل في [17-TODO](17-TODO.md) وأعمال iOS من لينكس في [21-MAC-TASKS](21-MAC-TASKS.md). استخدم [runner المحاكي](../tool/test_ios_preservation.sh) ومكتبة اختبار معزولة. يلزم طلب صريح قبل التثبيت على هاتف. لا تعدّل الروابط المولّدة يدويًا.

**ثوابت مشتركة.** [عقد DarkLib](10-DARKLIB.md) و[بحث HDR](11-HDR-RESEARCH.md) و[الفيديو](27-VIDEO-RESEARCH.md) و[الاستكمال](36-RESUME-RECOVERY.md) حاكمة. تبقى سياسة الصور في DarkLib والفيديو في DarkVid. احتفظ بالأصل حتى التحقق، وباتجاه العرض والأبعاد واللون وعلاقات العناصر. طبّق قرار HDR والشفافية الحالي، ورفض إزالة الخصوصية الفاشلة. افصل قابلية المعاينة عن مطابقة الحفظ. للمهمة نهاية واحدة، ولا يعني إغلاق البث نجاحها. افحص الناتج المحفوظ بقارئ مستقل عند مساس التغيير بمحتواه. استعمل [ترسانة AVIF](../tool/test_avif_arsenal.sh) عند تغيير فكّه أو عرضه أو ضغطه.

## Unverified Risks & Profiling Gates

**معنى الأدلة.** `[Verified]` مسار أو ملكية أو تخصيص ظاهر في المصدر. `[Measured]` تجربة سابقة موصوفة مع نطاقها. `[Calculated]` حجم منطقي مشتق من التمثيل. لا توجد قياسات جديدة في هذا التسليم. لا تجمع تخصيصات مراحل متعاقبة في ذروة واحدة. كل شروط القبول أدناه اختبارات مطلوبة، ولم تُنفّذ ضمن التدقيق.

**بوابات الهاتف.** «موقوف» يمنع اختيار التعديل المعتمد على فرضية الجهاز حتى تسجيل خط أساس لها. «إغلاق» يسمح بإصلاح السبب المثبت واختباره محليًا، ويؤجل ادعاء أثره على الجهاز. يمكن إغلاق إصلاح منطقي مستقل مع إبقاء بند قياسه مفتوحًا.

| بوابة | المجهول | القرار ودليل رفع القيد |
|---|---|---|
| D-RAM | ذروة rav1e ومخازن المراجع والمخصّص مع الشفافية والعمق والتداخل، وسلوك ImageIO الإقليمي حسب النظام | موقوف ضبط معاملات A1 وA3 وG2 وG3. قِس ذاكرة العملية وذروة التخصيص الحي في عملية جديدة لكل حالة، صورة معتمة/شفافة 8 و10 بت ومهمة/مهمتان، ونجاح/فشل البلاطات. لا تؤخر حد D1 أو منع السقوط غير المحجوز |
| D-GL | مزامنة GL، النسخ الفعلي في LiteRT، إمكان تبادل الأسطح، بقاء موارد GPU، عدد جلسات MediaCodec وذاكرة المورّد | موقوف اختيار نقل Q1 وU1 على Android وسقف جلسات G3. تتبع Perfetto وتوقيت GPU وانتظار العامل ومخازن الرسوم مع GPU وCPU، وNPU حيث يدعمه رفع الصور. راقب فشل التهيئة والإلغاء ثم إعادة الفتح |
| D-ML | إقامة Core ML وذاكرة ANE والنسخ داخل Core Video وتحريرها | موقوف اختيار نقل Q2 وU1 على iOS. قِس Instruments وCore ML وVM Tracker لكل مرحلة ثم بعد الإلغاء وإعادة التشغيل. اختيار ANE لعينة لا يثبت كلفة التصدير الكامل. راجع [T-25](17-TODO.md#L50) |
| D-UI | عمر مخازن Dart وFlutter Engine وGPU وتحرير مفاتيح flutter_avif | إغلاق B1 وB2 وL1 وP1–P4. قارن عدادات acquire/dispose ومفاتيح decoder ولقطات heap وموارد الرسوم بعد الخروج المتكرر. عداد المشغلات وحده لا يرى فشل الإنشاء |
| D-FFI | تعليمات SSE الناتجة في release، دمج النسخ وكلفة التسلسل على isolate الواجهة | موقوف استبدال آلية النقل العامة في F2 أو U1 اعتمادًا على بطء حلقة البايت. افحص أثر arm64 في release وتوقيت كل عبور وحجم payload وعدد النسخ الحية. حذف الفحص المكرر ونسخة Dart الصريحة مستقل |
| D-END | وصول FFmpeg completion بعد إلغاء مبكر، وحالة الجلسة عند انقطاع الجسر، وترتيب تحرير Media3 وAVFoundation | موقوف اعتماد بديل للـcallback أو مهلة للتحرير في C3 وV3. اختبر بدءًا مؤجلًا، إلغاءين، رفض الإلغاء، امتلاء القرص، الخلفية وغياب callback محقونًا. أثبت آخر كتابة وحالة المنتج قبل حذف الملف. إغلاق C1 وT1 وN1 يحتاج تتبعًا فعليًا عند الجسر |
| D-OS | وصول callbacks عند توقف AVAssetWriter عن قبول البيانات، وعمر codec وملفات النظام بعد الفشل | موقوف تشخيص تعليق نظامي. في `ios/Runner/AppDelegate.swift` راقب `VideoCompressorNative.run` و`Job.cancel` و`group.notify` (~3333). في `ios/Runner/MusicRemoverNative.swift` راقب `processStreaming.appendSamplesToWriter` و`finishSem.wait`. سجّل انتقال writer للفشل وعدد enter/leave وعودة الإلغاء عند ضغط القرص. لا تفترض أن callback سيغيب أو سيصل |
| D-CPU | تردد الأنوية وهجرتها، تنافس العمال، استهلاك الطاقة وهبوط الأداء بمرور الوقت | موقوف ضبط S1 وحصص العمال في A2 وA3. قارن منفردًا ومتداخلًا من بداية باردة حتى حالة حرارية مستقرة ثم أثناء التعافي. سجّل runnable threads وCPU time ووقت الإطار p95 والطاقة لكل صورة/ثانية ميديا ومعدل المعالجة الفعلي |

**بروتوكول المقارنة.** ثبّت بصمة المدخل وإصدار النظام والجهاز والبناء والجودة والعمق والمحرك. افصل التحضير والترميز والتغليف والتحقق والحفظ. في [اختبارات الأداء](18-PERFORMANCE.md) استخدم هواتف فعلية وprofile أو release وبدايات متطابقة. قِس ذروة RSS وفارقها عن خط الأساس مع حجم الذاكرة الحية، Java heap على Android وphysical footprint على iOS، وأقصى تخزين مؤقت وعدد المقابض والكتابات بعد الإلغاء. اذكر فترة أخذ العينات. قارن وسيط تشغيلات مكررة ونطاقها. لا تنسب تحسنًا داخل تشتت خط الأساس أو مع تغيّر جودة الناتج. عند اختبار الحدود استخدم ميزانية مصغّرة وعدادات تخصيص قبل اختبار الجهاز، وتجنب تعمّد إسقاط العملية.

### مرجع التبعيات المستخدم في السلاسل

المسارات التالية نسبية إلى جذر الحزمة المذكورة. طابقها مع [Cargo.lock](../native/darklib/Cargo.lock) و[Cargo.toml](../native/darklib/Cargo.toml) و[pubspec.lock](../pubspec.lock) و[Gradle](../android/app/build.gradle.kts) قبل الاعتماد عليها في جلسة لاحقة.

- **RD** — `rav1d 1.1.1` من `https://github.com/memorysafety/rav1d` عند `1cdd04065421c51acf1900a5fbb03dcd4da344ed`. `src/lib.rs`، `Rav1dSettings::default` و`rav1d_open`، و`src/obu.rs`، `parse_obus`. فعّل المشروع asm لـaarch64. لا تستنتج سرعة الهاتف من x86.
- **RE** — `ravif 0.11.3/src/av1encoder.rs`، `Encoder::encode_rgba` و`encode_raw_planes` و`init_frame_3` و`encode_to_av1`. `rav1e 0.6.6/src/api/config/mod.rs`، `Config::with_threads/new_context`، و`src/api/context.rs`، `Context::new_frame`. `rayon 1.12.0`. تميّز سلسلة الفيديو المتحرك التي تستدعي rav1e مباشرة عن ravif للثابت.
- **FB** — `flutter_rust_bridge 2.12.0` على الجانبين. `lib/src/rust/frb_generated.dart` و`native/darklib/src/frb_generated.rs` داخل Hayn. في حزمة Dart، `lib/src/third_party/flutter_foundation_serialization/write_buffer.dart`، `WriteBuffer.putUint8List/_append`. في crate، `src/thread_pool/io.rs`، `SimpleThreadPool::execute`.
- **FF** — `ffmpeg_kit_flutter_new_min 3.6.2`، FFmpeg 8.1.2 حسب الحزمة. `lib/ffprobe_kit.dart`، `FFprobeKit.executeWithArgumentsAsync` و`lib/ffmpeg_kit.dart`، `FFmpegKit.executeWithArgumentsAsync/cancel`. سجّل إصدار المحرك المحمّل عند القياس.
- **منصات** — `androidx.media3:media3-transformer` و`media3-effect` بالإصدار 1.9.2، `com.google.ai.edge.litert:litert` و`litert-gpu` بالإصدار 2.3.2. `flutter_avif 3.1.0`، `photo_manager 3.9.0`، `flutter_image_compress 2.4.0`، Dart `image 4.8.0`، Rust `image 0.25.10`، `libwebp-sys 0.9.6`، `mozjpeg-sys 2.2.3`. لا تغيّر التثبيت ضمن إصلاح أداء موضعي.

## Self-Audit Warnings

- **V2 وD1 وH1 وH2.** ثبت غياب الحواجز المحددة. لم تُعَد على هاتف حالة قتل العملية أو أقصى ملف يقبله كل محلل. تحقق من وصول الملف عبر المستدعي الفعلي ومن رفضه قبل التخصيص. سعة Vec والذاكرة المقيمة قياسان مختلفان.
- **T1.** الرقم التاريخي يقيس `StillFrameSource.open` بما فيه فتح المصدر. عزل مدة FFprobe وJSON وانتظار المصغرات يحتاج علامات زمنية مستقلة. لا تضرب رقم 1800 إطار خطيًا لتقدير ساعة.
- **A1 وA3.** قياسات ANIM-11 تغطي معاينة كاملة. قياسات ANIM-12 تخص المرمّز منفردًا. لا تنسب الزمن كله إلى rav1e ولا تستخدم قياسات flutter_avif القديمة لإعادة فتح ANIM-11. إعادة الاختبار مطلوبة قبل تغيير معاملات الذاكرة.
- **M3 وN1.** إسقاط مسار ألفا معتم يغيّر عقد عدد المسارات وبصمات العينات والتقدم. وملف M4A المستقل مستهلك في `integration_test/ui_followup_test.dart` (~707) رغم أن مشغّل الفيديو يفتح MP4. لا تحذف أيًا منهما لمجرد عدم ظهوره في واجهة بعينها.
- **C1–C3 وN4 وV3.** الفجوة في الملكية مثبتة في المواضع المحددة، وترتيب حدوث السباق فعليًا يحتاج حواجز اختبار. ميّز طلب الإلغاء وانتهاء الاشتراك وإغلاق المنتج وآخر كتابة. نجاح اختبارات RUN-03 السابقة لا يحسم غياب callback. لا تعمّم سباق DarkVid على كل منتج.
- **B2 وL1 وN2 وR2.** غياب تحرير صريح أو بقاء مرجع قابل للوصول لا يثبت تسريبًا أبديًا. فرّق بين كائن حي، ذاكرة احتفظ بها المخصّص، وملف يمسحه التشغيل التالي. اختبر عودة الملكية مباشرة.
- **G3 وQ1 وQ2 وU1 وF2 وS1.** التزامن الممكن وحجم التمثيلات معلومَان. زمن التوقف، عدد نسخ المشغّل، التردد وسبب بطء الهاتف غير معزولة. لا تستخدم جمع الأحجام لاستنتاج عرض حزمة DRAM أو حدّ الجهاز.
- **P1–P4 وG2 وW1.** أثبت وقوع الفرع البديل والمحرّك المختار قبل القياس. قد يكون PNG ناتجًا مطلوبًا أو أصلًا يعاد استخدامه عبر تغييرات الإعدادات. لا تعتبر كل PNG وسيطًا زائدًا، ولا تُسقط سلامة الاستعادة لتقليل الذاكرة.

## حزم التنفيذ

<a id="h1"></a>

### H1 · P0-01 · توسّع سجلات iloc

- **الحالة (2026-12-18)** — تُحقق منه في الكود وأُصلح: [IMG-58](14-ISSUES.md#img-58--p0--ملف-heifavif-مصنوع-يحجز-ذاكرة-بلا-حد-عند-قراءة-عناصره-h1-h2).

- **المسار** — `lib/features/image_ops/data/strip_metadata_task.dart`، `StripMetadataTask.run` → `lib/core/darklib/darklib.dart`، `DarkLibCore.stripMetadata` → `native/darklib/src/api/metadata.rs`، `strip_metadata` → `native/darklib/src/engine/metadata/mod.rs`، `strip` → `native/darklib/src/engine/metadata/isobmff.rs`، `strip_inner → strip_compact/strip_in_place → parse_iloc → read_uint` (~1470).
- **الدليل** — [Verified] فحص عدد السجلات يحدّ الحد الأدنى لحجم المدخل. عند `ext_bytes == 0` يتجاوز فحص عدد النطاقات، ويعيد `read_uint` صفرًا دون تقدم، ومع ذلك تدفع الحلقة `Extent` لكل نطاق. `min(64)` يحكم الحجز الأولي فقط. [Calculated] حقلا u64 يستهلكان 16 بايتًا لكل سجل قبل سعة المتجه.
- **الثابت والنطاق** — حدّ تراكمي قبل التوسع مع تمثيل مضغوط أو رفض التخطيطات غير المدعومة. احتفظ بالحالات الصالحة ذات الحقل الضمني وباختلاف الإصدارات. لا تغيّر سياسة حذف ICC أو ترتيب fallback ولا تُرجع الأصل على أنه منظّف.
- **الإثبات** — اختبر في وحدة isobmff نسخ iloc ‏0 و1 و2، عرضًا صفريًا، عدة عناصر ضمن حد منفرد تتجاوز معًا حد الاختبار، وحقلًا مبتورًا. تحقّق بعدّ السجلات أن التخصيص لا يتجاوز الحد حتى في المحاولة الثانية. اختبر عينة صالحة عند الحد وبقاء العناصر غير الخاصة.

<a id="h2"></a>

### H2 · P0-01 · تجميع بايتات العناصر

- **الحالة (2026-12-18)** — تُحقق منه في الكود وأُصلح: [IMG-58](14-ISSUES.md#img-58--p0--ملف-heifavif-مصنوع-يحجز-ذاكرة-بلا-حد-عند-قراءة-عناصره-h1-h2).

- **المسار** — `native/darklib/src/engine/metadata/isobmff.rs`، `extract_inner → read_item` و`extract_item_av1 → read_item_by_id → read_item` للطريقة 0، أو حلقة `idat` للطريقة 1 (~372، 1577). راجع أيضًا مقارنة العناصر في `strip_compact`.
- **الدليل** — [Verified] التحقق من كل نطاق مستقل. يجمع `extend_from_slice` جميع الأطوال حتى عند تداخل النطاقات، بلا سقف لحجم الناتج المجمع.
- **الثابت والنطاق** — احسب المجموع بأمان قبل النسخ أو اقرأ تدريجيًا. طبّق ميزانية العنصر والعملية في كلا الفرعين. احفظ ترتيب النطاقات ومبدأ الإزاحة وحدود idat. لا تحظر كل تداخل بلا سند ولا تُضعف مقارنة البايتات المحتفظ بها.
- **الإثبات** — نطاقات متجاورة ومكررة ومتداخلة، مجموع عند الحد وفوقه، overflow في base + offset، ونطاق داخل الملف يتجاوز idat. ارفض الزائد قبل تخصيص الناتج. طابق البايتات لعناصر متعددة النطاقات وامنع تسليم ناتج جزئي.

<a id="v1"></a>

### V1 · P0-02 · مجموع الصناديق وعمق الشجرة

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [VID-34](14-ISSUES.md#vid-34--p0--رأس-mp4-مصنوع-تعشيق-وصناديق-بلا-حد-v1).

- **المسار** — `lib/features/video_ops/presentation/video_editor_screen.dart`، `_VideoEditorScreenState._load → rust.videoFacts` → `native/darklib/src/api/video.rs`، `video_facts` → `native/darkvid/src/edit.rs`، `inspect/edit → scan → movie` → `native/darkvid/src/boxes.rs`، `Node::parse_box → parse_one ↔ parse_all`.
- **الدليل** — [Verified] يحد `MAX_MOOV` كل uuid بـ256 MiB ويحتفظ `extra` بالجميع. تتكرر الحاويات الست المعروفة دون حد عمق أو مجموع عقد. تنسخ الأوراق payload.
- **الثابت والنطاق** — حدّد قبل القراءة والتكرار مجموع البايتات والعقد والعمق. احتفظ بالحقول المجهولة الصالحة وبالصناديق عريضة الحجم. لا تفرض حدًا مماثلًا على mdat ولا تعِد تصميم كاتب MP4.
- **الإثبات** — حد مصغّر مع عدة uuid يتجاوز مجموعها الحد، تعشيق عند الحد وفوقه، أوراق صغيرة كثيرة، وmoov مبتور. يجب رفض مبكر بلا panic أو خروج ملف ناجح. مرّر `native/darkvid/tests/edit.rs` و`native/darkvid/tests/large.rs` بما فيه co64.

<a id="v2"></a>

### V2 · P0-02 · جداول العينات

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [VID-35](14-ISSUES.md#vid-35--p0--جداول-العينات-فحص-الحقائق-يبني-صفًا-لكل-عينة-والحد-لكل-مسار-v2).

- **المسار** — `native/darklib/src/api/video.rs`، `video_facts` و`info_of` للفحص و`video_edit` للقص. في `native/darkvid/src/edit.rs`، `inspect/edit → read_tracks → tracks` → `native/darkvid/src/tables.rs`، `read/parse_csgm`، وللمجزأ `native/darkvid/src/fragments.rs`، `index → read_traf`.
- **الدليل** — [Verified] تفك `read` تشغيلات stts وstsz الثابتة إلى durs وsizes وctos ثم Sample وخرائط المجموعات. الحد لكل مسار. [Calculated] عند 20,736,000 عينة، مجموع حقول الصف 41 بايتًا قبل المحاذاة، والمصفوفات الثلاث 16 بايتًا للعينة. مجموع تمثيلاتها نحو 1.10 GiB بلا محاذاة أو مجموعات. هذا مجموع السعات المطلوبة، وقد تبقى صفحات غير مقيمة.
- **الثابت والنطاق** — افصل تجميع حقائق الفحص عن التوسع اللازم للتعديل. احجز تراكميًا عبر المسارات والمجموعات والمقاطع قبل أي توسع. احتفظ بـDTS وPTS وctts الموقّع وB-frames وقوائم التعديل ومدة الذيل ومواضع المزامنة. لا تغيّر اختيار القص أو الترميز.
- **الإثبات** — stts طويل مضغوط مع stsz ثابت، stsc غير متسق، عدة sbgp ومسارات وtrun تتجاوز معًا ميزانية مصغرة. افحص منع الحجز السابق للرفض. ثبّت أن الفحص المختصر لا يبني صفًا لكل عينة في ملف ثابت التوقيت، وطابق الحقائق وأزمنة العينات المحفوظة في `integration_test/video_timing_test.dart` و`integration_test/video_fragments_test.dart`.

<a id="d1"></a>

### D1 · P0-03 · حد AV1 قبل فك الصورة

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [IMG-59](14-ISSUES.md#img-59--p0--فك-av1-بلا-حد-قبل-حجز-الإطار-d1).

- **المسار** — `lib/features/image_ops/data/native_image_encoder.dart`، `NativeImageEncoder.refusesDamaged` خارج Android → `native/darklib/src/api/verify.rs`، `avif_damaged` → `native/darklib/src/engine/codec/mod.rs`، `avif_damaged` → `native/darklib/src/engine/codec/avif_dav1d.rs`، `is_damaged → item_damaged → decode_item_rows → decode_rendered_rows → decode_obus → decode_with_ctx → picture_rows`. يدخل التحويل من `decode_still` والعرض من R1.
- **الدليل** — [Verified] يملأ `decode_rendered_rows` قيمة extent عند غير `Render::Rgba8`. دونها يبقى حد RD صفرًا على 64 بت. يفحص `picture_rows` الحجم بعد `dav1d_get_picture`. فحص رأس الحاوية لا يقيّد الحجم المشفر وحده.
- **الثابت والنطاق** — ضع حدًا غير صفري قبل فتح السياق لكل عنصر ولون وألفا وبلاطة، مع سقف محافظ عند غياب أبعاد موثوقة. افحص تطابق المقاس بعد الفك حيث يلزم. احفظ الطبقة الأخيرة للصور التقدمية وPQ ورفض التلف وتحرير context/data/picture. لا تكتفِ بتقليل حد canvas.
- **الإثبات** — قارِن ispe صغيرًا مع حجم مشفر أكبر ضمن عينة مختبر صغيرة، وعكسهما، وغياب ispe لعنصر تابع، وبلاطة حدّية وألفا مستقلة. اثبت عبر إعداد RD وعدّ تخصيص الصور أن الرفض سبق تكوين الصورة الزائدة. شغّل `native/darklib/tests/damaged_avif.rs` و`native/darklib/tests/pq_avif.rs` وترسانة AVIF. لا تُسقط صورة سليمة متعددة الطبقات.

<a id="g1"></a>

### G1 · P0-04 · تقدير صفري للأبعاد المجهولة

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [IMG-64](14-ISSUES.md#img-64--p0--أبعاد-مجهولة-تُقدَّر-ذاكرتها-صفرًا-g1).

- **المسار** — `lib/features/image_ops/data/source_facts.dart`، `SourceInspector.inspect` → `lib/features/image_ops/domain/image_format_policy.dart`، `ImageFormatPolicy.isGiant` → `lib/features/image_ops/data/image_encoder.dart`، `ImageEncoder.encode/memoryEstimate` أو `lib/features/image_ops/data/image_crop_task.dart`، `ImageCropTask.crop/memoryEstimate/_crop` → `lib/core/isolates/heavy_work.dart`، `HeavyWork.run/grow`.
- **الدليل** — [Verified] يعيد التقديران صفرًا عند غياب أحد الضلعين. لا يعدّها `isGiant` عملاقة، ويتخطى سقوط القص طلب grow إذا غابت الأبعاد. نجاح مفك المنصة لاحقًا يعتمد على الملف.
- **الثابت والنطاق** — استعد القياس من رأس موثوق محدود أو ارفض قبل فك غير محدود عند تعذر تقديره. اختبر الصفر والفيض قبل ضرب الأبعاد. لا تستنتج وجهة جديدة أو تصغّر الناتج خفية. حافظ على unknown للألفا وHDR.
- **الإثبات** — وسّع `test/image_encoder_test.dart` و`test/crop_memory_estimate_test.dart` بأبعاد ناقصة وصفرية وضخمة وفشل الفاحص ونجاح قارئ بديل. راقب عدم دخول مفك كامل بحجز صفر، حتى عند سقوط القص. أثبت بقاء JPEG المتتابع المعلوم في المسار التدفقي.

<a id="g2"></a>

### G2 · P0-04 · تبدّل كلفة HEIC على iOS

- **الحالة (2026-12-20)** — تُحقق منه في الكود وأُصلح منع السقوط غير المحجوز: [IMG-67](14-ISSUES.md#img-67--p0--إعادة-رسم-heic-الكاملة-خارج-الحجز-على-ios-g2). المعاملات وD-RAM كما هما. نتائج الجهاز في البند نفسه، ومعها عيب سابق ظهر في الاختبار وأُصلح: [IMG-68](14-ISSUES.md#img-68--p1--إعادة-رسم-heic-بعشر-بتات-مع-ميتاداتا-imageio-تخرج-8-بت).

- **المسار** — `lib/features/image_ops/data/image_encoder.dart`، `memoryEstimate → _admitted → _tryEncode` → `lib/features/image_ops/data/native_image_encoder.dart`، `NativeImageEncoder.encode` → `ios/Runner/AppDelegate.swift`، `ImageEncoderNative.encode → HeicTilesNative.encode → redraw16Bit` (~778–848). عند nil راجع `FlutterImageCompress.compressWithList` في Dart أيضًا.
- **الدليل** — [Verified] حجز 2 بايت/بكسل لمصدر JPEG/HEIC مؤهل، 8 إلى 10 بت. فشل البلاطات أو نسخ البيانات بعدها يسمح بإعادة رسم كاملة حتى 50,000,000 بكسل دون grow. [Calculated] عند 48 MP تكون حصة البكسلات 96 MB، وسطح 64 bpp وحده 384 MB، ومعامل المسار الكامل 768 MB، مع استبعاد حد بايتات المصدر المشترك.
- **الثابت والنطاق** — اطلب زيادة مؤكدة قبل الرسم أو ارفض المسار المكلف. اجعل رفض الذاكرة نهائيًا عبر الإضافة البديلة أيضًا. لا تغيّر Main10 أو الاتجاه أو حمل gain map أو خيار العمق الصريح. لا توسّع حكم iOS إلى Android.
- **الإثبات** — افرض فشل البلاطات وفشل نقل metadata بعد نجاحها، عند 48 MP وعلى جانبي حد 50 مليونًا. مع ميزانية ضيقة يجب ألا يبدأ الرسم أو بديله. مع ميزانية كافية تحقّق من العمق والأبعاد بقارئ مستقل. شغّل `integration_test/large_image_test.dart` وD-RAM على iPhone.

<a id="g3"></a>

### G3 · P0-04 · عمل خارج الحجز

- **المسار** — `lib/core/isolates/task_runner.dart`، `TaskRunner.enqueue → _start → MediaTask.run`، و`lib/core/isolates/heavy_work.dart`، `HeavyWork.run → _admit → _room` و`watch/grow`. في `android/app/src/main/kotlin/app/naqaa/hayn/MainActivity.kt`، `configureFlutterEngine`، فرع `memoryInfo`، وفي `ios/Runner/AppDelegate.swift`، `AppDelegate.didInitializeImplicitFlutterEngine`، فرع `memoryInfo` واستدعاء `os_proc_available_memory`.
- **الدليل** — [Verified] الحد الافتراضي مهمتان داخل البوابة. عند تعذر قراءة الذاكرة يبقى العدد فقط. Android يرسل availMem وthreshold العامين. `room()` لقطة بلا حجز. مسارات مستقلة أدناه يمكنها العمل معًا. لا تثبت هذه الوقائع حدوث OOM في توليفة بعينها.
- **الثابت والنطاق** — عالج موردًا واحدًا في جلسة. سجّل وقت الحجز وحجمه ومالك تحريره، وافصل الذاكرة عن القرص وعن جلسات codec. احتفظ بترتيب الانتظار وسحب التذاكر و`withinAdmission` للقص و`child()` لإعادة قبول JPEG و`HeavyWork.watch` للتسلسل. لا تحجز مرتين للعمل نفسه، ولا تجعل مهمة تنتظر نفسها أو تحتجز جلسة ترميز طيلة مراجعة النتيجة.
- **تفريع التنفيذ** — اختر صفًا واحدًا. يطبق عليه عقد الإثبات أدناه.

| صف | العمل السابق للحجز أو اللاحق له | الحالة التي يجب منعها |
|---|---|---|
| G3a | `lib/features/image_ops/data/image_compress_task.dart`، `ImageCompressTask.run → _read → SourceInspector.inspect`، وH1 وG1. في `lib/features/image_ops/data/image_probe.dart`، `hasAlpha` قد يبلغ `img.decodeImage` عند غموض الفحص | تكديس مصادر كاملة أو فك احتياطي قبل احتساب الذاكرة. للتنظيف احسب حجم الملف دون افتراض فك البكسلات |
| G3b | V1 وC1 وV3. `lib/features/video_ops/data/video_compress_task.dart`، `VideoCompressTask.run → encode`، و`lib/features/video_ops/data/video_edit_task.dart`، `VideoEditTask.run` | بدء عدد غير محجوز من الصادرات أو جلسات العتاد. افصل نسخ العينات عن ترميز الفيديو |
| G3c | T1 وB1 وR1 وM1. فتح عارض أو مقارنة أو استخراج أولي بالتوازي مع التصدير | احتساب مورد العرض نفسه مرتين أو تركه بلا مالك. اختبر كل منتج منفردًا |
| G3d | `lib/features/audio/data/music_removal_task.dart`، `MusicRemovalTask.run`، حجز 80 MiB للعامل ينتهي قبل المزج النهائي | تداخل عمليات mux وWAV بلا ميزانية تخزين. افصل إقامة النموذج عن مدة ملف الصوت |

- **الإثبات** — في `test/heavy_work_test.dart` و`test/task_runner_test.dart` جمّد المرحلة الأولى بعد القبول، اطلب مرحلة ثانية تتجاوز المتبقي، ثم اسحبها وأعد طلبها. لا يبدأ التخصيص الزائد، ولا يتغير رصيد العمل الآخر. اختبر فشل قراءة الذاكرة والنمو المتزامن والخطأ قبل أول progress. بعد فشل أو إلغاء أو نجاح يعود مجموع حجوزات الاختبار إلى صفر. أعد التداخل على الجهاز مع D-RAM وD-GL بحسب المورد.

<a id="b1"></a>

### B1 · P1-01 · ذاكرة مقارنة المتحركات

- **المسار** — `lib/features/animated/presentation/compress_animation_screen.dart`، `_CompressAnimationState._refresh → PhotoAnimationTask.preview` → `lib/features/animated/presentation/animation_comparison_player.dart`، `AnimationComparisonPlayer.prepare → _toPng/play/_tick/_load` → `lib/features/animated/data/image_sequence.dart`، `openImageSequence → _BoundedCodec/_AvifCodec`.
- **الدليل** — [Verified] بعد فحص الزوج الأول يخزن المشغل كل الأزواج كصور أو PNG. عند غياب قراءة الذاكرة يبقيها جاهزة. لا حد لتراكم PNG. يحدّ 2048 ضلع العرض فقط. ينسخ `_AvifCodec._readFrame` بيانات RGBA قبل تطبيق المقاس. [Calculated] 250 زوجًا بالقياس المعروض 1920×1080 تساوي 3.86 GiB خامًا عند 8 بايتات لكل موضع في الزوج.
- **الثابت والنطاق** — نافذة أزواج محدودة بالبايتات تشمل الجاري فكّه. أبقِ ساعة واحدة، عرض الطرفين بنفس الفهرس، مدد المصدر والتكرار، التخلص والمزج، التخطي عند التأخر، التكبير والمنزلق، وتحرير المقارنة قبل مهمة الحفظ. لا تعِد توقيت الملف ولا تقلّل أبعاد التصدير.
- **الإثبات** — وسّع `test/animation_comparison_player_test.dart` و`integration_test/animation_comparison_test.dart`. ثبّت المقاس والميزانية وغيّر العدد من 25 إلى 250 بإطارات عالية التفاصيل. لا يتخطى مجموع بايتات الصور وPNG الحية الحد المعلن، ولا يشترط بدء العرض فك الزوج الأخير. اختبر تأخر أحد الطرفين والالتفاف والتكرار المحدود وتعذر قياس الذاكرة. حدّث اختبارات نوع التخزين مع إبقاء شروط التزامن. طبّق D-UI.

<a id="b2"></a>

### B2 · P1-01 · تحرير الموارد عند نجاح طرف واحد

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [ANIM-13](14-ISSUES.md#anim-13--p1--مقارنة-التحريك-لا-تحرر-الطرف-الناجح-عند-فشل-الآخر-b2).

- **المسار** — `lib/features/animated/presentation/animation_comparison_player.dart`، `AnimationComparisonPlayer.prepare` (~53 و69) و`_toPng` و`_load` (~209) → `lib/features/animated/data/image_sequence.dart`، `_AvifCodec.dispose → _close → animationAvifCodec.disposeDecoder`.
- **الدليل** — [Verified] فتح codecين يسبق try. في Future.wait لا يحرّر الموقع الطرف الناجح إذا فشل الآخر. الزوج الجاري لم يدخل قائمة الصور عند فشل تحويل PNG أو قراءة room. إغلاق AVIF ينتظر القراءة الجارية داخليًا.
- **الثابت والنطاق** — انقل ملكية كل مورد مرة واحدة بعد اكتمال الزوج. حرّر النجاحات الجزئية حتى إن وصلت بعد الفشل. لا تُغلق decoder أثناء قراءة قيد التنفيذ، ولا تغيّر استراتيجية التشغيل في هذه الدفعة.
- **الإثبات** — افشل كل طرف أولًا وآخرًا عند الفتح والفك وتحويل PNG، وأغلق الشاشة أثناء القراءة. عدّ كل مفتاح وصورة حتى اكتمال الإغلاق. كل نجاح يقابله تحرير واحد، ولا إشعار بعد dispose. كرر 20 مرة وطبّق D-UI.

<a id="t1"></a>

### T1 · P1-02 · فهرسة كل إطارات الفيديو

- **المسار** — `lib/features/video_ops/presentation/widgets/video_trim_controls.dart`، `VideoTrimControls.build` → `lib/features/video_ops/presentation/widgets/video_timeline.dart`، `_VideoTimelineState.initState → _index`. المدخل الثاني `lib/features/animated/presentation/still_frame_screen.dart`، `_StillFrameScreenState._load` → `lib/features/animated/data/still_frame_source.dart`، `StillFrameSource.indexVideo`. يلتقيان في `lib/features/video_ops/data/ffmpeg_runner.dart`، `FfmpegRunner.stillFrameTimes` (~164) → FF.
- **الدليل** — [Verified] يطلب `show_frames` للملف كاملًا ثم getOutput وjsonDecode والقوائم على isolate المستدعي. لا يُحتفظ بجلسة FFprobe لإيقافها. [Measured] فتح مصدر 1800 إطار استغرق 4.72 ث على iPhone 13 Pro و3.97 ث على Galaxy S25 Edge في [تجربة 7 ديسمبر](features/F4-animated-images.md#L162). موضع القياس `integration_test/animation_qa_test.dart`، `videoIndex`.
- **الثابت والنطاق** — استخدم فهرس العرض من الحاوية حين يطابق التوقيت، وقيّد المسار الاحتياطي وألغِه عند الخروج. احفظ ترتيب العرض وطرح `start_time` وتمييز VFR وB-frames وedit lists والمسارات المرفقة. يحظر استخراج HDR غير المحوّل مع السماح بفهرسة شريط القص. لا تعتمد متوسط FPS ولا تُعد تصميم المحرر.
- **الإثبات** — قارِن كل طابع بمرجع مستقل على CFR وVFR ومجزأ وفيديو بتوقيت بدء غير صفري. في MP4 العادي لا عملية `show_frames` شاملة ولا JSON لكل إطار على الواجهة. اختبر تكبير نطاق قرب نهاية ساعة وفتح الشاشة وإغلاقها سريعًا. لا يبقى فاحص مملوك للشاشة بعد تأكيد التوقف. سجّل زمن أول مصغّر والفهرس منفصلين. D-END للمسار الاحتياطي.

<a id="t2"></a>

### T2 · P1-02 · انتظار المصغرات وبدء جلسة لكل طلب

- **المسار** — `lib/features/video_ops/presentation/widgets/video_timeline.dart`، `_VideoTimelineState._thumbnail → _decoding.then`، أو `lib/features/animated/data/still_frame_source.dart`، `StillFrameSource.read → _videoFrame` → `lib/features/video_ops/data/ffmpeg_runner.dart`، `FfmpegRunner.videoStill`. راجع `lib/features/animated/data/export_still_frame_task.dart`، `ExportStillFrameTask.run`.
- **الدليل** — [Verified] أول قيمة لـ`_decoding` هي مستقبل الفهرسة. لكل زمن غير مخزّن يبدأ FFmpeg مع seek ويكتب PNG مؤقتًا ثم يقرؤه ويحذفه. سقف 28 مدخلًا لا يختصر الكلفة عند تغير المواضع.
- **الثابت والنطاق** — ابدأ عينة العرض دون انتظار الفهرس الدقيق. أعد استخدام جلسة أو اجمع قراءات الشريط المرئي عند ثبوت التطابق. احتفظ بقيد الطابور والإلغاء وسياسة الزمن ناقص ميكروثانية عند اللزوم. افصل مصغّر 160 بكسل عن الإطار المصدّر. لا تبدّل محرك التصدير هنا.
- **الإثبات** — علّق إكمال الفهرس وتحقق من وصول مصغّر قبله. لشريط ثابت من 8 مواضع مختلفة قِس عدد الجلسات وملفات PNG قبل/بعد، واشترط انخفاضهما وتطابق صور المواضع. عند التمرير السريع لا تُرسل نتائج المواضع المتقادمة. تحقّق من الإطارات 300 و900 و1500 في اختبار T1.

<a id="m1"></a>

### M1 · P1-03 · تخزين التسلسل الوسيط

- **المسار** — `lib/features/video_ops/presentation/video_editor_screen.dart`، `_VideoEditorScreenState._exportAnimation` → `lib/features/animated/data/photo_animation_task.dart`، `PhotoAnimationTask.fromVideo → run → _readVideoSequence → _ffmpeg → _writeFrame → _encodeFrames → _assemble`. للمتحرك الحالي تبدأ `preview/run` من `_prepareSequence`. يقرأ `native/darklib/src/api/avif_sequence.rs`، `encode → read_frame` ملفات RGBA بالتتابع.
- **الدليل** — [Verified] يستخرج الفيديو كل PNG قبل أول حجز للتحويل. يقرأ الأول لتحديد الأبعاد، ويعيد نسخ GIF، ويفك PNG إلى ملفات RGBA لـAVIF. تُحذف كل PNG بعد تحويلها. يبقى تسلسل RGBA كاملًا على القرص قبل الترميز. يقرأ `_assemble` ناتج AVIF كاملًا أيضًا، حتى حين يستخدم `run` على iOS مسار الملف عبر `GallerySaver.saveImageFile` في `lib/features/image_ops/data/gallery_saver.dart`. [Calculated] عند 25 fps و1920×1080، حجم RGBA وحده 1.93 GiB لعشر ثوانٍ و11.59 GiB لدقيقة. العشر ثوانٍ اختيار ابتدائي.
- **الثابت والنطاق** — ابدأ بميزانية قرص قبل الاستخراج ومنع نسخ PNG المكرر لـGIF، ثم عالج كل صيغة في جلسة مستقلة بنافذة إنتاج واستهلاك محدودة. احتفظ بترتيب الإطارات والقص والتدوير وfps ورفض PQ/HLG/Dolby Vision غير المحوّل ومدة آخر إطار والتقدم. لا تحذف ملفًا يقرأه المنتج، ولا تغيّر جودة المرمز. احتفظ باستيراد AVIF كملف في PhotoKit وببايتات المعاينة حيث يلزم.
- **الإثبات** — قارن 10 و60 ثانية بنفس المقاس. افصل حجم الناتج النهائي عن الوسيط. بعد تقييد المسار يجب ألا يزيد عدد ملفات البكسلات الحية على نافذة معلنة، أو يجب رفض ما يتجاوز مساحة التخزين قبل الاستخراج إذا كانت الدفعة تخص الحجز فقط. اختبر ENOSPC والإلغاء في الاستخراج والتحويل والتغليف. بعد تأكيد الخروج لا بقايا ولا حفظ جزئي. في فرع حفظ AVIF من الملف على iOS لا تُعد قراءة الناتج بكامله بعد التحقق. راجع `integration_test/animation_qa_test.dart`.

<a id="m2"></a>

### M2 · P1-03 · تجميع WebP

- **المسار** — `lib/features/animated/data/photo_animation_task.dart`، `_assemble`، فرع WebP → `muxPhotoWebp` عبر FB → `native/darklib/src/api/animation.rs`، `mux_photo_webp → WebPMuxPushFrame → WebPMuxAssemble`.
- **الدليل** — [Verified] تجمع Dart جميع الإطارات المضغوطة، ويمرّرها FB إلى متجهات Rust. يستعير libwebp-sys البيانات مع `copy_data` صفرًا حتى التجميع. تُنسخ النتيجة قبل WebPDataClear. تقدير `animationEncodeEstimate` يحسب حجم الإطارات في هذه الصيغة.
- **الثابت والنطاق** — أزل حيازة القائمة الكاملة مرتين عبر الجسر. احسب الذاكرة اللازمة للبايتات المستعارة وللناتج حتى التحرير. حافظ على العمر عند FFI والتأخيرات والتكرار و`NO_BLEND` و`DISPOSE_NONE`. لا تحرر إطارًا مستعارًا مبكرًا ولا تكتب حاوية جديدة.
- **الإثبات** — راقب حجم payload وعدد الإطارات المضغوطة الحية في Dart عند 24 و240 إطارًا. لا تنقل القائمة الكاملة بعد الإصلاح. افشل الإطار الأوسط والتجميع، وتحقق من تحرير Mux مرة واحدة، وتطابق alpha والتوقيت والتكرار عند فك مستقل. لا تدّعِ ذاكرة ثابتة إذا بقيت المدخلات في native.

<a id="m3"></a>

### M3 · P1-03 · ألفا الفيديو المعتم في AVIF

- **المسار** — `lib/features/animated/data/photo_animation_task.dart`، `PhotoAnimationTask._encodeAvifDarkLib` → `native/darklib/src/api/avif_sequence.rs`، `encode_avif_sequence → encode → Stream::new/send → drain` ثم خريطتا IVF في `_assemble`.
- **الدليل** — [Verified] ينشئ Rust سياقي لون وألفا ويرسل مستوى الألفا لكل إطار ويقيس التقدم على ضعف العدد. يطلب mux المسارين دائمًا. لا يوجد قياس منفصل لكلفة ألفا معتمة.
- **الثابت والنطاق** — **توقف قبل تغيير شكل الناتج.** افحص شرط البصمات في `integration_test/avif_sequence_encode_test.dart` ودليل [ANIM-11](14-ISSUES.md#L1096). لا تسمح بإسقاط المسار مع شفافية مجهولة أو متأخرة. لا تغيّر عقد العينات أو واجهة التقدم ضمن تحسين النقل.
- **الإثبات** — افصل وقت وذاكرة سياق الألفا عن اللون على عينة معتمة وأخرى آخر إطار فيها شفاف. إن بقي عقد المسارين، حافظ على جميع البصمات. إن أُجيز تغيير العقد صراحة، أثبت غياب السياق الزائد فقط للحالة المضمونة، وتطابق البكسلات والمدد والتكرار والتقدم ونهاية البث وفتح الملف على المنصتين.

<a id="a1"></a>

### A1 · P1-04 · ذاكرة AVIF الثابتة وكلفة البلاطة

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [IMG-61](14-ISSUES.md#img-61--p1--نسخة-4-mib-لكل-بلاطة-في-ترميز-شبكة-avif-a1-نسخ-البلاطة-فقط) (نسخ البلاطة فقط؛ تقدير الشفافية باقٍ على D-RAM).

- **المسار** — `lib/features/image_ops/data/image_encoder.dart`، `ImageEncoder._tryEncode → DarkLibCore.transcode` عند بلوغ مسار البرمجيات → `native/darklib/src/api/codec.rs`، `transcode/target_of` → `native/darklib/src/engine/codec/mod.rs`، `transcode → decode → encode → encode_avif → encode_avif_grid/encode_avif_single` → RE.
- **الدليل** — [Verified] تصل الصورة كاملة إلى الترميز. فوق 16×1024² بكسل لا يدخل الشبكة إلا مصدر كل ألفاه 255. يملأ كل مربع 1024² ثم ينسخ block كاملًا. في RE اللون 4:4:4، وللشفافية مسار إضافي. [Calculated] 4 MiB لكل clone. عند 48 مليون بكسل شفافة و10 بت صريحة، تمثيل RGBA8 مع مستويات اللون الثلاثة u16 يساوي 480 MB، مقابل 384 MB لحصة البكسلات وحدها في التقدير، قبل حد المصدر. [Measured] على iPhone 13 Pro استغرق JPEG إلى AVIF بدقة 12 MP نحو 7.230 ث وPNG شفاف إلى AVIF نحو 14.652 ث [في جولة التحويل](18-PERFORMANCE.md#L97).
- **الثابت والنطاق** — افصل إصلاح نسخة البلاطة عن تقدير الشفافية. اسمح بإعادة استعمال كتلة واحدة مع نسخ حواف مطابق. عند تعديل التقدير راعِ عمق المحرك الفعلي والألفا المجهولة. لا تمرّر شفافية إلى شبكة لا تمثلها، ولا تستبدل فشل grid بترميز مفرد ضخم. لا تغيّر speed أو العمق أو قواعد gain map.
- **الإثبات** — عدّ تخصيصات 4 MiB مع شبكة ذات حواف جزئية، واشترط اختفاء النسخة لكل خلية. اختبر عند العتبة وفوقها، ألفا واحدة غير معتمة في آخر بكسل، 8 و10 بت. أثبت المسار من التشخيص وطابق الأبعاد والألفا واللون. لتقدير الذاكرة استخدم D-RAM مع حجم ملف صغير وكبير وتأكد من رفض الحالة فوق الميزانية قبل إنشاء RE.

<a id="a2"></a>

### A2 · P1-04 · إنشاء العمال لكل شريط AV1

- **المسار** — `native/darklib/src/engine/codec/avif_dav1d.rs`، `decoder_threads → decode_rendered_rows → decode_obus → decode_with_ctx → picture_rows → Planes::rows` (~585). يتلقى مفك RD عدد عماله بصورة مستقلة.
- **الدليل** — [Verified] ينشئ `std::thread::scope` عمالًا ويضمهم داخل حلقة أشرطة `BAND_ROWS`=256 عندما يتحقق فرع التوازي. [Calculated] صورة مفردة 4032×3024 بأربعة عمال تعني 12 شريطًا و48 إنشاءً تراكميًا. لا ينطبق الحساب على بلاطة مرّرت بخيط واحد.
- **الثابت والنطاق** — ثبّت عمر العمال عبر الأشرطة إن أثبت D-CPU الكلفة. احتفظ بترتيب sink وعمر مؤشرات الصورة ونتيجة الفشل عند إغلاقه. لا تغيّر RD أو مصفوفة اللون أو دقة التحويل.
- **الإثبات** — افصل عدّ إنشاء عمال التحويل عن عمال RD. عند ثبات عدد العمال لا يزداد عدد الإنشاءات بزيادة عدد الأشرطة للصورة نفسها. قارِن ناتج عامل واحد وعدة عمال لعروض فردية وارتفاع 255 و256 و257 و3024 وعمقي 8 و10. افشل sink في المنتصف وتحقق من انتهاء العمال قبل تحرير الصورة.

<a id="a3"></a>

### A3 · P1-04 · كلفة المرمّز المتحرك

- **المسار** — `lib/features/animated/data/photo_animation_task.dart`، `preview → _prepareSequence → _encodeFrames → _assemble → _encodeAvifDarkLib` و`animationEncodeEstimate` → `native/darklib/src/api/avif_sequence.rs`، `encode → Stream::new/send/step → drain` → RE. تتابع `lib/core/isolates/heavy_work.dart`، `HeavyWork.watch` فرق RSS للعملية.
- **الدليل** — [Measured] معاينة 20 إطارًا 1280×720 في عملية منفصلة لكل حالة استغرقت 122.2 ث وزادت الذروة 525 MB على iPhone 13 Pro، و77.3 ث و491 MB على S25 Edge [ANIM-11](14-ISSUES.md#L1123). المرمّز وحده لـ148 إطار فيديو 720×1280 بلغ 655 و648 MB [ANIM-12](14-ISSUES.md#L1153). [Verified] تُقرأ الملفات بالتتابع، ويؤخر rav1e إخراج أول حزمة. التقدير الحالي 160 MiB + 640 بايتًا للبكسل، والمراقبة كل 250 ms لفرق ذاكرة العملية بما فيها الأعمال المتداخلة.
- **الثابت والنطاق** — عزل قائم على القياس قبل تعديل lookahead أو العمال أو معامل الحجز. احتفظ بترميز اللون والألفا والتقدم وختم finished ومدة الإطار الأخير. لا تُعد تقدير الذروة بجمع جميع الإطارات الخام. لا تعتبر إغلاق مستمع التقدم إقرارًا بانتهاء المرمّز.
- **الإثبات** — في `integration_test/avif_sequence_encode_test.dart` افصل `AVIF_SOLO` عن `AVIF_ENCODER_ONLY` و`AVIF_REAL`. كرر 20 و148 إطارًا بنفس المقاس، حركة قليلة وكثيرة وشفافية. لا تعتمد ضبطًا قبل انخفاض الزمن أو الذروة المستهدفة خارج تشتت القياس مع بقاء بصمات العينات وتوقيتاتها. ألغِ قبل أول حزمة وأثناء flush وراقب آخر كتابة. D-RAM وD-CPU.

<a id="q1"></a>

### Q1 · P1-05 · مزامنة GL والاستدلال على Android

- **المسار** — `lib/features/video_ops/data/video_compress_task.dart`، `VideoCompressTask.run → encode → VideoEncoderChannel` → `android/app/src/main/kotlin/app/naqaa/hayn/VideoCompressor.kt`، `VideoCompressor.start → export`، تأثير Media3 → `android/app/src/main/kotlin/app/naqaa/hayn/QuickSRNetVideo.kt`، `configure → drawFrame → render → predict → GpuModel.run/CpuModel.run`.
- **الدليل** — [Verified] glReadPixels إلى ذاكرة CPU، ثم انتظار Future.get على خيط الرسم، وتحويلات Kotlin لكل بكسل وقراءة خرج FP32 ثم glTexSubImage2D. لا فحص إلغاء داخل حلقة البلاطات. [Calculated] 1920×1080 بخطوة 504 تعني 12 بلاطة، 36 MiB دخل و144 MiB خرج تنسور، و7.91 و31.64 MiB لصورتي RGBA. مجموع أحجام المرور المذكورة عند 30 fps يساوي 6.43 GiB/s نظريًا.
- **الثابت والنطاق** — بعد D-GL عالج مرحلة النقل أو الانتظار المثبتة وحدها. ضع حدًا للإطارات الجارية وأوقف البلاطات التالية عند الإلغاء. حافظ على قلب محور GL وhalo=4 وترتيب القنوات والمقاس بعد القص وتوقيت Media3. يبقى FP32 وسقوط CPU قبل أول بلاطة ناجحة فقط وXNNPACK معطلًا وفق VID-24. لا تغيّر النموذج.
- **الإثبات** — `integration_test/video_upscale_test.dart` و`tool/video_research/check_upscale.py` مع فيديو مدوّر و540p و1080p وHLG/PQ. قِس عدد readback/upload وزمن انتظار GL ووقت الإطار على GPU وCPU. اشترط انخفاض المؤشر المستهدف دون زيادة الإطارات الحية أو فساد PTS أو الصوت أو الحواف. ألغِ وسط إطار وتحقق من عدم إرسال البلاطة التالية بعد ملاحظة الإلغاء ومن تحرير FBO والمحرّك.

<a id="q2"></a>

### Q2 · P1-05 · تجهيز بلاطات الفيديو على iOS

- **المسار** — `lib/features/video_ops/data/video_compress_task.dart`، `VideoCompressTask.run → encode → VideoEncoderChannel` → `ios/Runner/AppDelegate.swift`، `VideoCompressorNative.start → run` → `ios/Runner/QuickSRNetVideo.swift`، `QuickSRNetVideo.upscale → render → model.prediction`.
- **الدليل** — [Verified] تعبئة دخل النموذج وكتابة الخرج في CVPixelBuffer بحلقات CPU مع strides وفحص إلغاء لكل بلاطة. [Measured] [تتبع iPhone](27-VIDEO-RESEARCH.md#L54) طابق 12 استدلالًا مع ANE في برنامج قياس منفصل.
- **الثابت والنطاق** — موقوف عند D-ML حتى عزل كلفة القفل والتحويل والتنبؤ. عالج مرحلة النقل المثبتة فقط. حافظ على pool وstride وBGRA وFP16 للنموذج وطوابع العينة وفحص الإلغاء. لا تنقل تقدير Android إلى iOS.
- **الإثبات** — كرّر عينات Q1 على iPhone. سجّل وقت CPU حول التنبؤ ووقت التنبؤ منفصلين وذروة الأسطح الحية. اشترط تراجع الكلفة المستهدفة وثبات توقيت آخر عينة وصحة الألوان والحواف وعدم نمو الأسطح عبر إلغاءات متتابعة.

<a id="u1"></a>

### U1 · P1-06 · بلاطات رفع دقة الصور عبر جسرين

- **المسار** — `lib/features/image_ops/data/image_upscaler.dart`، `ImageUpscaler.run → _run`. لكل بلاطة `native/darklib/src/api/upscale.rs`، `ImageUpscaleJob.tile` → FB → قناة hayn/upscale → `android/app/src/main/kotlin/app/naqaa/hayn/UpscaleNative.kt` أو `ios/Runner/UpscaleNative.swift`، `UpscaleNative.run` → Dart → FB → `ImageUpscaleJob.put`. في `native/darklib/src/engine/upscale/mod.rs` راجع `Job::open/tile/put`.
- **الدليل** — [Verified] انتظار متسلسل لكل عبور. [Calculated] دخل 608²×3 وخرج 1216²×3 يساويان 5,544,960 بايتًا للبلاطة. صورة معتمة 4032×3024 تحتاج 48 بلاطة لونية، أي 253.83 MiB عبر كل جسر على حدة قبل التنسورات. قد تضاف بلاطات ألفا.
- **الثابت والنطاق** — موقوف اختيار مشاركة المخازن عند D-FFI وD-GL أو D-ML. قلّل عبور payload مع تحديد مالك البلاطة ووقت إعادة استخدامها. احفظ 512+هامش 48 من كل جانب، الانعكاس، تخطّي الشفاف، فصل ألفا الحواف، تسلسل Android ومرة release عند النهاية. لا تغيّر Fallin أو صيغة الخرج في هذه الحزمة.
- **الإثبات** — عدّ النداءات والبايتات على الجسرين لصورة 12 MP وشفافة بالكامل وحواف مختلطة وأبعاد 511 و512 و513. يجب انخفاض البايتات عبر Dart دون نقل الزيادة إلى تخصيصات أخرى غير محسوبة. ألغِ بعد tile وقبل put وافشل المحرك. طابق البكسلات والتقدم وتحرير الموارد في `integration_test/image_upscale_test.dart` و`integration_test/upscale_alpha_test.dart` و`integration_test/upscale_backend_test.dart`.

<a id="c1"></a>

### C1 · P1-07 · إلغاء قص الفيديو بلا ترميز

- **الحالة (2026-12-20)** — تُحقق منه في الكود وأُصلح: [VID-41](14-ISSUES.md#vid-41--p1--إلغاء-قص-الفيديو-يضيع-قبل-التسجيل-والتنظيف-لا-ينتظر-الكاتب-c1). نتائج الجهاز في البند نفسه.

- **المسار** — `lib/features/video_ops/data/video_edit_task.dart`، `VideoEditTask.run → videoFacts → edit` غير المنتظر. يصل `cancel/cleanup` من `lib/core/isolates/task_runner.dart`، `TaskRunner._stopAndClean`. في `native/darklib/src/api/video.rs`، `jobs → video_edit/video_edit_cancel` → `native/darkvid/src/edit.rs`، `edit` (~1867).
- **الدليل** — [Verified] يفحص Dart الإلغاء قبل facts ثم يمر بانتظارات حتى الإطلاق. لا يغيّر cancel سجلًا غير موجود، ويُدخل Rust سجلًا جديدًا عند البدء. يفحص progress الإلغاء بعد run كامل رغم النسخ بمخزن 1 MiB. قد ينتهي الاشتراك عند yield قبل اكتمال المستقبل المنفصل.
- **الثابت والنطاق** — اربط الإلغاء بهوية صالحة قبل الإرسال، وأعد الفحص بعد التحضير، وانتظر نهاية الكاتب قبل حذف الخرج أو تحرير المصدر. أضف نقاط توقف في العمل الطويل. احتفظ بنهاية واحدة ورفض الحفظ بعد الإلغاء واحترام irreversibleDone. لا تغيّر خوارزمية القص أو ترتيب العينات.
- **الإثبات** — في `test/video_edit_task_test.dart` و`integration_test/video_edit_test.dart` أوقف التنفيذ أثناء facts وقبل تسجيل Rust وأثناء run أطول من عدة مخازن وقبل `sync_all`. بعد رصد الإلغاء لا يبدأ نسخ مخزن آخر ولا نشر. لا تحرير قبل آخر كتابة، ولا بقايا في jobs أو القرص. أعد المحاولة فورًا بمعرّف مستقل وتحقق من توقيت الناتج السليم.

<a id="c2"></a>

### C2 · P1-07 · معاينات ضغط قديمة تستهلك التصاريح

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [IMG-66](14-ISSUES.md#img-66--p1--معاينات-ضغط-قديمة-تحجز-تصاريح-الترميز-c2).

- **المسار** — `lib/features/image_ops/presentation/compress_screen.dart`، `_CompressScreenState._scheduleEncode → _runEncode` → `lib/features/image_ops/presentation/preview_encodes.dart`، `PreviewEncodes.invalidate/begin/complete/reusable` → `lib/core/isolates/heavy_work.dart`، `HeavyWorkTicket.withdraw` → `lib/features/image_ops/data/image_encoder.dart`، `ImageEncoder._admitted/_tryEncode`.
- **الدليل** — [Verified] مهلة 350 ms تسقط الطلبات قبل البدء فقط. لا يوقف withdraw عملًا بدأ. يمنع رقم الجيل عرض النتيجة القديمة، ويمكن لعمليتين قديمتين حجز التصريحين.
- **الثابت والنطاق** — ادمج الطلبات لكل محرر إلى جارٍ وأحدث منتظر. لا تبدأ بديلًا أو تحققًا مكلفًا لطلب متقادم إذا أمكن الوقوف بين المراحل. لا تحرّر التصريح قبل عودة المحرك. احفظ تطابق PreviewRequest عند الحفظ، وتغيير الأصل ورفض fallback المخالف.
- **الإثبات** — وسّع `test/preview_encodes_test.dart` بمحرك بطيء، وغيّر الجودة والصيغة ثم الأصل 20 مرة بفواصل تتجاوز المهلة قبل إرجاع النتيجة الأولى. لا يتداخل ترميزان لنفس المحرر، ولا ينطلق من المعلّق إلا الأخير. لا عرض أو حفظ لنتيجة قديمة ولا منع لمهمة مستقلة. كرّر مع AVIF حقيقي.

<a id="c3"></a>

### C3 · P1-07 · انتظار callback من FFmpeg

- **الحالة (2026-12-20)** — أُصلح جزء المستمعين وحده: [VID-42](14-ISSUES.md#vid-42--p1--مستمع-لكل-جولة-في-حلقة-إلغاء-ffmpeg-c3). إثبات نهاية بديلة باقٍ مفتوحًا على D-END.

- **المسار** — `lib/features/video_ops/data/ffmpeg_runner.dart`، `FfmpegRunner.run → FFmpegKit.executeWithArgumentsAsync → FfmpegRun.success/cancel`، FF. المستهلكون M1 وN1 وV3 و`lib/features/video_ops/data/remove_audio_task.dart`، `RemoveAudioTask.cancel`.
- **الدليل** — [Verified] يعيد cancel الطلب كل 50 ms حتى `_done` وينتظره في finally. كل Future.any يعيد تسجيل then مع المستقبل نفسه. راجعت Dart SDK 3.14.0 المحلي، `lib/async/future.dart`، `Future.any` (~656). لا يوجد في هذا المسار مصدر ثانٍ لإثبات انتهاء الجلسة.
- **الثابت والنطاق** — حصر المستمعين والعاملين بالإلغاء لكل معرّف، مع إعادة طلب الإلغاء الضائع في طابور Android. لا تعتبر انقضاء مهلة إذنًا بالحذف. اعتماد استعلام حالة بديل موقوف على D-END. لا تُلغِ جلسات أخرى أو تقلب نجاحًا انتهى.
- **الإثبات** — وسّع `test/ffmpeg_lifecycle_test.dart` بمحاكاة تأخير طويل وفقد callback ورفض cancel. بعد 100 دورة لا ينمو عدد المستمعين المتبقين مع عدد الدورات. مع كاتب نشط لا حذف، ومع نهاية مؤكدة لا انتظار دائم ولا تنظيف مزدوج. شغّل `integration_test/ffmpeg_cancel_test.dart` بما فيه الإلغاء الفوري والمكرر وخمس جلسات متوازية. إن تعذر إثبات نهاية بديلة أبقِ هذا الجزء مفتوحًا.

<a id="n1"></a>

### N1 · P1-08 · ترميز AAC مرتين على Android

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [VID-37](14-ISSUES.md#vid-37--p1--ترميز-aac-مرتين-على-android-وجلسة-خارج-الإلغاء-n1). نتائج الجهاز في البند نفسه.

- **المسار** — `lib/features/audio/presentation/separate_audio_screen.dart`، `_SeparateAudioScreenState._start` أو `lib/features/video_ops/data/video_batch.dart`، `VideoJobTask.run` → `lib/features/audio/data/music_removal_task.dart`، `MusicRemovalTask.run` (~158، 297، 348) → `lib/features/video_ops/data/ffmpeg_runner.dart`، `FfmpegRunner.run`. المستهلك `lib/features/audio/presentation/separate_audio_result_screen.dart`، `_initVideoPlayers/_initAudioPlayers`.
- **الدليل** — [Verified] عندما يكون الإدخال فيديو ومسار Android هو WAV ومع keepResultFiles أو تعطيل saveToGallery، يرمّز المزج AAC ثم يقرأ encRun المحلي WAV مرة ثانية لترميز M4A. لا يستهدفه `cancel` الذي يرى `_ffmpegRun` فقط. عند فشل encRun ينسخ WAV باسم M4A. [Calculated] PCM16 أحادي 44,100 Hz يساوي 302.81 MiB للساعة في كل مرور كامل.
- **الثابت والنطاق** — ترميز AAC واحد ثم إعادة استخدام الحزم عند الحاجة. امتلك كل جلسة حتى نهايتها. حافظ على priming وedit list وإزاحة صوت Android والحالة التي أضافت فيها PCM الصمت مسبقًا. لا تقص الفيديو عند قصر الصوت ولا تُعِد ترميز الفيديو أو تحذف خرج الاختبار. حالة iOS الأساسية تنتج AAC مباشرة.
- **الإثبات** — في `test/music_removal_test.dart` و`integration_test/ui_followup_test.dart` افحص عدد مرمّزات AAC الفعلية لكل فيديو، مسار الدفعة المركب، صوتًا متأخرًا وأقصر وأطول، ومدخل صوت مستقل. تحقق من AAC داخل M4A وموضع البداية ونهاية الصورة وغياب انزياح VID-21. ألغِ أثناء كل مرحلة. لا تبدأ جلسة تالية أو تسلّم ملفًا بامتداد مخالف.

<a id="n2"></a>

### N2 · P1-08 · فشل تهيئة موارد Android

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [VID-38](14-ISSUES.md#vid-38--p1--فشل-تهيئة-موارد-إزالة-الموسيقى-على-android-n2). نتائج الجهاز في البند نفسه.

- **المسار** — `lib/features/audio/data/native_music_remover.dart`، `NativeMusicRemover.process` → `android/app/src/main/kotlin/app/naqaa/hayn/MainActivity.kt`، `configureFlutterEngine` → `android/app/src/main/kotlin/app/naqaa/hayn/MusicRemover.kt`، `MusicRemover.start → processStreaming → getOrLoadEngine → TigerLiteRtEngine.init`، ثم MediaExtractor وMediaCodec وStreamingWavWriter.
- **الدليل** — [Verified] يبدأ finally بعد إنشاء الكاتب وتشغيل المفك. فشل setDataSource أو configure أو start أو إنشاء الكاتب قد يتخطى التحرير. إذا فشل النموذج الثاني أو الثالث لا يغلق catch السابقين قبل المرشح التالي. إنشاء TensorBuffer متتابع أيضًا بلا تراجع جزئي.
- **الثابت والنطاق** — ملكية فورية وتراجع عكسي لكل مورد ناجح بما فيه المخازن الجزئية. أبقِ المحرك المكتمل المشترك صالحًا للعمل التالي، ولا تغلق المخزن المستعار مرتين. لا تغيّر اختيار المسرّع أو DSP أو تضف مسار AAC أصليًا.
- **الإثبات** — احقن فشلًا بعد كل acquisition وقبل اكتمال التهيئة، بما فيه النموذج الثاني ومخزن الخرج الأخير. طابق create مع close/release لكل محاولة فاشلة حتى عند فشل stop. كرر 20 مرة ثم مهمة سليمة. راقب المقابض وجلسات codec وذاكرة GPU بعد الاستقرار عبر D-GL.

<a id="n3"></a>

### N3 · P1-08 · إعادة محاولة كاملة عند خطأ غير متعلق بالفك

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [VID-39](14-ISSUES.md#vid-39--p1--السقوط-إلى-pcm-كامل-عند-أي-خطأ-n3). نتائج الجهاز في البند نفسه.

- **المسار** — `lib/features/audio/data/music_removal_task.dart`، `MusicRemovalTask._processWithContainerFallback` → `lib/features/audio/data/native_music_remover.dart`، `NativeMusicRemover.process` → `android/app/src/main/kotlin/app/naqaa/hayn/MusicRemover.kt`، `MusicRemover.start` أو `ios/Runner/MusicRemoverNative.swift`، `MusicRemoverNative.start`، ثم FF وإعادة process.
- **الدليل** — [Verified] يحوّل الجسر الخطأ غير الملغى إلى StateError، ويتبع catch العام محاولة استخراج WAV كامل وإعادة الاستدلال حتى عند فشل النموذج أو الكتابة. نجاح الإعادة غير مضمون.
- **الثابت والنطاق** — ميّز رفض المصدر القابل للفك بمسار بديل من خطأ موارد أو نموذج أو وجهة. احفظ السبب الأصلي ورمز المنصة مع إلغاء مستقل. لا تعتمد مطابقة نص محلي ولا تزل دعم الحاويات التي تحتاج PCM. لا تغيّر aresample أو `first_pts` أو موضع الصمت.
- **الإثبات** — رفض حاوية مدعومة بالبديل يطلق استخراجًا واحدًا ثم محاولة native واحدة إضافية. فشل تهيئة النموذج والاستدلال والكتابة ونفاد القرص والإلغاء تطلق صفر محاولات PCM. ألغِ بين نجاح FF وعودة native. لا تبقَ ملفات fallback ولا يتحول فشل إلى نجاح.

<a id="n4"></a>

### N4 · P1-08 · ملكية ملفات الصوت قبل وصول شاشة النتيجة

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [VID-40](14-ISSUES.md#vid-40--p1--ملفات-نتيجة-إزالة-الموسيقى-بلا-مالك-قبل-شاشة-النتيجة-n4). نتائج الجهاز في البند نفسه.

- **المسار** — `lib/features/audio/data/music_removal_task.dart`، `run → _tempPaths → completedResult → cleanup` → `lib/features/audio/presentation/separate_audio_screen.dart`، `_SeparateAudioScreenState._start/dispose` → `lib/features/audio/presentation/separate_audio_result_screen.dart`، `_SeparateAudioResultScreenState._closePlayersAndCleanup → _cleanupTempFiles`.
- **الدليل** — [Verified] عند keepResultFiles تُستثنى الأسماء النهائية من `_tempPaths` منذ البداية، والشاشة الأولى تستمع مباشرة وتستطيع الخروج قبل الانتقال. تنظيف الشاشة الثانية يتطلب إنشاءها أصلًا. تغطي بادئات `lib/core/storage/app_temp_cleanup.dart` هذه الأسماء في التشغيل التالي.
- **الثابت والنطاق** — تبقى النتائج الجزئية للمهمة حتى نجاح التسليم. احتفظ بالملف حتى إغلاق الكاتب والمشغلات، وبمدخل المهمة المركبة حتى انتهاء مستهلكه. لا تلمس الأصل أو نتيجة مشاركة نشطة. لا تجعل التنظيف معتمدًا على إعادة التشغيل.
- **الإثبات** — افشل بعد إنشاء الصوت وأثناء mux وبين اكتماله وفتح الشاشة. أغلق الشاشة أثناء الانتظار ثم كرر المحاولة. افحص المجلد قبل إعادة التشغيل. صفر مخلفات مملوكة للطلب الفاشل، والملفات الناجحة قابلة للفتح حتى آخر close ثم تزول. اختبر تطابق مساري الصوت المستقل حتى لا يُحذف مرتين.

<a id="f1"></a>

### F1 · P2-01 · إعادة فحص المصدر نفسه

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [IMG-62](14-ISSUES.md#img-62--p2--فحص-المصدر-يقرأ-الحاوية-مرتين-f1).

- **المسار** — `lib/features/image_ops/data/source_facts.dart`، `SourceInspector.inspect` → `lib/features/image_ops/data/image_probe.dart`، `ImageProbe.hasAlpha` → `lib/core/darklib/darklib.dart`، `DarkLibCore.inspect` → `native/darklib/src/api/inspect.rs`، `inspect_image`. يعيد SourceInspector النداء ثم يستشير `lib/features/image_ops/data/native_image_info.dart`، `NativeImageProbe.probeHdr`.
- **الدليل** — [Verified] عند صيغة معروفة غير JPEG يحصل نداءان لنفس البايتات إذا كان الجسر متاحًا. [Calculated] ملف 34 MB يعني 68 MB من payload الداخل لهذين النداءين. لا ينطبق ذلك على JPEG أو unknown.
- **الثابت والنطاق** — شارك نتيجة واحدة داخل عملية الفحص بما فيها نتيجة التعذر. احفظ الدمج الثلاثي وسبق أي إشارة HDR إيجابية وفحص native الاحتياطي. لا تُنشئ ذاكرة تخزين عامة للصور ولا تحذف فحص ألفا الناتج.
- **الإثبات** — عدّ استدعاءات `inspect_image` لكل SourceInspector.inspect على PNG وWebP وHEIC وAVIF، وJPEG كضابط. يجب ألا يتجاوز العدد واحدًا عند سلامة الجسر. قارِن جميع الحقول عند فشل Rust أو تعارضه مع المنصة، وأعد الفحص بعد تبديل مصدر بنفس assetId للتأكد من عدم استعمال نتيجة قديمة.

<a id="f2"></a>

### F2 · P2-01 · نقل الملف الكامل ونسخة الحفظ

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [IMG-63](14-ISSUES.md#img-63--p2--نسخة-زائدة-قبل-حفظ-الصورة-المنظّفة-f2-نسخة-الحفظ-فقط) (نسخة الحفظ فقط؛ النقل باقٍ على D-FFI).

- **المسار** — سلسلة H1 ثم `lib/features/image_ops/data/strip_metadata_task.dart`، `StripMetadataTask.run → Uint8List.fromList` → `lib/features/image_ops/data/gallery_saver.dart`، `GallerySaver.saveImage`. في FB راجع `sse_encode_list_prim_u_8_loose` (~3693) و`SseDecode/SseEncode for Vec<u8>` (~2225 و3782).
- **الدليل** — [Verified] ينسخ WriteBuffer كتلة Dart إلى مخزن التسلسل، ويخصص Rust متجهًا ويمر على عناصره. توجد حلقة لإرجاعه. ينسخ التنظيف الناتج مرة إضافية قبل الحفظ حتى عندما يكون Uint8List جاهزًا.
- **الثابت والنطاق** — أزل نسخة الحفظ المثبتة مع حفظ offset والطول وعمر المخزن. في جلسة مستقلة بعد D-FFI قلّل نقل الملفات المتكرر للعمليات المتسلسلة إن ثبتت الكلفة. لا تحرّر الذاكرة الأصلية أثناء القراءة ولا تعمّم واجهة جديدة على كل API. نظّف المورد الحالي المعدّل في Photos واحفظ شروط رفض إزالة البيانات غير المكتملة.
- **الإثبات** — مرّر عرض Uint8List بإزاحة غير صفرية وتحقق من عدم استنساخه قبل saveImage وتطابق حدود البايتات. اختبر غياب الجسر وفشل الإزالة دون حفظ. على ملف كبير سجّل أحجام العبور وعدد المخازن الحية ووقت isolate مع release. إن تغير النقل اشترط انخفاض حجم البيانات التسلسلية وتحققًا مستقلًا من الميتاداتا والصورة.

<a id="r1"></a>

### R1 · P2-02 · هرم AVIF كامل على القرص

- **المسار** — `lib/features/library/presentation/asset_detail_screen.dart`، `_AssetPageState._loadFullRes` → `lib/features/image_ops/data/region_image.dart`، `RegionImage.open → _DarkLibRegion.open → RegionImage._tempFile` → `lib/core/darklib/darklib.dart`، `DarkLibCore.openRegion` → `native/darklib/src/api/region.rs`، `RegionReader::open` → `native/darklib/src/engine/codec/region.rs`، `AvifRegion::open → open_whole → PyramidWriter::rows/finish`.
- **الدليل** — [Verified] تُكتب البايتات المضغوطة ثم يقرأها Rust كاملة. يكتب العنصر المفرد RGBA ويقرأ المستوى السابق لتصغير التالي حتى `PYRAMID_FLOOR`=256. للشبكة `open_grid` مختلف. [Calculated] للأبعاد العادية يقترب المجموع من 4×(1+¼+…) ≈ 5.33 بايت/بكسل، نحو 244 MiB عند 48 MP. [Measured] فتح 4032×3024 على S25 Edge استغرق 537 ms وارتفعت الذاكرة 100 MB [في تجربة العرض](18-PERFORMANCE.md#L186).
- **الثابت والنطاق** — قلّل إعادة قراءة المستويات بتغذيتها من الأشرطة أو أجّل المستويات غير المستخدمة. قيّد القرص وأوقف البناء المتقادم. حافظ على التقريب للأبعاد الفردية ووزن ألفا وICC والاتجاه والإحداثيات والعرض في مستويات التكبير. لا تدّعِ فكًا عشوائيًا لعنصر AV1 مفرد ولا تغيّر cache الشبكة.
- **الإثبات** — سجّل بايتات القراءة والكتابة لكل مستوى وزمن أول بلاطة والحجم الأقصى. اشترط انخفاض إعادة القراءة أو المستويات المبنية قبل أول عرض، مع رفض منضبط عند تجاوز القرص. قارِن بكسلات القص عند تكبيرات مختلفة وبحواف فردية وشفافة، وأغلق أثناء البناء. اشترط زوال الملفات بعد الإغلاق وبقاء `open_grid` كسولًا. راجع `test/region_tiles_test.dart` و`integration_test/large_image_test.dart`.

<a id="r2"></a>

### R2 · P2-02 · فشل flush عند نقل ملكية المستوى الأول

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [IMG-60](14-ISSUES.md#img-60--p2--ملف-المستوى-الأول-يبقى-إن-فشل-التفريغ-الأخير-r2).

- **المسار** — `native/darklib/src/engine/codec/region.rs`، `PyramidWriter::finish → first.take → BufWriter::into_inner → Pyramid.levels.push` و`Drop for PyramidWriter/Pyramid` (~698، 784، 619).
- **الدليل** — [Verified] عند فشل `into_inner` بعد take لا يبقى المسار في first ولم ينتقل إلى levels. إغلاق المقبض وحده لا يزيل اسم الملف.
- **الثابت والنطاق** — احفظ مسؤولًا عن حذف المستوى طوال النقل. لا تغيّر صيغة الهرم أو عتبة المستويات أو تضف حذفًا عامًا عند بدء التشغيل.
- **الإثبات** — احقن فشل التفريغ النهائي مع بايتات لم تخرج بعد، وفشل كتابة مبكر وآخر في مستوى تالٍ. بعد إسقاط الكاتب يجب أن يطابق المجلد حالته الأولية، مع بقاء ملفات قارئ آخر. في النجاح تبقى الملفات حتى إسقاط Pyramid ثم تزول.

<a id="p1"></a>

### P1 · P2-03 · دمج الشفافية قبل JPEG

- **المسار** — `lib/features/image_ops/data/image_encoder.dart`، `ImageEncoder._admitted` → `lib/features/image_ops/data/alpha_flatten.dart`، `AlphaFlatten.toOpaquePng → _readable → DarkLibCore.flattenOnWhite` → `native/darklib/src/api/codec.rs`، `flatten_on_white` → `native/darklib/src/engine/codec/mod.rs`، `flatten_on_white` → `ImageEncoder._tryEncode`، JPEG المنصة.
- **الدليل** — [Verified] يفك Rust إلى RGBA ويملأ RGB ثم يضغط PNG يُفك لإنتاج JPEG. [Calculated] أثناء الدمج 48 مليون بكسل × (4+3) = 336 MB قبل ناتج PNG. لا ينطبق على JPEG متتابع معتم.
- **الثابت والنطاق** — مرّر RGB المدمج إلى مرمّز JPEG دون PNG عند دعم المسار. حافظ على معادلة التقريب فوق الأبيض، الاتجاه المخبوز مرة واحدة، profile الأصلي وفق سياسة SDR، والتحقق من فقد ألفا HEIC قبل الدمج. لا تغير دلالة الألفا المجهولة أو تستبدل المرمز ضمن الدفعة.
- **الإثبات** — اختبر ألفا 0 و1 و127 و128 و254 و255 بألوان مخفية مع P3 وشفافية HEIC. طابق بكسلات ما قبل JPEG مع المرجع حسابيًا واقرأ الناتج مستقلاً. في الفرع الجديد صفر ضغط وفك PNG للوسيط وذروة أدنى عند نفس الجودة. افرض تعذر الفرع الأساسي واختبر البديل منفصلًا.

<a id="p2"></a>

### P2 · P2-03 · سقوط القص إلى صورة كاملة

- **المسار** — `lib/features/image_ops/data/image_crop_task.dart`، `ImageCropTask.crop → _crop → NativeImageEncoder.bakeUpright` عند الحاجة، ثم `_decodeRgba → Isolate.run → transformRgba → ImageEncoder.encode` مع withinAdmission. ملفات المنصة في P4.
- **الدليل** — [Verified] عند رفض القص الإقليمي قد تُخبز الصورة إلى PNG، ثم يفك Flutter الصورة كاملة ويصدر rawRgba. يعيد transformRgba ترميز الجزء PNG قبل مسار الوجهة. طلب grow موجود للأبعاد المعلومة. مقدار نسخ isolate يحتاج D-UI.
- **الثابت والنطاق** — قلّل التمثيلات الكاملة في فرع السقوط وحده. احتفظ بالنمو قبل التخصيص وبتسلسل الاتجاه ثم الدوران والقلب والقص والتقريب والحدود، وبقيم raw وملف اللون ورفض ضياع الشفافية وHDR. لا تعطّل RegionCrop ولا تقبل حجزًا متداخلًا.
- **الإثبات** — أجبر رفض المسار الإقليمي ثم اختبر زاوية صغيرة وصورة كاملة وقياسات فردية واتجاهات EXIF الثمانية. افحص أركانًا ملونة وألفا جزئية في `test/crop_transform_test.dart` و`integration_test/orientation_album_test.dart`. سجّل عدد الوسائط الكاملة قبل/بعد. مع رفض grow لا يبدأ فك كامل ومع الإلغاء لا يبدأ ترميز لاحق.

<a id="p3"></a>

### P3 · P2-03 · PNG كامل بعد رفع الدقة

- **المسار** — نهاية U1، `native/darklib/src/engine/upscale/mod.rs`، `Job::finish → png` → `lib/features/image_ops/data/image_upscaler.dart`، `ImageUpscaler._run` → `lib/features/image_ops/data/image_upscale_task.dart`، `ImageUpscaleTask.encodeUpscaled → SourceInspector.inspect → ImageEncoder.encode`. راجع `lib/features/image_ops/presentation/compress_screen.dart`، `_loadUpscaleActive/_runEncode/_apply` وإعادة استعمال `_upscaledBytes`.
- **الدليل** — [Verified] ينبني PNG للصورة المكبرة حتى إن كانت الوجهة JPEG أو HEIC، ثم يمر إلى مفك جديد. يُستعمل أيضًا لتغيير إعدادات المعاينة دون إعادة inference. [Calculated] رفع ×2 لكل ضلع يضاعف عدد البكسلات أربع مرات، من 12 إلى 48 MP تقريبًا.
- **الثابت والنطاق** — افصل إعادة استعمال الناتج عن وسيط النقل في فرع واحد. لا تحذف PNG النهائي المطلوب ولا تستبدله بسطح كامل يحتجز ذاكرة أعلى دون حجز. احفظ ICC ونقل metadata من الأصل وتمييز RGB المعتم وRGBA والعمق وخيار الوقت. لا تعِد تشغيل النموذج لكل تغيير جودة.
- **الإثبات** — في `integration_test/upscale_format_test.dart` و`integration_test/upscale_alpha_test.dart` بدّل الجودة والصيغة ثلاث مرات ثم احفظ الطلب الأخير. مرور استدلال واحد، اختفاء دورة PNG الزائدة في الفرع المختار، وتطابق الأبعاد واللون والشفافية والوقت. افشل القراءة قبل التسليم وأغلق المحرر للتأكد من تحرير الناتج وفق L1.

<a id="p4"></a>

### P4 · P2-03 · جسر المنصة إلى AVIF

- **المسار** — `lib/features/image_ops/data/image_encoder.dart`، `ImageEncoder._tryEncode` بعد تعذر التحويل المباشر → `lib/features/image_ops/data/native_image_encoder.dart`، `NativeImageEncoder.bakeUpright` → `android/app/src/main/kotlin/app/naqaa/hayn/PlatformDecoder.kt`، `PlatformDecoder.bakeUprightToFile` ثم `_readTemp`، أو `ios/Runner/AppDelegate.swift`، `ImageBaker.bakeUprightPng` → `DarkLibCore.transcode` في سلسلة A1.
- **الدليل** — [Verified] يمر الناتج المخبوز عبر PNG قبل إعادة فكّه في Rust في هذا الفرع. يتفرع PQ AVIF في Android إلى toneMapPqAvif وHLG HEIC قد يسقط إلى HeifHlg.decodeSdr. يوجد fallback أخير لـflutter_avif.
- **الثابت والنطاق** — استهدف مصدرًا يتطلب مفك المنصة مثل HEIC. قلّل دورة PNG مع إبقاء مساحة اللون والاتجاه وألفا HEIC ورفض التالف والعمق المطلوب والفرق بين HDR ونسخة SDR. لا تُعد ByteArrayOutputStream لكامل الصورة على Java heap ولا تتجاوز رفض DarkLibPreservationFailure.
- **الإثبات** — أجبر تعذر التحويل المباشر ثم نجاح الجسر على HEIC معتم وشفاف ومصدر HLG. اثبت محرك الخرج وعدد دورات PNG وبايتات الملفات المؤقتة. افحص التدرج والاتجاه والألفا والعمق بقارئ مستقل، واختبر فشل tone mapping ورفض الحفظ. افحص ترسانة AVIF على الجهازين.

<a id="l1"></a>

### L1 · P2-04 · احتفاظ سجلّ المهام ببيانات لم تُستهلك

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [IMG-65](14-ISSUES.md#img-65--p2--سجل-المهام-يحتفظ-بحمولة-المعاينة-بعد-الفشل-أو-الإلغاء-l1).

- **المسار** — `lib/features/image_ops/presentation/compress_screen.dart`، `_CompressScreenState._apply` → `lib/features/image_ops/data/image_compress_task.dart`، `ImageCompressTask.run/cleanup`، أو `lib/features/image_ops/data/image_crop_task.dart`، `ImageCropTask.run/cleanup`، أو `lib/features/image_ops/data/image_upscale_task.dart`، `ImageUpscaleTask.run/cleanup`. يحتفظ `lib/core/isolates/task_runner.dart`، `_stopAndClean → TaskState.copyWith` بالكائن الأصلي حتى إزالة السجل.
- **الدليل** — [Verified] تُصفّر `_precomputed` عند الاستهلاك فقط، و`_upscaledBytes` كذلك عند الرفع. الفشل قبل قراءة الأصل أو إلغاء دفعة قبل عنصر المعاينة قد يترك المرجع داخل تاريخ المهمة. لا يحرر cleanup هذه الحقول.
- **الثابت والنطاق** — أفرج عن حمولة التنفيذ عند كل نهاية وإن لم تُستهلك، حتى عند فشل تنظيف آخر. احفظ بيانات retry ومعرّفات النتائج وإتمام الاستبدال ومهام الانتظار المؤقت ونتائج الفيديو المحتفظ بها عمدًا. لا تمسح السجل لإخفاء الاحتفاظ.
- **الإثبات** — احتفظ بصف المهمة في `test/task_runner_test.dart`. افشل قراءة الأصل بعد تمرير المعاينة، ألغِ عند أول progress وقبل عنصر المعاينة في دفعة، واختبر تنظيفًا يرمي خطأ. بعد النهاية لا مرجع من المهمة للحمولة، وإعادة المحاولة تقرأ المصدر. كرر على الجهاز وافحص retaining paths وفق D-UI.

<a id="v3"></a>

### V3 · P2-05 · تطبيع الفيلم المجزأ لكل معاينة

- **المسار** — `lib/features/video_ops/presentation/video_editor_screen.dart`، `_VideoEditorScreenState._prepareReview` → `lib/features/video_ops/data/video_compress_task.dart`، `VideoCompressTask.run → encode → FfmpegRunner.run → rust.videoFacts → VideoEncoderChannel` (~333–427). ملكية المصدر في `lib/features/video_ops/data/video_source.dart`، `VideoSource.current/verifyRevision/retain/release`.
- **الدليل** — [Verified] عند fragmented على Android، أو على iOS مع صوت، يعيد FF تغليف كل المسارات مع copyts قبل تطبيق نطاق المعاينة لدى المرمّز. يُحذف مجلد التطبيع في finally. طلب نطاق ثانٍ يبدأ تطبيعًا جديدًا.
- **الثابت والنطاق** — احصر إعادة الاستعمال في نفس جلسة التحرير والمصدر والمراجعة الموثوقة وإعدادات التطبيع نفسها. لا تستعمل نتيجة جزئية أو متقادمة. احفظ التحقق من المدة والمسارات والأبعاد والدوران واللون والعمق وDolby Vision وإصلاح ذيل الصوت، وتحرير آخر قارئ فقط. لا تُنشئ cache دائمًا ولا تقتطع مراجع الفك من نطاق القص.
- **الإثبات** — في `integration_test/video_fragments_test.dart` اطلب معاينتين منفصلتين ثم تصديرًا كاملاً من نفس المراجعة. عند اختيار إعادة الاستعمال يجب ألا يتجاوز عدد التطبيع الناجح مرة واحدة. غيّر المراجعة وألغِ أول محاولة واملأ القرص. لا مشاركة للناقص، ولا تطبيع لملف عادي. قارِن PTS وحزم الصوت الأخيرة وتحقق من زوال النسخة بعد آخر مستخدم. D-END.

<a id="v4"></a>

### V4 · P2-05 · مجلد تطبيع متروك بعد قتل العملية

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [VID-36](14-ISSUES.md#vid-36--p2--مجلد-تطبيع-الفيديو-يبقى-بعد-قتل-العملية-v4).

- **المسار** — `lib/features/video_ops/data/video_compress_task.dart`، `VideoCompressTask.run`، المجلد hayn-video-normalize- → عند التشغيل `lib/app/app.dart`، `_HaynAppState._launchHousekeeping` → `lib/core/storage/app_temp_cleanup.dart`، `AppTempCleanup.sweepOnLaunch → sweepTempDirectory → _isOwnedDirectory`.
- **الدليل** — [Verified] البادئة غير مدرجة ضمن `_ownedDirectoryPrefixes`. قد ينقطع finally بالقتل. إزالة النظام لمحتوى cache لاحقًا غير مضمونة.
- **الثابت والنطاق** — عالج مجلدات Hayn المتروكة فقط. استبعد مجلدًا حيًا أنشئ بالتوازي مع التنظيف والروابط الرمزية والمجلدات غير المملوكة. لا توسع المسح إلى cache الإضافات أو بيانات الاسترداد.
- **الإثبات** — في `test/app_temp_cleanup_test.dart` ضع شبيهًا بالاسم ومجلدًا متروكًا بملف جزئي ورابطًا ومجلدًا حيًا. شغّل التنظيف مرتين وافحص بقاء غير المستهدف. في اختبار معزول أوقف العملية أثناء التطبيع وتحقق من إزالة المتروك في التشغيل التالي.

<a id="w1"></a>

### W1 · P2-06 · استرداد Android يقرأ النسخة كاملة إلى heap

- **الحالة (2026-12-19)** — تُحقق منه في الكود وأُصلح: [EDIT-17](14-ISSUES.md#edit-17--p2--استرداد-الاستبدال-على-android-يقرأ-النسخة-كاملة-إلى-الذاكرة-w1). نتائج الجهاز في البند نفسه.

- **المسار** — `lib/features/image_ops/data/in_place_replacer.dart`، `InPlaceReplacer.replace` → `lib/features/image_ops/data/native_in_place_editor.dart`، `NativeInPlaceEditor.editInPlace` → `android/app/src/main/kotlin/app/naqaa/hayn/MainActivity.kt`، `editAssetInPlace` → `android/app/src/main/kotlin/app/naqaa/hayn/InPlaceWriter.kt`، `InPlaceWriter.write → restore` (~273).
- **الدليل** — [Verified] بعد فشل الكتابة يخصص backup.readBytes مصفوفة Java بطول الأصل قبل فتح وجهة الاستعادة. قد تنفد الذاكرة في لحظة الاسترداد.
- **الثابت والنطاق** — نقل محدود الذاكرة مع فحص إمكانية فتح النسخة وحجمها قبل المساس بالوجهة، والتحقق بعد الإغلاق. أبقِ مراتب Refused وRestored وDamaged وتسلسل scan والتراجع عن الاسم وMIME وحفظ النسخة في السلة عند الفشل. لا تغيّر الإذن أو سلوك Photos.
- **الإثبات** — `integration_test/in_place_test.dart`، حالتا EDIT-01 والإخفاق write+restore. استخدم أصلين بفارق حجم كبير وافحص أن أكبر مصفوفة استعادة لا تنمو مع الملف. احقن قراءة جزئية وفشل إغلاق. طابق بصمة الأصل عند النجاح وعدد صفوف MediaStore بعد تغيير الصيغة. عند فشل الاستعادة تظل النسخة قابلة للاسترداد ولا تعلن نجاحًا.

<a id="s1"></a>

### S1 · سياسة التزامن والحرارة

- **المسار** — مسارات G3 وA1 وA2 وQ1 وN2، مع `lib/features/library/presentation/providers/thumbnail_cache.dart`، `ThumbnailCache.load` → `lib/core/async/concurrency_limiter.dart`، `ConcurrencyLimiter.run`. JPEG المتتابع من `lib/features/image_ops/data/image_encoder.dart`، `ImageEncoder.jpegRoute → _tryEncode → DarkLibCore.jpegReencode` → `native/darklib/src/api/codec.rs`، `jpeg_reencode` → `native/darklib/src/engine/codec/jpeg_stream.rs`، `Options::default/reencode_with` → `native/darklib/src/engine/codec/huffman.rs`، `optimize → split`.
- **الدليل** — [Verified] بوابة مهمتين، مصغرات بستة طلبات، وMainActivity في G3 يملك regionExecutor بعاملين ومنفّذات مستقلة للفك والمعاينة وAVIF. يطلب JPEG حتى 8 عمال بحسب الجهاز. يصل A2 إلى 4، ويستعمل RE ‏Rayon في مسار ravif، ويطلب Q1 أربعة لخيار CPU. يطبق `MusicRemover.applyThermalPacing` في N2 تأخيرًا محليًا. لا توجد حصة CPU مشتركة لهذه المواقع.
- **الثابت والنطاق** — **موقوف عند D-CPU.** إن أثبت التتبع تنافسًا، اضبط مصدرًا واحدًا أولًا تحت ضغط التصفح أو الحرارة. احفظ أولوية الصور الظاهرة ومنع تجويع الدفعات وتسلسل الجلسات الخاصة بالعتاد. لا تجمع حدود الطلبات كعدد خيوط فعلي ولا تعمم مؤقت الصوت أو تغيّر جودة الترميز.
- **الإثبات** — شغّل `integration_test/performance_test.dart` للتصفح منفردًا ثم مع JPEG وAVIF ثم أثناء تصدير فيديو. ثبّت الجهاز ومعدل التحديث والمدخل والحالة الحرارية. قارِن p95 للإطارات المتأخرة وزمن إنجاز الدفعة والطاقة والعمل المتبقي بعد الإلغاء. يلزم انخفاض المؤشر الذي أثبت التنافس مع ثبات الناتج وعدم تجويع العمل الخلفي أو تجاوز حدود [18-PERFORMANCE](18-PERFORMANCE.md). إن لم يظهر تنافس قابل للتكرار، أغلق القياس دون تغيير حدود التوازي.

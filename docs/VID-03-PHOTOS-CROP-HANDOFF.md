# VID-03 — اختلاف قصّ الحواف بين مصغّر Apple Photos والتشغيل

## البلاغ والحالة

أفاد المستخدم على آيفون فعلي بأن Hayn حفظ القص، وعرض المقطع بالجهة المختارة، وأن «الرجوع إلى الأصل» عمل في Apple Photos. في ألبوم Apple ظهر المصغّر صحيحًا، وعرض التشغيل مقطعًا مقصوصًا من جهة رأسية مختلفة. تكرر العرض على محاكي iOS 27.2 مع عنصر عدّله Hayn في المكتبة ومع ملفات مستوردة كعناصر جديدة. حالة اختلاف تشغيل Apple Photos مفتوحة في [VID-03](14-ISSUES.md#vid-03--p1--عرض-قص-ios-يختلف-بين-المصغّر-والتشغيل-ومحرر-photos).

مسار الحفظ في Hayn على iOS يكتب نافذة `clap` ويحتفظ بحزم الفيديو المشفّرة. مسار التشغيل داخل Hayn يمرّر نافذة العرض غير المتمركزة رأسيًا عبر `AVVideoComposition`. مسار الحفظ والتشغيل الفعليان في [VideoEditTask](../lib/features/video_ops/data/video_edit_task.dart) و[VideoAperturePlayer](../ios/Runner/VideoAperturePlayer.swift). كتابة حقول `clap` في الدالة `clap_node` في [DarkVid](../native/darkvid/src/edit.rs).

## 1. قياس المصغّر والتشغيل من الملف نفسه

استُخدمت عينة H.264 بأبعاد 640×368 ومدّة خمس ثوانٍ عند 30 إطارًا/ث. الإطار أربعة ألوان وحدّاها عند `x=320` و`y=184`. المستطيل المطلوب `(224,104,320,224)` بصيغة `(x,y,w,h)` من أعلى اليسار. يقع الحد الرأسي عند 35.7٪ من أعلى المستطيل المحدد، وعند 64.3٪ إذا بدأ المستطيل من `y=40`. طابق XCUITest اسم كل ملف في بطاقة معلومات Photos، والتقط المصغّر من الشبكة والتشغيل مع ظهور زر الإيقاف المؤقت. حُددت مساحة الفيديو من اللقطة وقورنت البكسلات ونسبة العرض إلى الارتفاع.

| الملف أو التغيير | مصغّر Apple Photos | تشغيل Apple Photos |
|---|---|---|
| `original` | كامل الإطار | كامل الإطار |
| `clap` بالإزاحة الرأسية ‎+32 | يبدأ عند `y=104`، وحد الألوان عند نحو 36٪ | يبدأ عند `y=40`، وحد الألوان عند نحو 64٪ |
| `clap-mirrored` بالإزاحة الرأسية ‎−32 | يبدأ عند `y=40` | يبدأ عند `y=104` |
| `sps` في H.264 مع مقاس 320×224 في مدخل العينة و`tkhd` | نافذة 320×224 من `(0,0)` | النافذة نفسها |
| `sps-stream` في H.264 بنفس SPS مع أبعاد الحاوية الأصلية | كامل الإطار | كامل الإطار |
| `sps` و`sps-stream` في HEVC | البكسلات تطابق `(0,0,544,328)` | البكسلات نفسها، ونسبة العرض تتبع مقاس الحاوية لكل ملف |
| `reference` بعد قصّ البكسلات وترميزها، في H.264 وHEVC | المستطيل المطلوب | المستطيل المطلوب |

كرّر `clap` في HEVC نفس اختلاف الجهة المقيس في H.264. قورنت SHA-256 لكل حزمة فيديو بالترتيب. طابقت الحزم الـ150 المصدر في متغيّرات `clap` وSPS لكلا الترميزين. قرأ FFmpeg المستطيل المطلوب في `clap` الموجب ونسختي SPS، وطابق المرجع المصيّر. قيم SPS في H.264 هي 112 و48 و52 و20 من اليسار واليمين والأعلى والأسفل بوحدة بكسلين. [بنية H.264](../test-data/crop-album/h264/structure.json) · [بنية HEVC](../test-data/crop-album/hevc/structure.json) · [نتائج iOS H.264](../test-data/crop-album/ios-h264-results.txt) · [نتائج iOS HEVC](../test-data/crop-album/ios-hevc-results.txt) · [لقطات المقارنة](../test-data/crop-album/apple-photos-h264-comparison.png)

## 2. مقارنة كاتب Apple بكاتب Hayn

ولّد `AVAssetWriter` على الماك ملفين H.264 مستقلين من الإطار الرباعي نفسه. استُخدم `AVVideoCleanApertureKey` لفتحة 320×224 وإزاحة أفقية ‎+64، مرة بإزاحة رأسية ‎+32 ومرة بإزاحة ‎−32. قرأ محلّل مستقل حقول `clap` الخام، ثم استُورد الملفان إلى Apple Photos على المحاكي.

| الملف | حقول `clap` بالترتيب (العرض، الارتفاع، X، Y) | بداية المصغّر من الأعلى | بداية التشغيل من الأعلى |
|---|---|---:|---:|
| DarkVid | `320/1, 224/1, 128/2, 64/2` | 104 | 40 |
| `apple-plus` | `320/1, 224/1, 64/1, 32/1` | 104 | 40 |
| `apple-minus` | `320/1, 224/1, 64/1, -32/1` | 40 | 104 |

أبعاد مدخل العينة 640×368 وأبعاد `tkhd` ‏320×224 في الملفات الثلاثة. لملف `apple-plus` أعاد `CMVideoFormatDescriptionGetCleanAperture` مع `originIsAtTopLeft: true` المستطيل `(224,104,320,224)`. أعاد `CVImageBufferGetCleanRect` المستطيل `(224,40,320,224)` بإحداثيات من أسفل اليسار. يصف الرقمان نفس النافذة لأن `368 − 40 − 224 = 104`. المصغّر ومولّد صور AVFoundation طابقا النافذة عند 104. بكسلات تشغيل Photos طابقت النافذة عند 40 من أعلى اليسار. اسم الدالة الداخلية المستخدمة في Photos غير مقاس. [الحقول الخام](../test-data/crop-album/clip-probe/aperture-values.txt) · [سجل قارئ Apple](../test-data/crop-album/clip-probe/mac-avf-apple.log) · [نتيجة اختبار الألبوم](../test-data/crop-album/clip-probe/apple-results.txt)

## 3. تعديلات الحاوية التي قيس أثرها

- لعينة `(256,110,365,203)` أعطى `AVAssetImageGenerator` الحد عند 36.6٪، و`AVPlayerLayer` مباشرة عند 63.4٪، وتشغيل Photos عند 63.3٪. أعاد تشغيل نفس الملف عبر `AVVideoComposition` الحد إلى 36.6٪. متغيرا `tapt` للفتحة الكاملة والمقصوصة أعطيا 63.4٪ في العرض المباشر. في العينة الزوجية أعطى مقاما الإزاحة 1 و2 نتيجة 63.6٪ نفسها. [قياسات الجولة](27-VIDEO-RESEARCH.md#13-جهة-القص-وتفاصيل-مهمة-الفيديو-2026-12-04) · [أدلة العارض](../test-data/ios-video-editor/diagnosis/)
- في تجربة سابقة على عينة بدوران 90°، ضبط `pasp` على 1:1 غيّر النسبة التي قرأها FFprobe من 5:6 إلى 1:1، وبقيت بكسلات `AVPlayerLayer` على حالها. أعادت نسخة بأبعاد كاملة في `tkhd` مع `pasp=1:1` قياس 720×1280 في فهرس Photos، وظهرت الدائرة المرجعية مقطوعة من اليسار أثناء التشغيل وفي تبويب الفيديو. النسخة المصيّرة 540×800 عرضت الدائرة كاملة في المسارين. [اختبار العرض ومحرّر Photos](27-VIDEO-RESEARCH.md#7-قص-ios-داخل-hayn-وphotos-وإعادة-التحرير-2026-12-04)
- `track-clip` أضاف `clip/crgn` للمسار عند `(224,104,320,224)`. `movie-clip-only` وضعه على مستوى الفيلم عند المستطيل نفسه. `movie-clip` وضع مستطيل الفيلم عند `(0,0,320,224)` ونقل المسار بمقدار `(-224,-104)`. عرضت المتغيّرات الثلاثة بكسلات الإطار كاملة في المصغّر والتشغيل. `track-canvas` أضاف إلى الحالة الأخيرة أبعاد 320×224 في `tkhd`، فتغيّرت نسبة العرض أثناء التشغيل وبقيت بكسلات الإطار كاملة. تطابقت حزم الفيديو الـ150 مع المصدر. أعاد مولّد الصور على macOS الإطار كاملًا لعينات MOV من هذه المتغيّرات. [نتائج Photos](../test-data/crop-album/clip-probe/clip-results.txt) · [سجل AVFoundation](../test-data/crop-album/clip-probe/mac-avf.log) · [ملفات الاختبار](../test-data/crop-album/clip-probe/fixtures/)

## 4. الحفظ على عنصر المكتبة وقص Photos نفسه

- اجتاز `integration_test/video_editor_test.dart` الحالات الـ12 على المحاكي. تحقّق اختبار `asymmetric crops keep both seams in the library player` من جهة القص داخل Hayn في أفقي وعمودي بدوران 90°. فتح اختبار Apple المستقل عنصر `hayn-asymmetric-quadrants` المعدّل على معرّفه نفسه. ظهر الحد في المصغّر عند نحو 37٪ وفي تشغيل Photos عند 64٪. [سجل تكامل Hayn](../test-data/crop-album/ios-hayn-hevc.log) · [لقطات عنصر المكتبة](../test-data/crop-album/ios-saved-item-fresh/hayn-asymmetric-quadrants/manifest.json)
- في اختبار PhotoKit مستقل، حُفظ قصّ `(360,130,800,450)` ونطاق 1.2–6.4 ثانية من MOV ‏H.264/AAC على نفس المعرّف. أعادت `.current` ملف `FullSizeRender.mov` مطابقًا لخرج DarkVid، وطابقت 193 حزمة فيديو و226 حزمة صوت نطاقي المصدر. أعاد الرجوع الأصل إلى 1280×720 ومدّة 8 ثوانٍ وبصمة المصدر. [ملفات اختبار الحفظ والرجوع](../test-data/ios-lossless-video-save/) · [وصف الاختبار](27-VIDEO-RESEARCH.md#10-حفظ-القص-والمدة-على-عنصر-photos-نفسه-بلا-إعادة-ترميز-2026-12-04)
- عند قصّ الحواف من داخل Apple Photos على محاكي iOS 27.2، بقي الأصل مطابقًا وظهر سجل `com.apple.photo` ومصغّر مقصوص. في اختبار H.264 مستقل افتُتحت جلسة ترميز HEVC بعد «تم» وقبل المشاركة، ثم توقفت خدمة التحويل بالشرط `minimumSegmentFrameCount > 0`. لم يُستلم ملف تعديل iOS مكتمل من تلك الجولة. على مكتبة اختبار macOS، قصّ Photos مصدر H.264 ‏1280×720 إلى HEVC ‏924×500 بحزم فيديو جديدة وإزاحة `clap` صفر. [مقارنة البنية](27-VIDEO-RESEARCH.md#8-مقارنة-بنية-قص-الحواف-من-المصدر-نفسه-2026-12-04) · [سجل التحويل](../test-data/photos-share-timing/)

## 5. قياسات Android وتقارير macOS

معرض Samsung 15.9.02.2 على Galaxy S25 Edge فعلي شغّل نسختي SPS بالقص الصحيح في H.264 وHEVC. في مصغّرة H.264 تطابق موضع الحواف وظهر فرق سطوع 74 من 255 بين رقعتين داخل اللون نفسه، وتكرر بعد إعادة فتح الألبوم. كان الفرق صفرًا في التشغيل ومصغّرة HEVC. عرض Samsung كامل الإطار مع `clap`. على محاكي Android 15، عرض Google Photos قص SPS في H.264 من أعلى اليسار وأعطى القص الصحيح في HEVC. [قياسات Samsung وGoogle Photos](27-VIDEO-RESEARCH.md#معرض-samsung-على-الهاتف) · [سجل مصغّرة Samsung H.264](../test-data/crop-album/samsung-h264-results.txt)

ظهرت في جولات المحاكي تقارير مهلات إيقاف XPC لخدمات النظام وتقارير `SIGTRAP` لخدمات منها `intelligencetasksd` و`splashboardd`. خلل جهة القص قيس أثناء تشغيل ناجح. تقرير خدمة تحويل Photos المذكور أعلاه وقع في تجربة ترميز قصّ Apple. [تقارير جولة مقارنة الألبومات](../test-data/crop-album/diagnostic-reports.json) · [تقارير جولة الكاتب وQuickTime](../test-data/crop-album/clip-probe/diagnostic-reports.json)

## أوامر إعادة القياس

الأوامر من جذر المشروع. يطبع مشغّل الاختبارات UUID للمحاكي المعزول في سطر `Simulator kept for inspection`. قيمة `SIMULATOR_UUID` في أوامر الالتقاط هي معرّف المحاكي الجديد لكل جولة.

```bash
bash tool/video_research/make_numbered.sh test-data/video-research
HAYN_KEEP_SIMULATOR=1 bash tool/test_ios_preservation.sh integration_test/video_editor_test.dart
bash tool/video_research/capture_crop_album_ios.sh "$SIMULATOR_UUID" test-data/video-research test-data/crop-album/rerun-saved --existing hayn-asymmetric-quadrants
```

```bash
python3 tool/video_research/crop_album.py prepare test-data/crop-album/h264
python3 tool/video_research/crop_album.py prepare test-data/crop-album/hevc --codec hevc
for codec in h264 hevc; do
  python3 tool/video_research/crop_album.py verify ffmpeg "test-data/crop-album/$codec"
done
bash tool/video_research/capture_crop_album_ios.sh "$SIMULATOR_UUID" test-data/crop-album/h264 test-data/crop-album/rerun-ios-h264
python3 tool/video_research/crop_album.py verify apple-photos-ios27.2-h264 test-data/crop-album/rerun-ios-h264
```

في جولة HEVC استُبدلت مسارات عينات H.264 ومجلد اللقطات بالمسارات المقابلة لـHEVC، وملف التوقعات بـ`apple-photos-ios27.2-hevc`.

```bash
mkdir -p test-data/crop-album/rerun-apple-native
swiftc -parse-as-library tool/video_research/write_apple_aperture.swift -o test-data/crop-album/rerun-apple-native/writer
test-data/crop-album/rerun-apple-native/writer test-data/crop-album/rerun-apple-native/apple-plus.mp4 32
test-data/crop-album/rerun-apple-native/writer test-data/crop-album/rerun-apple-native/apple-minus.mp4 -32
bash tool/video_research/capture_crop_album_ios.sh "$SIMULATOR_UUID" test-data/crop-album/rerun-apple-native test-data/crop-album/rerun-apple-capture apple-plus apple-minus
python3 tool/video_research/crop_album.py verify apple-photos-ios27.2-native-writer test-data/crop-album/rerun-apple-capture

python3 tool/video_research/crop_album.py verify apple-photos-ios27.2-quicktime-clip test-data/crop-album/clip-probe/photos
```

سُجّلت جولات H.264 وHEVC والكاتب الأصلي على مكتبات محاكٍ مؤقتة. مجلد `build` يحتوي الأدلة المحلية. تعريفات التوقعات وأدوات إعادة القياس في [crop_album_expectations.json](../tool/video_research/crop_album_expectations.json) و[أداة التقاط Photos](../tool/video_research/capture_crop_album_ios.sh).

---

## 6. الخلاصة الهندسية الحاسمة وقرار المستخدم الموحد (2026-12-05)

### السبب الجذري المثبت (توقف عن تعديل صناديق الحاوية!)

أظهرت التجارب أن مصغّر Photos وتشغيله يطبّقان `clap` بطريقتين مختلفتين. تكرر القياس مع ملف كتبه `AVAssetWriter` على محاكي iOS 27.2، وظهر الفرق نفسه في بلاغ المستخدم على الآيفون.

- لملف ارتفاعه المشفّر $H$ وفتحته $h$ وإزاحته الرأسية $v_{\text{off}}$:
  - مصغّر Photos (`AVAssetImageGenerator` / `CMVideoFormatDescriptionGetCleanAperture(..., originIsAtTopLeft: true)`) يطبّق: $y_{\text{thumb}} = \frac{H - h}{2} + v_{\text{off}}$.
  - قيس في تشغيل Photos وفي `AVPlayerLayer` المباشر الموضع $y_{\text{play}} = \frac{H - h}{2} - v_{\text{off}}$. النتيجة تطابق وضع إحداثي `CVImageBufferGetCleanRect` ذي الأصل أسفل اليسار في إحداثيات أعلى اليسار.
  - بالتالي لا يتطابق المصغّر مع التشغيل إلا إذا كان $v_{\text{off}} = 0$ فقط. وفي الفيديو العمودي بدوران `90°` (تصوير الآيفون المعتاد) ينعكس ذلك إلى القص الأفقي.
- حتى مع $v_{\text{off}} = 0$، يختل محرر Apple Photos نفسه ([§7](27-VIDEO-RESEARCH.md#7-قص-ios-داخل-hayn-وphotos-وإعادة-التحرير-2026-12-04))، وتتجاهل معارض Android والمتصفحات `clap` بالكامل فتكشف الأجزاء المقصوصة.
- كل بدائل القص بلا إعادة ترميز على iOS أُثبت عجزها: H.264 SPS تتجاهل الإزاحة، HEVC SPS تطبّق اليمين والأسفل فقط (لا توازن `top > bottom` وتسبب قصًا مزدوجًا مع `clap` في FFmpeg)، وصندوقا `clip/crgn` و`tkhd` translation تتجاهلهما AVFoundation وPhotos.
- وApple Photos نفسها تعيد ترميز البكسلات المقصوصة عند القص ([§8](27-VIDEO-RESEARCH.md#8-مقارنة-بنية-قص-الحواف-من-المصدر-نفسه-2026-12-04)) مع `clap` بإزاحة `0`.
- وعلى Android، قص نافذة SPS في H.264 تسبب في شرائط سطوع في مصغّر Samsung Gallery ([VID-12](14-ISSUES.md#vid-12--p2--شرائط-سطوع-في-مصغّر-h264-المقصوص-بنافذة-sps-في-samsung-gallery)) وانهيار مصغّرات >4K ([VID-02](14-ISSUES.md)) وتجاهل Apple لها عند المشاركة.

### قرار المستخدم المعتمد للمنصتين معًا (2026-12-05 — ينسخ قرار 2026-12-02 لقص الحواف)

**توحيد المنظومة على جميع المنصات (iOS وAndroid وغيرها):**

1. **قص المدة فقط (Trim-only، بدون قص حواف وبدون ضغط):** يبقى **100% بلا إعادة ترميز** عبر `DarkVid` (`elst` + نسخ الحزم بايتًا ببايت). سريع ولحظي وبلا فقد.
2. **قص الحواف (Spatial Crop — وحده أو مع قص المدة أو مع الضغط):** يُنفَّذ **بإعادة ترميز عتادية نظيفة لبكسلات الفيديو** إلى الأبعاد المقصوصة الفعلية (`VideoToolbox` عبر `AVAssetReader` + `AVVideoComposition` + `AVAssetWriter` على iOS، و`Media3 Transformer` عبر `Crop` effect على Android)، مع **نسخ الصوت كما هو بلا إعادة ترميز** (`audioBitrate = 0`) ما لم يطلب المستخدم إعادة ترميز الصوت في الضغط.
3. **لا كتابة لقص `clap` ولا لقص نافذة SPS بعد الآن.** يبقى *قراءة* `clap` ونافذة SPS في `DarkVid::inspect` فقط للتعامل الصحيح مع ملفات خارجية أو ملفات مقصوصة سابقًا.
4. **الحفظ في المحرر الموحد (`VideoEditorScreen`):**
   - قص المدة فقط: يدعم «حفظ» على نفس العنصر (حيث تدعمه المنصة، iOS عبر `PHContentEditingOutput` مع «الرجوع إلى الأصل») و«حفظ كنسخة».
   - قص الحواف (أو قص الحواف + المدة) **دون تفعيل الضغط الصريح (`_compress == null`)**: **يظل يدعم «حفظ» على نفس عنصر Photos في iOS عبر `PHContentEditingOutput` (قابل للرجوع إلى الأصل تمامًا كـApple Photos)** بالإضافة إلى «حفظ كنسخة».
   - تفعيل الضغط الصريح (`_compress != null`): «حفظ كنسخة» فقط كما في قرار 2026-12-04، ويُنفَّذ القص + المدة + الضغط في **مرور ترميز واحد** لا مرورين.

---

## 7. دليل التنفيذ الجراحي للوكيل المنفّذ (Execution Brief)

> **توجيه صارم قبل كتابة أي سطر كود:**
> - **توقف تمامًا** عن تجربة أي حيل حاويات (`clap` / `tapt` / `clip` / `SPS` / `com.apple.photo`). التشخيص محسوم والقرار معتمد.
> - **نفّذ بأصغر تغيير جراحي نظيف** فوق البنية الموجودة (`VideoCompressorNative` في iOS و`VideoCompressor.kt` في Android و`DarkVid::compress`) بدل اختراع مسار ترميز جديد من الصفر.
> - **نظّف الكود الميت** بعد التحقق وفق القاعدة 4 من [workflow.md](../.claude/rules/workflow.md).

### الخطوة 1 — التخطيط (DarkVid: `native/darkvid/src/compress.rs` و`api/video.rs`)

- أضف دالة تخطيط مخصصة لقص الحواف بلا ضغط صريح (مثل `compress::crop_plan` أو تمرير واضح يميّز «القص بجودة الأصل» عن «الضغط») بدل إعادة استخدام `Quality::Medium` عشوائيًا:
  - **الأبعاد:** قرّب عرض وارتفاع مستطيل القص إلى أعداد **زوجية** (`>= 2`) **قبل** حساب الكسور الممررة للمرمّز، حتى تطابق نسبة العرض في `Crop` أبعاد الإخراج **1:1** بلا تمديد ولا شرائط سوداء.
  - **الترميز (Codec):** طابق ترميز المصدر إذا كان له مرمّز عتادي متاح (H.264 ← H.264، وHEVC ← HEVC؛ وللمصدر HDR 10-bit اختر HEVC Main10 إن توفر `hevc_10bit` وإلا SDR وفق سياسة 2026-09-28). إن لم يتوفر مرمّز المصدر العتادي فاختر المتاح.
  - **معدل الإطارات:** أبقِ معدل إطارات المصدر كما هو (`fps = 0` في النداء الأصلي حتى لا يسقط إطارات أو يعيد شبكتها دون داعٍ).
  - **معدل البت / الجودة (حساس جدًا — قِسه على عينات حقيقية):**
    - لا تتجاوز ما يصرفه الأصل لكل بكسل (`cap = source_video_bitrate * (crop_w * crop_h) / (src_w * src_h)`) حتى لا يتضخم الملف كما حدث مع Photos في §8 (87 KB ← 161 KB).
    - وعند المصادر عالية الجودة (4K/8K كاميرا) تأكد أن معدل البت لا يهبط دون جودة الأصل المتوقعة للجزء المقصوص (استعمل سقفًا نسبيًا لمعدل المصدر أو `Quality::High` مع مراعاة عدم الهبوط غير المبرر على لقطات الكاميرا). قِس الحجم والجودة البصرية على عينة حقيقية من iPhone وS25.
  - **الصوت:** نسخ دائمًا (`copy_audio = true`, `audio_bitrate = 0`).
- **لا تزل قراءة `clap` وSPS من `inspect`** في `native/darkvid/src/edit.rs`: نحتاجها لقراءة الفيديوهات الخارجية أو المقصوصة سابقًا بشكل صحيح.

### الخطوة 2 — توحيد مسار المهام في Dart (`lib/features/video_ops/`)

- راجع التوجيه في [video_editor_screen.dart](../lib/features/video_ops/presentation/video_editor_screen.dart#L177-L202) و[video_edit_task.dart](../lib/features/video_ops/data/video_edit_task.dart) و[video_compress_task.dart](../lib/features/video_ops/data/video_compress_task.dart):
  - **قص المدة فقط (`_trim != null && _crop == null && _compress == null`):** يمر عبر `VideoEditTask` ← `DarkVid::edit` (بلا إعادة ترميز، `crop: null`).
  - **قص الحواف (مع أو بدون مدة) بلا ضغط (`_crop != null && _compress == null`):** يمر عبر المرمّز العتادي في مرور واحد، **مع دعم `saveOriginal: true`** على iOS عبر `VideoSource.saveEdit` (`PHContentEditingOutput`، وبامتداد `.mov`)، و`TaskType.crop` (أو `trim` عند الجمع) وبيانات التحقق الواضحة في تفاصيل المهمة (`VID-06`).
  - **وجود ضغط (`_compress != null`):** كما هو حاليًا (`VideoCompressTask`، مرور واحد يجمع القص والمدة والضغط، حفظ كنسخة فقط).
  - لا تستدعِ `coverFrame` في مسار القص بعد الآن (فالناتج بكسلات مقصوصة حقيقية بلا نافذة SPS).
- **انتبه لمحاذير `VideoSelection.cropPixels`:**
  - تأكد من أن الكسور المرسلة إلى iOS وAndroid مشتقة من المستطيل الزوجي النهائي (لا المستطيل الفردي قبل التقريب)، وتأكد من مطابقة `targetMedia` و`verifyVideoOutput` لها.

### الخطوة 3 — الفحوص الجراحية في جسر iOS (`ios/Runner/AppDelegate.swift`)

راجع `VideoCompressorNative` في [AppDelegate.swift](../ios/Runner/AppDelegate.swift#L2948-L3221) بدقة:
1. **حاوية الحفظ على الأصل:** عند `saveOriginal == true` يجب أن يخرج الملف `.mov` (`AVFileType.mov`) ليقبله `PHContentEditingOutput` بسلاسة.
2. **نطاق الوقت عند القص بلا مدة (`trim == null`):** في [video_compress_task.dart](../lib/features/video_ops/data/video_compress_task.dart#L168-L169) يُمرَّر حاليًا `startUs: 0, endUs: durationUs` دائمًا؛ تحقق ألا يقتطع هذا آخر إطار أو يخل بمزامنة الصوت عند القص بدون trim (مرّر `null` لـ`startUs`/`endUs` حين لا يوجد trim ولا تداخل نهاية مثل `VID-10`).
3. **الاتجاه والدوران (`0° / 90° / 180° / 270°`):** `rendersUpright` يصيّر البكسلات مستقيمة (`rotation = 0`, `tkhd == stsd == (w, h)`, وبلا `clap` مزاح). تحقق من الإحداثيات على فيديو أفقي وفيديو عمودي بدوران `90°` و`180°` و`270°` وعلى فيديو مقصوص مسبقًا بـ`clap`.
4. **الألوان وHDR:** تحقق من بقاء HLG/PQ 10-bit مع HEVC Main10، وتحقق من خصائص اللون لـSDR (ألا يُفرض BT.709 خطأً على مصدر Display P3 أو BT.601 إن أمكن الحفاظ على `colr` المصدر). وسجّل بوضوح سلوك Dolby Vision 8.4 (بقاء أساس HLG 10-bit).
5. **المحاكي مقابل الآيفون الحقيقي:** تأكد من سلوك `VideoCompressorNative.encoders()` على محاكي iOS (حيث قد تغيب المرمّزات العتادية) مقابل الآيفون الحقيقي (الذي يلتزم بالمرمّز العتادي فقط بقرار 2026-12-01).

### الخطوة 4 — الفحوص الجراحية في جسر Android (`android/app/src/main/kotlin/app/naqaa/hayn/VideoCompressor.kt`)

راجع `VideoCompressor.kt` في [VideoCompressor.kt](../android/app/src/main/kotlin/app/naqaa/hayn/VideoCompressor.kt#L118-L149):
1. **اتجاه إحداثيات `Media3.Crop` مع الدوران:** تأكد بالقياس على `0° / 90° / 180° / 270°` أن `Crop(left, right, bottom, top)` يعمل في إحداثيات العرض بعد الدوران (لا الإحداثيات المخزّنة قبل الدوران)، وأن الإشارة الرأسية (`1 - 2 * bottom`, `1 - 2 * top`) تطابق المعاينة بدقة البكسل.
2. **منع التمديد أو الهوامش:** لأن المستطيل قُرّب لزوجي قبل حساب الكسور، تحقق أن `Presentation.createForWidthAndHeight(width, height, LAYOUT_SCALE_TO_FIT)` يعطي الصورة المقصوصة كاملة الحواف بلا شرائط سوداء ولا تشويه نسبة.
3. **حدود العتاد لدقة 4K/8K على S25 Edge:** قِس قص فيديو 8K و4K HDR على S25 Edge وتأكد من عدم تجاوز سقف المرمّز العتادي (`c2.qti.hevc.encoder.hdr` حده 4096؛ `c2.qti.hevc.encoder` و`avc` حدهما 8192).
4. **مزامنة الصوت ونطاق الوقت:** عند القص بدون trim تأكد من عدم تمرير `ClippingConfiguration` لا داعي له إن لم يكن هناك trim أو `VID-10`، وتحقق أن حزم الصوت نُسخت بلا إعادة ترميز (`audioEncoder == null` أو مطابق للأصل).

### الخطوة 5 — تنظيف الكود الميت بعد إثبات النجاح

بعد أن تجتاز الاختبارات على المحاكيات والهاتفين:
- أزل مسارات كتابة `clap` وSPS غير المستخدمة (مثل `VideoEditTask.cropMethod` / `cropFor` / `_coverFor`، و`VideoCompressor.coverFrame` في Kotlin و`MainActivity.kt`، و`EditPlan.cover` / `put_cover` / `apply_crop` / `sps::with_window` إن لم يعد لها أي مستدعٍ). **أبقِ** `read_clap` و`sps::read_window` لـ`inspect`.
- راجع [VideoAperturePlayer.swift](../ios/Runner/VideoAperturePlayer.swift) و[video_playback.dart](../lib/features/library/presentation/widgets/video_playback.dart): ملفات Hayn الجديدة لن تحتاج إليه بعد الآن. قرّر صراحةً ووثّق: إما إبقاءه فقط كحماية لعرض الفيديوهات الخارجية التي قد تحمل `clap` مزاحًا، أو إزالته إن لم يعد مبرَّرًا — لا تتركه كودًا يتيمًا بلا سبب موثّق.

### الخطوة 6 — بوابة التحقق الإلزامية قبل إغلاق VID-03 وVID-12

المستخدم أتاح المحاكيات (iOS وAndroid) والهاتفين الموصولين (iPhone 13 Pro وGalaxy S25 Edge). **لا يُغلق أي بند قبل اجتياز التالي بقياسات ولقطات فعلية:**

1. **الوحدة والبناء:**
   - Rust: `cargo fmt --check`، `cargo clippy --all-targets --locked -- -D warnings`، `cargo test --locked` (في `darkvid` و`darklib`).
   - Flutter: `dart format`، `flutter analyze`، وكل `flutter test --no-pub`.
   - بناء Android `arm64-v8a` وبناء iOS دون توقيع.
2. **قص المدة فقط (التأكد من بقائه بلا إعادة ترميز):**
   - مقارنة SHA-256 لحزم الفيديو والصوت بالترتيب مع الأصل على iOS وAndroid ← **تطابق 100%**.
3. **اختبار مصغّر وتشغيل ومحرر Apple Photos (محاكي iOS 27.2 + iPhone 13 Pro بـiOS 18.7.2):**
   - فيديو أفقي `0°` + فيديو عمودي `90°` + `180°`/`270°`، لـH.264 وHEVC (وعينة HDR 10-bit HLG)، بقص غير متمركز `(224,104,320,224)` على أربع مناطق لونية ودائرة مرجعية:
     - مصغّر Photos ✅
     - تشغيل Photos ✅
     - محرر Photos: تبويب «فيديو» وتبويب «قص» وإعادة القص داخل Photos ثم «الرجوع إلى الأصل» ✅
     - مشغّل Hayn ✅
     - الحفظ على نفس العنصر (`PHContentEditingOutput`) ← بقاء المعرّف وعمل «الرجوع إلى الأصل» مع تطابق SHA-256 للأصل ✅
     - الحفظ كنسخة ✅
     - الصوت منسوخ بلا إعادة ترميز (تطابق بصمات حزم AAC عند عدم قص المدة أو تطابق نطاقها عند قص المدة) ✅
4. **اختبار Samsung Gallery وGoogle Photos (محاكي Android 15 + Galaxy S25 Edge):**
   - نفس مصفوفة H.264 وHEVC (أفقي وعمودي 90°)، وفيديو 8K من S25:
     - مصغّر وتشغيل Samsung Gallery: حواف صحيحة، نسبة الدائرة صحيحة، **فرق سطوع 0/255 في H.264 (إغلاق VID-12)**، ومصغّر 8K ينجح بلا `covr` (إغلاق الحاجة لـVID-02) ✅
     - Google Photos: مصغّر وتشغيل صحيحان في H.264 وHEVC ✅
5. **اختبار التوافق بين المنصتين (Cross-platform):**
   - ملف مقصوص على iOS يُفتح في Samsung Gallery وFFmpeg ← يظهر المستطيل المقصوص بالضبط بلا أي حواف مسرّبة ✅
   - ملف مقصوص على Android يُفتح في Apple Photos وFFmpeg ← يظهر المستطيل المقصوص بالضبط في المصغّر والتشغيل ✅
6. **تحديث الوثائق (بنفس الدفعة، بلا أي `git commit` أو `git push`):**
   - حدّث [14-ISSUES.md](14-ISSUES.md) (VID-03 وVID-12 وVID-01/02) و[27-VIDEO-RESEARCH.md](27-VIDEO-RESEARCH.md) و[16-HANDOFF.md](16-HANDOFF.md) و[17-TODO.md](17-TODO.md) بالنتائج المقيسة الفعلية.
   - على الآيفون الفعلي: التزم بـ`--keep-app-running` واستعادة نسخة `release` بعد انتهاء الاختبار كما في [16-HANDOFF.md](16-HANDOFF.md).

## 8. نتيجة التنفيذ

طبق Hayn القرار على المنصتين. سجّل [بحث الفيديو](27-VIDEO-RESEARCH.md) قياس الملف والمعارض ونسخ الحزم والحفظ والرجوع. سجل [T-20](17-TODO.md) تجارب Photos وHDR المتبقية.

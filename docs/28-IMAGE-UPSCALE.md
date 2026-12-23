# 28 — رفع دقة الصور

## السلوك

من شاشة الصورة الثابتة اختر «رفع دقة الصورة» في شريط الأدوات. تُفتح شاشة المقارنة والضغط (`CompressScreen`) مباشرة: يعالج هين النسخة المكبّرة ×2 ويعرضها في مكوّن المقارنة (`HaynComparisonViewer`) مع حجم الأصل مقابل الحجم الناتج أسفل خيار «تلقائي / متقدم»، مع إتاحة اختيار الصيغة والجودة والبيانات الوصفية وحفظ نسخة جديدة أو استبدال الأصل. يقرأ هين المورد الحالي بعد تعديلات الألبوم، ويستخدم تاريخ الالتقاط والموقع حسب الاختيار. يحتفظ الناتج باتجاه العرض وبملف ICC المتوافق وبالشفافية، وتُحمل البيانات الوصفية غير البكسلية عند تفعيل خيار الاحتفاظ بالمعلومات (مع حذف أبعاد/اتجاه المصدر القديمة).

المحرك الأول Fallin Soft بدقته الأصلية ×2 في كل محور. الحد 25,000,000 بكسل في المصدر (قرار المستخدم 2026-12-09)؛ فوقه يظهر الزر رماديًا ويقول لمسه إن رفع الدقة للصور الأقل من 24 ميغابكسل. تُرفع دقة الصور الحيّة في Photos من موردها الثابت الحالي. تعرض المقارنة «حفظ كنسخة» وتحفظ صورة ثابتة واحدة، ويبقى الفيديو المقترن على الأصل. تبقى تسلسلات الصور المتحركة خارج مسار رفع الدقة. تقرأ DarkLib صيغ JPEG وPNG وWebP وAVIF الثابتة. يستخدم HEIC مسار قراءة النظام، كما تستخدمه المصادر ذات ملف ICC غير RGB للتحويل إلى sRGB.

صور HDR وخريطة الكسب وما فوق 8 بت تُرفع دقتها من نسخة SDR بعمق 8 بت (UI-35). على Android يحوّل DarkLib صور BT.2020 PQ AVIF، بما فيها الألفا المرتبطة. يحوّل Android صور HLG HEIC عبر مفكك النظام، وعند تعذره يحوّل FFmpeg المشحون عينات BT.2020 HLG إلى sRGB وتعيد DarkLib تجميع الشبكة والاتجاه. تقتصر المعالجة البرمجية لـHLG على الصور المعتمة ببيانات لون مدعومة. [سجل التحويل](14-ISSUES.md#img-14--p1--تحويل-صور-hdr-المباشرة-إلى-sdr-على-android)

## العمل والتقدّم

يستغرق رفع الدقة ثانية لصورة 1795×1170 على iPhone 13 Pro و3.6 ثانية على Galaxy S25 Edge، و4 و13.9 ثانية لصورة 12 ميغابكسل (UI-36). تعرض شاشة المقارنة شريطًا تحت عبارة رفع الدقة يتقدم بعدد القطع المنتهية، ومهمة الخلفية تتقدم كذلك. الإلغاء يتوقف قبل القطعة التالية.

## التقسيم بين DarkLib وهين

- [DarkLib](../native/darklib/src/engine/upscale/mod.rs) لا تشغّل النموذج. تفحص المصدر وتعطي خطة القراءة وتقدير الذاكرة، ثم تفك الصورة وتقطّعها إلى قطع ثابتة 608×608: كل قطعة تملك 512 بكسل وتقرأ هامش 48 من كل جهة. النوافذ تبقى داخل الصورة متى كان ضلعها 608 فأكثر، والضلع الأصغر يُكمل بالانعكاس. تعيد DarkLib كل قطعة مكبّرة 1216×1216 إلى مكانها. للصورة الشفافة قطع إضافية تمرّر الشفافية نفسها على النموذج كصورة رمادية، للقطع التي فيها حافة شفافية فقط، والقطع الشفافة بالكامل لا تدخل النموذج (IMG-53). وتحفظ الناتج PNG بملف ICC المصدر. الواجهة في [api/upscale.rs](../native/darklib/src/api/upscale.rs): `plan_image_upscale` و`open_image_upscale` ثم `tile` و`put` و`finish`.
- هين يشغّل النموذج على عتاد الهاتف قطعة قطعة عبر قناة `hayn/upscale` ([ImageUpscaler](../lib/features/image_ops/data/image_upscaler.dart)):
  - iOS: Core ML بدقة 16 بت، `computeUnits = .all` فيضعه النظام على المحرك العصبي ([UpscaleNative.swift](../ios/Runner/UpscaleNative.swift)).
  - Android: LiteRT على Qualcomm NPU عندما تتطابق الشريحة مع نموذج مثبت وجاهز للتنفيذ. المسار العام هو GPU بدقة 16 بت مع حفظ برنامج GPU المترجم في الكاش بين الصور. [جسر Android](../android/app/src/main/kotlin/app/naqaa/hayn/UpscaleNative.kt)
  - يُحمَّل محرك الصورة ويُحرَّر عند الانتهاء أو الإلغاء. فشل تهيئة NPU أو أول بلاطة قبل إرجاع نتيجة يسمح بإعادة المحاولة على GPU. فشل NPU بعد تسليم بلاطة ينهي العملية ويسجّل خطأ المحرك لتبقى كل نتيجة من محرك واحد، وتستخدم العمليات التالية GPU في الجلسة نفسها.
- يمر العمل عبر بوابة الذاكرة المشتركة في هين. الخطة تحتسب 256 MiB للنموذج على العتاد تقديرًا لم يُقس بعد.

## دعم Android وقرار NPU (2026-12-10)

هين يشحن `arm64-v8a` بحد أدنى Android 7 (API 24). اختيار GPU يعتمد على قدرة برنامج التشغيل على تهيئة نموذج Fallin Soft، ويشمل الأجهزة التي لا تستخدم Snapdragon. مسار NPU يبدأ من Android 12 (API 31) وعنده حاليًا نموذج مثبت لشريحة `SM8750` فقط.

اعتمد المستخدم `HTP_OPTIMIZE_FOR_INFERENCE` مع `BURST` لمسار Qualcomm NPU. يجهز هين التشغيل في عامل الخلفية بعد عرض أول إطار، ثم يحرر ذاكرة النموذج حتى يحتاجه المستخدم. يصل الملف مترجمًا مسبقًا وتضم الحزمة مكتبات التنفيذ فقط. يختار الجسر النموذج من رمز `Build.SOC_MODEL` ومحتويات الحزمة. [نتائج اختبارات التخزين والتشغيل](14-ISSUES.md#ui-37--p2--تقطيع-الرسم-أثناء-رفع-دقة-الصور-على-android)

| الشريحة | اسم Snapdragon | توافق مسار Qualcomm مع Fallin Soft |
|---|---|---|
| `SM8850` | 8 Elite Gen 5 | يدعمه LiteRT/QNN وفق قائمة Google، وFallin Soft غير مختبر عليه |
| `SM8750` | 8 Elite | ثبت على Galaxy S25 Edge بنظام Android 17 |
| `SM8650` | 8 Gen 3 | يدعمه LiteRT/QNN وفق قائمة Google، وFallin Soft غير مختبر عليه |
| `SM8550` | 8 Gen 2 | يدعمه LiteRT/QNN وفق قائمة Google، وFallin Soft غير مختبر عليه |
| `SM8475` | 8+ Gen 1 | يدعمه LiteRT/QNN وفق قائمة Google، وFallin Soft غير مختبر عليه |
| `SM8450` | 8 Gen 1 | يدعمه LiteRT/QNN وفق قائمة Google، وFallin Soft غير مختبر عليه |

متطلبات حزمة Qualcomm الموصوفة لـFlutter هي `arm64` وAndroid 12 (API 31) أو أحدث، مع مكتبات تشغيل مطابقة للشريحة. الجدول أعلاه يطابق قائمة دليل Google المختصرة. جدول العتاد في مصدر LiteRT ‏2.3.2 أوسع: يربط 7+ Gen 3 (`SM7675`) و7 Gen 3 (`SM7550`) و6 Gen 1 (`SM6450`) بـHTP `V73`، و7+ Gen 2 (`SM7475`) بـ`V69`، و778G (`SM7325`) بـ`V68`. وجود الشريحة في الجدول يحدد جيل المكتبة المطلوب، ودعم Fallin Soft على أي منها لم يُقس. [دليل Qualcomm في LiteRT](https://developers.google.com/edge/litert/next/qualcomm#supported_socs) · [جدول العتاد في 2.3.2](https://raw.githubusercontent.com/google-ai-edge/LiteRT/v2.3.2/litert/vendors/qualcomm/supported_soc.csv) · [متطلبات Android NPU](https://developers.google.com/edge/litert/next/flutter#npu-acceleration)

ملف Fallin Soft الناتج للتجربة يحمل `soc_type=SM8750;arch=79` و`min_arch=79`. يستهدف QNN Context Binary شريحة بعينها، وللأجيال ملفات تشغيل Hexagon مختلفة مثل `V73Stub` و`V73Skel`. يمكن أن تشارك شرائح الجيل نفسه مكتبات Stub وSkel المطابقة لجيلها. مشاركة نفس الملف المترجم بينها تحتاج إثبات توافق مستقل، حتى عند تطابق جيل HTP. APK واحد يستطيع حمل عدة نماذج مترجمة، أو يستطيع المتجر توصيل حزمة الشريحة المطابقة، مع بقاء واجهة هين ومسار GPU عامين. [توافق QNN Context Binary لدى Qualcomm](https://workbench.aihub.qualcomm.com/docs/hub/faq.html) · [تعليمات ملفات التشغيل بحسب جيل HTP](https://github.com/google-ai-edge/LiteRT/blob/main/litert/vendors/qualcomm/doc/HTP_INSTRUCTIONS.md)

لـMediaTek وGoogle وSamsung وحدات عصبية ومسارات تشغيل مستقلة. دليل LiteRT يذكر Dimensity 7300 و8300 ضمن NeuroPilot، ويذكر Tensor G5 وG6 ضمن Tensor SDK. لدى Exynos 1580 وحدة NPU وفق مواصفات Samsung، بينما دليل LiteRT لـAI LiteCore يذكر Exynos 2500 و2600. يستخدم هين GPU لهذه الشرائح في نسخته الحالية. [MediaTek NeuroPilot](https://developers.google.com/edge/litert/next/mediatek#supported_socs) · [Google Tensor](https://developers.google.com/edge/litert/next/tensor-sdk#supported_socs) · [Exynos 1580](https://semiconductor.samsung.com/processor/mobile-processor/exynos-1580/) · [Samsung AI LiteCore](https://developers.google.com/edge/litert/next/samsung#supported_socs)

قياس حزمة الترجمة داخل الجهاز لجيل `V79`: شغلت المكتبات ‏46.9 MB داخل APK و113.6 MB بعد الاستخراج، منها 37.9 MB مضغوطة لمترجم `libQnnHtpPrepare.so`. في اختبار التشغيل من نموذج مترجم مسبقًا، أضاف توصيل مكتبات التنفيذ ونموذج `SM8750` نحو 17.62 MB إلى APK أداة القياس مقارنةً بحزمة GPU من البناء نفسه. حمل QNN النموذج خلال 189 مللي ثانية وشغله دون ترجمة. هذه أوزان APK الاختبار وليست تقديرًا لزيادة التوزيع لكل هدف أو لحجم التنزيل من المتجر. [توزيع مكتبات Qualcomm حسب الجهاز](https://github.com/google-ai-edge/flutter_litert/blob/main/doc/android_compiled_model_npu.md#runtime-distribution)

قبل إضافة هدف عتادي إلى الإصدار، يُترجم النموذج في بيئة البناء، ويُفحص إسناد كل العمليات إلى وحدة التنفيذ المستهدفة ومطابقة الناتج بمرجع ONNX Runtime. تختبر مصفوفة التوجيه وجود الحزمة وغيابها ورفضها، وتُقاس الدقة وزمن الاستدلال وسلاسة العرض على عتاد ممثل حيث يتوفر. أداة القياس استخرجت الملف المترجم من اختبار QNN السابق ثم حمّلته في حزمة مستقلة؛ بناء AOT على Linux لباقي أهداف الشرائح لم يُنفذ. سجل عمليات Fallin Soft يضم `MIRROR_PAD`، ووثائق LiteRT لا تضع هذه العملية ضمن عمليات MediaTek NPU المدعومة، فيلزم قياس التقسيم الفعلي عند ترجمة هذا الهدف. [تعليمات بناء Qualcomm AOT](https://github.com/google-ai-edge/LiteRT/blob/main/litert/vendors/qualcomm/doc/HTP_INSTRUCTIONS.md) · [مصفوفة العمليات](https://developers.google.com/edge/litert/inference#supported-operators)

### بديل المعالج حيث لا يعمل معالج الرسوميات (دراسة 2026-12-23، رفض المستخدم إضافته)

الآن يظهر خطأ حيث لا يقبل معالج الرسوميات النموذج ([VID-55](14-ISSUES.md)). رفض المستخدم تشغيل Fallin على المعالج لبطئه. والبديل المدروس QuickSRNet-Small ×2 المشحون أصلًا للفيديو (94 KB): ‏6 مليارات عملية ضرب لكل قطعة 512 مقابل 130 لـFallin في قطعة 608. القياس على معالج S25 Edge، نسخة release، وسيط بعد التشغيلة الأولى:

| النموذج | القطعة | 48 قطعة (12 ميقابكسل)، حسابًا |
|---|---|---|
| Fallin، ‏FP32 بأربعة خيوط / ثمانية | 1131 / 813 مللي ثانية | 54 / 39 ث |
| Fallin، ‏FP16 | 624 | 30 ث |
| Fallin، أوزان 8 بت | 428 | 21 ث |
| QuickSRNet بمسار الفيديو الحالي (بلا XNNPACK) | 115 | 5.5 ث |
| QuickSRNet مع XNNPACK، ‏FP32 / FP16 | 51 / 27 | 2.4 / 1.3 ث |

- Fallin بتكميم كامل 8 بت لم يُقس زمنه على الهاتف: أداة القياس أرسلت أرقامًا عشرية والنموذج يطلب أعدادًا صحيحة. فزمن «أوزان 8 بت» ليس الحد الأدنى.
- الجودة: على أربع صور صُغّرت للنصف ثم رُفعت، QuickSRNet أقرب إلى الأصل من Lanczos بـ0.1–4.7 dB. وعلى صور بحجمها الأصلي يزيد الحدة ولا ينظف الضوضاء كما يفعل Fallin. الصور والأدوات في `build/upscale-cpu-study/`.
- يقبل المفسّر قطعة 608 نفسها بتغيير مقاس المدخل، فلا يتغير تقطيع DarkLib ولا Dart. القطعة الأكبر تزيد الزمن نحو 1.4 مرة: نحو 7.5 ث لـ12 ميقابكسل على S25، تقديرًا.
- XNNPACK يُسقط العملية على المحاكي ([VID-19](14-ISSUES.md))، ومسار الفيديو يتجنبه.
- المتأثرون: المعروف أن LiteRT يحتاج OpenCL أو OpenGL ES 3.1 (لم نجد صفحة رسمية حالية تنص عليه)، و[إحصاء Google](https://developer.android.com/about/dashboards) (نوفمبر 2025) يعطي 1.35% من الأجهزة المحمولة تحت 3.1. لا يشمل ذلك من يفشل تعريفه، ولا يستبعد 32 بت التي لا يدعمها هين.

### وزن GPU وخيارات التوزيع

جرد APK هين الأصلي المسحوب من الجالكسي (`build/android-upscale-backends/ui-aot/original.apk`، 75,293,635 بايت) وجد `libLiteRtClGlAccelerator.so` بحجم 3,253,024 بايت داخل الحزمة دون ضغط. هذه مكتبة LiteRT المشتركة لـOpenCL وOpenGL. يحمل LiteRT مكتبة OpenCL وقت التشغيل من الجهاز، ولا يوجد `libOpenCL.so` داخل APK. يشترك رفع الدقة وفصل الموسيقى في المكتبة الرسومية، بينما يشغل ملف Fallin Soft العام 5,773,944 بايت مستقلة عن المكتبة. هذه أرقام APK المباشر؛ حجم التنزيل من المتجر غير مقاس.

يتضمن APK المباشر النموذج ومكتبات NPU افتراضيًا، بما في ذلك `flutter run --release`. يتضمن AAB المخصص لـPlay وحدة `fallin_npu`، وتجمع النموذج ومكتبات التنفيذ تحت شرط تثبيت `SM8750` وAndroid 12 أو أحدث. يقرأ التطبيق موارد الوحدة بعد التثبيت عبر نفس جسر التشغيل. [إعداد Gradle](../android/app/build.gradle.kts) · [استهداف الشريحة](../android/upscale-device-targeting.xml) · [Play Feature Delivery](https://developer.android.com/guide/playcore/feature-delivery/conditional)

```sh
flutter run --release
ORG_GRADLE_PROJECT_haynPlayDelivery=true flutter build appbundle --release
```

## النموذج وإعادة إنتاجه

توزيع Fallin Soft من renarchi مرخّص بـCC BY 4.0. الإسناد يظهر ضمن تراخيص التطبيق. [إصدار Fallin الأصلي](https://github.com/renarchi/Re-SISR/releases/tag/Fallin) · [إشعار الترخيص](../tool/upscale/NOTICE.txt)

- ONNX المنشور يزن 5,670,257 بايت. بصمة SHA-256 هي `487792c65406a6851a6bd48d5cbdcee75317fdc3e241f02fe7054936b9914d15`.
- [أداة التحويل](../tool/upscale/convert_fallin.py) تبني `ios/Runner/Models/fallin/fallin_x2_608.mlmodelc` (نحو 2.9 MB) و`android/app/src/main/assets/models/fallin/fallin_x2_608.tflite` (نحو 5.8 MB) من ONNX المنشور، بإصدارات [requirements.txt](../tool/upscale/requirements.txt):
  - تثبّت المدخل على 1×3×608×608 وتطوي حسابات الأبعاد (`onnxsim`)، وتستبدل خمس عمليات `Pad` سالبة بعمليات `Slice` مكافئة.
  - تستبدل عمليات لا يقبلها Core ML على iOS 15 أو معالج LiteRT الرسومي بمكافئات دقيقة: إعادة الترتيب في البداية التفاف ثابت بأوزان 0 و1، و`DepthToSpace` هو `pixel_shuffle`، والالتفاف العكسي التفاف عادي مع `pixel_shuffle`. الأوزان المتعلَّمة لا تتغير، وتُخزن في Core ML بدقة 16 بت.
  - تقارن كل ناتج بـONNX Runtime على النموذج الأصلي لقطعة من صورة حقيقية، وتفشل تحت الحد (60 dB لمسارات 16 بت، 120 dB لمسارات 32 بت). وتكتب ملفي اختبار الهاتف في `build/upscale-fixtures`.
- مشتق Android لـ`SM8750` في [ملفات بناء NPU](../android/fallin-npu-assets/models/fallin/aot/): أُنتج من النموذج نفسه باستخدام QNN ‏2.50.0 وLiteRT ‏2.3.2 و`HTP_OPTIMIZE_FOR_INFERENCE`، وثبتت مطابقته في ثلاث بلاطات. بصمته `5d4553810bb45b8204a8101fc1d186236ae0281b7a9a219115751f8436cc79e2`. ملف AOT لا يحتاج ترجمة على الجهاز. [مهمة Gradle للمكتبات](../android/fallin-npu-runtime.gradle)

```sh
uv venv -p 3.12 .venv && VIRTUAL_ENV=.venv uv pip install -r tool/upscale/requirements.txt
.venv/bin/python tool/upscale/convert_fallin.py 2x_Fallin_soft_renarchi_fp32.onnx
```

## التحقق

- Rust: نموذج بديل يكرر كل بكسل 2×2، فيجب أن يطابق الناتج المصدر بكسلًا بكسلًا عند أبعاد أصغر من قطعة وغريبة ومتعددة القطع. ويُختبر بقاء النوافذ داخل الصورة بهامشها، والانعكاس، ورفض قطعة بحجم خاطئ أو صورة ناقصة، والتدوير وملف ICC، ورفض المصادر خارج النطاق.
- المحاكي ([image_upscale_test.dart](../integration_test/image_upscale_test.dart)): التقدّم لكل قطعة والإلغاء بين القطع على Core ML الحقيقي، وفتح «رفع دقة الصورة» من العارض وحفظ PNG، وصور HDR وخريطة الكسب و16 بت، ومقارنة صورة حيّة اصطناعية وحفظ ناتجها الثابت مع بقاء موارد الأصل.
- الهاتف ([upscale_device_test.dart](../integration_test/upscale_device_test.dart)): قطعة صورة حقيقية مقابل ناتج ONNX Runtime على الماك (iPhone 13 Pro ‏56.8 dB وأكبر فرق 2 من 255، Galaxy S25 Edge ‏58.2 dB و3 من 255)، وأزمان الأحجام، وصور HDR.
- [اختبار توجيه Android](../tool/test_android_upscale_backend.sh) يقارن البلاطة بالمرجع، ويتحقق من الإلغاء ثم نجاح صورة متعددة البلاطات، ويطابق وحدة التنفيذ المتوقعة مع السجل دون فتح الألبوم. يتحقق من المعرّف `app.naqaa.hayn.upscaleqa` قبل تشغيل APK، ثم يزيل حزمة الاختبار بهذا المعرّف مباشرةً.

```sh
cargo +1.88.0 test --locked --manifest-path native/darklib/Cargo.toml
bash tool/test_ios_preservation.sh integration_test/image_upscale_test.dart
bash tool/test_ios_device.sh integration_test/upscale_device_test.dart <iphone-udid>
HAYN_TEST_TARGET=integration_test/upscale_device_test.dart bash tool/test_android_device.sh <serial>
bash tool/test_android_upscale_backend.sh <serial> qnn_npu
```

اختبار الهاتف يحتاج `build/upscale-fixtures` من أداة التحويل؛ السكربتان ينقلانه مع بقية الملفات.

# 28 — رفع دقة الصور

## السلوك

من شاشة الصورة الثابتة اختر «المزيد» ثم «رفع دقة الصورة». تُفتح شاشة المقارنة والضغط (`CompressScreen`) مباشرة: يعالج هين النسخة المكبّرة ×2 ويعرضها في مكوّن المقارنة (`HaynComparisonViewer`) مع حجم الأصل مقابل الحجم الناتج أسفل خيار «تلقائي / متقدم»، مع إتاحة اختيار الصيغة والجودة والبيانات الوصفية وحفظ نسخة جديدة أو استبدال الأصل. يقرأ هين المورد الحالي بعد تعديلات الألبوم، ويستخدم تاريخ الالتقاط والموقع حسب الاختيار. يحتفظ الناتج باتجاه العرض وبملف ICC المتوافق وبالشفافية، وتُحمل البيانات الوصفية غير البكسلية عند تفعيل خيار الاحتفاظ بالمعلومات (مع حذف أبعاد/اتجاه المصدر القديمة).

المحرك الأول Fallin Soft بدقته الأصلية ×2 في كل محور. الحد 25,000,000 بكسل في المصدر (قرار المستخدم 2026-12-09)؛ فوقه يظهر الزر رماديًا ويقول لمسه إن رفع الدقة للصور الأقل من 24 ميغابكسل. صور HDR وخريطة الكسب وما فوق 8 بت تُقرأ عبر النظام إلى نسخة SDR بعمق 8 بت ثم تُرفع دقتها (UI-35)؛ على Android تفشل PQ/HLG المباشرة لغياب محوّل نغمات موثّق. يرفض الصور المتحركة وLive Photos برسائل مستقلة. تقرأ DarkLib صيغ JPEG وPNG وWebP وAVIF الثابتة. يستخدم HEIC مسار قراءة النظام الموجود في هين، كما تستخدمه المصادر ذات ملف ICC غير RGB للتحويل إلى sRGB.

## العمل والتقدّم

يستغرق رفع الدقة ثانية لصورة 1795×1170 على iPhone 13 Pro و3.6 ثانية على Galaxy S25 Edge، و4 و13.9 ثانية لصورة 12 ميغابكسل (UI-36). تعرض شاشة المقارنة شريطًا تحت عبارة رفع الدقة يتقدم بعدد القطع المنتهية، ومهمة الخلفية تتقدم كذلك. الإلغاء يتوقف قبل القطعة التالية.

## التقسيم بين DarkLib وهين

- [DarkLib](../native/darklib/src/engine/upscale/mod.rs) لا تشغّل النموذج. تفحص المصدر وتعطي خطة القراءة وتقدير الذاكرة، ثم تفك الصورة وتقطّعها إلى قطع ثابتة 608×608: كل قطعة تملك 512 بكسل وتقرأ هامش 48 من كل جهة. النوافذ تبقى داخل الصورة متى كان ضلعها 608 فأكثر، والضلع الأصغر يُكمل بالانعكاس. تعيد DarkLib كل قطعة مكبّرة 1216×1216 إلى مكانها، وتستوفي الشفافية، وتحفظ PNG بملف ICC المصدر. الواجهة في [api/upscale.rs](../native/darklib/src/api/upscale.rs): `plan_image_upscale` و`open_image_upscale` ثم `tile` و`put` و`finish`.
- هين يشغّل النموذج على عتاد الهاتف قطعة قطعة عبر قناة `hayn/upscale` ([ImageUpscaler](../lib/features/image_ops/data/image_upscaler.dart)):
  - iOS: Core ML بدقة 16 بت، `computeUnits = .all` فيضعه النظام على المحرك العصبي ([UpscaleNative.swift](../ios/Runner/UpscaleNative.swift)).
  - Android: LiteRT على المعالج الرسومي وحده بدقة 16 بت، وبرنامجه المترجم محفوظ في ذاكرة التطبيق المؤقتة بين الصور ([UpscaleNative.kt](../android/app/src/main/kotlin/app/naqaa/hayn/UpscaleNative.kt)).
  - يُحمَّل النموذج لكل صورة ويُحرَّر بعدها. لا محرك بديل (قرار المستخدم 2026-12-09)؛ فشل العتاد يظهر خطأ المحرك ويُسجَّل في التشخيص (`MediaBackend.upscaleModel`).
- يمر العمل عبر بوابة الذاكرة المشتركة في هين. الخطة تحتسب 256 MiB للنموذج على العتاد تقديرًا لم يُقس بعد (T-23).

## النموذج وإعادة إنتاجه

توزيع Fallin Soft من renarchi مرخّص بـCC BY 4.0. الإسناد يظهر ضمن تراخيص التطبيق. [إصدار Fallin الأصلي](https://github.com/renarchi/Re-SISR/releases/tag/Fallin) · [إشعار الترخيص](../tool/upscale/NOTICE.txt)

- ONNX المنشور يزن 5,670,257 بايت. بصمة SHA-256 هي `487792c65406a6851a6bd48d5cbdcee75317fdc3e241f02fe7054936b9914d15`.
- [أداة التحويل](../tool/upscale/convert_fallin.py) تبني `ios/Runner/Models/fallin/fallin_x2_608.mlmodelc` (نحو 2.9 MB) و`android/app/src/main/assets/models/fallin/fallin_x2_608.tflite` (نحو 5.8 MB) من ONNX المنشور، بإصدارات [requirements.txt](../tool/upscale/requirements.txt):
  - تثبّت المدخل على 1×3×608×608 وتطوي حسابات الأبعاد (`onnxsim`)، وتستبدل خمس عمليات `Pad` سالبة بعمليات `Slice` مكافئة.
  - تستبدل عمليات لا يقبلها Core ML على iOS 15 أو معالج LiteRT الرسومي بمكافئات دقيقة: إعادة الترتيب في البداية التفاف ثابت بأوزان 0 و1، و`DepthToSpace` هو `pixel_shuffle`، والالتفاف العكسي التفاف عادي مع `pixel_shuffle`. الأوزان المتعلَّمة لا تتغير، وتُخزن في Core ML بدقة 16 بت.
  - تقارن كل ناتج بـONNX Runtime على النموذج الأصلي لقطعة من صورة حقيقية، وتفشل تحت الحد (60 dB لمسارات 16 بت، 120 dB لمسارات 32 بت). وتكتب ملفي اختبار الهاتف في `build/upscale-fixtures`.

```sh
uv venv -p 3.12 .venv && VIRTUAL_ENV=.venv uv pip install -r tool/upscale/requirements.txt
.venv/bin/python tool/upscale/convert_fallin.py 2x_Fallin_soft_renarchi_fp32.onnx
```

## التحقق

- Rust: نموذج بديل يكرر كل بكسل 2×2، فيجب أن يطابق الناتج المصدر بكسلًا بكسلًا عند أبعاد أصغر من قطعة وغريبة ومتعددة القطع. ويُختبر بقاء النوافذ داخل الصورة بهامشها، والانعكاس، ورفض قطعة بحجم خاطئ أو صورة ناقصة، والتدوير وملف ICC، ورفض المصادر خارج النطاق.
- المحاكي ([image_upscale_test.dart](../integration_test/image_upscale_test.dart)): التقدّم لكل قطعة والإلغاء بين القطع على Core ML الحقيقي، وفتح «رفع دقة الصورة» من العارض وحفظ PNG، وصور HDR وخريطة الكسب و16 بت.
- الهاتف ([upscale_device_test.dart](../integration_test/upscale_device_test.dart)): قطعة صورة حقيقية مقابل ناتج ONNX Runtime على الماك (iPhone 13 Pro ‏56.8 dB وأكبر فرق 2 من 255، Galaxy S25 Edge ‏58.2 dB و3 من 255)، وأزمان الأحجام، وصور HDR.

```sh
cargo +1.88.0 test --locked --manifest-path native/darklib/Cargo.toml
bash tool/test_ios_preservation.sh integration_test/image_upscale_test.dart
bash tool/test_ios_device.sh integration_test/upscale_device_test.dart <iphone-udid>
HAYN_TEST_TARGET=integration_test/upscale_device_test.dart bash tool/test_android_device.sh <serial>
```

اختبار الهاتف يحتاج `build/upscale-fixtures` من أداة التحويل؛ السكربتان ينقلانه مع بقية الملفات.

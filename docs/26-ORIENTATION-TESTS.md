# 26 — اختبارات الاتجاه في ألبوم الجهاز

آخر تحديث: **2026-11-29**. طلب المستخدم: لا يُعتمد ادعاء عن اتجاه الصور قبل رؤيته في ألبوم الجهاز الأصلي وفي التطبيق، وباختبار آلي يتحقق من الصور بنفسه دون أن يقرأها الوكيل كل مرة.

## الفكرة

صورة الاختبار مقسومة إلى أربعة ألوان: **أحمر أعلى اليسار، أخضر أعلى اليمين، أزرق أسفل اليسار، أصفر أسفل اليمين**، أفقية 400×300. أي تدوير أو قلب خاطئ ينقل لونًا واحدًا على الأقل من مكانه، فيكفي أن يقرأ السكربت لون مركز كل ربع وأبعاد الصورة ليحكم.

## الأدوات

| الملف | ما يفعله |
|---|---|
| `test_native/orientation_quadrants.swift` | `make <dir>`: يكتب بـApple ImageIO (كاتب مستقل عن كودنا) 24 ملفًا: JPEG وHEIC وAVIF بالاتجاهات 1 إلى 8، والبكسلات مخزنة بعكس الاتجاه حتى يُظهرها القارئ الصحيح بالشكل القياسي. `check`: يقرأ كما يعرض العارض (ImageIO مع الاتجاه) ويشترط الشكل القياسي. `layout`: يطبع ما يظهر دون حكم |
| `test_native/isobmff_orientation.py` | يطبع إشارات الاتجاه داخل HEIF/AVIF (`irot` و`imir` وربطهما بالعنصر الأساسي، ووسم EXIF) بمكتبة Python القياسية وحدها. و`set-irot` يغيّر بايت `irot` الموجود في ملف Apple دون تغيير أي حجم |
| `native/darklib/tests/orientation_quadrants.rs` | يمرّر الملفات على `codec::transcode` في DarkLib إلى PNG بلا بيانات، ثم يحكم عليها `check`. يعمل حين يُضبط `DARKLIB_ORIENTATION_IN` |
| `integration_test/orientation_album_test.dart` | على الجهاز: يحفظ كل أصل في المعرض، ويقرأ الصورة المصغّرة التي يعطيها المعرض نفسه، ثم يحوّل كما يحوّل هين (`ImageEncoder.encode`) إلى كل صيغة، ويحفظ الناتج في المعرض ويقرأ مصغّرته، ويحكم على الجميع آليًا. على iOS يجمع كل أصل ونواتجه بالترتيب في ألبوم «Hayn Orientation» للنظر في Photos |

## ما يعنيه كل ملف (المرجع)

المرجع هو ما تفرضه الصيغة، لا قارئ بعينه:
- **JPEG وHEIC:** يُعرضان باتجاههما (EXIF، و`irot/imir` في HEIC)، فيظهران بالشكل القياسي.
- **AVIF:** قارئات HEIF/MIAF تطبّق `irot/imir` وحدها وتتجاهل وسم EXIF. كاتب AVIF في ImageIO يكتب EXIF بالاتجاه ويضع `irot=0` (يثبته `isobmff_orientation.py`)، فملف `q-avif-oN` يُعرض ببكسلاته المخزنة. هكذا عرضه **Photos على iOS** و**Google Photos على Android** (لقطة شاشة لـ`q-avif-o6` على محاكي Android 15، 2026-11-29).
- **`q-avifirot-oN` (N = 3 و6 و8):** نسخة من ملف Apple نفسه بـ`irot` يطابق وسم EXIF، كما يكتب Apple ملفات HEIC (يكتب `irot/imir` وEXIF معًا). يُعرض بالشكل القياسي.

## التشغيل

```sh
xcrun swift test_native/orientation_quadrants.swift make test-data/orientation-quadrants/src
mkdir -p test-data/orientation-quadrants/src-irot test-data/orientation-quadrants/orientation-fixtures
for o a in 3 180 6 270 8 90; do
  python3 test_native/isobmff_orientation.py set-irot \
    test-data/orientation-quadrants/src/q-avif-o$o.avif test-data/orientation-quadrants/src-irot/q-avifirot-o$o.avif $a
done
cp test-data/orientation-quadrants/src/* test-data/orientation-quadrants/src-irot/* test-data/orientation-quadrants/orientation-fixtures/

# DarkLib على المضيف
(cd native/darklib && DARKLIB_ORIENTATION_IN=$PWD/../../test-data/orientation-quadrants/orientation-fixtures \
  DARKLIB_ORIENTATION_OUT=$PWD/../../test-data/orientation-quadrants/darklib-png \
  cargo test --locked --test orientation_quadrants)
xcrun swift test_native/orientation_quadrants.swift check test-data/orientation-quadrants/darklib-png

# محاكي iOS (HAYN_KEEP_SIMULATOR=1 يبقيه لفتح ألبوم Hayn Orientation في Photos)
HAYN_KEEP_SIMULATOR=1 bash tool/test_ios_preservation.sh integration_test/orientation_album_test.dart

# محاكي Android أو هاتف (يمكن تشغيله بالتوازي مع iOS)
HAYN_TEST_TARGET=integration_test/orientation_album_test.dart \
HAYN_EXTRA_FIXTURES=test-data/orientation-quadrants/orientation-fixtures \
  bash tool/test_android_device.sh emulator-5554
```

النتائج: `build/ios-orientation/<الوقت>/` و`build/android-device/<الوقت>/results/`، وفيها `orientation-report.json` والصور المصغّرة من المعرض (`album-*.png`) والنواتج (`out-*`). كل اختبار يترك صوره في معرض الجهاز.

## النتائج (2026-11-29)

محاكي iOS 27.2 (iPhone 17 Pro)، ومحاكي Android 15 (`Pixel_API_35_arm64`)، والمضيف (ماك). الأرقام لكل منصة من 27 أصلًا.

| ما فُحص | iOS | Android | الحكم |
|---|---|---|---|
| مصغّرة المعرض للأصل | 27 من 27 صحيحة | **20 من 27**: الملفات `q-avif-o2..o8` تظهر مدارة بوسم EXIF، بخلاف Google Photos | **IMG-29** |
| JPEG من JPEG وHEIC وAVIF | صحيح كله (ImageIO) | **HEIC بالاتجاهات المقلوبة 2 و4 و5 و7 كان خاطئًا؛ صحيح بعد إصلاح IMG-28** | **IMG-28** (أُصلح) |
| PNG | صحيح كله (ImageIO) | مثل JPEG: HEIC المقلوب كان خاطئًا، وصحيح بعد الإصلاح | **IMG-28** (أُصلح) |
| AVIF (DarkLib) | **AVIF مصدرًا: 10 من 11 كانت خاطئة؛ صحيحة كلها بعد إصلاح IMG-27** | **AVIF مصدرًا: 10 من 11 كانت خاطئة؛ صحيحة كلها بعد الإصلاح**؛ HEIC صحيح بعد IMG-28 | **IMG-27** (أُصلح) |
| HEIC (iOS وحده) | صحيح كله | — | |
| DarkLib على المضيف (`transcode` إلى PNG، الحكم بـImageIO) | — | — | `q-avifirot-o3/6/8` مدارة مرتين؛ `q-avif-oN` تُدار بوسم EXIF |

الصور المصغّرة التي حكم بها الاختبار أعيد فحصها مستقلًا بـ`orientation_quadrants.swift layout` على الماك، وطابقت. ورُئي على الشاشة: Photos على محاكي iOS (الشبكة)، وGoogle Photos على محاكي Android لـ`q-heic-o5` (صحيح) وناتجه JPEG من هين (مقلوب رأسيًا)، و`q-avif-o6` وناتجه JPEG (متطابقان).

**بعد إصلاح IMG-28 (2026-11-29، محاكي Android):** صفوف HEIC كلها صحيحة (24 من 24 تحويلًا)، والباقي من الفشل AVIF وحده (IMG-27 وIMG-29).

**بعد إصلاح IMG-27 (2026-11-29):** iOS ‏108 تحويلات صحيحة من 108 والاختبار ينجح كاملًا. Android ‏81 من 81، ويبقى فشل واحد: مصغّرة المعرض لسبعة ملفات AVIF (IMG-29، سلوك النظام، يبقى بقرار المستخدم 2026-12-01).

**Galaxy S25 Edge (Android 17، 2026-11-29):** ‏81 تحويلًا صحيحًا من 81، ومنها HEIC بمفكك Samsung (IMG-28 صحيح على الهاتف). المصغّرات السبع (IMG-29) كما في المحاكي، ومعرض Samsung نفسه يعرض `q-avif-o6` بوسم EXIF مطبّقًا (لقطة بفتح الملف وحده)، بخلاف Google Photos وPhotos.

**10-bit HEIC بالبلاطات على iOS (IMG-47):** ‏`heic10-q-jpeg-o1..8` من مجموعة F2 مستقيمة كلها بـ`check`؛ على المحاكي سلكت الرسم الكامل (`irot=0`)، فمسار البلاطات يُحكم على الآيفون.

**iPhone 13 Pro (2026-11-29):** ‏108 تحويلات صحيحة من 108، ومصغّرات Photos للأصول الـ27 كلها كما تعني الصيغة؛ والـ10-bit HEIC بالبلاطات (`irot` 90 و270) مستقيم.

## حدود ما ثبت

- شُغّل على Galaxy S25 Edge وiPhone 13 Pro (أعلاه).
- عينات AVIF الحقيقية من غير Apple (libavif وكاميرات Android) لم تُجرَّب؛ `q-avifirot` نسخة معدّلة ببايت واحد من ملف Apple.
- العارض داخل هين (البلاطات) لم يدخل الاختبار الآلي بعد؛ شبكة هين على Android تستعمل مصغّرة المعرض نفسها (IMG-29).

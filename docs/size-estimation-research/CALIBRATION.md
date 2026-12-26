# معايرة تقدير الحجم

الأرقام في [table.rs](../../native/darklib/src/engine/estimate/table.rs) مكتوبة بالأداة من ترميز حقيقي، ولا تُعدَّل باليد. شرح المعادلات في [model.rs](../../native/darklib/src/engine/estimate/model.rs).

## متى تُعاد

- تغيّر مرمّز أو سرعته أو إعداداته أو نسخته.
- أُضيفت صيغة، أو صور أفضل للتعلّم.

الاختبار `the_table_is_of_the_encoders_that_ship` يفشل إذا ابتعد مرمّز DarkLib عن الجدول أكثر من 30٪ إلى 40٪. تغيّر أصغر يمر، فأعد المعايرة مع كل تغيير مقصود. ولا يغطي مرمّزي المنصة (JPEG وHEIC على iOS).

## الخطوات

من `tool/size_bench`، على ماك (HEIC وJPEG الآيفون عبر `sips`). الصور في `per_images/` و`test-data/` محليًا.

```bash
cargo build --release --locked
```

صور الكاميرا في `test-data/camera` محليًا بالأسماء `c01` إلى `c11`: ‏`c01` إلى `c06` هي `IMG_0001` إلى `IMG_0006` من عينات محاكي iOS 26 (داخل الـruntime: ‏`Contents/Resources/SampleContent/Media/DCIM/100APPLE`)، و`c07` صورة آيفون من `test-data/live-photo`، و`c08` إلى `c11` من `Hayn-App`. `fnv` في [manifest.csv](../../tool/size_bench/manifest.csv) يكشف أي اختلاف.

الصور ومطابقتها للمثبت:

```bash
target/release/size_bench corpus ../../test-data/size-bench
```

احذف من [truth.csv](../../tool/size_bench/truth.csv) صفوف الصيغة التي تغيّرت (العمود الثاني)، ثم رمّز الناقص. الكل من الصفر نحو 8 دقائق:

```bash
target/release/size_bench truth ../../test-data/size-bench truth.csv
```

الدقة على صور لم يتعلم منها، قبل كتابة الجدول. `cv` تصنع مصغّرات الصور أول مرة في `test-data/size-bench/thumbnails`، و`thumbnail` و`size` بدل `content` تقيسان المصغّرة والأبعاد:

```bash
target/release/size_bench cv content ../../test-data/size-bench ../../test-data/size-bench/content.csv
```

```bash
target/release/size_bench score ../../test-data/size-bench/content.csv
```

الجدول، ثم فحوص DarkLib:

```bash
target/release/size_bench calibrate ../../test-data/size-bench ../../native/darklib/src/engine/estimate/table.rs
```

```bash
cargo test --manifest-path ../../native/darklib/Cargo.toml --locked --lib estimate::
```

**المقبول:** `cv` قريب من 8.7٪ متوسطًا، و`camera` من 8.9٪، ودفعات dev من 3.1٪. إن ساءت صيغة واحدة فالعلة في ترميزها أو صفوفها.

## إضافة صور

1. الملفات في `per_images/`، ولكل ملف سطر في [real.csv](../../tool/size_bench/real.csv): رمز، و`fnv`، ونوع، ومشهد (المتشابه في مشهد واحد)، و`new`.
2. `corpus` يتوقف لأن الصور غير المثبتة. إن كان الفرق صورك الجديدة وحدها فانسخ `manifest.csv` الناتج فوق المثبت. ثم `truth`، ثم `size_bench batches batches.csv`.
3. HEIC أندرويد من جوال: `heic_sizes_test.dart`، وأسطر `SIZE`.
4. **قبل كتابة الجدول** اقرأ `fresh` في `score`: خطأ النموذج على صور لم يرها. ثم `new` و`mine` بعد التعلّم.
5. دفعة تالية: غيّر `new` القديمة إلى `dev`، وإلا دخلت في `fresh`.

## إضافة صيغة

1. اسم في `Output` و`Output::ALL` ([model.rs](../../native/darklib/src/engine/estimate/model.rs))، وبالترتيب نفسه في `TARGETS` وترميزها في `encoded` ([main.rs](../../tool/size_bench/src/main.rs)).
2. الخطوات أعلاه. لا رقم يُختار باليد.

## الاستدعاء

من Dart ‏([size.dart](../../lib/src/rust/api/size.dart)، مولَّد):

```dart
final batch = SizeBatch(images: sources); // الأبعاد فقط، بلا فتح ملف
final outputs = <Output?>[for (final _ in sources) Output.avif8]; // صيغة لكل صورة، وnull لما لا يُحسب
await batch.total(outputs: outputs, quality: 80); // رقم فوري ونطاقه
for (final i in await batch.order(count: 64)) { // توقف متى شئت
  await batch.lookFile(index: i, bytes: await read(i)); // أو lookThumbnail بمصغّرة كاملة غير مقصوصة
  await batch.total(outputs: outputs, quality: 80); // أدق بعد كل صورة
}
batch.dispose();
```

ومن Rust: ‏`Batch` و`Model::SHIPPED.from_content` ‏([estimate](../../native/darklib/src/engine/estimate/mod.rs)).

- صورة واحدة: دفعة من واحدة، أو `batch.image` لأي صورة في الدفعة.
- تغيير الصيغة أو الجودة لا يعيد قراءة شيء. تغيير الأبعاد يحتاج دفعة جديدة بـ`scale` جديد.
- `lookFile` تعمل خارج خيط الواجهة، وأربع معًا مناسبة. الذروة نحو 120 MB على الماك.
- المستدعي في التطبيق: [compress_estimate_controller](../../lib/features/image_ops/data/compress_estimate_controller.dart) (64 صورة، اثنتان معًا، عبر بوابة الذاكرة)، و[batch_savings_estimator](../../lib/core/batch/batch_savings_estimator.dart) (64 من مصغّرات الشبكة). وصيغة كل صورة من `CompressEstimator.outputFor`.
- `lookFile` ترمي على ما لا تقرؤه DarkLib، وHEIC أوله: أعطِ `lookPixels` بكسلات المنصة بمقاس الأصل. المصغّرة لها `lookThumbnail`، بأوزانها وشكها (EXP-047). والتقدير يبقى كما كان.
- الفحص بكود التطبيق نفسه على المكتبة والصور الحقيقية، بعد `cargo build --release` في `native/darklib`:

```bash
flutter test --no-pub tool/size_bench/app_test.dart
```

## ما لا يشمله الرقم

- البيانات المرافقة: EXIF وICC وخريطة HDR ‏(gain map). الرقم للصورة وحدها.
- الصور المتحركة.
- HEIC من مرمّز Android: أرقامه من جوال Qualcomm واحد (EXP-042). `size_bench truth` لا تعيدها: احذف صفوف `heic_android` وشغّل `integration_test/heic_sizes_test.dart` على جوال، وأسطر `SIZE` في السجل هي الصفوف.
- صور HEIC يُنظر إلى شرائط منها على المنصتين (EXP-037).
- الاحتفاظ بالأصل حين يخرج الناتج أكبر منه: على المستدعي.

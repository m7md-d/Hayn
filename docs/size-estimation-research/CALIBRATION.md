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

الصور ومطابقتها للمثبت:

```bash
target/release/size_bench corpus ../../test-data/size-bench
```

احذف من [truth.csv](../../tool/size_bench/truth.csv) صفوف الصيغة التي تغيّرت (العمود الثاني)، ثم رمّز الناقص. الكل من الصفر نحو 8 دقائق:

```bash
target/release/size_bench truth ../../test-data/size-bench truth.csv
```

الدقة على صور لم يتعلم منها، قبل كتابة الجدول:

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

**المقبول:** `cv` قريب من 10.6٪ متوسطًا، ودفعات dev من 4.5٪. إن ساءت صيغة واحدة فالعلة في ترميزها أو صفوفها.

## إضافة صيغة

1. اسم في `Output` و`Output::ALL` ([model.rs](../../native/darklib/src/engine/estimate/model.rs))، وبالترتيب نفسه في `TARGETS` وترميزها في `encoded` ([main.rs](../../tool/size_bench/src/main.rs)).
2. الخطوات أعلاه. لا رقم يُختار باليد.

## الاستدعاء

```rust
let mut batch = Batch::new(Model::SHIPPED, facts); // من الفهرس، بلا فتح ملف
batch.total(Output::Avif8, 80);                    // رقم فوري ونطاقه
for at in batch.order(64) {                        // توقف متى شئت
    batch.look(at, Content::of_file(&bytes(at), 1.0)?);
    batch.total(Output::Avif8, 80);                // أدق بعد كل صورة
}
```

- تغيير الصيغة أو الجودة لا يعيد قراءة شيء. تغيير الأبعاد يعيدها: مرّر المقاس الجديد في `Facts` والنسبة إلى `of_file`.
- صورة واحدة: `Model::SHIPPED.from_content`.
- `of_file` خارج خيط الواجهة. أربعة خيوط: 2 ms للصورة، والذروة نحو 120 MB على الماك.
- HEIC لا تفكه DarkLib: أعطِ `of_pixels` بكسلات المنصة بمقاس الناتج. المصغّرة لا تصلح، تفاصيلها غير تفاصيل الأصل (EXP-010).

## ما لا يشمله الرقم

- البيانات المرافقة: EXIF وICC وخريطة HDR ‏(gain map). الرقم للصورة وحدها.
- الصور المتحركة.
- HEIC من مرمّز Android: لا أرقام له. أرقام ImageIO ليست له.
- الاحتفاظ بالأصل حين يخرج الناتج أكبر منه: على المستدعي.

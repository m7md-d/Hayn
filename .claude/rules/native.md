---
paths:
  - "native/**/*"
  - "rust_builder/**/*"
  - "lib/src/rust/**/*"
  - "flutter_rust_bridge.yaml"
  - "android/**/*"
  - "ios/**/*"
---

# Rust والجسور الأصلية

- Rust يملك السياسة والتحقق القابلين للمشاركة؛ Swift/Kotlin يملكان الوصول لقدرات النظام. توحيد الواجهة لا يفرض إعادة كتابة ImageIO أو MediaCodec.
- لا `unwrap`/panic على مدخلات الملفات. افحص overflow والأبعاد وعدد العناصر وعمق المراجع قبل الحجز، وحدّ الذاكرة والتزامن. التقاط الاستثناءات لا يعالج OOM أو انهيار native process.
- احصر `unsafe` وموارد FFI، واشرح `SAFETY` والملكية والتحرير والإلغاء. اختبر نهاية العمر عند الفشل كذلك.
- لا تكتب container عامًّا جديدًا لتجنب اعتمادية دون مقارنة تكلفة الصيانة والتوافق. أي كتابة offsets تحتاج تحققًا مستقلًا من المحتوى والعلاقات.
- `ffmpeg_kit_flutter_new_min` مثبّت بدقة على `3.6.2` (LGPL، دون x264/x265): أول نسخة بمقطع arm64 لمحاكي iOS 26 وبلا arm64e الذي يرفضه App Store، ومعها FFmpeg 8.1.2. مع SPM المفعّل يدمجه Flutter عبر Swift Package Manager لا CocoaPods. لا ترفعه ضمن تعديل آخر.
- كل تغيير في فك AVIF أو عرضه أو ضغطه يمر بترسانة AVIF في Rust وعلى الأجهزة (`tool/test_avif_arsenal.sh`، [13-DEVELOPMENT](../../docs/13-DEVELOPMENT.md)). كل عيب AVIF جديد تُضاف حالته إلى `tool/avif_arsenal.py`.
- FRB runtime وcodegen متطابقان (`2.12.0` حاليًا). أعد التوليد عند تغيير API؛ لا تعدّل `frb_generated` أو Dart المولد يدويًا.
- راجع `native/darklib/CONTRIBUTING.md` و`docs/BUILD.md` و`docs/SUPPORT.md` داخل المكتبة. لا تضف nightly أو ABI جديدًا ضمن إصلاح جانبي.
- **الحد الأدنى لـRust هو 1.88** (`rust-version` في Cargo.toml)، مثبت مع القفل (`cargo +1.88.0 test --locked`، 2026-09-30). يفرضه `image 0.25.10`. تغيير اعتمادية يرفعه يُحدّث manifest والوثائق معًا بعد اختبار الإصدار الجديد.
- قبل إضافة backend: قِس فرق حجم الحزمة المثبتة لكل ABI، زمن البناء، الذاكرة، زمن التشغيل والجودة، وحدد codec المكرر الذي سيزال. لا تخلط حجم مجلدات build بحجم ما يشحن للمستخدم.

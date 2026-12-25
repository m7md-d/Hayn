# عينات انحدار الحفظ

عينات عامة، ليست من مكتبة المستخدم، وليست ضمن assets ولا تُشحن داخل التطبيق. الاختبارات تعمل أوفلاين بالملفات المودعة، والبصمات تثبت هويتها إذا تغير المصدر البعيد.

## من corpus libavif

نُزلت دون تعديل من [corpus libavif الرسمي](https://github.com/AOMediaCodec/libavif/tree/main/tests/data): الأولان في 2026-09-27، والبقية في 2026-09-30. رخصة كل ملف «same as libavif» بحسب [وصف العينات](https://github.com/AOMediaCodec/libavif/blob/main/tests/data/README.md)؛ نسخة الرخصة الكاملة في [LICENSE.libavif](LICENSE.libavif). مسار التنزيل: `https://raw.githubusercontent.com/AOMediaCodec/libavif/main/tests/data/<filename>`.

الخصائص أدناه كما قرأها ImageIO على الماك، لا كما يوحي الاسم.

| الملف | ما فيه | البند |
|---|---|---|
| `seine_hdr_rec2020.avif` | HDR مباشر Rec.2100 PQ، 10 بت | IMG-03/05 |
| `seine_sdr_gainmap_srgb.avif` | أساس SDR وخريطة ISO | IMG-10 |
| `seine_hdr_gainmap_srgb.avif` | أساس HDR (BT.709 PQ) وخريطة ISO | IMG-10، T-12 |
| `colors_wcg_hdr_rec2020.avif` | PQ بألوان خارج sRGB | IMG-03 |
| `seine_sdr_gainmap_srgb.jpg` | JPEG بخريطة ISO وMPF | IMG-06، T-09 |
| `apple_gainmap_new.jpg`، `apple_gainmap_old.jpg` | JPEG بخريطة Apple، وICC Display P3 وحده | IMG-04، IMG-08 |
| `color_grid_alpha_nogrid.avif` | لون بشبكة وألفا بلا شبكة | IMG-02 |
| `color_grid_alpha_grid_gainmap_nogrid.avif` | لون وألفا بشبكة، وخريطة ISO بلا شبكة، 10 بت | IMG-02، IMG-10 |
| `sofa_grid1x5_420.avif` | شبكة 1×5 | IMG-02 |
| `abc_color_irot_alpha_irot.avif` | ألفا واتجاه `irot` (ImageIO يقرأ 8) | IMG-07 |
| `paris_icc_exif_xmp.avif`، `paris_icc_exif_xmp.png` | ICC ‏sRGB مع EXIF وXMP | IMG-08 |

## من مرمّز Apple

`test_native/make_platform_fixtures.swift` يكتبها بـImageIO على الماك، من صور libavif أعلاه (والرخصة رخصة المصدر) أو من محتوى اصطناعي، فالكاتب مستقل عن DarkLib. التوليد ثابت: إعادة التشغيل تعطي البصمات نفسها (macOS 15، 2026-09-30).

| الملف | ما فيه | المصدر | البند |
|---|---|---|---|
| `apple_heic_10bit_p3.heic` | HEIC ‏SDR بعمق 10، Display P3 | أساس `seine_sdr_gainmap_srgb.avif` | IMG-13 |
| `apple_heic_hlg.heic` | HEIC ‏HLG بعمق 10 (Rec.2100) | `seine_hdr_rec2020.avif` محولًا بـCoreGraphics | IMG-03/05/14 |
| `android_hlg_chart.heic` | لوحة HLG بحجم 768×256 مع 16 مستوى إضاءة وألوان مشبعة | توليد اصطناعي بواسطة Core Image | IMG-14 |
| `android_hlg_grid.heic` | اللوحة نفسها بحجم 3840×1280، محفوظة في شبكة HEIF | توليد اصطناعي بواسطة Core Image | IMG-14 |
| `apple_heic_alpha.heic` | HEIC بألفا، 64×48: اللون (80,120,160) بألفا 64 ومربع أسود معتم في الوسط، فيميّز ألفا مقروءة من ألفا متجاهلة | اصطناعي، بلا رخصة | IMG-15، PROD-02 |
| `apple_heic_alpha_grid.heic` | الألفا نفسها بحجم 1280×960 (×20)، فيقسّمها ImageIO شبكة. ومعها مربع شفاف تمامًا (x 1090–1190، y 100–200 من الأسفل) بعيد عن حدود البلاطات، فيظهر خطأ موضع البلاطة ثقبًا منقولًا. والمربع الأسود (x 480–800، y 320–640) يعبر حدود 512 عمدًا | اصطناعي، بلا رخصة | IMG-15 (M-04) |
| `apple_png_p3_icc.png` | PNG بـICC ‏Display P3، ومعه `cICP` كتبه ImageIO | أساس `apple_gainmap_new.jpg` | IMG-08 |

يولّد اختبار Android اللوحتين محليًا على macOS بـ[مولّد HLG](../../../../test_native/make_android_hlg_charts.swift). يختبر Rust تركيب البلاطات بواسطة شبكة HEIF موجودة تُعدّل خصائصها في الذاكرة، مع حقن بكسلات مفكوكة بألوان معروفة. يبقى اختبار فك عينات Apple الفعلية ضمن اختبار Android.

### عينات PQ لمسار SDR

يفحص Rust وAndroid اللوحات الاصطناعية نفسها. يولّد [مشغّل العينات](../../../../tool/hdr_fixtures.py) المدخلات بقيم ST 2084، ويرمّزها بـ`avifenc`. على macOS يولّد [ImageIO](../../../../test_native/make_pq_sdr_reference.swift) المرجع المستقل من عينة Seine الموجودة في المستودع.

من جذر المشروع، يُشغّل Rust بـ`python3 tool/hdr_fixtures.py rust cargo test --manifest-path native/darklib/Cargo.toml --locked`. يحتاج Python 3 و`avifenc` (حزمة `libavif-bin` على Ubuntu). يستدعي `bash tool/test_android_hdr_sdr.sh <serial>` تجهيز العينات تلقائيًا. لتشغيل اختبار Android من لينكس، جهّز ملفات Apple على الماك باستخدام الوضع `apple` وانسخ اللوحتين والمرجع من `HAYN_HDR_FIXTURES` إلى مجلد محلي متاح من لينكس، ثم مرّر مساره في `HAYN_APPLE_HDR_FIXTURES`.

الملفات المولّدة تحت `build/hdr-fixtures/`. يحذف المشغّل مجلد التشغيل بعد النجاح أو الفشل. إذا بلغ توليد مجموعة ثلاث ثوانٍ أو أكثر، يحتفظ بها في كاش محلي. يتحقق المشغّل من اكتمال الملفات ويعيد استخدامها عند تطابق إصدار الأدوات ومدخلات المولّد.

| الملف | التمثيل | ما يرصده |
|---|---|---|
| `pq_chart_limited_10.avif` | 3840×1280، ‏BT.2020/PQ ‏YUV 4:2:0 بمدى محدود | تفسير المدى وحياد الرمادي |
| `pq_grid_rgb_12.avif`، `pq_flat_rgb_12.avif` | 3840×1280، ‏BT.2020/PQ ‏RGB identity، شبكة 4×2 وعنصر واحد | تطابق البكسلات في الشبكة |
| `pq_chart_rgb_12.avif`، `pq_rotated_rgb_12.avif` | 768×256، نسخة مستقيمة ونسخة تحمل دورانًا وانعكاسًا | مواضع البكسلات واتجاه القص |
| `pq_alpha_12.avif` | 768×256، أرباع ألفا 0 و64 و128 و255 بعد التقريب إلى 8 بت | قيم الألفا في فك PQ والحفظ ورفع الدقة |
| `pq_premultiplied_12.avif` | اللوحة نفسها بخيار `--premultiply` وعلاقة `prem` | فك مزج الألفا قبل منحنى PQ ومطابقة الناتج بعينة الألفا المستقلة |
| `pq_seine_imageio_sdr.png` | ‏ImageIO بطلب SDR إلى sRGB من `seine_hdr_rec2020.avif` | مرجع مستقل لمقارنة ألوان الصورة |

## ألفا HEIC مفكوكة بـFFmpeg

`apple_heic_alpha.gray`: طبقة الألفا في `apple_heic_alpha.heic` مفكوكة بمفكك HEVC في FFmpeg 7.1.3 على لينكس، مفكك مستقل عن DarkLib (2026-10-02). 64×48 بايتًا رماديًا بالمدى الكامل، صف بعد صف: 64 حيث الصورة شبه شفافة و255 في المربع المعتم. الأمر: استخرج تيار Annex-B من `hvcC` والعنصر 2، ثم `ffmpeg -f hevc -i alpha.hevc -frames:v 1 -f rawvideo -pix_fmt gray alpha.gray`. وفك FFmpeg المشحون مع التطبيق على S25 Edge أعطى القيم نفسها. يستعمله `tests/heif_alpha.rs` (IMG-15).

## بنية `apple_heic_alpha_grid.heic`

فُحصت بقارئ صناديق مستقل (macOS 15.6، 2026-10-02، ImageIO من نظام الماك). ما كتبه ImageIO:

- **الأساسي:** العنصر 7 من النوع `grid`، فيه ستة عناصر `hvc1` (العناصر 1 إلى 6) بعلاقة `dimg`: ثلاثة أعمدة وصفان، كل بلاطة 512×512 (`ispe`)، والأبعاد الكلية 1280×960. وصف الشبكة في `idat`: الإصدار 0، والصفوف−1 = 1، والأعمدة−1 = 2.
- **الألفا:** العنصر 14 من النوع `grid` أيضًا، وعلاقة `auxl` منه إلى العنصر 7، وخاصية `auxC` بالمعرّف `urn:mpeg:hevc:2015:auxid:1`. بلاطاته ستة عناصر `hvc1` (8 إلى 13) بعلاقة `dimg`، بالأبعاد نفسها. فالألفا **شبكة بحدودها نفسها لا ألفا لكل بلاطة**.
- **خصائص:** `irot` بزاوية 0 على الأساسي والألفا، و`colr` و`clli` على بلاطات الأساسي. الملف في `mdat` بعد `meta`، وحجمه 3820 بايتًا.
- **قراءة ImageIO للقيم:** اللون (79,119,159) بألفا 64 في أي موضع، ومربع أسود بألفا 255 يعبر حدود البلاطات، وثقب بألفا 0 في موضعه بدقة بكسل (الحد من الداخل ألفا 0، ومن الخارج 64). `sips -g hasAlpha` يعطي yes.
- **الحد:** لم يُبحث عن أصغر حجم يقسّمه ImageIO، فالسجل هو ما يكتبه ImageIO عند 1280×960 وبلاطة 512 بجودة 0.95.

## من HeifWriter على Android

`android_heifwriter_grid.heic`: ناتج `HeifWriter` (عبر `flutter_image_compress`) على Galaxy S25 Edge، بمرمّز `c2.qti.heic.encoder`، من PNG ‏16×12 بلون (80,120,160) (اختبار الهاتف «heic: primary Android encode decodes back»، 2026-10-02). كاتب مستقل عن DarkLib، وشكله ما يكتبه `MediaMuxer`: `mdat` قبل `meta` بحجم 64 بت، وشبكة 1×1 من بلاطة 512 وواصفها في `idat` (طريقة البناء 1)، وبلا `colr` ولا EXIF. يستعمله `tests/heif_inject.rs` (RUN-01، الخطوة 5)، ويتحقق `test_native/check_heif_inject.py` من الناتج بـlibheif.

## من libheif

`libheif_p3_icc.heic` و`libheif_p3_nclx.heic`: صورة 64×48 بأربعة أرباع (أحمر وأخضر وأزرق وأصفر من أعلى اليسار، بقيم P3 ‏(220,40,40) و(40,200,60) و(40,60,220) و(230,210,40)). كتبها libheif 1.23.4 عبر pillow-heif بجودة 100 (2026-10-02)، والأول بملف Display P3 من Apple (من `apple_png_p3_icc.png`)، والثاني بـ`nclx` (12/13/6، مدى كامل) بلا ICC. ألوانها في sRGB كما يحولها LittleCMS بملف Apple عند مراكز الأرباع: (240,0,23) و(0,204,12) و(34,61,228) و(235,209,0). يستعملها اختبار الهاتف لـIMG-21 (العرض والقص)، واختبار الجسر الحقيقي.

## WebP من libwebp عبر Pillow

`test_native/make_webp_fixtures.py` يكتبها بـPillow 12.3.0 (libwebp 1.6.0)، كاتب مستقل عن DarkLib. المحتوى اصطناعي بلا رخصة: تدرج 64×48، والشفافة نصفها الأيسر بألفا 64. التوليد ثابت (أعيد فأعطى البايتات نفسها، 2026-09-30). ImageIO يرى الألفا في الشفافتين وحدهما.

| الملف | القطع | البند |
|---|---|---|
| `pillow_webp_lossy_opaque.webp` | `VP8 ` وحدها | IMG-16 |
| `pillow_webp_lossy_alpha.webp` | `VP8X`، `ALPH`، `VP8 ` | IMG-16 |
| `pillow_webp_lossless_opaque.webp` | `VP8L`، بت ألفا 0 | IMG-16 |
| `pillow_webp_lossless_alpha.webp` | `VP8L`، بت ألفا 1 | IMG-16 |

## JPEG تدريجي من libjpeg-turbo عبر Pillow

`progressive.jpg`: تدرج اصطناعي 48×32 بلا رخصة (الأحمر `x*5`، والأخضر `y*7`، والأزرق 128)، كتبه Pillow 12.3.0 بـlibjpeg-turbo بجودة 90 و`progressive=True` (SOF2، ‏4:2:0، 2026-10-09)، كاتب مستقل عن DarkLib. يستعمله اختبار الجسر الحقيقي لـRUN-01 (الخطوة 6): الترميز التدفقي يرفضه بسبب مصنّف، لأن فك JPEG تدريجي يحفظ معاملات الصورة كلها.

P3 بـICC وحده بلا وسم لون آخر موجود في `apple_gainmap_*.jpg`؛ JPEG لا يحمل cICP.

## البيانات الوصفية من ExifTool وPillow

كاتبان مستقلان عن DarkLib (2026-10-10)، لاختبار النموذج الوسيط للبيانات الوصفية (`tests/metadata_model.rs`، وقارئه المستقل `test_native/check_metadata_model.py`). البكسلات تدرج اصطناعي 64×48 بلا رخصة كتبه Pillow 12.3.0، ثم أضاف ExifTool 13.59 البيانات:

- **`meta_rich.jpg`:** EXIF (الكاميرا والعدسة والتاريخ مع المنطقة الزمنية وGPS والارتفاع، و`Orientation` ‏6، وصورة مصغّرة في IFD1)، وXMP (`dc:title` و`dc:creator` و`dc:subject` و`photoshop:City` و`Iptc4xmpCore:Location`)، وIPTC-IIM بقيم تخالف XMP عمدًا ومعها ما ليس في XMP (`Headline` و`Credit`)، و`IPTCDigest` (المورد 0x0425) يطابقه، وملف Display P3 من `apple_png_p3_icc.png`. الأوامر: `-Make=… -GPSLatitude=… -Orientation#=6 "-ThumbnailImage<=…" -XMP-dc:Title=… -IPTC:By-line=… -IPTC:Headline=… -IPTCDigest=new "-icc_profile<=p3.icc"`.
- **`meta_extended_xmp.jpg`:** `meta_rich.jpg` ووصف XMP بنحو 72800 حرف (`-XMP-dc:Description=…`)، فقسّمه ExifTool إلى حزمة رئيسية وExtended XMP بـ`HasExtendedXMP` ‏`D725E577…`.
- **`meta_zxmp.png`:** ‏EXIF وGPS وXMP (وصف مكرر بنحو 5KB) وملف Display P3 من ExifTool، ثم أعاد Pillow كتابة XMP في `iTXt` **مضغوطًا** (`add_itxt(…, zip=True)`). مواصفة XMP لا تضغطه في PNG، وبعض الكتّاب يفعل.

## البصمات

| الملف | بايت | SHA-256 |
|---|---:|---|
| `abc_color_irot_alpha_irot.avif` | 10597 | `b371cc88244a873131e4d10ff9363d71ce4f41cf333bd4a491b38d970d9abd3b` |
| `color_grid_alpha_grid_gainmap_nogrid.avif` | 2870 | `c424c43fe4bab3b8ef37b86c0bab3851b850b94e5d46b9fae979586dae45de0a` |
| `color_grid_alpha_nogrid.avif` | 2373 | `bae56368b348b1d847e2bfb662522599f0c63dfe62fb68826c9e42a300ff405d` |
| `colors_wcg_hdr_rec2020.avif` | 20613 | `848d4e3ad357e73c9d7183146ab65ef2e5e4e482183d3617fcb7e31804a54110` |
| `paris_icc_exif_xmp.avif` | 21132 | `961bc38b61e60b7651fa20efa24269ae2f35e4958822a81c908c9bbf9b3f66e1` |
| `seine_hdr_gainmap_srgb.avif` | 122961 | `9bf9c6a7606951de07e4079cd63c2cfe379d95139cd99ab9142d8a6ee22d28c7` |
| `seine_hdr_rec2020.avif` | 87071 | `fd002bd4d51152b1cac533046ebfbc710aca7aaa519c0e7dc59d668aa12313ac` |
| `seine_sdr_gainmap_srgb.avif` | 129773 | `e0ebdb2f1f44c7d901e6b5f817eb2520eace344624cab0d57aaa929d05d6d971` |
| `sofa_grid1x5_420.avif` | 25409 | `c9e04ff9d90d7093454750fa33b7543ee5479e0cfb151e2c3d2ce6a16c1651c1` |
| `apple_gainmap_new.jpg` | 50824 | `492a94bd0636bcf15b3f560c68142a7783936c1597e78b0d0461d8be7fddc078` |
| `apple_gainmap_old.jpg` | 50742 | `2e4310a0dd37a98678e057e25d936bbc4f936bb6fe17380c0ce99e58ecaa603b` |
| `seine_sdr_gainmap_srgb.jpg` | 142972 | `1aaf0a1afa91a485c13e4ad696a3da1fe1ddd2675417e3812a23a9d13f765262` |
| `paris_icc_exif_xmp.png` | 153217 | `308bb51c3338ed9519cdaaa79186b934a21d1748d94120ed0348eb4f193d0988` |
| `apple_png_p3_icc.png` | 165136 | `d74a964e751c39ba180f9096fe772047ec5ecd351cf6edc0d89afa6679e19db7` |
| `apple_heic_10bit_p3.heic` | 77952 | `1b73a555c824ff7a8cc99d7ca14d9d3f53fbb4b3587f755c59a177ae8bda15b4` |
| `apple_heic_alpha.heic` | 830 | `2eaff577ba577254db2b4110c4f86e3dab46e4af777090229138f1beb0bb18ca` |
| `apple_heic_alpha_grid.heic` | 3820 | `137371a1dd16e016e8d6ddb2783b38ce5038ed1cbb0bd422e2077a78ae50a541` |
| `apple_heic_alpha.gray` | 3072 | `2b8c6694d3d953e5a08f0ffa3c092fde12b7b6417678580f2cdf59bd26beb535` |
| `apple_heic_hlg.heic` | 73083 | `d699edef45fa92d93331b3de94b8285372c89681a58a1a857d254175cbebafd6` |
| `libheif_p3_icc.heic` | 1201 | `4459f6e15e55ee2c409c16ae993e0e93321d69c739d25b8ab8b78661a25749f3` |
| `libheif_p3_nclx.heic` | 672 | `da44fa93a6b9d8b9643a459a89b4ec1cf5a34328f66b02edce9a465006bdcb8e` |
| `android_heifwriter_grid.heic` | 552 | `3df650c04f088cecdbedfb853c4f8a450158c222a9566a1845e7c690fa8fa9d1` |
| `pillow_webp_lossless_alpha.webp` | 72 | `ea86ca4d8c1020b91f0ad3db4784a2cfdc617d51e16f6de6638c6c9d7b5b99ca` |
| `pillow_webp_lossless_opaque.webp` | 60 | `08deddec4ba383d688bcf571e20faada915e99f7e4b4bd1b4abd4281375b62f9` |
| `pillow_webp_lossy_alpha.webp` | 314 | `d223a2fdcd9976431443eba88252fc5134e564262fff2b8872e9c4a5e2e809eb` |
| `pillow_webp_lossy_opaque.webp` | 266 | `beafd7b54b8f03cf37dbc5b1800f2d2a9482a6df6041e8001a64d933bebf21c4` |
| `progressive.jpg` | 672 | `add155dc2da8a63b503c0ade9db780ec89f0eea9b4f878adcc4eee8e38e61679` |
| `meta_rich.jpg` | 7173 | `d59e09c1d4e523512b4857229d2244ecb1d4822ca8950fc5cde7a445708d5556` |
| `meta_extended_xmp.jpg` | 80559 | `8126bf89443ea21599413fac080994888603ee3fd54a562ec3479e972ffbb5cd` |
| `meta_zxmp.png` | 1133 | `11d49d5de94332a7360ded6f42c206bda48a80f991bf7b03fa12e1bc6fed6ebd` |
| `libavif_alpha_gainmap_sdr.avif` | 1229 | `25b089b29eee4a3ffac2724cc7c321116cfb335bf63aa904306a1b4504dcb7ca` |
| `libavif_sequence_3frames.avif` | 4393 | `d9a49fa35e395b87902d752e91ae381d41ed79e227c0a8deb63b6db2408e3f4f` |
| `imageio_gray_icc.jpg` | 5034 | `e81b2a1ccb64ff1c619567d899c941ff4cc83c0cd83fd46ca1133617bebeaf39` |
| `exiftool_xmp_orientation.jpg` | 7596 | `9d05c037661dcb2d464bd14a1422c7f0b7eba521e388c3c72387fccd7989b38f` |
| `libavif_premultiplied.avif` | 494 | `db9556aa8aef451f6057cb72162baa6fab2f26a0167549f422b5049069908d9e` |
| `libavif_clap.avif` | 544 | `29b5bef317fdb427d3ecd8083bcab81d60736bdc938440a06502a2d2aa122623` |
| `derived_colr_order.avif` | 129773 | `3fd76fe31cf2b5c1a7c274f0958174d64f1940957a683a4f586d41495d582051` |
| `exiftool_motion_photo.jpg` | 7486 | `fe78c7e89732f59a70ed42a401239b1dbb69ca6d1c91468bed9d9cbffd59403f` |
| `exiftool_subsec.jpg` | 7185 | `cb65a22bc05b27baf5378f3c71651b34e4b0c06fc0c34d6c430ec970fccf2e06` |
| `exiftool_le.jpg` | 2749 | `e977544b8a52eeb59bbfcc27180a7faa46c269c071c850e64ce2140170c1889c` |

`libavif_alpha_gainmap_sdr.avif` (2026-11-29): كتبه `avifgainmaputil combine` من libavif 1.4.2 (Homebrew، مرمّز aom) من صورتين اصطناعيتين 64×64: أساس SDR بألفا (`--cicp-base 1/13/1`) وبديل PQ بعمق 16 (`--cicp-alternate 9/16/9`). أول عينة بألفا وgain map وأساس SDR معًا؛ عينة libavif الأخرى (`color_grid_alpha_grid_gainmap_nogrid.avif`) أساسها HDR فترفضها DarkLib قبل مسار الحفظ (IMG-30).

`libavif_sequence_3frames.avif` (2026-11-29): سلسلة AVIF بثلاثة إطارات 32×32 كتبها `avifenc --fps 2` (libavif 1.4.2)، ثم أضاف ExifTool 13 إليها Artist وGPS وXMP Creator، فوضعها في `moov/udta` وصندوق `uuid` علوي لا في عناصر `meta` (IMG-31).

`imageio_gray_icc.jpg` (2026-11-29): JPEG رمادي 32×24 بمكوّن واحد وملف «Generic Gray Gamma 2.2»، كتبه ImageIO على macOS 27 (IMG-36).

`exiftool_xmp_orientation.jpg` (2026-11-29): `meta_rich.jpg` بعد أن أضاف ExifTool 13 إلى XMP ‏`tiff:Orientation=6` وأبعادًا قديمة (`exif:PixelX/YDimension` و`tiff:ImageWidth/Length`) (IMG-37).

`libavif_premultiplied.avif` و`libavif_clap.avif` (2026-11-29): كتبهما avifenc 1.4.2: الأول `--premultiply` للون (200,100,50) بألفا 128 على 32×32، والثاني 64×48 بـ`--clap 32,1,24,1,0,1,0,1` (IMG-38).

`derived_colr_order.avif` (2026-11-29): مشتق من `seine_sdr_gainmap_srgb.avif` ببايتات قليلة: أول `nclx` في `ipco` صار 9/16 (BT.2020/PQ)، و`ipma` للعنصر الأساسي يشير إلى الثالث (1/13)، والعكس لعنصر tmap (IMG-40).

`exiftool_motion_photo.jpg` (2026-11-29): `meta_rich.jpg` مع XMP ‏`GCamera:MotionPhoto` و`MicroVideoOffset` كتبه ExifTool 13، وذيل MP4 مصطنع (40 بايتًا) بعد EOI بلا MPF (IMG-41).

`exiftool_subsec.jpg` (2026-12-01): `meta_rich.jpg` مع `SubSecTimeOriginal=361` كتبه ExifTool 13 (EDIT-16: كسور الثانية تُحمل مع تاريخ الالتقاط).

`exiftool_le.jpg` (2026-12-01): بكسلات `meta_rich.jpg` وEXIF نفسه (التاريخ والإزاحة والكاميرا وGPS والاتجاه 6) بترتيب البايتات الصغير `II`، كتبه ExifTool 13 بلا ICC (EDIT-16: كيف يقرأ معرض Android ‏HEIF بـEXIF ‏`II`).

`libavif130_pq_rgb_unspecified_stream.avif` و`libavif130_pq_yuv_unspecified_stream.avif` (2026-12-11): مخططا PQ من `tool/hdr_fixtures.py` (‏`pq_chart_rgb_12` بلا فقد 12 بت 4:4:4 بـ`--cicp 9/16/0`، و`pq_chart_limited_10` بـ10 بت 4:2:0 محدود بـ`--cicp 9/16/9`)، كتبهما avifenc 1.3.0 من Ubuntu 26.04 (aom 3.13.1). ترويسة AV1 فيهما بلا وصف لون (CICP ‏2/2/2)، والقيم في `colr` وحدها؛ avifenc 1.4.2 يكتبها في الاثنين. اختبار `pq_stream_without_colour_follows_the_container`. الحجمان 6325 و1674 بايتًا، وSHA-256:
- `libavif130_pq_rgb_unspecified_stream.avif`: `a7d8ec88f9f38e0afcc5bb732826614c13a6f664fd5e26c793559d956b63cef3`
- `libavif130_pq_yuv_unspecified_stream.avif`: `787723f7bbb6b2462151393cd4f7f20766692d774ce68aa0135590aa19407542`

## الاستخدام الحالي

`preservation.rs` يستخدم الأولين، وينشئ منهما مشتقين في الذاكرة فقط: تعطيل اسم علاقة dimg، وتغيير أول خانة IFD0 في EXIF إلى Orientation=6 دون تحريك offsets. كلاهما اختبار رفض، لا صورة مرجعية للعرض. القارئ المستقل في `test_native/inspect_preservation.swift`. اختبار الهاتف (`integration_test/android_device_test.dart`) يستخدم عينات HEIC الثلاث و`seine_sdr_gainmap_srgb.jpg` (Ultra HDR: XMP `hdrgm` وMPF). `tests/jpeg_mpf_strip.rs` ينظف عينات JPEG الثلاث ذات MPF، و`test_native/check_jpeg_mpf.py` يتحقق من الناتج بقارئ MPF مستقل (IMG-06). `tests/avif_alpha.rs` يفك ألفا عينات AVIF الثلاث الشفافة، و`test_native/compare_avif_alpha.swift` يقارنها بـImageIO وffmpeg (IMG-02). `tests/alpha_facts.rs` يقرأ ألفا كل العينات من الحاوية ويقارنها بما يراه ImageIO. `color_grid_alpha_nogrid.avif` هو الاستثناء: ImageIO لا يرى ألفا البلاطات فيه، والمواصفة تجيزها، ووصف libavif يعدّه ملفًا بألفا (IMG-02). بقية العينات مُحضَّرة للبنود المذكورة ولم تدخل اختبارًا بعد؛ وجودها هنا لا يعني أن بندها مختبر. لا عينة HLG من كاتب ثالث مستقل عن Apple بعد.

`upscale_fallin_45x41_rgb.bin` is packed RGB8 output from Fallin Soft through ONNX Runtime 1.32.0. The synthetic input and its padding are described in `engine/upscale/tests.rs` and the model adapter.

## من libavif محليًا

| الملف | ما فيه | المصدر | البند |
|---|---|---|---|
| `hayn_progressive_64.avif` | AVIF بطبقتين: الأولى 32×32 والأخيرة 64×64. يفصل حدًا لا يتسع إلا للطبقة الأولى | تدرج اصطناعي 64×64، بلا رخصة، بـ`avifenc 1.4.2 --layered --scaling-mode:u 1/2 src.png --scaling-mode:u 1 src.png` (aom 3.15.3) | IMG-59 |

## من libjpeg-turbo محليًا

| الملف | ما فيه | المصدر | البند |
|---|---|---|---|
| `jpeg_420_interleaved.jpg` | JPEG ‏99×67 بـ4:2:0، مسح واحد | `testsrc` من FFmpeg، بلا رخصة، بـ`cjpeg 3.2.1 -quality 92 -sample 2x2` | AUD-60 |
| `jpeg_420_separate_scans.jpg` | المعاملات نفسها، ومسح لكل من Y وCb وCr | الملف السابق بـ`jpegtran -scans` (`0; 1; 2;`)، بلا إعادة ترميز | AUD-60 |

- `jpeg_420_interleaved.jpg`: `0dd5b1ce4873cd531fb383a0e7e367bcf3f2a69a2686178dde40ee967c46f94a`
- `jpeg_420_separate_scans.jpg`: `59afed1284394dabff0e63d0a49cfcb5a6d2f3b94e05dd0fd1bb1a8497d092d2`

## من iPhone

| الملف | ما فيه | المصدر | البند |
|---|---|---|---|
| `iphone_odd_clap.heic` | HEIC بمقاس 201×151، مرمّز 202×152 وفيه `clap` | `apple_heic_10bit_p3.heic` مصغرة بهين على iPhone 13 Pro | IMG-78 |

# 20 — العمل على الجهازين (الماك ولينكس)

آخر تحديث: 2026-11-29. **قرار المستخدم (2026-11-29): العمل واحد على الجهازين.** قيود الماك السابقة (القرص الخارجي، وتجنّب البناء والمحاكي، والفحوص خطوة خطوة، وGradle بلا daemon، ومنع clean) وُضعت يوم كان الماك بذاكرة 8GB، وأُلغيت كلها. الماك الحالي يتحمل البناء والاختبار، ويجوز تشغيل محاكي Android ومحاكي iOS وبناءَيهما بالتوازي. الفرق الوحيد الباقي أن iOS (البناء، والمحاكي، والآيفون، وقارئا ImageIO وAVFoundation) يحتاج macOS، فما يمس iOS من جلسة لينكس يُسجَّل في [21-MAC-TASKS](21-MAC-TASKS.md).

(قبل ذلك، من 2026-10-02، كان التطوير الرئيسي على لينكس والماك لـiOS وحده؛ هذا التقسيم تاريخي.)

## 1. من يعمل ماذا

| العمل | لينكس | الماك |
|---|---|---|
| DarkLib: fmt وclippy والاختبارات وMSRV 1.88 | نعم | نعم |
| الجسر الحقيقي على المضيف (`libdarklib.so`، و`.dylib` على الماك) | نعم | نعم |
| توليد روابط FRB (`flutter_rust_bridge_codegen`) | نعم | نعم |
| Flutter: التحليل والاختبارات والتنسيق | نعم | نعم |
| بناء Android (debug وrelease، arm64) | نعم | نعم |
| اختبارات هاتف Android: الصحة (`tool/test_android_device.sh`) والأداء (`tool/test_performance.sh`) | نعم، والهاتف موصول به | نعم |
| بناء iOS، وXcode وPods وSPM | **لا** | **وحده** |
| محاكي iOS (`tool/test_ios_preservation.sh`) | **لا** | **وحده** |
| آيفون: التثبيت واختبار الأداء | **لا** | **وحده** |
| قارئا ImageIO وAVFoundation المستقلان (سكربتات `test_native/*.swift`) | **لا** | **وحده** |
| لقطات README (`tool/screenshots/generate.sh`، تستعمل محاكي iOS) | **لا** | **وحده** |
| تعديل كود Swift وPodfile ومشروع Xcode | يُحرَّر ولا يُبنى | يُبنى ويُتحقق |
| القراءة المستقلة للنواتج | ffmpeg وffprobe وPillow وexiftool و`test_native/check_jpeg_mpf.py`، وlibheif 1.23 عبر pillow-heif مع LittleCMS: `check_heif_inject.py` بعد `cargo test --test heif_inject`، و`check_heic_tiles.py <نتائج الهاتف> native/darklib/tests/fixtures` بعد `tool/test_android_device.sh`، و`check_jpeg_stream.py native/darklib/tests/fixtures <نتائج الهاتف>/jpeg-paths` لـJPEG التدفقي، و`check_metadata_model.py native/darklib/tests/fixtures <مجلد>` بعد `DARKLIB_METADATA_OUT=<مجلد> cargo test --test metadata_model` للصيغة الوسيطة للبيانات. ExifTool 13.59 في `~/tools/Image-ExifTool-13.59/` (سكربت Perl، نُزّل من exiftool.org وطابقت بصمته SHA-256 المنشورة، 2026-10-10)، أو `EXIFTOOL=<مسار>`. ولعرض معرض Samsung: `tool/android_gallery_colour.sh` بعد تشغيل المجموعة | كل ما سبق مع ImageIO |
| تحديث الوثائق والسجل | نعم | نعم |

**قاعدة الادعاء:** ما لا يستطيع لينكس تحقيقه لا يُعلن متحققًا. أي سلوك يمس iOS يبقى في السجل بعبارة «غير مختبر على iOS (M-NN)» حتى تنفذ مهمة الماك وتُكتب نتيجتها. نجاح الاختبارات على لينكس يثبت لينكس وAndroid، لا iOS.

## 2. قواعد واحدة على الجهازين

- البوابات كاملة بعد كل دفعة على أي جهاز (workflow.md)، بلا تبرير لكل بناء.
- يجوز تشغيل البوابات متوازية: محاكي Android ومحاكي iOS، وبناء Android وiOS، وRust وFlutter. القيد الوحيد تقني: بناءا Xcode اثنان يكتبان مخرجات المشروع نفسها لا يعملان معًا (F1 وF2 مثلًا متتابعان)، أما بناء Android مع Xcode فلا تعارض بينهما.
- `flutter clean` و`cargo clean` مسموحان عند الحاجة، **بعد نقل العينات مرة واحدة على كل جهاز**: السكربتات تقرؤها من `test-data/` منذ 2026-12-24، لا من `build/` ([13-DEVELOPMENT](13-DEVELOPMENT.md)). لا سياسة Gradle خاصة.
- الأدوات في أماكنها المعتادة على القرص الداخلي (على الماك: `~/.config/hayn-development.zsh`). مسارات `/Volumes/CUSU` في الوثائق القديمة تاريخية.

**وتنطبق على الجهازين أيضًا:**
- **قواعد المنتج:** القواعد الثابتة التسع في [CLAUDE.md](../CLAUDE.md): أوفلاين، الأصل لا يُمس، لا إسقاط صامت للون أو الاتجاه، وبقيتها. وقرارات المستخدم في [16-HANDOFF](16-HANDOFF.md).
- **Git للمستخدم وحده:** لا `add` ولا `commit` ولا `reset` ولا فروع ولا `push`. الوثائق لا تسجل حالة Git.
- **اللغة:** التوثيق بالعربية، وتعليقات الكود بالإنجليزية، ونصوص التطبيق عبر ARB.
- **الهاتف:** القواعد في القسم 6.
- **التوثيق مع الإصلاح:** كل عيب في [14-ISSUES](14-ISSUES.md) بمعرّف وسبب ودليل ومعيار إغلاق. وما يحتاج جهازًا لا نملكه في [17-TODO](17-TODO.md).
- **لا ترقيات جانبية:** لا ترفع lockfiles ولا الاعتماديات ولا Flutter ولا FFmpeg (3.6.2) ضمن عمل آخر.

## 3. التجهيز

الإصدارات مأخوذة من الماك ومن `ci.yml`. لا تستبدلها بأحدث نسخة.

| الأداة | الإصدار | ملاحظات |
|---|---|---|
| Flutter / Dart | **3.50.4** / 3.14.4 | منذ 2026-12-26 على الماك (AUD-78 في 14-ISSUES)، وCI مثبت عليها. أرشيف Flutter الرسمي لهذه النسخة، أو في checkout موجود: `git fetch --tags && git checkout 3.50.4` داخل مجلد Flutter. نسخة أقدم تعيد توليد `app_localizations.dart` بشكل مختلف، ويفشل عليها `semantics_updates_test`. `flutter doctor -v` بعد التثبيت |
| Java | **Temurin 21** | تُجمَّع Java وKotlin بمستوى 17 |
| Android SDK | API 36، وBuild Tools **35.0.0**، وNDK **28.2.13676358**، وCMake **3.22.1**، وplatform-tools | `sdkmanager` ثم `flutter doctor --android-licenses`. قد ينزل Gradle منصات إضافية |
| Rust | **stable** للتطوير، و**1.88.0** لفحص MSRV | `rustup toolchain install 1.88.0`. هدف Android `aarch64-linux-android`؛ Cargokit يضيفه عند أول بناء إن غاب |
| مولّد الروابط | `flutter_rust_bridge_codegen` **2.12.0** | `cargo install flutter_rust_bridge_codegen --version 2.12.0 --locked` |
| `cargo-expand` | **1.0.126** | `cargo install cargo-expand --version 1.0.126 --locked`. يحتاج المولّد، وهو يحتاج مترجم nightly: على الماك مثبت `nightly` لهذا الغرض (`rustup toolchain install nightly`). nightly للأداة وحدها، لا للمنتج (native.md) |
| مترجم C | `build-essential` أو `clang` | حزمة `webp` تبني libwebp من C |
| Python 3 | مع `venv` | `python3 -m venv ~/hayn-venv && ~/hayn-venv/bin/pip install pillow pillow-heif`، ثم `PATH=$HOME/hayn-venv/bin:$PATH tool/test_performance.sh` (السكربت يستدعي `python3` للعينات؛ بدونها يفشل) |
| avifenc وPython 3 | حزمة `libavif-bin` على Ubuntu | توليد عينات PQ وترسانة AVIF لاختبارات Rust |
| ffmpeg وffprobe | الأحدث المتاح (الماك: 9.0.1) | قارئ مستقل لبلاطات AVIF (`docs/14` IMG-02) |
| `adb` | من platform-tools | قواعد `udev` لسامسونج (المعرّف `04e8`)، والمستخدم في مجموعة `plugdev`، وقبول طلب RSA على الهاتف |
| `curl` و`sha256sum` | | سكربت الأداء ينزّل عينة ويتحقق من بصمتها |

**الملفات المرتبطة بالجهاز، لا تُنسخ من الماك:** `android/local.properties`، و`.dart_tool/`، و`.flutter-plugins-dependencies`، و`build/`، و`native/darklib/target/`. يعيد `flutter pub get` توليدها بالمسارات الصحيحة.

### التحقق من البيئة (أول جلسة)

شغّل هذه كلها وسجّل النتيجة في هذا الملف (سطر بالتاريخ والجهاز). أي فرق عمّا توقعه الماك يُصحَّح هنا:

```sh
flutter doctor -v
flutter pub get --enforce-lockfile
flutter gen-l10n
flutter analyze                         # نظيف
flutter test                            # 205 ناجحًا
cd native/darklib
cargo fmt --check
cargo clippy --all-targets --locked -- -D warnings
python3 ../../tool/hdr_fixtures.py rust cargo test --locked
python3 ../../tool/hdr_fixtures.py rust cargo +1.88.0 test --locked
cargo build --locked                    # target/debug/libdarklib.so
cd ../..
flutter test --no-pub test_native/darklib_host_test.dart \
  --dart-define=DARKLIB_TEST_LIBRARY=$PWD/native/darklib/target/debug/libdarklib.so   # 12 ناجحة
flutter build apk --release             # arm64 وحدها، نحو 50MB
```

الأرقام آخر ما ثبت على الماك (2026-09-30/10-02). إن اختلف عدد على لينكس فهذا عيب يُحقَّق فيه ولا يُتجاهل: اختبار يتوقف على النظام (مثل ما كشفه CI في `sheets_test.dart`، BUILD-01).

استثناء معروف (2026-12-29): 43 اختبارًا تفشل على لينكس لأن `photo_manager` ترفض قراءة ملفات الصور عليه، وتنجح على الماك، ولذلك يعمل فحص التطبيق في CI على `macos-latest` ‏([BUILD-09](14-ISSUES.md)).

## 4. الأوامر اليومية

بعد كل تغيير، حسب ما لُمس (workflow.md):

```sh
# Dart: نسّق الملفات التي غيّرتها وحدها، وافحص أن الفرق محصور فيها
dart format <ملفاتك>
flutter analyze
flutter test

# Rust
cd native/darklib && cargo fmt --check && cargo clippy --all-targets --locked -- -D warnings && python3 ../../tool/hdr_fixtures.py rust cargo test --locked

# تغيّرت واجهة crate::api أو اعتماديات native
source "$HOME/.cargo/env"
flutter_rust_bridge_codegen generate    # من جذر المستودع؛ لا تعدّل المولَّد يدويًا
```

`dart format` على ملف كامل أعاد تنسيق أجزاء لم نلمسها في جلسات سابقة؛ تحقق من الفرق بعده.

**FFI أو اعتماديات native أو Gradle:** ابنِ Android (`flutter build apk --release`) وiOS: على الماك في الدفعة نفسها، ومن لينكس مهمة ماك (القسم 7). فحص المضيف وحده لا يكفي.

## 5. اختبارات هاتف Android من لينكس

الهاتف: Galaxy S25 Edge (Android 16، Snapdragon 8 Elite، بلا AV1 عتادي). ملف الأجهزة والنتائج السابقة في [18-PERFORMANCE](18-PERFORMANCE.md) و[12-STABILIZATION](12-STABILIZATION.md).

```sh
tool/test_android_device.sh [serial]  # الصحة كلها، ومنها القص الذي يحفظ في المعرض
tool/test_darklib_on_phone.sh [serial]  # اختبار DarkLib على معالج الهاتف: أقنعة rav1d (cpu_paths)
tool/test_performance.sh [serial]     # الأداء: ستة أقسام
```

- **البناء profile لا debug.** debug يبني Rust بلا تحسين، وتحويل gain map واحد يتجاوز 12 دقيقة.
- **الشاشة مفتوحة وغير مقفلة** طوال التشغيل.
- **نتائج الأداء:** تُحفظ في `test-data/performance/android-<الوقت>/` وتُنسخ إلى 18-PERFORMANCE بجانب نتائج الآيفون. الحد المتجاوز عيب جديد في 14-ISSUES.
- **عينات الأداء على لينكس:** لا `swift` هناك، فيولّد السكربت HEIC وPNG بـ`test_native/make_perf_fixtures.py` (libheif وPillow). ملف HEIC يختلف بايتيًا عن نسخة Apple على الماك، فلا تقارن أزمنة HEIC بين مولّدين. يُسجل المولّد في `fixtures-generator.txt` بجانب التقرير.
- **المعالج أسرع بكثير من الماك:** الأرقام التي تهمنا من الهاتف لا من المضيف. أزمنة المضيف لا تدخل 18-PERFORMANCE.

## 6. الهاتف: ما لا يتغير

- **التصريح:** المستخدم طلب الاختبار على Android من لينكس (2026-10-02)، وأذن سابقًا بالتثبيت على Galaxy S25 Edge (2026-09-29). هذا التصريح لهذا الهاتف. أي هاتف آخر يتطلب سؤاله.
- **التطبيق يبقى وبياناته:** اختبار الصحة واختبار الأداء يستعملان `flutter drive --keep-app-running`؛ بدونه يُحذف التطبيق بعد الجولة وتُمسح بياناته. واختبار الصحة يترك نسخة اختبار مثبتة: احفظ النسخة الموجودة قبله (`adb pull`) وأعدها بعده بـ`adb install -r`.
- **صور المستخدم لا تُقرأ ولا تُصوَّر.** اختبار الأداء يقيس الزمن والهندسة فقط.
- **ما يضيفه الاختبار إلى المعرض** (`Pictures/` بأسماء `hayn-test-crop-*`، و`Pictures/HaynTest/`) لا يحذفه الوكيل. يُبلَّغ المستخدم بمكانه وهو يحذفه.
- **لا تثبيت لنسخة نشر ولا تغيير توقيع** دون طلب.
- **العينات الناقصة:** يجلبها الوكيل بنفسه مع المصدر والرخصة وSHA-256 في `native/darklib/tests/fixtures/README.md`.

## 7. التسليم بين الجهازين

عند **نهاية كل جلسة** (على أي جهاز):

1. حدّث الوثائق بنفس الدفعة: [14-ISSUES](14-ISSUES.md) (الحالة والدليل ومعيار الإغلاق)، و[12-STABILIZATION](12-STABILIZATION.md) (قسم بالتاريخ)، و[16-HANDOFF](16-HANDOFF.md) (الحالة الحالية)، و[17-TODO](17-TODO.md) (ما تأجل لغياب مورد).
2. **من لينكس فقط:** أضف مهام الماك إلى [21-MAC-TASKS](21-MAC-TASKS.md) وفق جدول «ما الذي يستدعي مهمة» فيه. على الماك تتحقق من iOS بنفسك في الدفعة. لا تكتب ما قد يُنسى داخل التقرير وحده.
3. في التقرير للمستخدم: ما نُفذ وما نجح وما فشل أو لم يُشغَّل، وأرقام المهام التي أضفتها للماك، وما ينتظر قرارًا منه.

عند **بدء كل جلسة على الماك:** اقرأ 21-MAC-TASKS أولًا، ونفّذ المفتوح منها، واكتب النتيجة والأدلة في الملف، وانقل ما يغلق عيبًا إلى 14-ISSUES.

**السجلات:** على الجهازين خارج المستودع، في `~/hayn-logs/` (تُنشأ عند الحاجة)، باسم البند والتاريخ، ولا تدخل Git. الأدلة الصغيرة المختارة تُلخص في الوثائق. مسارات `/Volumes/CUSU/Development/logs/` في 12 و15 و16 لسجلات قديمة على قرص لم يعد مستعملًا.

## 8. من أين تبدأ

الخطوة القادمة المعتمدة وترتيب العمل في [16-HANDOFF](16-HANDOFF.md)، على أي جهاز.

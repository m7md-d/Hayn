# 29 — بحث نظام إزالة الموسيقى (Cinematic Audio Source Separation)

آخر تحديث: **2026-12-07**. توثيق اختيار النموذج ومحرك الاستدلال وبنية خط الأنابيب لميزة إزالة الموسيقى من الفيديو والملفات الصوتية مع المحافظة على الكلام والمؤثرات الصوتية وأصوات البيئة، أوفلاين بالكامل وبمسرّعات الهواتف (NPU / GPU / CPU).

## 1. تعريف المسألة ولماذا استُبعدت النماذج الشهيرة

المسألة المطلوبة ليست فصل غناء عن عزف (Music Source Separation)، بل **فصل المسارات السينمائية (CASS / Divide and Remaster — DnR)** الذي يفصل المزيج الصوتي إلى ثلاث فئات: **كلام (Dialogue) + مؤثرات وبيئة (SFX / Ambient) + موسيقى (Music)**، بحيث يُزال مسار الموسيقى وحده وتبقى بقية الأصوات سليمة.

| النموذج المستبعد | سبب الاستبعاد |
|---|---|
| **HTDemucs / Mel-RoFormer / MDX-Net / Spleeter** | مدرّبة على مسار «vocals» فقط، فتحذف المؤثرات الصوتية وأصوات البيئة مع الموسيقى؛ إضافة إلى حجمها الكبير (40 إلى 300+ MB) وتكلفة حسابها العالية على الجوال. |
| **DeepFilterNet (`fast-music-remover`)** | نموذج عزل كلام وتقليل ضوضاء؛ يُضعف أو يزيل أصوات البيئة والمؤثرات الصوتية مع الموسيقى. |
| **Bandit-v2 (DnR v3)** | وزنه ضخم (~252 MB كامل، ~81–135 MB لفرع واحد ONNX) ويعتمد على 16 طبقة BiGRU متسلسلة لا تستفيد جيدًا من مسرّعات NPU. |
| **SCNet-Large (DnR v3)** | ممتاز في الجودة على الخوادم، لكنه ثقيل (~40M+ معامل؛ والنسخة القياسية ~42 MB FP32) ويحتوي Dual-Path BiLSTM. |
| **SAM Audio (Meta)** | نموذج Diffusion / Flow Matching تأسيسي ضخم غير ملائم للتشغيل المحلي السريع على الهواتف. |

## 2. المقارنة العملية بين أحدث المرشحين (2025–2026)

أُجري قياس عملي مباشر بين أحدث نموذجين مفتوحين خفيفين مدرّبين على DnR v2 (44.1 kHz Mono، ترخيص **Apache-2.0** للأوزان):

1. **`JusperLee/DBS-TIGER-DnR`** (أكتوبر 2026، `arXiv:2610.14993`): 1.01M معامل (`4.11 MB` FP32)، 128 حزمة ديناميكية عبر BiLSTM router + Top-K + pooling/unpooling.
2. **`JusperLee/TIGER-DnR`** (ICLR 2025، `arXiv:2410.01469`): ثلاثة فروع مستقلة (`dialog` و`effect` و`music`) كل منها **1,407,282** معامل، 57 حزمة ثابتة، **بلا RNN نهائيًا** (Conv + Multi-Scale Selective Attention + F³A). وبسبب قيد اتساق المزيج (`M_music + M_effect + M_dialog = 1 + 0j`) فإن تشغيل **فرع الموسيقى وحده** وحساب `clean = mix - α · music` يكافئ `dialog + effect` بثلث الحجم وثلث الحساب.

### نتائج القياس العملي (Apple Silicon، نافذة `T = 256` إطارًا = 2.96 ثانية، `n_fft = 2048`، `hop = 512`)

| المقياس | `TIGER-DnR` (فرع الموسيقى، 57 حزمة، مقسّم) | `DBS-TIGER-DnR` (128 حزمة ديناميكية) |
|---|---|---|
| المعاملات | 1,407,282 | 1,013,535 |
| الحساب لكل نافذة 2.96 ثانية | **35.41 G MACs** (12.0 G/s) | 104.71 G MACs (35.4 G/s — **3× أكثر**) |
| LiteRT CPU (`XNNPACK 4T`، نافذة واحدة) | **595.4 ms** (`RTF = 0.201×`، 5× الزمن الفعلي) | 2,607.0 ms (`RTF = 0.881×` — **4.4× أبطأ**) |
| تصدير CoreML (`torch.export`) | **نجح بالكامل** (`4.3 MB` `.mlmodelc` FP16) | فشل (`Unsupported fx node lstm.input`) |
| خطة Apple Neural Engine (`MLComputePlan`) | **`100.0%` من التكلفة على ANE** (`0% CPU`, `0% GPU`) | غير متاح |
| CoreML ANE (60 ثانية حقيقية، 42 نافذة بـoverlap 50%) | **`6.26 s`** (**`9.6×` أسرع من الزمن الفعلي**، `NaN = 0`) | — |
| CoreML CPU فقط (60 ثانية حقيقية، مقارنة) | `26.39 s` (`2.3×` RT — تسريع ANE فعلي **4.2×**) | — |
| الدقة مقابل المرجع الكامل PyTorch (`dialog + sfx`) | **CoreML ANE: `+22.39 dB`** · **LiteRT: `+23.13 dB`** | — |
| حجم حزمة النماذج المضمّنة | **iOS: `4.3 MB`** (`.mlmodelc`) · **Android: `6.72 MB`** (`.tflite` FP32) | `21.02 MB` (`.tflite` غير مقسّم) |

**القرار المعتمد:** اعتماد **`TIGER-DnR` (فرع الموسيقى، Apache-2.0)** بالبنية المقسّمة ثلاثية الرسوم (Encoder + 1-Step Separator ×8 + Decoder)؛ لأن `DBS-TIGER-DnR` رغم صغر معاملاته يستهلك 3× MACs و4.4× وقتًا بسبب 128 حزمة وBiLSTM router غير المتوافق مع CoreML ANE.

## 3. التحسينات الهندسية للتصدير والتشغيل على NPU

1. **فصل الـDSP عن الشبكة العصبية:** تنفيذ STFT/iSTFT ونافذة Hann وOverlap-Add خارج النموذج (عبر `Accelerate/vDSP` على iOS، وFFT سريعة في Kotlin على Android)، بحيث لا يدخل الـNPU إلا مصفوفات حقيقية ثابتة الأبعاد `[1, 2, 1025, 256]`.
2. **منع تكرار الأوزان 8 مرات:** حلقة التكرارات الثمانية في `Recurrent` تشارك نفس الأوزان؛ التصدير الساذج ينتج 18,326 عقدة و12.4 MB، بينما فصل خطوة واحدة (`tiger_sep_step_T256`) يخفضها إلى **1,949 عقدة** و**4.3 MB** على iOS و**6.72 MB** على Android، ويجب تمرير مصفوفتين منفصلتين (`x.clone()` و`randn_like(x)`) عند `torch.export` حتى لا يدمج المدخلين `x` و`mixture`.
3. **أبعاد ثابتة بالكامل:** استبدال `F.adaptive_avg_pool1d` بمصفوفات إسقاط ثابتة مطابقة رياضيًا (`max_abs_diff = 1e-7`)، وتحويل `reshape` السداسي إلى خماسي متوافق مع CoreML.
4. **معالجة متدفقة بذاكرة محدودة:** فك الصوت إلى Mono 44.1 kHz وتغذية دفعات بطول `130,560` عينة (`2.96 s`) وبخطوة `65,536` عينة (`1.486 s`، تداخل 50% بنافذة Hann) دون تحميل المقطع كاملًا في الذاكرة، مع نقطة إلغاء بين كل دفعة وأخرى وتهدئة حرارية عند طول المعالجة.
5. **نسخ الفيديو بلا إعادة ترميز:** في ملفات الفيديو يُرمّز الصوت النظيف مرة واحدة (AAC) ويُنسخ مسار الفيديو بت-ببت (`-c:v copy`) للمحافظة على HDR والاتجاه ومعدل الإطارات. وفي الملفات الصوتية يُنتج ملف صوتي نظيف (`.m4a` AAC) جاهز للمعاينة والمشاركة والحفظ.

## 4. إعادة إنتاج النماذج والبصمات

سكربت التصدير في [export_models.py](../tool/music_removal/export_models.py) وإشعار الترخيص في [NOTICE.txt](../tool/music_removal/NOTICE.txt).

| الملف | المنصة | الحجم | SHA-256 |
|---|---|---|---|
| `ios/Runner/Models/tiger_dnr/tiger_enc_T256.mlmodelc` | iOS (CoreML FP16) | 904 KB | مجلد مُجمَّع بـ`coremlcompiler` |
| `ios/Runner/Models/tiger_dnr/tiger_sep_step_T256.mlmodelc` | iOS (CoreML FP16) | 1.7 MB | مجلد مُجمَّع بـ`coremlcompiler` |
| `ios/Runner/Models/tiger_dnr/tiger_dec_T256.mlmodelc` | iOS (CoreML FP16) | 1.7 MB | مجلد مُجمَّع بـ`coremlcompiler` |
| `android/app/src/main/assets/models/tiger_dnr/tiger_enc_T256.tflite` | Android (LiteRT FP32) | 1.37 MB | `f2307f9bc83accb700d3195393e712b5adea1229ed1efb0dae9ce0fcffef3661` |
| `android/app/src/main/assets/models/tiger_dnr/tiger_sep_step_T256.tflite` | Android (LiteRT FP32) | 2.91 MB | `ac1ade34274fee9a2184b863b0f794e24e5d3bbf64284b59a09e23e948d28d1b` |
| `android/app/src/main/assets/models/tiger_dnr/tiger_dec_T256.tflite` | Android (LiteRT FP32) | 2.44 MB | `abe07f72ee26dba69f4bd0d831fed51be0ba93aaa2e429ad164ff1879c3d3d3a` |

## 5. نتائج التحقق والبناء (2026-12-07)

- **التطابق العددي لمحرّك iOS (`TigerStftProcessor` + `TigerCoreMLEngine`):** اختبار Swift مباشر على الماك: `STFT→iSTFT round-trip max_err = 0.0000000`، مطابقة `vDSP STFT` مع `torch.stft` بـ`mean_diff = 1e-7` (`max_diff = 8e-6`)، وسرعة نافذة 2.96 ثانية `144.9 ms` (**`20.4×` الزمن الفعلي**).
- **اختبارات Flutter:** `345 / 345` ناجحة (منها 4 اختبارات جديدة في `test/music_removal_test.dart` للقدرات، والشدة، وسير العمل، والإلغاء).
- **بناء iOS release بلا توقيع (`flutter build ios --release --no-codesign`):** نجح في `32.7s`، وحجم `Runner.app` هو `81.4 MB` (`Models/tiger_dnr` = `4.3 MB`، و**0 B** مكتبات استدلال إضافية).
- **بناء Android release (`flutter build apk --release`):** نجح في `41.9s`، وحجم `app-release.apk` هو `77.0 MB` (`libLiteRt.so` 5.37 MiB + `libLiteRtClGlAccelerator.so` 3.10 MiB + `liblitert_jni.so` 517 KiB + نماذج `.tflite` 6.72 MiB، مع صفر ملفات `.mlmodelc` داخل الـAPK).
- **ما بقي للتحقق على الهاتفين (مسجَّل في [17-TODO](17-TODO.md#t-21--التحقق-من-إزالة-الموسيقى-على-الهاتفين-الحقيقيين)):** قياس RTF الفعلي والذاكرة والحرارة على iPhone 13 Pro (ANE) وGalaxy S25 Edge (LiteRT NPU/GPU/CPU)، واختبار سمعي على مقاطع حوار عربي + مؤثرات بيئية + موسيقى.

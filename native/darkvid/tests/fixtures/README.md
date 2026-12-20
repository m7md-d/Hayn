# عينات اختبار DarkVid

## فيديو مرقّم الإطارات

`tool/video_research/make_fixtures.sh` يصنعها بـffmpeg على الماك (2026-12-02)، محتوى اصطناعي بلا رخصة: 320×240، و30 إطارًا في الثانية، و3 ثوانٍ، وإطار مفتاحي كل ثانية، وصوت AAC (نغمة). كل إطار رمادي بنصفين يحملان رقمه كما في [27-VIDEO-RESEARCH](../../../../docs/27-VIDEO-RESEARCH.md). يستعملها `tests/edit.rs`.

| الملف | ما فيه |
|---|---|
| `video_x264_bf.mp4` | x264 بإطارات B (إزاحات عرض `ctts`)، MP4 |
| `video_vt_hevc_rot90.mov` | HEVC من VideoToolbox في MOV مدار 90° كما يكتب الآيفون الفيديو العمودي |

## عينة PQ لا تحدد دالة النقل في الحاوية

`hevc_pq_colr_unspecified.mp4` فيديو اصطناعي من `libx265`، بأربع رقع رمادية بقيم Y ‏350 و470 و580 و680 على 10 بت، عند 640×368 و30 إطارًا/ث لمدة ثانيتين. يصرّح HEVC في SPS بفضاء BT.2020 ودالة `PQ` (`16`)، وتصرّح الحاوية في `colr/nclx` بدالة نقل غير محددة (`2`). القص من `(224،104)` إلى `(544،328)` يبقي جزءًا من الرقع الأربع.

يمكن قراءة قيمة SPS بأداة مستقلة عبر `ffmpeg -i hevc_pq_colr_unspecified.mp4 -map 0:v:0 -c copy -bsf:v trace_headers -f null -` والبحث عن `transfer_characteristics`. اختبارات DarkVid تغيّر وسم الحاوية وحده لقياس الأولوية وإزالة الوسم دون تغيير حزم المصدر.

## عينة PQ في H.264 بلا `colr` ‏(REV-03)

`avc_pq_no_colr.mp4` ثلاثة إطارات 64×64 من `testsrc` بـ`libx264` (2026-12-20)، يصرّح SPS فيها بـBT.2020 ودالة `PQ` (`16`) ولا صندوق `colr` في الحاوية:

```sh
ffmpeg -f lavfi -i testsrc=size=64x64:rate=30 -frames:v 3 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -x264-params colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc -movflags -write_colr avc_pq_no_colr.mp4
```

يقرأ `ffprobe` منها `color_transfer=smpte2084` (من التيار)، وهو المرجع المستقل لقراءة DarkVid.

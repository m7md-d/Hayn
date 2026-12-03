# عينات اختبار DarkVid

## فيديو مرقّم الإطارات

`tool/video_research/make_fixtures.sh` يصنعها بـffmpeg على الماك (2026-12-02)، محتوى اصطناعي بلا رخصة: 320×240، و30 إطارًا في الثانية، و3 ثوانٍ، وإطار مفتاحي كل ثانية، وصوت AAC (نغمة). كل إطار رمادي بنصفين يحملان رقمه كما في [27-VIDEO-RESEARCH](../../../../docs/27-VIDEO-RESEARCH.md). يستعملها `tests/edit.rs`.

| الملف | ما فيه |
|---|---|
| `video_x264_bf.mp4` | x264 بإطارات B (إزاحات عرض `ctts`)، MP4 |
| `video_vt_hevc_rot90.mov` | HEVC من VideoToolbox في MOV مدار 90° كما يكتب الآيفون الفيديو العمودي |

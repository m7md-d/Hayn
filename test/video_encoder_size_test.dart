import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/video_ops/data/video_task.dart';

// VID-51: a hardware encoder that takes no picture as small as planned
// writes the smallest it takes (S25 Edge: 160×96 came out 214×128). The
// output is kept at that size when it has the planned shape (user decision
// 2026-12-22); a crop or scale the encoder dropped is still refused.
void main() {
  VideoTaskMedia planned(int w, int h) => VideoTaskMedia(
    container: 'MP4',
    codec: 'H.264',
    width: w,
    height: h,
    durationUs: 500000,
  );
  Map<String, Object?> report(int w, int h, {bool resized = true}) => {
    'width': w,
    'height': h,
    'encoderResized': resized,
  };
  (int, int)? size(VideoTaskMedia p, Map<String, Object?> r) {
    final t = encoderResizedTarget(p, r);
    return t == null ? null : (t.width, t.height);
  }

  test('the encoder\'s larger size at the planned shape is kept', () {
    expect(size(planned(160, 96), report(214, 128)), (214, 128));
    final kept = encoderResizedTarget(planned(160, 96), report(214, 128))!;
    expect((kept.codec, kept.durationUs), ('H.264', 500000));
  });

  test('a portrait picture reported at its stored size', () {
    expect(size(planned(96, 160), report(214, 128)), (128, 214));
  });

  test('without the encoder\'s word, nothing changes', () {
    expect(size(planned(160, 96), report(214, 128, resized: false)), isNull);
    expect(size(planned(160, 96), {'width': 214, 'height': 128}), isNull);
  });

  test('smaller, or of another shape, is still a mismatch', () {
    expect(size(planned(160, 96), report(150, 90)), isNull);
    // A crop to 80×96 the encoder dropped: the full 160×96 shape, scaled.
    expect(size(planned(80, 96), report(214, 128)), isNull);
  });
}

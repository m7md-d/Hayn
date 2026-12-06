import 'dart:ui';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_frame_render.dart';

void main() {
  test(
    'a narrow crop uses source coordinates and can be positioned at the right edge',
    () {
      const framing = PhotoFraming(
        crop: Rect.fromLTRB(.25, 0, .75, 1),
        position: Offset(1, 0),
      );
      final rects = photoFrameRects(
        const Size(24, 48),
        const Size(64, 48),
        framing,
      );
      expect(rects.source, const Rect.fromLTRB(6, 0, 18, 48));
      expect(rects.destination, const Rect.fromLTRB(52, 0, 64, 48));
      final frame = const PhotoFrame('test', 125, framing).withDuration(null);
      expect(frame.framing, same(framing));
    },
  );
  test('a wide frame can align to the bottom of the canvas', () {
    final rects = photoFrameRects(
      const Size(64, 48),
      const Size(64, 64),
      const PhotoFraming(position: Offset(0, 1)),
    );
    expect(rects.destination, const Rect.fromLTRB(0, 16, 64, 64));
  });
}

import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/animated/data/image_sequence.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';

void main() {
  test('animated resize preserves original size and never enlarges', () {
    const landscape = Size(1200, 24);
    expect(fitAnimationSize(landscape, null), landscape);
    expect(fitAnimationSize(landscape, 1440), landscape);
    expect(fitAnimationSize(landscape, 1080), const Size(1080, 22));
    expect(fitAnimationSize(const Size(480, 1920), 720), const Size(180, 720));
  });

  test('overrides travel with the photo and the last delay counts', () {
    final frames = [
      const PhotoFrame('a'),
      const PhotoFrame('b', 375),
      const PhotoFrame('c', 801),
    ];
    frames.insert(0, frames.removeLast());
    final plan = PhotoAnimation(frames: frames, defaultMs: 250);
    expect(plan.delays, [801, 250, 375]);
    expect(plan.totalMs, 1426);
    frames.clear();
    expect(plan.frames.length, 3);
  });

  test(
    'GIF reports representable durations without changing the source draft',
    () {
      const frames = [PhotoFrame('a', 375), PhotoFrame('b', 801)];
      expect(PhotoAnimation(frames: frames, format: PhotoFormat.gif).delays, [
        380,
        800,
      ]);
      expect(PhotoAnimation(frames: frames, format: PhotoFormat.avif).delays, [
        375,
        801,
      ]);
    },
  );

  test('finite playback is independent of the container time grid', () {
    const frames = [PhotoFrame('a', 1), PhotoFrame('b', 27)];
    final gif = PhotoAnimation(
      frames: frames,
      format: PhotoFormat.gif,
      repetitions: 2,
    );
    expect(gif.totalPlays, 3);
    expect(gif.looping, isFalse);
    expect(gif.delays, [10, 30]);
    expect(PhotoAnimation(frames: frames).totalPlays, 0);
  });

  test(
    'exact seconds accept Arabic digits and reject invalid precision and bounds',
    () {
      expect(parsePhotoSeconds('٠٫٣٧٥'), 375);
      expect(parsePhotoSeconds('1,25'), 1250);
      for (final text in ['', 'NaN', '-2', '0', '1.0001', '655.36']) {
        expect(parsePhotoSeconds(text), isNull, reason: text);
      }
    },
  );
}

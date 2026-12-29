import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/animated/data/image_sequence.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';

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

  test('a video runs as long as its stretch, a GIF too (AUD-46)', () {
    for (final format in PhotoFormat.values) {
      for (final fps in [10, 15, 20, 25]) {
        final delays = videoFrameDelays(fps, fps * 10, format);
        final total = delays.reduce((a, b) => a + b);
        expect(total, closeTo(10000, format == PhotoFormat.avif ? 50 : 10));
        // As written: a GIF's plan keeps the centiseconds it was given.
        final plan = PhotoAnimation(
          frames: [for (final ms in delays) PhotoFrame('v', ms)],
          format: format,
        );
        expect(plan.delays, delays);
      }
    }
    expect(videoFrameDelays(15, 4, PhotoFormat.gif), [70, 60, 70, 70]);
  });

  test('a frame of no duration is shown, not refused (AUD-46)', () {
    expect(shownDuration(Duration.zero).inMilliseconds, 100);
    expect(shownDuration(const Duration(milliseconds: 10)).inMilliseconds, 10);
  });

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

  test('the AVIF memory estimate covers the peaks measured on the phones, '
      'whatever the frame count (ANIM-12)', () {
    const mb = 1 << 20;
    // Highest encoder-alone peak per size on iPhone 13 Pro and Galaxy S25
    // Edge (profile, 2026-12-13), real video and generated frames.
    const peaks = [
      (w: 360, h: 640, peak: 196 * mb),
      (w: 480, h: 480, peak: 180 * mb),
      (w: 900, h: 450, peak: 345 * mb),
      (w: 576, h: 1024, peak: 485 * mb),
      (w: 1280, h: 720, peak: 668 * mb),
      (w: 720, h: 1280, peak: 655 * mb),
      (w: 1920, h: 1080, peak: 964 * mb),
    ];
    for (final c in peaks) {
      final frame = c.w * c.h * 4;
      final short = animationEncodeEstimate(
        PhotoFormat.avif,
        c.w,
        c.h,
        frame * 20,
      );
      final long = animationEncodeEstimate(
        PhotoFormat.avif,
        c.w,
        c.h,
        frame * 150,
      );
      expect(short, long, reason: '${c.w}x${c.h}: frame count');
      expect(
        short,
        greaterThanOrEqualTo(c.peak * 105 ~/ 100),
        reason: '${c.w}x${c.h}: at least 5% over the peak',
      );
      expect(short, lessThan(c.peak * 2), reason: '${c.w}x${c.h}: not double');
    }
    // GIF and WebP still hold every frame.
    expect(
      animationEncodeEstimate(PhotoFormat.gif, 100, 100, 1000),
      4000 + 240000,
    );
  });

  group('saving shows the AVIF encode as it goes (ANIM-11)', () {
    test('from where the bar is to .95, then the result', () async {
      int? result;
      final events = await trackEncode<int>(
        (report) async {
          for (final done in [.25, .5, 1.0]) {
            await Future<void>.delayed(Duration.zero);
            report(done);
          }
          return 7;
        },
        from: 0,
        onDone: (r) => result = r,
      ).toList();
      expect(events.map((e) => e.progress), [
        closeTo(.2375, 1e-9),
        closeTo(.475, 1e-9),
        closeTo(.95, 1e-9),
      ]);
      expect(events.map((e) => e.phase).toSet(), {'encode'});
      expect(result, 7);
    });

    test('after preparing photos, the encode starts at .7', () async {
      final events = await trackEncode<int>(
        (report) async {
          report(0);
          report(.5);
          return 0;
        },
        from: .7,
        onDone: (_) {},
      ).toList();
      expect(events.map((e) => e.progress), [
        closeTo(.7, 1e-9),
        closeTo(.825, 1e-9),
      ]);
    });

    test('an encoder failure ends it as a failure', () async {
      var done = false;
      final stream = trackEncode<int>(
        (report) async {
          report(.5);
          await Future<void>.delayed(Duration.zero);
          throw StateError('encode');
        },
        from: 0,
        onDone: (_) => done = true,
      );
      final seen = <double>[];
      await expectLater(
        stream.forEach((e) => seen.add(e.progress)),
        throwsStateError,
      );
      expect(seen, [closeTo(.475, 1e-9)]);
      expect(done, isFalse);
    });

    test('the time left follows the rate since the first frame', () async {
      var now = Duration.zero;
      final events = await trackEncode<int>(
        (report) async {
          // The first frame takes 5 s (start-up), then 1 s for each tenth.
          now = const Duration(seconds: 5);
          report(.1);
          now = const Duration(seconds: 6);
          report(.2);
          now = const Duration(seconds: 8);
          report(.4);
          now = const Duration(seconds: 14);
          report(1);
          return 0;
        },
        from: 0,
        onDone: (_) {},
        clock: () => now,
      ).toList();
      expect(events.map((e) => e.estimatedRemaining), [
        null,
        const Duration(seconds: 8),
        const Duration(seconds: 6),
        null,
      ]);
    });

    test('no reports: no progress, still the result', () async {
      int? result;
      final events = await trackEncode<int>(
        (_) async => 3,
        from: 0,
        onDone: (r) => result = r,
      ).toList();
      expect(events, isEmpty);
      expect(result, 3);
    });
  });
}

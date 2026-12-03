import 'dart:ui' show Rect;

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/video_ops/data/video_edit_task.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;

// The crop the screen picks (fractions of the picture as shown) becomes
// displayed pixels of the file as DarkLib reads it (docs/27 §4).
void main() {
  rust.VideoFacts facts(int w, int h) => rust.VideoFacts(
    durationUs: 10000000,
    width: w,
    height: h,
    rotation: 0,
    codec: 'hvc1',
    tracks: 2,
    hasAudio: true,
    cropStep: 2,
    frameUs: 33333,
    fps: 30,
    videoBitrate: BigInt.from(8000000),
    audioBitrate: BigInt.from(128000),
    transfer: 1,
    dolbyVision: false,
    tenBit: false,
  );

  test('fractions map onto the shown size, clamped inside it', () {
    final c = VideoEditTask.cropFor(
      const Rect.fromLTRB(0.25, 0.1, 1.0001, 0.9),
      facts(1280, 720),
    );
    expect((c.x, c.y, c.w, c.h), (320, 72, 960, 576));
  });

  test('a portrait video is cropped in its shown orientation', () {
    final c = VideoEditTask.cropFor(
      const Rect.fromLTRB(0, 0, 0.5, 0.25),
      facts(1080, 1920),
    );
    expect((c.x, c.y, c.w, c.h), (0, 0, 540, 480));
  });

  test('the method follows the platform', () {
    expect(VideoEditTask.cropMethod, rust.VideoCropMethod.parameterSets);
  });
}

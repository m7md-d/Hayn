import 'dart:ui' show Rect;

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/video_ops/data/video_selection.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;

// The crop the screen picks (fractions of the picture as shown) becomes
// displayed pixels of the file as DarkLib reads it (docs/27 §4).
void main() {
  rust.VideoFacts facts(int w, int h) => rust.VideoFacts(
    fragmented: false,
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
    losslessEdit: true,
    losslessTooLong: false,
  );

  test('fractions map onto the shown size, clamped inside it', () {
    final c = const VideoSelection(
      crop: Rect.fromLTRB(0.25, 0.1, 1.0001, 0.9),
    ).cropPixels(facts(1280, 720))!;
    expect(c, const Rect.fromLTWH(320, 72, 960, 576));
  });

  test('a portrait video is cropped in its shown orientation', () {
    final c = const VideoSelection(
      crop: Rect.fromLTRB(0, 0, 0.5, 0.25),
    ).cropPixels(facts(1080, 1920))!;
    expect(c, const Rect.fromLTWH(0, 0, 540, 480));
  });

  test('the encoder uses the same even rectangle as the target plan', () {
    const selection = VideoSelection(crop: Rect.fromLTRB(.4, .30, .97, .85));
    final source = facts(640, 368);
    final pixels = selection.cropPixels(source)!;
    final region = selection.compressionRegion(source)!;
    expect(pixels, const Rect.fromLTWH(256, 110, 364, 202));
    expect((region.width, region.height), (364, 202));
  });
}

import 'dart:ui';

import '../../../src/rust/api/video.dart' as rust;

typedef VideoTrim = ({Duration start, Duration end});

bool showVideoUpscale(int width, int height, {required bool allowLarge}) =>
    allowLarge || (width > 0 && height > 0 && (width <= 720 || height <= 720));

/// Spatial and temporal edits in the current video's displayed coordinates.
class VideoSelection {
  const VideoSelection({this.trim, this.crop});

  static const fullFrame = Rect.fromLTRB(0, 0, 1, 1);
  final VideoTrim? trim;
  final Rect? crop;

  VideoTrim timeRange(Duration duration) =>
      trim ?? (start: Duration.zero, end: duration);

  Rect? cropPixels(rust.VideoFacts facts) {
    final fraction = crop;
    if (fraction == null || fraction == fullFrame) return null;
    return encoderCrop(fraction, facts.width, facts.height);
  }

  static Rect encoderCrop(Rect fraction, int width, int height) {
    (double, double) axis(double start, double end, int extent) {
      if (extent < 2) return (0, extent.toDouble());
      final first = (start * extent).round().clamp(0, extent - 2);
      final last = (end * extent).round().clamp(first + 2, extent);
      return (first.toDouble(), (last - (last - first) % 2).toDouble());
    }

    final (left, right) = axis(fraction.left, fraction.right, width);
    final (top, bottom) = axis(fraction.top, fraction.bottom, height);
    return Rect.fromLTRB(left, top, right, bottom);
  }

  rust.VideoCompressRegion? compressionRegion(rust.VideoFacts facts) {
    if (trim == null && crop == null) return null;
    final pixels = cropPixels(facts);
    return rust.VideoCompressRegion(
      width: pixels?.width.toInt() ?? facts.width,
      height: pixels?.height.toInt() ?? facts.height,
      startUs: trim?.start.inMicroseconds ?? 0,
      endUs: trim?.end.inMicroseconds ?? facts.durationUs,
    );
  }
}

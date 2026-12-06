import 'dart:ui';

enum PhotoFormat { webp, avif, gif }

/// Store integer milliseconds. GIF measures delay in centiseconds.
class PhotoFrame {
  const PhotoFrame(
    this.id, [
    this.durationMs,
    this.framing = const PhotoFraming(),
  ]);
  final String id;
  final int? durationMs;
  final PhotoFraming framing;

  PhotoFrame withDuration(int? duration) => PhotoFrame(id, duration, framing);
  PhotoFrame withFraming(PhotoFraming value) =>
      PhotoFrame(id, durationMs, value);
}

/// Crop in upright source coordinates and placement in the output canvas.
class PhotoFraming {
  const PhotoFraming({
    this.crop = const Rect.fromLTRB(0, 0, 1, 1),
    this.position = Offset.zero,
  });

  final Rect crop;

  /// Uses physical axes, from -1 (left/top) to 1 (right/bottom).
  final Offset position;

  bool get isValid =>
      crop.left >= 0 &&
      crop.top >= 0 &&
      crop.right <= 1 &&
      crop.bottom <= 1 &&
      crop.width > 0 &&
      crop.height > 0 &&
      position.dx.abs() <= 1 &&
      position.dy.abs() <= 1;
}

const maxPhotoDelayMs = 655350; // GIF's unsigned 16-bit centisecond delay.

int? parsePhotoSeconds(String input) {
  final ascii = input
      .trim()
      .replaceAll(RegExp('[,٫]'), '.')
      .replaceAllMapped(
        RegExp('[٠-٩۰-۹]'),
        (m) => (m[0]!.codeUnitAt(0) % 16).toString(),
      );
  if (!RegExp(r'^\d+(\.\d{1,3})?$').hasMatch(ascii)) return null;
  final parts = ascii.split('.');
  final seconds = int.tryParse(parts.first);
  if (seconds == null || seconds > maxPhotoDelayMs ~/ 1000) return null;
  final ms =
      seconds * 1000 +
      (parts.length == 2 ? int.parse(parts.last.padRight(3, '0')) : 0);
  return ms >= 10 && ms <= maxPhotoDelayMs ? ms : null;
}

class PhotoAnimation {
  PhotoAnimation({
    required List<PhotoFrame> frames,
    this.format = PhotoFormat.webp,
    this.defaultMs = 500,
    bool looping = true,
    int? repetitions,
    this.quality = 85,
    bool creatingFromPhotos = true,
    this.width = 720,
    this.height = 720,
  }) : frames = List.unmodifiable(frames),
       repetitions = repetitions ?? (looping ? -1 : 0) {
    final dimensionLimit = creatingFromPhotos
        ? 1080
        : switch (format) {
            PhotoFormat.webp => 16383,
            PhotoFormat.avif || PhotoFormat.gif => 65535,
          };
    if (frames.any((frame) => !frame.framing.isValid) ||
        width < 1 ||
        height < 1 ||
        width > dimensionLimit ||
        height > dimensionLimit ||
        this.repetitions < -1 ||
        this.repetitions > 65534 ||
        quality < 1 ||
        quality > 100 ||
        [
          defaultMs,
          ...frames.map((f) => f.durationMs ?? defaultMs),
        ].any((d) => d < 1 || d > maxPhotoDelayMs)) {
      throw ArgumentError('Invalid animation dimensions or duration');
    }
  }
  final List<PhotoFrame> frames;
  final PhotoFormat format;
  final int defaultMs, width, height;
  final int repetitions;
  final int quality;
  bool get looping => repetitions == -1;
  int get totalPlays => looping ? 0 : repetitions + 1;
  int delay(PhotoFrame frame) {
    final ms = frame.durationMs ?? defaultMs;
    return format == PhotoFormat.gif
        ? ((ms + 5) ~/ 10).clamp(1, 65535) * 10
        : ms;
  }

  late final List<int> delays = List.unmodifiable(frames.map(delay));
  late final int totalMs = delays.fold(0, (a, b) => a + b);
}

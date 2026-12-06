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
    this.looping = true,
    this.width = 720,
    this.height = 720,
  }) : frames = List.unmodifiable(frames) {
    if (frames.any((frame) => !frame.framing.isValid) ||
        width < 1 ||
        height < 1 ||
        width > 1080 ||
        height > 1080 ||
        [
          defaultMs,
          ...frames.map((f) => f.durationMs ?? defaultMs),
        ].any((d) => d < 10 || d > maxPhotoDelayMs)) {
      throw ArgumentError('Invalid animation dimensions or duration');
    }
  }
  final List<PhotoFrame> frames;
  final PhotoFormat format;
  final int defaultMs, width, height;
  final bool looping;
  int delay(PhotoFrame frame) {
    final ms = frame.durationMs ?? defaultMs;
    return format == PhotoFormat.gif ? ((ms + 5) ~/ 10) * 10 : ms;
  }

  late final List<int> delays = List.unmodifiable(frames.map(delay));
  late final int totalMs = delays.fold(0, (a, b) => a + b);
}

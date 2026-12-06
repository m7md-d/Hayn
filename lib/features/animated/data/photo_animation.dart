enum PhotoFormat { webp, avif, gif }

/// Store integer milliseconds. GIF measures delay in centiseconds.
class PhotoFrame {
  const PhotoFrame(this.id, [this.durationMs]);
  final String id;
  final int? durationMs;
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
    if (width < 1 ||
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

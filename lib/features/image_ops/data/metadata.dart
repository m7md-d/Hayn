import 'package:flutter/foundation.dart';

import '../../../core/darklib/darklib.dart';
import '../../../src/rust/api/metadata.dart' as rust;
import 'image_probe.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Metadata read + strip.
//
// Reading (for "here's what will be removed"): DarkLib's container scan, so it
// works for every container the strip handles (HEIC and AVIF included).
//
// Stripping is LOSSLESS-ONLY and lives in DarkLib (`DarkLibCore.stripMetadata`,
// every platform) with the iOS native writer as a HEIC/AVIF fallback. It keeps
// an orientation-only EXIF so the image stays upright (IMG-07). The former
// pure-Dart JPEG/PNG/WebP editor duplicated that path, had the orientation bug,
// and was removed; this file keeps only the cheap entry-point gate.
// ─────────────────────────────────────────────────────────────────────────────

/// Thrown by [StripMetadataTask] when nothing could be stripped because every
/// input was in a format with no lossless editor (GIF/BMP/TIFF), or a specific
/// file DarkLib refused to edit safely. The UI maps this to a helpful, localised
/// hint instead of a raw error string.
class StripUnsupportedFormat implements Exception {
  const StripUnsupportedFormat();
}

class MetadataSummary {
  const MetadataSummary({
    required this.hasGps,
    required this.hasDate,
    required this.hasCamera,
    required this.tagCount,
  });

  final bool hasGps;
  final bool hasDate;
  final bool hasCamera;
  final int tagCount;

  bool get isEmpty => tagCount == 0;

  static const empty = MetadataSummary(
    hasGps: false,
    hasDate: false,
    hasCamera: false,
    tagCount: 0,
  );
}

abstract final class MetadataReader {
  /// What [bytes] carry, read by DarkLib from the container itself (EXIF and
  /// XMP in JPEG, PNG, WebP, HEIC and AVIF; package:exif missed AVIF and
  /// XMP-only files, IMG-46). Without either, what the strip itself would
  /// remove decides: IPTC, comments, PNG text (AUD-27). Null when it cannot be
  /// read: unknown, never "nothing to remove".
  static Future<MetadataSummary?> read(Uint8List bytes) async {
    if (!await DarkLibCore.ensureReady()) return null;
    try {
      final s = rust.readMetadataSummary(bytes: bytes);
      var private = s.hasExif || s.hasXmp;
      if (!private) {
        final clean = await DarkLibCore.stripMetadata(bytes);
        if (clean == null) return null;
        private = !listEquals(clean, bytes);
      }
      return MetadataSummary(
        hasGps: s.hasGps,
        hasDate: s.hasDate,
        hasCamera: s.hasCamera,
        // Something to remove, though no EXIF tag names it.
        tagCount: private ? (s.tagCount == 0 ? 1 : s.tagCount) : 0,
      );
    } catch (_) {
      return null;
    }
  }
}

abstract final class MetadataStripper {
  /// Whether the strip PIPELINE can handle [bytes] losslessly. DarkLib strips
  /// JPEG/PNG/WebP/HEIC/AVIF on every platform, with the iOS native writer as a
  /// HEIC/AVIF fallback. GIF/BMP/TIFF still
  /// have no lossless editor. Cheap (magic-byte sniff only) — lets callers warn
  /// up front before enqueuing. A specific file DarkLib can't safely edit is
  /// still caught at run time (the task reports [StripUnsupportedFormat]).
  static bool canStrip(Uint8List bytes) => switch (ImageProbe.sniff(bytes)) {
    SniffedFormat.jpeg ||
    SniffedFormat.png ||
    SniffedFormat.webp ||
    SniffedFormat.heic ||
    SniffedFormat.avif => true,
    _ => false,
  };
}

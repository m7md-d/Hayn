import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;

import '../../../core/capabilities/format_capabilities.dart';
import '../../../src/rust/engine/estimate/model.dart' show Output;
import '../../../src/rust/engine/format.dart' show ImageFormat;
import '../../settings/providers/preferences_providers.dart';
import 'image_format_policy.dart';

// ─────────────────────────────────────────────────────────────────────────────
// CompressEstimator — what DarkLib's size estimator (`SizeBatch`) is told of
// a photo known by its row in the index: its format, and which encoder will
// write it. The sizes are DarkLib's, from real encodes
// (docs/size-estimation-research); only moving images, which it does not
// read, are predicted here.
// ─────────────────────────────────────────────────────────────────────────────

enum SourceFamily {
  jpeg,
  heif,
  avif,
  webp,
  png,

  /// Taken as moving. Its bytes are all its frames', and its pixels one
  /// frame's, so it is predicted from its bytes alone (AUD-56).
  /// shortcut: a one-frame GIF looks the same in the index, and a moving WebP
  /// or AVIF looks still; store the motion there if they matter.
  gif,
  other;

  ImageFormat get format => switch (this) {
    SourceFamily.jpeg => ImageFormat.jpeg,
    SourceFamily.heif => ImageFormat.heic,
    SourceFamily.avif => ImageFormat.avif,
    SourceFamily.webp => ImageFormat.webp,
    SourceFamily.png => ImageFormat.png,
    SourceFamily.gif => ImageFormat.gif,
    SourceFamily.other => ImageFormat.unknown,
  };
}

extension SourceFamilyFromMime on SourceFamily {
  static SourceFamily of(String? mime, {String? ext}) {
    final m = (mime ?? '').toLowerCase();
    final e = (ext ?? '').toLowerCase();
    bool has(String s) => m.contains(s) || e == s || e == 'j$s';
    if (m.contains('jpeg') || m.contains('jpg') || e == 'jpg' || e == 'jpeg') {
      return SourceFamily.jpeg;
    }
    if (has('png')) return SourceFamily.png;
    if (has('gif')) return SourceFamily.gif;
    if (m.contains('hei') || e == 'heic' || e == 'heif') {
      return SourceFamily.heif;
    }
    if (m.contains('avif') || e == 'avif') return SourceFamily.avif;
    if (m.contains('webp') || e == 'webp') return SourceFamily.webp;
    return SourceFamily.other;
  }

  /// By the file's name where the index's type says nothing.
  static SourceFamily ofRow(String? mime, String? title) {
    final family = of(mime);
    if (family != SourceFamily.other) return family;
    final t = title ?? '';
    return of(null, ext: t.substring(t.lastIndexOf('.') + 1));
  }
}

abstract final class CompressEstimator {
  /// What "Auto" most likely is for a photo known by its family alone. On iOS
  /// a camera's HEIC carries a gain map, and stays HEIC to keep it
  /// (`SourceFacts.autoPrefersHeic`): as AVIF it promised 49% where 1% was
  /// saved (user decision 2026-12-25, AUD-48).
  static DefaultFormat autoFor(SourceFamily family) =>
      family == SourceFamily.heif && defaultTargetPlatform == TargetPlatform.iOS
      ? DefaultFormat.heic
      : DefaultFormat.autoUsual;

  /// The encoder that writes a still photo of [width]×[height] (the output's)
  /// for the user's [choice].
  static Output outputFor(
    SourceFamily family,
    DefaultFormat choice, {
    required int width,
    required int height,
    required FormatCapabilities caps,
    int bitDepth = 0,
  }) {
    final ios = defaultTargetPlatform == TargetPlatform.iOS;
    final format = ImageFormatPolicy.resolve(
      choice: choice,
      // The index does not say; few photos have any.
      hasAlpha: false,
      caps: caps,
      giant: ImageFormatPolicy.isGiant(width: width, height: height),
      preferHeic: autoFor(family) == DefaultFormat.heic,
    ).format;
    return switch (format) {
      DefaultFormat.avif ||
      DefaultFormat.auto => bitDepth == 10 ? Output.avif10 : Output.avif8,
      // shortcut: Android's own encoder has no numbers, and gets ImageIO's;
      // calibrate it on a phone (T-41).
      DefaultFormat.heic => Output.heicImageIo,
      DefaultFormat.webp => Output.webp,
      DefaultFormat.jpeg => ios ? Output.jpegImageIo : Output.jpeg,
      DefaultFormat.png => Output.png,
    };
  }

  /// A GIF's size as a moving WebP or AVIF, whichever [choice] makes it. The
  /// middle of real GIFs at quality 80: WebP 15 to 60% of the source, AVIF 5
  /// to 78% (AUD-57).
  static int gifBytes(int sourceBytes, DefaultFormat choice, int quality) {
    final share = ImageFormatPolicy.movingTarget(choice) == DefaultFormat.avif
        ? .25
        : .45;
    final factor = math.pow(quality.clamp(1, 100) / 80, 1.6).clamp(.15, 3.5);
    return (sourceBytes * math.min(1, share * factor)).round();
  }
}

import 'dart:typed_data';

import '../../features/image_ops/domain/compress_estimator.dart';
import '../../features/settings/providers/preferences_providers.dart';
import '../../src/rust/api/size.dart';
import '../capabilities/format_capabilities.dart';
import '../darklib/darklib.dart';
import '../diagnostics/media_diagnostics.dart';

// ─────────────────────────────────────────────────────────────────────────────
// BatchSavingsEstimator — predicts how many bytes compressing a selection will
// save, for the library's savings chip. DarkLib's estimate from the photos'
// dimensions and the gallery's thumbnails of some of them, without opening a
// photo: how a photo was saved says nothing of what it will be. A format that
// would grow the whole shows 0%, not a negative.
// ─────────────────────────────────────────────────────────────────────────────

/// Minimal per-asset facts the estimate needs, from an index row.
typedef AssetSizeFacts = ({
  int sizeBytes,
  int width,
  int height,
  SourceFamily family,
});

class BatchSavingsEstimate {
  const BatchSavingsEstimate({
    required this.totalOriginalBytes,
    required this.estimatedNewBytes,
    required this.savedPercent,
    required this.isApproximation,
    required this.assetCount,
  });

  final int totalOriginalBytes;
  final int estimatedNewBytes;
  final int savedPercent;

  /// Always true here: no photo is encoded.
  final bool isApproximation;
  final int assetCount;

  static const empty = BatchSavingsEstimate(
    totalOriginalBytes: 0,
    estimatedNewBytes: 0,
    savedPercent: 0,
    isApproximation: false,
    assetCount: 0,
  );
}

abstract final class BatchSavingsEstimator {
  /// Thumbnails looked at: the total is within 7% to 10% on average after
  /// these many.
  static const _looks = 64;

  /// iOS may wait for iCloud to send one: the number does without it (IMG-92).
  static const _patience = Duration(seconds: 2);

  /// Build facts from an index row, classifying the source family from its
  /// mime/title.
  static AssetSizeFacts factsFrom({
    required int sizeBytes,
    required int width,
    required int height,
    String? mimeType,
    String? title,
  }) => (
    sizeBytes: sizeBytes,
    width: width,
    height: height,
    family: SourceFamilyFromMime.ofRow(mimeType, title),
  );

  /// [format] may be `auto`: each photo counts as what its family gets
  /// ([CompressEstimator.autoFor]). Empty when DarkLib does not load.
  /// [thumbnail] gives that of `facts[index]`, whole, or null.
  static Future<BatchSavingsEstimate> estimate({
    required List<AssetSizeFacts> facts,
    required DefaultFormat format,
    required int quality,
    required FormatCapabilities caps,
    required Future<Uint8List?> Function(int index) thumbnail,
  }) async {
    // One GIF opens its own screen, which keeps it a GIF unless told
    // otherwise: nothing to promise (AUD-56).
    if (facts.isEmpty ||
        facts.length == 1 && facts.single.family == SourceFamily.gif ||
        !await DarkLibCore.ensureReady()) {
      return BatchSavingsEstimate.empty;
    }

    var original = 0;
    var output = 0;
    final stills = <AssetSizeFacts>[];
    final places = <int>[];
    for (final (i, f) in facts.indexed) {
      original += f.sizeBytes;
      if (f.family == SourceFamily.gif) {
        output += CompressEstimator.gifBytes(f.sizeBytes, format, quality);
      } else {
        stills.add(f);
        places.add(i);
      }
    }
    final batch = SizeBatch(
      images: [
        for (final f in stills)
          SizeSource(width: f.width, height: f.height, scale: 1),
      ],
    );
    try {
      Future<void> look(int at) async {
        try {
          final bytes = await thumbnail(places[at]);
          if (bytes != null && !batch.isDisposed) {
            await batch.lookThumbnail(index: at, bytes: bytes);
          }
        } catch (_) {
          // It keeps the number of its dimensions.
          MediaDiagnostics.record(
            MediaBackend.darklib,
            MediaOperation.thumbnail,
            MediaDiagnosticCode.exception,
          );
        }
      }

      await Future.wait([
        for (final at in await batch.order(count: _looks)) look(at),
      ]).timeout(_patience, onTimeout: () => const []);
      final total = await batch.total(
        outputs: [
          for (final f in stills)
            CompressEstimator.outputFor(
              f.family,
              format,
              width: f.width,
              height: f.height,
              caps: caps,
            ),
        ],
        quality: quality,
      );
      output += total.expected;
    } finally {
      batch.dispose();
    }
    if (output > original) output = original;

    return BatchSavingsEstimate(
      totalOriginalBytes: original,
      estimatedNewBytes: output,
      savedPercent: original == 0 ? 0 : ((1 - output / original) * 100).round(),
      isApproximation: true,
      assetCount: facts.length,
    );
  }
}

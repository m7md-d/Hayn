import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../core/capabilities/format_capabilities.dart';
import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/heavy_work.dart';
import '../../../data/index/index_providers.dart';
import '../../../src/rust/api/size.dart';
import '../../library/presentation/providers/thumbnail_cache.dart';
import '../../settings/providers/preferences_providers.dart';
import '../domain/compress_estimator.dart';
import '../domain/image_format_policy.dart';
import 'current_asset_bytes.dart';
import 'region_image.dart';

// ─────────────────────────────────────────────────────────────────────────────
// CompressEstimateController — the size and time of compressing a selection of
// several photos, without encoding them (docs/size-estimation-research).
//
// DarkLib's `SizeBatch` gives a number from the dimensions at once, then up to
// [_looks] photos are read, the ones that decide the total first, and
// the number gets better: [onLooked] says to ask again. Their thumbnails come
// first, and stand for those not read yet, or never. Another format or
// quality needs no new look. The photo on screen is really encoded for its
// preview, so its own size is used as it is, and its time gives the ETA.
//
// Reading goes through the heavy-work gate, two at a time at most, and never
// from iCloud: a photo that is not on the phone keeps the number of its
// thumbnail.
// ─────────────────────────────────────────────────────────────────────────────

class EstimateResult {
  const EstimateResult({
    required this.size,
    required this.refining,
    this.etaSeconds,
  });
  final SizeEstimate size;
  final bool refining;
  final double? etaSeconds;
}

typedef _Photo = ({
  String id,
  int width,
  int height,
  int sizeBytes,
  SourceFamily family,
});

/// A selection as DarkLib knows it, at one scale.
class _Batch {
  _Batch(this.sizes, this.photos, this.gifs);

  final SizeBatch sizes;

  /// The photos in [sizes], in its order.
  final List<_Photo> photos;

  /// It does not read them.
  final List<_Photo> gifs;
  final ticket = HeavyWorkTicket();
  bool looking = true;

  /// Runs while a photo is read, and not while all wait at the gate.
  final reading = Stopwatch();
  int _readers = 0;

  Future<void> read(Future<void> Function() body) async {
    if (++_readers == 1) reading.start();
    try {
      await body();
    } finally {
      if (--_readers == 0) reading.stop();
    }
  }

  bool get closed => ticket.withdrawn;

  void close() {
    if (closed) return;
    ticket.withdraw();
    sizes.dispose();
  }
}

class CompressEstimateController {
  CompressEstimateController(
    this.ref, {
    this.onLooked,
    this.patience = const Duration(seconds: 5),
  });
  final WidgetRef ref;

  /// Photos were looked at: [estimate] has a better number now.
  final VoidCallback? onLooked;

  /// The total is within 6% on average after these many, and 5% after all of
  /// a thousand, for fifteen times the reading.
  static const _looks = 64;

  /// Looking stops after this much reading on a slow phone: the first ones
  /// matter the most.
  final Duration patience;

  Future<_Batch?>? _batch;
  Object? _batchKey;
  Set<String> _moving = const {};

  /// The sizes and time of [ids] as [target]; null when DarkLib does not load.
  /// [anchorId], [anchorRealBytes] and [anchorMs] are the photo on screen, its
  /// real size and the time it took, when there is one. [moving] are the ids
  /// known to move. [bitDepth] is the user's choice: 0 for the photo's own.
  Future<EstimateResult?> estimate({
    required List<String> ids,
    required DefaultFormat target,
    required int quality,
    double scale = 1,
    int bitDepth = 0,
    Set<String> moving = const {},
    String? anchorId,
    int? anchorRealBytes,
    double? anchorMs,
  }) async {
    // Before any wait: the screen may be gone after it.
    final caps = ref.read(formatCapabilitiesProvider);
    _moving = moving;
    final key = Object.hash(Object.hashAll(ids), scale);
    if (key != _batchKey) {
      close();
      _batchKey = key;
      _batch = _open(ids, scale);
    }
    final batch = await _batch;
    if (batch == null || batch.closed) return null;

    // A smaller photo is encoded as one that was always that size.
    int side(int v) => (v * scale).round();
    final outputs = [
      for (final p in batch.photos)
        moving.contains(p.id)
            ? null
            : CompressEstimator.outputFor(
                p.family,
                target,
                width: side(p.width),
                height: side(p.height),
                caps: caps,
                bitDepth: bitDepth,
              ),
    ];
    // A moving WebP or AVIF is counted at its own size (AUD-57).
    int other(_Photo p) => p.family == SourceFamily.gif
        ? CompressEstimator.gifBytes(
            (p.sizeBytes * scale * scale).round(),
            target,
            quality,
          )
        : p.sizeBytes;

    final others = [
      ...batch.gifs,
      for (final p in batch.photos)
        if (moving.contains(p.id)) p,
    ];

    // What the real size of the photo on screen adds to its estimate.
    var known = 0;
    _Photo? anchor;
    if (anchorId != null && anchorRealBytes != null && anchorRealBytes > 0) {
      final at = batch.photos.indexWhere((p) => p.id == anchorId);
      if (at >= 0 && outputs[at] != null) {
        anchor = batch.photos[at];
        final guess = batch.sizes.image(
          index: at,
          output: outputs[at]!,
          quality: quality,
        );
        known = anchorRealBytes - (guess?.expected ?? 0);
      }
      for (final p in others) {
        if (p.id == anchorId) known = anchorRealBytes - other(p);
      }
    }
    final total = await batch.sizes.total(outputs: outputs, quality: quality);
    final add = others.fold(known, (sum, p) => sum + other(p));

    double? eta;
    if (anchorMs != null && anchorMs > 0 && anchor != null) {
      int pixels(_Photo p) => p.width * p.height;
      final all = [
        for (final p in batch.photos)
          if (!moving.contains(p.id)) pixels(p),
      ].fold(0, (a, b) => a + b);
      if (pixels(anchor) > 0) eta = all / pixels(anchor) * anchorMs / 1000;
    }

    return EstimateResult(
      size: SizeEstimate(
        low: math.max(total.low + add, anchorRealBytes ?? 0),
        expected: total.expected + add,
        high: total.high + add,
      ),
      refining: batch.looking,
      etaSeconds: eta,
    );
  }

  /// Stops looking. An [estimate] after it starts over.
  void close() {
    final batch = _batch;
    _batch = _batchKey = null;
    if (batch != null) unawaited(batch.then((b) => b?.close()));
  }

  Future<_Batch?> _open(List<String> ids, double scale) async {
    final index = ref.read(mediaIndexDatabaseProvider);
    if (!await DarkLibCore.ensureReady()) return null;
    final rows = await index.estimateFactsFor(ids);
    final photos = <_Photo>[];
    final gifs = <_Photo>[];
    for (final r in rows) {
      final photo = (
        id: r.id,
        width: r.width,
        height: r.height,
        sizeBytes: r.sizeBytes,
        family: SourceFamilyFromMime.ofRow(r.mimeType, r.title),
      );
      (photo.family == SourceFamily.gif ? gifs : photos).add(photo);
    }
    final batch = _Batch(
      SizeBatch(
        images: [
          for (final p in photos)
            SizeSource(width: p.width, height: p.height, scale: scale),
        ],
      ),
      photos,
      gifs,
    );
    unawaited(_look(batch));
    return batch;
  }

  Future<void> _look(_Batch batch) async {
    final order = await batch.sizes.order(count: _looks);
    final left = order.iterator;
    var looked = 0;
    Future<void> worker() async {
      while (!batch.closed &&
          batch.reading.elapsed < patience &&
          left.moveNext()) {
        await _lookAt(batch, left.current);
        // Eight halve the doubt: worth showing before the rest.
        if (++looked == 8 && !batch.closed) onLooked?.call();
      }
    }

    // iOS may wait for iCloud to send a thumbnail (IMG-92).
    final glance = _glance(batch, order).timeout(patience, onTimeout: () {});
    await Future.wait([worker(), worker(), glance]);
    if (batch.closed) return;
    batch.looking = false;
    onLooked?.call();
  }

  /// The gallery's thumbnails tell the picture at once, less surely.
  Future<void> _glance(_Batch batch, List<int> order) async {
    var glanced = false;
    await Future.wait([
      for (final index in order)
        if (!_moving.contains(batch.photos[index].id))
          () async {
            try {
              final bytes = await ThumbnailCache.loadId(
                batch.photos[index].id,
                cancelled: () => batch.closed,
              );
              if (bytes == null || batch.closed) return;
              await batch.sizes.lookThumbnail(index: index, bytes: bytes);
              glanced = true;
            } catch (_) {
              if (batch.closed) return;
              MediaDiagnostics.record(
                MediaBackend.darklib,
                MediaOperation.thumbnail,
                MediaDiagnosticCode.exception,
              );
            }
          }(),
    ]);
    if (glanced && !batch.closed) onLooked?.call();
  }

  /// One that cannot be looked at keeps the number of its thumbnail, or of its
  /// dimensions.
  Future<void> _lookAt(_Batch batch, int index) async {
    final photo = batch.photos[index];
    if (_moving.contains(photo.id)) return;
    final heic = photo.family == SourceFamily.heif;
    final pixels = ImageFormatPolicy.plannedPixels(photo.width, photo.height);
    try {
      await HeavyWork.instance.run(
        // Decoding whole takes up to 14.3 bytes a pixel, and no row says which
        // JPEG or PNG is (progressive, interlaced). DarkLib refuses to past
        // 24 megapixels (`WHOLE`): the others there are read by rows.
        estimateBytes:
            photo.sizeBytes * 3 +
            (heic || pixels <= 24 << 20 ? pixels * 16 : 0),
        ticket: batch.ticket.child(),
        body: () => batch.read(() async {
          final entity = await AssetEntity.fromId(photo.id);
          if (entity == null ||
              !await entity.isLocallyAvailable(isOrigin: true)) {
            return;
          }
          final bytes = await CurrentAssetBytes.tryRead(entity);
          if (bytes == null || batch.closed) return;
          if (heic) {
            await _lookAtBands(batch, index, bytes);
          } else {
            await batch.sizes.lookFile(index: index, bytes: bytes);
          }
        }),
      );
    } on HeavyWorkWithdrawn {
      return;
    } catch (e) {
      if (batch.closed) return;
      MediaDiagnostics.record(
        MediaBackend.darklib,
        MediaOperation.probe,
        e is InsufficientMemory
            ? MediaDiagnosticCode.insufficientMemory
            : MediaDiagnosticCode.exception,
      );
    }
  }

  /// A HEIC is the platform's to decode, and whole it is 48 MB in each of
  /// three places for a 12-megapixel photo. Twelve bands, one below the other,
  /// are within 3% of it for half the photos (EXP-037).
  static Future<void> _lookAtBands(
    _Batch batch,
    int index,
    Uint8List bytes,
  ) async {
    const bands = 12, deep = 32;
    final region = await RegionImage.open(bytes, atOnce: true);
    if (region == null) return; // recorded
    try {
      final height = math.min(deep, region.height);
      final all = region.height ~/ height;
      final count = math.min(bands, all);
      final rgba = BytesBuilder(copy: false);
      for (var i = 0; i < count; i++) {
        if (batch.closed) return;
        final top = (2 * i + 1) * all ~/ (2 * count) * height;
        final band = ui.Rect.fromLTWH(
          0,
          top.toDouble(),
          region.width.toDouble(),
          height.toDouble(),
        );
        // shortcut: premultiplied, so a transparent HEIC, which is rare, is
        // read as if on black; undo it here if such photos matter.
        final read = await region.pixels(band, const [], 1);
        if (read == null) return;
        rgba.add(read.single.pixels);
      }
      if (batch.closed) return;
      await batch.sizes.lookPixels(
        index: index,
        width: region.width,
        height: height * count,
        rgba: rgba.takeBytes(),
      );
    } finally {
      await region.close();
    }
  }
}

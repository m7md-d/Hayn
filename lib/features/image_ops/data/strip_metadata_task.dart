import 'dart:async';
import 'dart:typed_data';

import 'package:photo_manager/photo_manager.dart';

import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/batch_cursor.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
import '../../../core/storage/app_temp_cleanup.dart';
import 'gallery_saver.dart';
import 'image_probe.dart';
import 'metadata.dart';
import 'native_image_stripper.dart';
import 'output_name.dart';
import 'current_asset_bytes.dart';

// ─────────────────────────────────────────────────────────────────────────────
// StripMetadataTask — saves a metadata-free copy of each selected image
// (EXIF/GPS/camera/comments removed). Strips are LOSSLESS-ONLY (never
// re-encode): DarkLib handles JPEG/PNG/WebP and AVIF/HEIF; formats nobody can
// edit losslessly (GIF/BMP/TIFF) are reported unsupported and skipped.
//
// Deliberately does NOT carry date/GPS to the new asset — removing them is the
// whole point. The original is untouched.
// ─────────────────────────────────────────────────────────────────────────────

class StripMetadataTask extends MediaTask with BatchCursor {
  StripMetadataTask({required this.assetIds, String? id})
    : id =
          id ??
          'strip-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';

  /// Rebuilds a batch from its journal (docs/36), to go on from its next file.
  factory StripMetadataTask.fromJournal(String id, Map<String, Object?> data) =>
      StripMetadataTask(
          id: id,
          assetIds: (data['assetIds']! as List).cast<String>(),
        )
        ..restoreCursor(data)
        .._unsupported = data['unsupported']! as int;

  final List<String> assetIds;

  @override
  final String id;

  @override
  TaskType get type => TaskType.stripMetadata;

  @override
  List<String> get batchIds => assetIds;

  @override
  String get journalKind => 'strip';

  bool _cancelled = false;
  int _unsupported = 0; // formats with no lossless stripper (HEIC/AVIF/…)

  @override
  Map<String, Object?> toJournal() => {
    'assetIds': assetIds,
    'unsupported': _unsupported,
    ...cursorJournal(),
  };

  @override
  MediaTask? retryTask() =>
      canRetry ? StripMetadataTask(assetIds: remainingIds) : null;

  @override
  Stream<TaskEvent> run() async* {
    final total = assetIds.length;
    if (total == 0) {
      throw ArgumentError('No images selected');
    }

    startBatch();
    while (batchNext < total) {
      if (_cancelled) return;
      final assetId = assetIds[batchNext];
      // Pause and resume, and a full device, stop between files (docs/36).
      if (pauseRequested) {
        yield const TaskPaused();
        return;
      }
      if (!await hasRoomFor(assetId)) {
        yield const TaskPaused(PauseReason.noSpace);
        return;
      }
      yield TaskProgress(
        progress: batchNext / total,
        phase: '$batchNext/$total',
      );

      final entity = await AssetEntity.fromId(assetId);
      Uint8List? src;
      try {
        src = entity == null ? null : await CurrentAssetBytes.read(entity);
      } on StateError {
        src = null; // iOS throws for a photo deleted since it was listed
      }
      if (batchNext % 12 == 11) {
        await AppTempCleanup.clearPhotoManagerFiles();
      }
      if (_cancelled) return;
      if (entity == null) {
        skipNotFound(assetId);
        continue;
      }
      if (src == null) {
        await skipUnread(assetId); // gone since it was queued, or unreadable
        continue;
      }

      // Lossless ONLY (never re-encode/inflate). DarkLib (Rust) is tried first:
      // it strips JPEG/PNG/WebP AND — the win for Android — AVIF/HEIF, on every
      // platform. If it's unavailable or bails on an odd container, we fall back
      // to the legacy pure-Dart stripper (JPEG/PNG/WebP) and then the iOS-only
      // native ImageIO strip (HEIC/AVIF). A container nobody can edit losslessly
      // is reported as unsupported — never re-encoded.
      // Both strippers give a Uint8List: saved as it is, not copied (F2).
      var bytes = Uint8List(0);
      String ext = 'jpg';
      final fmt = ImageProbe.sniff(src);

      final dl = await DarkLibCore.stripMetadata(src);
      if (_cancelled) return;
      if (dl != null) {
        bytes = dl;
        ext = _extFor(fmt);
      } else if (fmt == SniffedFormat.heic || fmt == SniffedFormat.avif) {
        final native = await NativeImageStripper.strip(src);
        if (_cancelled) return;
        if (native != null) {
          bytes = native;
          ext = fmt == SniffedFormat.avif ? 'avif' : 'heic';
        }
      }
      if (bytes.isEmpty) {
        _unsupported++;
        skipFailed(assetId);
        yield TaskProgress(
          progress: batchNext / total,
          phase: '$batchNext/$total',
        );
        continue;
      }

      try {
        final asset = await GallerySaver.saveImage(
          bytes,
          filename: await outputFilename(entity, ext, suffix: 'clean'),
          // No date/GPS — this is the strip tool.
        );
        if (asset != null) {
          batchSaved++;
          outputAssetIds.add(asset.id);
        } else {
          batchFailed.add(assetId);
        }
      } catch (_) {
        MediaDiagnostics.record(
          MediaBackend.gallery,
          MediaOperation.save,
          MediaDiagnosticCode.exception,
        );
        batchFailed.add(assetId);
      }

      advance();
      yield TaskProgress(
        progress: batchNext / total,
        phase: '$batchNext/$total',
      );
    }

    if (_cancelled) return;
    // Files gone before their turn are not counted against the batch.
    final expected = expectedSaves;
    if (batchSaved != expected) {
      MediaDiagnostics.record(
        MediaBackend.taskRunner,
        MediaOperation.task,
        MediaDiagnosticCode.incompleteBatch,
      );
    }
    // All gone before their turn: nothing failed, the list says so (UI-69).
    if (batchSaved == 0 && expected > 0) {
      // Nothing saved: if it was purely unsupported formats, surface a helpful
      // hint (use Compress for HEIC) rather than a generic failure.
      if (_unsupported > 0) throw const StripUnsupportedFormat();
      throw StateError('Nothing was stripped');
    }
    yield TaskProgress(progress: 1, phase: '$batchSaved/$total');
    if (batchSaved != expected) {
      throw IncompleteBatch(saved: batchSaved, total: expected);
    }
    yield const TaskSucceeded();
  }

  // Container is preserved by a lossless strip, so the output extension matches
  // the source format.
  static String _extFor(SniffedFormat f) => switch (f) {
    SniffedFormat.jpeg => 'jpg',
    SniffedFormat.png => 'png',
    SniffedFormat.webp => 'webp',
    SniffedFormat.heic => 'heic',
    SniffedFormat.avif => 'avif',
    _ => 'jpg',
  };

  @override
  Future<void> cancel() async => _cancelled = true;

  @override
  Future<void> cleanup() async {}
}

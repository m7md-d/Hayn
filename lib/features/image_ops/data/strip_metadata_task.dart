import 'dart:async';
import 'dart:typed_data';

import 'package:photo_manager/photo_manager.dart';

import '../../../core/darklib/darklib.dart';
import '../../../data/index/media_size_channel.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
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

class StripMetadataTask extends MediaTask implements ResumableBatch {
  StripMetadataTask({required this.assetIds, String? id})
    : id =
          id ??
          'strip-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';

  /// Rebuilds a batch from its journal (docs/36), to go on from its next file.
  factory StripMetadataTask.fromJournal(String id, Map<String, Object?> data) {
    List<String> ids(String key) => (data[key]! as List).cast<String>();
    final task = StripMetadataTask(id: id, assetIds: ids('assetIds'));
    task._next = data['next']! as int;
    task._saved = data['saved']! as int;
    task._unsupported = data['unsupported']! as int;
    task.outputAssetIds.addAll(ids('outputs'));
    task._notFound.addAll(ids('notFound'));
    task._failed.addAll(ids('failed'));
    return task;
  }

  final List<String> assetIds;

  @override
  final String id;

  @override
  TaskType get type => TaskType.stripMetadata;

  @override
  String? get sourceAssetId => assetIds.isNotEmpty ? assetIds.first : null;

  @override
  int get itemCount => assetIds.length;

  bool _cancelled = false;

  // ── Resumable batch (docs/36) ──────────────────────────────────────────
  int _next = 0;
  int _saved = 0;
  int _unsupported = 0; // formats with no lossless stripper (HEIC/AVIF/…)
  final List<String> _notFound = [];
  final List<String> _failed = [];
  bool _pauseRequested = false;

  @override
  void Function()? onCheckpoint;

  @override
  String get journalKind => 'strip';

  @override
  int get notFound => _notFound.length;

  @override
  int get deletedBytes => 0;

  @override
  void requestPause() => _pauseRequested = true;

  @override
  Map<String, Object?> toJournal() => {
    'assetIds': assetIds,
    'next': _next,
    'saved': _saved,
    'unsupported': _unsupported,
    'outputs': outputAssetIds,
    'notFound': _notFound,
    'failed': _failed,
  };

  List<String> get _remaining => [..._failed, ...assetIds.skip(_next)];

  @override
  bool get canRetry => _remaining.isNotEmpty;

  @override
  MediaTask? retryTask() =>
      _remaining.isEmpty ? null : StripMetadataTask(assetIds: _remaining);

  /// Room for the clean copy of [assetId] and a reserve; unknown counts as
  /// room.
  Future<bool> _roomFor(String assetId) async {
    final free = await MediaSizeChannel.freeBytes();
    if (free == null) return true;
    final size = (await MediaSizeChannel.getSizes([assetId]))[assetId] ?? 0;
    return free >= 2 * size + 200 * 1024 * 1024;
  }

  void _advance() {
    _next++;
    onCheckpoint?.call();
  }

  @override
  Stream<TaskEvent> run() async* {
    final total = assetIds.length;
    if (total == 0) {
      throw ArgumentError('No images selected');
    }

    _pauseRequested = false;
    while (_next < total) {
      if (_cancelled) return;
      final assetId = assetIds[_next];
      // Pause and resume, and a full device, stop between files (docs/36).
      if (_pauseRequested) {
        yield const TaskPaused();
        return;
      }
      if (!await _roomFor(assetId)) {
        yield const TaskPaused(PauseReason.noSpace);
        return;
      }
      yield TaskProgress(progress: _next / total, phase: '$_next/$total');

      final entity = await AssetEntity.fromId(assetId);
      Uint8List? src;
      try {
        src = entity == null ? null : await CurrentAssetBytes.read(entity);
      } on StateError {
        src = null; // iOS throws for a photo deleted since it was listed
      }
      if (_next % 12 == 11) {
        await PhotoManager.clearFileCache();
      }
      if (_cancelled) return;
      if (entity == null) {
        _notFound.add(assetId);
        _advance();
        continue;
      }
      if (src == null) {
        // Gone since it was queued, or unreadable.
        (await AssetEntity.fromId(assetId) == null ? _notFound : _failed).add(
          assetId,
        );
        _advance();
        continue;
      }

      // Lossless ONLY (never re-encode/inflate). DarkLib (Rust) is tried first:
      // it strips JPEG/PNG/WebP AND — the win for Android — AVIF/HEIF, on every
      // platform. If it's unavailable or bails on an odd container, we fall back
      // to the legacy pure-Dart stripper (JPEG/PNG/WebP) and then the iOS-only
      // native ImageIO strip (HEIC/AVIF). A container nobody can edit losslessly
      // is reported as unsupported — never re-encoded.
      List<int> bytes = const [];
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
        _failed.add(assetId);
        _advance();
        yield TaskProgress(progress: _next / total, phase: '$_next/$total');
        continue;
      }

      try {
        final asset = await GallerySaver.saveImage(
          Uint8List.fromList(bytes),
          filename: await outputFilename(entity, ext, suffix: 'clean'),
          // No date/GPS — this is the strip tool.
        );
        if (asset != null) {
          _saved++;
          outputAssetIds.add(asset.id);
        } else {
          _failed.add(assetId);
        }
      } catch (_) {
        MediaDiagnostics.record(
          MediaBackend.gallery,
          MediaOperation.save,
          MediaDiagnosticCode.exception,
        );
        _failed.add(assetId);
      }

      _advance();
      yield TaskProgress(progress: _next / total, phase: '$_next/$total');
    }

    if (_cancelled) return;
    // Files gone before their turn are not counted against the batch.
    final expected = total - _notFound.length;
    if (_saved != expected) {
      MediaDiagnostics.record(
        MediaBackend.taskRunner,
        MediaOperation.task,
        MediaDiagnosticCode.incompleteBatch,
      );
    }
    if (_saved == 0) {
      // Nothing saved: if it was purely unsupported formats, surface a helpful
      // hint (use Compress for HEIC) rather than a generic failure.
      if (_unsupported > 0) throw const StripUnsupportedFormat();
      throw StateError('Nothing was stripped');
    }
    yield TaskProgress(progress: 1, phase: '$_saved/$total');
    if (_saved != expected) {
      throw IncompleteBatch(saved: _saved, total: expected);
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

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:photo_manager/photo_manager.dart';

import '../../../core/capabilities/format_capabilities.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/heavy_work.dart';
import '../../../core/isolates/batch_cursor.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
import '../../../core/storage/app_temp_cleanup.dart';
import '../../settings/providers/preferences_providers.dart';
import '../../trash/data/trash_repository.dart';
import '../domain/image_format_policy.dart';
import 'gallery_saver.dart';
import '../../animated/data/image_sequence.dart';
import '../../animated/data/photo_animation.dart' show PhotoFormat;
import '../../animated/data/photo_animation_task.dart';
import 'image_encoder.dart';
import 'image_probe.dart';
import 'in_place_replacer.dart';
import 'native_in_place_editor.dart' show InPlaceStatus;
import 'original_replacement.dart';
import 'output_name.dart';
import 'source_facts.dart';
import 'current_asset_bytes.dart';

// ─────────────────────────────────────────────────────────────────────────────
// ImageCompressTask — the actual compress/convert engine, run through the
// shared TaskRunner so it surfaces in the floating Tasks badge with progress +
// cancellation.
//
// Per asset: load original → inspect it once (alpha, HDR) → resolve the target format
// (docs/03-FORMATS.md, transparency-safe) → encode (with the encoder's own
// alpha-safe fallback) → save a NEW asset to the gallery, the original
// untouched; or, with [replaceOriginal], put the smaller encode in the
// original's place (OriginalReplacement, EDIT-15). A moving image is encoded
// whole by PhotoAnimationTask, as its own screen does (AUD-57). Heavy work (decode/encode) happens in native/FFI off the main
// isolate, so the async loop here never blocks the UI.
// ─────────────────────────────────────────────────────────────────────────────

class ImageCompressTask extends MediaTask with BatchCursor {
  ImageCompressTask({
    required this.assetIds,
    required this.format,
    required this.quality,
    required this.keepMetadata,
    this.keepOriginalTime = false,
    this.bitDepth = 0,
    this.scale = 1,
    this.smallAvif = 0,
    this.precomputedId,
    this._precomputed,
    this.previewModified,
    FormatCapabilities? caps,
    this.replaceOriginal = false,
    this._trash,
    this._replacement,
    this._encode,
    String? id,
  }) : id =
           id ??
           'compress-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}',
       _caps = caps ?? FormatCapabilities.detect();

  /// Rebuilds a batch from its journal (docs/36), to go on from its next file.
  factory ImageCompressTask.fromJournal(
    String id,
    Map<String, Object?> data, {
    TrashRepository? trash,
    Future<EncodedImage?> Function(Uint8List source)? encode,
  }) {
    List<String> ids(String key) => (data[key]! as List).cast<String>();
    final task = ImageCompressTask(
      id: id,
      assetIds: ids('assetIds'),
      format: DefaultFormat.values.byName(data['format']! as String),
      quality: data['quality']! as int,
      keepMetadata: data['keepMetadata']! as bool,
      keepOriginalTime: data['keepOriginalTime']! as bool,
      bitDepth: data['bitDepth']! as int,
      // Absent from a journal written before the choice existed.
      scale: (data['scale'] as num?)?.toDouble() ?? 1,
      smallAvif: data['smallAvif'] as int? ?? 0,
      replaceOriginal: data['replaceOriginal']! as bool,
      trash: trash,
      encode: encode,
    );
    task.restoreCursor(data);
    task._deletedBytes = data['deletedBytes']! as int;
    task._restoredDeletes.addAll(ids('pendingDeletes'));
    task._pendingBytes.addAll(
      (data['pendingBytes']! as Map).cast<String, int>(),
    );
    return task;
  }

  final List<String> assetIds;
  final DefaultFormat format;
  final int quality;

  /// The compress screen already encoded ONE image (the active preview) with
  /// these exact settings. We reuse those bytes for [precomputedId] instead of
  /// re-encoding — saving a second (slow, for AVIF) pass and a re-export of the
  /// original. The bytes are byte-for-byte what this task would produce, so the
  /// chosen format + metadata + time are already baked in. The screen only
  /// passes these when its settings signature still matches, so they can't drift.
  final String? precomputedId;

  /// Taken once, then released: a finished task stays in the queue until the
  /// user clears it, and must not hold a whole encoded image (RUN-16).
  EncodedImage? _precomputed;

  /// The previewed photo's modification date when it was read.
  final DateTime? previewModified;

  /// Whether the preview's encode is still held (L1).
  @visibleForTesting
  bool get holdsPayload => _precomputed != null;

  /// Largest preview encode a paused batch keeps for its resume (L1, user
  /// decision 2026-12-20): a paused batch can stay in the queue for hours.
  static const keptPreviewBytes = 10 * 1000 * 1000;

  void _releaseLargePreview() {
    if ((_precomputed?.bytes.length ?? 0) > keptPreviewBytes) {
      _precomputed = null;
    }
  }

  /// Keep the photo's info — camera, EXIF and GPS location — on the new copy.
  final bool keepMetadata;

  /// Requested bit depth; actual HDR preservation is not yet verified.
  final int bitDepth;

  /// The share of each photo's own sides to write (IMG-78); 1 keeps them.
  final double scale;

  /// For moving images written as AVIF: PhotoAnimationTask.smallAvif.
  final int smallAvif;

  /// Release iOS's tmp-exported originals every this many images (memory).
  static const int _cacheClearEvery = 12;

  /// Keep the ORIGINAL capture time on the copy. When false (default) the copy
  /// gets the current moment, so it lands at the top of the gallery timeline.
  /// Independent of [keepMetadata] so the user can keep location yet re-date.
  final bool keepOriginalTime;
  final FormatCapabilities _caps;

  /// The smaller encode takes the original's place instead of a new copy
  /// (EDIT-15). Implies the original capture time.
  final bool replaceOriginal;
  final TrashRepository? _trash;
  final OriginalReplacement? _replacement;

  /// Tests stand in for the engine here; null in the app.
  final Future<EncodedImage?> Function(Uint8List source)? _encode;

  @override
  final String id;

  @override
  TaskType get type => TaskType.compress;

  @override
  List<String> get batchIds => assetIds;

  bool _cancelled = false;

  /// A cancel is too late only when every photo was done: one that leaves
  /// photos is a cancel, with Retry for them (REV-20).
  @override
  bool get irreversibleDone => super.irreversibleDone && remainingIds.isEmpty;

  // ── Resumable batch (docs/36) ──────────────────────────────────────────
  int _deletedBytes = 0;

  /// iOS: originals whose copy took their place, and their sizes, until the
  /// batch deletes them.
  final Map<String, int> _pendingBytes = {};
  final List<String> _restoredDeletes = [];
  OriginalReplacement? _replacingCache;

  @override
  String get journalKind => 'compress';

  @override
  int get deletedBytes => _deletedBytes;

  @override
  Map<String, Object?> toJournal() => {
    'assetIds': assetIds,
    'format': format.name,
    'quality': quality,
    'keepMetadata': keepMetadata,
    'keepOriginalTime': keepOriginalTime,
    'bitDepth': bitDepth,
    'scale': scale,
    'smallAvif': smallAvif,
    'replaceOriginal': replaceOriginal,
    ...cursorJournal(),
    'deletedBytes': _deletedBytes,
    'pendingDeletes': _replacingCache?.pendingDeletes ?? _restoredDeletes,
    'pendingBytes': _pendingBytes,
  };

  OriginalReplacement? _replacing() {
    if (!replaceOriginal) return null;
    final cached = _replacingCache;
    if (cached != null) return cached;
    final made = _replacement ?? OriginalReplacement(trash: _trash);
    made.restorePending(_restoredDeletes);
    return _replacingCache = made;
  }

  @override
  MediaTask? retryTask() => !canRetry
      ? null
      : ImageCompressTask(
          assetIds: remainingIds,
          format: format,
          quality: quality,
          keepMetadata: keepMetadata,
          keepOriginalTime: keepOriginalTime,
          bitDepth: bitDepth,
          scale: scale,
          smallAvif: smallAvif,
          caps: _caps,
          replaceOriginal: replaceOriginal,
          trash: _trash,
        );

  // The encode's place in the heavy-work gate: a cancel withdraws it if it
  // has not started (RUN-02), instead of letting it run to be dropped.
  HeavyWorkTicket? _ticket;

  /// The moving image being encoded, for a cancel to stop.
  PhotoAnimationTask? _moving;

  @override
  Stream<TaskEvent> run() async* {
    final total = assetIds.length;
    if (total == 0) {
      throw ArgumentError('No images selected');
    }
    startBatch();
    final replacing = _replacing();
    // Android: one prompt for the photos the app does not own (EDIT-15).
    if (replacing != null &&
        !await replacing.prepare(assetIds.sublist(batchNext))) {
      yield const TaskCancelled();
      return;
    }
    // An edited original keeps its capture time.
    final keepTime = replaceOriginal || keepOriginalTime;

    while (batchNext < total) {
      if (_cancelled) return;
      final assetId = assetIds[batchNext];
      // Pause and resume, and a full device, stop between files (docs/36).
      if (pauseRequested) {
        _releaseLargePreview();
        yield const TaskPaused();
        return;
      }
      if (!await hasRoomFor(assetId)) {
        // iOS: delete the originals whose copies are in place, then wait
        // for the user to empty Recently Deleted.
        if (replacing != null && replacing.pendingDeletes.isNotEmpty) {
          final pending = replacing.pendingDeletes;
          if (await replacing.finish() == InPlaceStatus.ok) {
            deletedAssets.addAll(replacing.deleted);
            for (final id in pending) {
              _deletedBytes += _pendingBytes.remove(id) ?? 0;
            }
          }
        }
        _releaseLargePreview();
        onCheckpoint?.call();
        yield const TaskPaused(PauseReason.noSpace);
        return;
      }
      yield TaskProgress(
        progress: batchNext / total,
        phase: '$batchNext/$total',
      );

      final entity = await AssetEntity.fromId(assetId);
      if (_cancelled) return;
      if (entity == null) {
        skipNotFound(assetId);
        continue;
      }

      // A replace needs the original's bytes (its backup, its size, and
      // whether it carries a video) even when the preview's encode is reused.
      Uint8List? src;
      if (replacing != null) {
        src = await _read(entity);
        if (_cancelled) return;
        if (src == null) {
          await skipUnread(assetId);
          continue;
        }
        if (!await replacing.eligible(assetId, src)) {
          // A Live / Motion Photo stays as it is: nothing to do for it.
          batchSaved++;
          advance();
          continue;
        }
      }

      // Reuse the preview's finished encode for the active image; otherwise
      // load + probe + encode. The reuse path skips `originBytes` when not
      // replacing, so it neither re-exports the original nor encodes again.
      EncodedImage? encoded;
      var moving = false;
      if (replaceOriginal &&
          assetId == precomputedId &&
          CurrentAssetBytes.outdated(entity, previewModified)) {
        _precomputed = null;
      }
      final reuse = _precomputed;
      if (reuse != null && assetId == precomputedId) {
        encoded = reuse;
        _precomputed = null;
      } else {
        src ??= await _read(entity);
        if (_cancelled) return;
        if (src == null) {
          await skipUnread(assetId);
          continue;
        }
        moving = await isAnimatedImage(src);
        final encode = _encode;
        if (encode != null) {
          encoded = await encode(src);
        } else if (moving) {
          final source = src;
          EncodedImage? made;
          try {
            // AVIF reports its frames: the bar moves within the image's share.
            await for (final p in trackEncode<EncodedImage>(
              (report) => _encodeMoving(assetId, source, report),
              from: 0,
              onDone: (result) => made = result,
            )) {
              yield TaskProgress(
                progress: (batchNext + p.progress) / total,
                phase: '$batchNext/$total',
              );
            }
          } catch (_) {
            if (_cancelled) return;
            MediaDiagnostics.record(
              MediaBackend.taskRunner,
              MediaOperation.encode,
              MediaDiagnosticCode.exception,
            );
          }
          encoded = made;
        } else {
          final facts = await SourceInspector.inspect(src);
          // A giant image gets JPEG or HEIC whatever the batch's format
          // (RUN-01), by the size it is written at.
          final target = ImageFormatPolicy.resolve(
            choice: format,
            hasAlpha: facts.alpha,
            caps: _caps,
            giant: facts.scaled(scale).giant,
            preferHeic: facts.autoPrefersHeic(
              caps: _caps,
              sourceIsAvif: ImageProbe.sniff(src) == SniffedFormat.avif,
              keepMetadata: keepMetadata,
              bitDepth: bitDepth,
            ),
          );
          if (_cancelled) return;
          try {
            encoded = await ImageEncoder.encode(
              source: src,
              target: target.format,
              allowFormatFallback: format == DefaultFormat.auto,
              quality: quality,
              facts: facts,
              keepMetadata: keepMetadata,
              keepOriginalTime: keepTime,
              bitDepth: bitDepth,
              scale: scale,
              ticket: _ticket = HeavyWorkTicket(),
            );
          } on HeavyWorkWithdrawn {
            return; // cancelled while it waited its turn
          } catch (_) {
            MediaDiagnostics.record(
              MediaBackend.taskRunner,
              MediaOperation.encode,
              MediaDiagnosticCode.exception,
            );
            encoded = null;
          }
        }
      }
      if (_cancelled) return;
      if (encoded == null) {
        batchFailed.add(assetId);
        await _advanceAndRelease();
        continue;
      }

      if (replacing != null) {
        try {
          final (outcome, holder) = await replacing.replace(
            original: InPlaceOriginal(
              assetId: assetId,
              filename: await entity.titleAsync,
              createdDateMs: entity.createDateTime.millisecondsSinceEpoch,
              modifiedDateMs: entity.modifiedDateTime.millisecondsSinceEpoch,
              latitude: entity.latitude,
              longitude: entity.longitude,
              mimeType: entity.mimeType,
              width: entity.width,
              height: entity.height,
            ),
            source: src!,
            encoded: encoded,
            filename: await outputFilename(entity, encoded.extension),
            keepMetadata: keepMetadata,
            scale: scale,
            // A moving image's encode has no EXIF of its own.
            forceCarryDate: moving,
            cancelled: () => _cancelled,
          );
          switch (outcome) {
            case ReplaceOutcome.replaced:
              irreversibleDone = true;
              outputAssetIds.add(holder ?? assetId);
              batchSaved++;
              if (replacing.pendingDeletes.contains(assetId)) {
                _pendingBytes[assetId] = src.length;
              }
            case ReplaceOutcome.notSmaller:
            case ReplaceOutcome.skipped:
              batchSaved++; // the original already is the smaller photo
            case ReplaceOutcome.declined:
              if (_cancelled) return;
              batchFailed.add(assetId);
          }
        } on InPlaceFailure {
          // Recorded by the replacer; the original is intact or backed up
          // in the trash. The batch goes on and ends incomplete.
          batchFailed.add(assetId);
        }
      } else {
        try {
          final asset = await GallerySaver.saveImage(
            encoded.bytes,
            filename: await outputFilename(entity, encoded.extension),
            // Time + location are independent choices. When the user opts
            // OUT of keeping the original time we must pass `now`
            // EXPLICITLY, not null — PhotoKit falls back to the file's
            // embedded EXIF date on null, which is why an AVIF copy kept its
            // original time. `now` forces the asset to the top of the
            // timeline regardless of any in-file date.
            creationDate: keepTime ? entity.createDateTime : DateTime.now(),
            latitude: keepMetadata ? entity.latitude : null,
            longitude: keepMetadata ? entity.longitude : null,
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
      }

      await _advanceAndRelease();
      yield TaskProgress(
        progress: batchNext / total,
        phase: '$batchNext/$total',
      );
    }

    await AppTempCleanup.clearPhotoManagerFiles();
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
      throw StateError('No image was saved');
    }
    yield TaskProgress(progress: 1, phase: '$batchSaved/$total');
    if (batchSaved != expected) {
      throw IncompleteBatch(saved: batchSaved, total: expected);
    }
    yield const TaskSucceeded();
  }

  /// [source], a moving image, encoded with every frame.
  Future<EncodedImage> _encodeMoving(
    String assetId,
    Uint8List source,
    void Function(double done) report,
  ) async {
    final target = ImageFormatPolicy.movingTarget(format);
    final size = await animationDimensions(source);
    final task = _moving = PhotoAnimationTask.recompress(
      sourceAssetId: assetId,
      format: target == DefaultFormat.avif
          ? PhotoFormat.avif
          : PhotoFormat.webp,
      maxEdge: scaledEdge(size, scale),
      quality: quality,
      smallAvif: smallAvif,
    )..onEncodeProgress = report;
    try {
      if (_cancelled) throw HeavyWorkWithdrawn();
      return EncodedImage(await task.preview(source, size), target);
    } finally {
      _moving = null;
    }
  }

  /// The photo's current bytes, or null when they cannot be read (iOS throws
  /// for a photo deleted since it was listed).
  static Future<Uint8List?> _read(AssetEntity entity) async {
    try {
      return await CurrentAssetBytes.read(entity);
    } on StateError {
      return null; // recorded by the reader
    }
  }

  Future<void> _advanceAndRelease() async {
    advance();
    // Memory hygiene for big batches: on iOS, reading originBytes EXPORTS
    // each original to a tmp file — left unchecked a 10k run piles those
    // up (disk + RAM) and the OS kills us. Release them every batch.
    // Processing is already strictly one-at-a-time, so peak memory stays
    // ~a single image.
    if (batchNext % _cacheClearEvery == 0) {
      await AppTempCleanup.clearPhotoManagerFiles();
    }
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    _ticket?.withdraw();
    await _moving?.cancel();
  }

  /// iOS: the replaced originals go in one deletion here, however the batch
  /// ended (a cancel included), so no photo is left twice. Declined, both stay
  /// and are not asked for again. A pause does not come here: it keeps them
  /// for the rest of the batch.
  @override
  Future<void> cleanup() async {
    // Released however the task ended (L1), before the step that may throw;
    // Retry builds a task that reads the source again.
    _precomputed = null;
    final replacing = _replacing();
    await replacing?.finish();
    deletedAssets.addAll(replacing?.deleted ?? const {});
  }
}

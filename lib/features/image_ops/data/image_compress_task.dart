import 'dart:async';
import 'dart:typed_data';

import 'package:photo_manager/photo_manager.dart';

import '../../../core/capabilities/format_capabilities.dart';
import '../../../data/index/media_size_channel.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/heavy_work.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
import '../../settings/providers/preferences_providers.dart';
import '../../trash/data/trash_repository.dart';
import '../domain/image_format_policy.dart';
import 'gallery_saver.dart';
import '../../animated/data/image_sequence.dart';
import 'image_encoder.dart';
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
// original's place (OriginalReplacement, EDIT-15). Heavy work (decode/encode) happens in native/FFI off the main
// isolate, so the async loop here never blocks the UI.
// ─────────────────────────────────────────────────────────────────────────────

class ImageCompressTask extends MediaTask implements ResumableBatch {
  ImageCompressTask({
    required this.assetIds,
    required this.format,
    required this.quality,
    required this.keepMetadata,
    this.keepOriginalTime = false,
    this.bitDepth = 0,
    this.precomputedId,
    this._precomputed,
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
      replaceOriginal: data['replaceOriginal']! as bool,
      trash: trash,
      encode: encode,
    );
    task._next = data['next']! as int;
    task._saved = data['saved']! as int;
    task.outputAssetIds.addAll(ids('outputs'));
    task._notFound.addAll(ids('notFound'));
    task._failed.addAll(ids('failed'));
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

  /// Keep the photo's info — camera, EXIF and GPS location — on the new copy.
  final bool keepMetadata;

  /// Requested bit depth; actual HDR preservation is not yet verified.
  final int bitDepth;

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
  String? get sourceAssetId => assetIds.isNotEmpty ? assetIds.first : null;

  @override
  int get itemCount => assetIds.length;

  bool _cancelled = false;

  // ── Resumable batch (docs/36) ──────────────────────────────────────────
  /// The first file not yet finished; a run starts here.
  int _next = 0;
  int _saved = 0;
  final List<String> _notFound = [];
  final List<String> _failed = [];
  int _deletedBytes = 0;

  /// iOS: originals whose copy took their place, and their sizes, until the
  /// batch deletes them.
  final Map<String, int> _pendingBytes = {};
  final List<String> _restoredDeletes = [];
  OriginalReplacement? _replacingCache;
  bool _pauseRequested = false;

  @override
  void Function()? onCheckpoint;

  @override
  String get journalKind => 'compress';

  @override
  int get notFound => _notFound.length;

  @override
  int get deletedBytes => _deletedBytes;

  @override
  void requestPause() => _pauseRequested = true;

  @override
  Map<String, Object?> toJournal() => {
    'assetIds': assetIds,
    'format': format.name,
    'quality': quality,
    'keepMetadata': keepMetadata,
    'keepOriginalTime': keepOriginalTime,
    'bitDepth': bitDepth,
    'replaceOriginal': replaceOriginal,
    'next': _next,
    'saved': _saved,
    'outputs': outputAssetIds,
    'notFound': _notFound,
    'failed': _failed,
    'deletedBytes': _deletedBytes,
    'pendingDeletes': _replacingCache?.pendingDeletes ?? _restoredDeletes,
    'pendingBytes': _pendingBytes,
  };

  /// Kept free on the device besides the file in hand.
  static const int _reserveBytes = 200 * 1024 * 1024;

  OriginalReplacement? _replacing() {
    if (!replaceOriginal) return null;
    final cached = _replacingCache;
    if (cached != null) return cached;
    final made = _replacement ?? OriginalReplacement(trash: _trash);
    made.restorePending(_restoredDeletes);
    return _replacingCache = made;
  }

  /// Room for [assetId]: its export, its encode and the reserve. Unknown
  /// sizes or free space count as room.
  Future<bool> _roomFor(String assetId) async {
    final free = await MediaSizeChannel.freeBytes();
    if (free == null) return true;
    final size = (await MediaSizeChannel.getSizes([assetId]))[assetId] ?? 0;
    return free >= 2 * size + _reserveBytes;
  }

  /// What is left to do: the files that failed and the ones not reached.
  List<String> get _remaining => [..._failed, ...assetIds.skip(_next)];

  @override
  bool get canRetry => _remaining.isNotEmpty;

  @override
  MediaTask? retryTask() => _remaining.isEmpty
      ? null
      : ImageCompressTask(
          assetIds: _remaining,
          format: format,
          quality: quality,
          keepMetadata: keepMetadata,
          keepOriginalTime: keepOriginalTime,
          bitDepth: bitDepth,
          caps: _caps,
          replaceOriginal: replaceOriginal,
          trash: _trash,
        );

  // The encode's place in the heavy-work gate: a cancel withdraws it if it
  // has not started (RUN-02), instead of letting it run to be dropped.
  HeavyWorkTicket? _ticket;

  @override
  Stream<TaskEvent> run() async* {
    final total = assetIds.length;
    if (total == 0) {
      throw ArgumentError('No images selected');
    }
    _pauseRequested = false;
    final replacing = _replacing();
    // Android: one prompt for the photos the app does not own (EDIT-15).
    if (replacing != null &&
        !await replacing.prepare(assetIds.sublist(_next))) {
      yield const TaskCancelled();
      return;
    }
    // An edited original keeps its capture time.
    final keepTime = replaceOriginal || keepOriginalTime;

    var paused = false;
    try {
      while (_next < total) {
        if (_cancelled) return;
        final assetId = assetIds[_next];
        // Pause and resume, and a full device, stop between files (docs/36).
        if (_pauseRequested) {
          paused = true;
          yield const TaskPaused();
          return;
        }
        if (!await _roomFor(assetId)) {
          // iOS: delete the originals whose copies are in place, then wait
          // for the user to empty Recently Deleted.
          if (replacing != null && replacing.pendingDeletes.isNotEmpty) {
            final pending = replacing.pendingDeletes;
            if (await replacing.finish() == InPlaceStatus.ok) {
              for (final id in pending) {
                _deletedBytes += _pendingBytes.remove(id) ?? 0;
              }
            }
          }
          paused = true;
          onCheckpoint?.call();
          yield const TaskPaused(PauseReason.noSpace);
          return;
        }
        yield TaskProgress(progress: _next / total, phase: '$_next/$total');

        final entity = await AssetEntity.fromId(assetId);
        if (_cancelled) return;
        if (entity == null) {
          _notFound.add(assetId);
          _advance();
          continue;
        }

        // A replace needs the original's bytes (its backup, its size, and
        // whether it carries a video) even when the preview's encode is reused.
        Uint8List? src;
        if (replacing != null) {
          src = await _read(entity);
          if (_cancelled) return;
          if (src == null) {
            await _unread(assetId);
            continue;
          }
          if (await isAnimatedImage(src)) {
            _failed.add(assetId);
            _advance();
            continue;
          }
          if (!await replacing.eligible(assetId, src)) {
            // A Live / Motion Photo stays as it is: nothing to do for it.
            _saved++;
            _advance();
            continue;
          }
        }

        // Reuse the preview's finished encode for the active image; otherwise
        // load + probe + encode. The reuse path skips `originBytes` when not
        // replacing, so it neither re-exports the original nor encodes again.
        EncodedImage? encoded;
        final reuse = _precomputed;
        if (reuse != null && assetId == precomputedId) {
          encoded = reuse;
          _precomputed = null;
        } else {
          src ??= await _read(entity);
          if (_cancelled) return;
          if (src == null) {
            await _unread(assetId);
            continue;
          }
          final encode = _encode;
          if (encode != null) {
            encoded = await encode(src);
          } else if (!await isAnimatedImage(src)) {
            final facts = await SourceInspector.inspect(src);
            // A giant image gets JPEG or HEIC whatever the batch's format
            // (RUN-01); always at full size.
            final target = ImageFormatPolicy.resolve(
              choice: format,
              hasAlpha: facts.alpha,
              caps: _caps,
              giant: facts.giant,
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
          _failed.add(assetId);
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
              cancelled: () => _cancelled,
            );
            switch (outcome) {
              case ReplaceOutcome.replaced:
                irreversibleDone = true;
                outputAssetIds.add(holder ?? assetId);
                _saved++;
                if (replacing.pendingDeletes.contains(assetId)) {
                  _pendingBytes[assetId] = src.length;
                }
              case ReplaceOutcome.notSmaller:
              case ReplaceOutcome.skipped:
                _saved++; // the original already is the smaller photo
              case ReplaceOutcome.declined:
                if (_cancelled) return;
                _failed.add(assetId);
            }
          } on InPlaceFailure {
            // Recorded by the replacer; the original is intact or backed up
            // in the trash. The batch goes on and ends incomplete.
            _failed.add(assetId);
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
        }

        await _advanceAndRelease();
        yield TaskProgress(progress: _next / total, phase: '$_next/$total');
      }
    } finally {
      // iOS: the replaced originals go in one deletion, also after a cancel,
      // so no photo is left twice. Declined, both stay. A pause keeps them
      // for the rest of the batch.
      if (!paused) await replacing?.finish();
    }

    await PhotoManager.clearFileCache();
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
      throw StateError('No image was saved');
    }
    yield TaskProgress(progress: 1, phase: '$_saved/$total');
    if (_saved != expected) {
      throw IncompleteBatch(saved: _saved, total: expected);
    }
    yield const TaskSucceeded();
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

  /// A file that could not be read: gone since it was queued, or failed.
  Future<void> _unread(String assetId) async {
    (await AssetEntity.fromId(assetId) == null ? _notFound : _failed).add(
      assetId,
    );
    _advance();
  }

  /// One more file finished: saved in the journal before the next starts.
  void _advance() {
    _next++;
    onCheckpoint?.call();
  }

  Future<void> _advanceAndRelease() async {
    _advance();
    // Memory hygiene for big batches: on iOS, reading originBytes EXPORTS
    // each original to a tmp file — left unchecked a 10k run piles those
    // up (disk + RAM) and the OS kills us. Release them every batch.
    // Processing is already strictly one-at-a-time, so peak memory stays
    // ~a single image.
    if (_next % _cacheClearEvery == 0) {
      await PhotoManager.clearFileCache();
    }
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    _ticket?.withdraw();
  }

  /// A paused batch that is cancelled still deletes, on iOS, the originals
  /// whose copies took their place, so no photo stays twice.
  @override
  Future<void> cleanup() async {
    await _replacing()?.finish();
  }
}

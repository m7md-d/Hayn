import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:photo_manager/photo_manager.dart';

import '../../../core/capabilities/format_capabilities.dart';
import '../../../core/darklib/darklib.dart';
import '../../../core/isolates/heavy_work.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
import '../../../core/storage/app_temp_cleanup.dart';
import '../../../src/rust/api/upscale.dart';
import '../../settings/providers/preferences_providers.dart';
import '../../trash/data/trash_repository.dart';
import '../domain/image_format_policy.dart';
import 'current_asset_bytes.dart';
import 'gallery_saver.dart';
import 'image_encoder.dart';
import 'image_probe.dart';
import 'image_upscaler.dart';
import 'in_place_replacer.dart';
import 'large_upscale.dart';
import 'native_image_encoder.dart';
import 'original_replacement.dart';
import 'output_name.dart';
import 'source_facts.dart';

/// Largest source DarkLib upscales, in pixels (`MAX_INPUT_PIXELS` in
/// native/darklib/src/engine/upscale/mod.rs). The viewer dims the tool above
/// it; the user-facing text says 24 MP (user's decision, 2026-12-09).
const upscaleMaxPixels = 25000000;

/// The ceiling once the user turned that limit off in the advanced settings:
/// what DarkLib reads at all (`MAX_DECODE_PIXELS`).
const upscaleLargeMaxPixels = 256 * 1024 * 1024;

enum ImageUpscaleFailure {
  read,
  unsupported,
  animated,
  tooLarge,
  engine,
  encode,
  save;

  static ImageUpscaleFailure fromNative(String code) => switch (code) {
    'read' => read,
    'unsupported' => unsupported,
    'animated' => animated,
    'too_large' => tooLarge,
    'encode' => encode,
    _ => engine,
  };
}

class ImageUpscaleTask extends MediaTask {
  ImageUpscaleTask({
    required this.sourceAssetId,
    this.format = DefaultFormat.auto,
    this.quality = 80,
    this.keepMetadata = true,
    this.keepOriginalTime = false,
    this.bitDepth = 0,
    this.replaceOriginal = false,
    this._precomputed,
    this._upscaledBytes,
    this._upscaledFile,
    this.previewModified,
    this.allowLarge = false,
    this.platformDecode = false,
    this._trash,
    FormatCapabilities? caps,
  }) : _caps = caps ?? FormatCapabilities.detect();

  @override
  final String sourceAssetId;
  final DefaultFormat format;
  final int quality;
  final bool keepMetadata;
  final bool keepOriginalTime;
  final int bitDepth;
  final bool replaceOriginal;
  final bool platformDecode;

  /// The user turned the size limit off (IMG-75).
  final bool allowLarge;
  final TrashRepository? _trash;
  final FormatCapabilities _caps;

  // Released as soon as taken so a finished task never retains whole images.
  EncodedImage? _precomputed;
  Uint8List? _upscaledBytes;

  /// The same for a photo above the limit; deleted when the task ends.
  LargeUpscale? _upscaledFile;

  /// The photo's modification date when the preview read it.
  final DateTime? previewModified;

  /// The file the enlarging writes and the work that writes it, this task's
  /// from the start: a cancel ends [run] before it takes the result (IMG-86).
  /// The future holds the enlarged photo, so it goes with it.
  File? _output;
  Future<void>? _enlarging;

  /// Whether the preview's encode or upscaled pixels are still held (L1).
  @visibleForTesting
  bool get holdsPayload =>
      _precomputed != null ||
      _upscaledBytes != null ||
      _upscaledFile != null ||
      _enlarging != null;

  @override
  final String id = 'upscale-${DateTime.now().microsecondsSinceEpoch}';
  @override
  TaskType get type => TaskType.upscale;

  final _ticket = HeavyWorkTicket();
  final _upscaler = ImageUpscaler();
  bool _cancelled = false;

  /// Encodes an already-upscaled PNG [upscaledPng] into the requested target
  /// format and optionally transplants non-pixel metadata from [originalSource].
  static Future<EncodedImage> encodeUpscaled({
    required Uint8List upscaledPng,
    required Uint8List originalSource,
    required bool platformDecode,
    required DefaultFormat format,
    required int quality,
    required bool keepMetadata,
    required bool keepOriginalTime,
    required int bitDepth,
    required FormatCapabilities caps,
    SourceFacts? upscaledFacts,
    HeavyWorkTicket? ticket,
    bool allowFormatFallback = true,
  }) async {
    final facts = upscaledFacts ?? await SourceInspector.inspect(upscaledPng);
    final target = ImageFormatPolicy.resolve(
      choice: format,
      hasAlpha: facts.alpha,
      caps: caps,
      giant: facts.giant,
      preferHeic: facts.autoPrefersHeic(
        caps: caps,
        sourceIsAvif: false,
        keepMetadata: keepMetadata,
        bitDepth: bitDepth,
      ),
    );
    final result = await ImageEncoder.encode(
      source: upscaledPng,
      target: target.format,
      allowFormatFallback: allowFormatFallback,
      quality: quality,
      facts: facts,
      keepMetadata: keepMetadata,
      keepOriginalTime: keepOriginalTime,
      bitDepth: bitDepth,
      ticket: ticket,
    );
    if (!keepMetadata) return result;
    return _carry(
      result,
      originalSource,
      platformDecode: platformDecode,
      keepOriginalTime: keepOriginalTime,
    );
  }

  /// [encodeUpscaled] for a photo above the limit, from its file.
  static Future<EncodedImage> encodeLarge({
    required LargeUpscale upscaled,
    required Uint8List originalSource,
    required bool platformDecode,
    required DefaultFormat format,
    required int quality,
    required bool keepMetadata,
    required bool keepOriginalTime,
    required int bitDepth,
    required FormatCapabilities caps,
    HeavyWorkTicket? ticket,
  }) async {
    final result = await upscaled.encode(
      format: format,
      quality: quality,
      bitDepth: bitDepth,
      caps: caps,
      ticket: ticket,
    );
    if (keepMetadata) {
      return _carry(
        result,
        originalSource,
        platformDecode: platformDecode,
        keepOriginalTime: keepOriginalTime,
        profileRequired: true,
      );
    }
    // A platform rendition is sRGB. Other pixels are in the source's own
    // space, and the encoders here do not name it.
    if (platformDecode) return result;
    final named = await ImageEncoder.carryMetadata(
      originalSource,
      result.bytes,
      keepMetadata: false,
    );
    if (named == null || named.isEmpty) {
      throw ImageEncodingFailure(result.format, result.diagnostics);
    }
    return _withBytes(result, named);
  }

  static EncodedImage _withBytes(EncodedImage result, Uint8List bytes) =>
      EncodedImage(
        bytes,
        result.format,
        backend: result.backend,
        requestedFormat: result.requestedFormat,
        diagnostics: result.diagnostics,
        hdr: result.hdr,
      );

  /// The original's metadata on [result]. Where DarkLib cannot carry it,
  /// [result] as it is, or a failure when its colours need the profile that
  /// comes with it ([profileRequired]).
  static Future<EncodedImage> _carry(
    EncodedImage result,
    Uint8List originalSource, {
    required bool platformDecode,
    required bool keepOriginalTime,
    bool profileRequired = false,
  }) async {
    final mappedAndroidHdr =
        platformDecode &&
        NativeImageEncoder.android &&
        switch (ImageProbe.sniff(originalSource)) {
          SniffedFormat.avif =>
            (await DarkLibCore.inspect(originalSource))?.transfer ==
                Transfer.pq,
          SniffedFormat.heic =>
            (await DarkLibCore.inspect(originalSource))?.transfer ==
                Transfer.hlg,
          _ => false,
        };
    if (platformDecode && !mappedAndroidHdr) return result;
    var carried = await ImageEncoder.carryMetadata(
      originalSource,
      result.bytes,
      keepMetadata: true,
      keepSourceProfile: !mappedAndroidHdr,
    );
    if (carried == null || carried.isEmpty) {
      if (profileRequired && !platformDecode) {
        throw ImageEncodingFailure(result.format, result.diagnostics);
      }
      return result;
    }
    if (!keepOriginalTime && mappedAndroidHdr) {
      final undated = await DarkLibCore.stripDates(carried);
      if (undated == null) return result;
      carried = undated;
    } else if (!keepOriginalTime && !NativeImageEncoder.android) {
      final undated = await NativeImageEncoder.stripDates(carried);
      if (undated != null && undated.isNotEmpty) {
        carried = undated;
      }
    }
    return _withBytes(result, carried);
  }

  @override
  bool get canRetry => true;

  @override
  MediaTask retryTask() => ImageUpscaleTask(
    sourceAssetId: sourceAssetId,
    format: format,
    quality: quality,
    keepMetadata: keepMetadata,
    keepOriginalTime: keepOriginalTime,
    bitDepth: bitDepth,
    replaceOriginal: replaceOriginal,
    platformDecode: platformDecode,
    allowLarge: allowLarge,
    trash: _trash,
    caps: _caps,
  );

  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: .1, phase: 'prepare');
    final AssetEntity asset;
    final Uint8List source;
    try {
      final current = await AssetEntity.fromId(sourceAssetId);
      if (current == null) throw ImageUpscaleFailure.read;
      if (current.type != AssetType.image) {
        throw ImageUpscaleFailure.animated;
      }
      asset = current;
      final bytes = await CurrentAssetBytes.read(asset);
      if (bytes == null || bytes.isEmpty) throw ImageUpscaleFailure.read;
      source = bytes;
    } on ImageUpscaleFailure {
      rethrow;
    } catch (_) {
      throw ImageUpscaleFailure.read;
    }
    if (_cancelled) return;

    final wantsReplacement = replaceOriginal && !asset.isLivePhoto;
    final keepTime = wantsReplacement || keepOriginalTime;
    var usedPlatformDecode = platformDecode;
    if (wantsReplacement &&
        CurrentAssetBytes.outdated(asset, previewModified)) {
      _precomputed = null;
      _upscaledBytes = null;
      await _upscaledFile?.delete();
      _upscaledFile = null;
    }
    EncodedImage? encoded = _precomputed;
    _precomputed = null;
    Uint8List? upscaledPng = _upscaledBytes;
    _upscaledBytes = null;

    if (encoded == null) {
      if (upscaledPng == null && _upscaledFile == null) {
        if (!await DarkLibCore.ensureReady()) throw ImageUpscaleFailure.engine;
        final ImageUpscalePlan plan;
        try {
          plan = await planImageUpscale(source: source, allowLarge: allowLarge);
        } on String catch (code) {
          throw ImageUpscaleFailure.fromNative(code);
        }
        if (_cancelled) return;
        usedPlatformDecode = plan.platformDecode;

        yield const TaskProgress(progress: .2, phase: 'process');
        // Tiles done move the bar from .2 to .7.
        final progress = StreamController<TaskProgress>();
        final output = _output = plan.large
            ? await LargeUpscale.newFile()
            : null;
        final pace = output == null ? null : TilePace();
        Object? failure;
        StackTrace? failureStack;
        final done = HeavyWork.instance
            .run(
              ticket: _ticket,
              estimateBytes: plan.workingBytes + source.lengthInBytes * 2,
              body: () async {
                if (_cancelled) return null;
                final Uint8List? normalized;
                if (plan.platformDecode) {
                  // An SDR rendition: HDR, gain-map and deep sources are
                  // upscaled as SDR (HDR→SDR policy).
                  normalized = await NativeImageEncoder.bakeUpright(
                    source: source,
                    keepMetadata: false,
                    keepOriginalTime: false,
                    toSdr: true,
                    colours: BakeColours.srgb,
                  );
                  if (normalized == null) throw ImageUpscaleFailure.read;
                } else {
                  normalized = null;
                }
                if (_cancelled) return null;
                return _upscaler.run(
                  source: source,
                  normalized: normalized,
                  output: output,
                  onProgress: (done, total) => progress.add(
                    TaskProgress(
                      // The tiles are nearly all of a large photo's time.
                      progress: .2 + (pace == null ? .5 : .7) * done / total,
                      phase: 'process',
                      estimatedRemaining: pace?.left(done, total),
                    ),
                  ),
                );
              },
            )
            .then<Uint8List?>(
              (png) => png,
              onError: (Object error, StackTrace stack) {
                failure = error;
                failureStack = stack;
                return null;
              },
            )
            .whenComplete(progress.close);
        _enlarging = done;
        yield* progress.stream;
        upscaledPng = await done;
        _enlarging = null;
        if (output != null && upscaledPng != null) {
          _upscaledFile = await LargeUpscale.read(output);
        }
        if (failure case final Object error) {
          Error.throwWithStackTrace(error, failureStack!);
        }
        if (_cancelled || upscaledPng == null) return;
      }

      final large = _upscaledFile;
      yield TaskProgress(progress: large == null ? .7 : .9, phase: 'encode');
      final ticket = _ticket.child();
      try {
        encoded = large != null
            ? await encodeLarge(
                upscaled: large,
                originalSource: source,
                platformDecode: usedPlatformDecode,
                format: format,
                quality: quality,
                keepMetadata: keepMetadata,
                keepOriginalTime: keepTime,
                bitDepth: bitDepth,
                caps: _caps,
                ticket: ticket,
              )
            : await encodeUpscaled(
                upscaledPng: upscaledPng!,
                originalSource: source,
                platformDecode: usedPlatformDecode,
                format: format,
                quality: quality,
                keepMetadata: keepMetadata,
                keepOriginalTime: keepTime,
                bitDepth: bitDepth,
                caps: _caps,
                ticket: ticket,
                allowFormatFallback: format == DefaultFormat.auto,
              );
      } on HeavyWorkWithdrawn {
        return; // cancelled while it waited its turn
      }
      upscaledPng = null;
      if (_cancelled) return;
    }

    yield TaskProgress(
      progress: _upscaledFile == null ? .9 : .95,
      phase: 'save',
    );
    if (_cancelled) return;

    final replacing = wantsReplacement
        ? OriginalReplacement(trash: _trash)
        : null;
    if (replacing != null) {
      if (!await replacing.prepare([sourceAssetId])) {
        yield const TaskCancelled();
        return;
      }
      final eligible = await replacing.eligible(sourceAssetId, source);
      if (eligible) {
        final ReplaceOutcome outcome;
        try {
          final expectedSize = await InPlaceReplacer.uprightSize(encoded.bytes);
          final String? holder;
          (outcome, holder) = await replacing.replace(
            original: InPlaceOriginal(
              assetId: sourceAssetId,
              filename: await asset.titleAsync,
              createdDateMs: asset.createDateTime.millisecondsSinceEpoch,
              modifiedDateMs: asset.modifiedDateTime.millisecondsSinceEpoch,
              latitude: asset.latitude,
              longitude: asset.longitude,
              mimeType: asset.mimeType,
              width: asset.width,
              height: asset.height,
            ),
            source: source,
            encoded: encoded,
            filename: await outputFilename(
              asset,
              encoded.extension,
              suffix: 'upscale',
            ),
            keepMetadata: keepMetadata,
            cancelled: () => _cancelled,
            requireSmaller: false,
            expectedSize: expectedSize,
            forceCarryDate: usedPlatformDecode,
          );
          if (outcome == ReplaceOutcome.replaced) {
            irreversibleDone = true;
            outputAssetIds.add(holder ?? sourceAssetId);
          }
        } finally {
          // Once: declined, the original stays and is not asked for again.
          await replacing.finish();
          deletedAssets.addAll(replacing.deleted);
        }
        if (outcome == ReplaceOutcome.declined) {
          yield const TaskCancelled();
          return;
        }
        if (outcome == ReplaceOutcome.replaced) {
          yield const TaskSucceeded();
          return;
        }
      }
    }

    final saved = await GallerySaver.saveImage(
      encoded.bytes,
      filename: await outputFilename(
        asset,
        encoded.extension,
        suffix: 'upscale',
      ),
      creationDate: keepTime ? asset.createDateTime : DateTime.now(),
      latitude: keepMetadata ? asset.latitude : null,
      longitude: keepMetadata ? asset.longitude : null,
    );
    if (saved == null) throw ImageUpscaleFailure.save;
    outputAssetIds.add(saved.id);
    irreversibleDone = true;
    yield const TaskSucceeded();
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    _ticket.withdraw();
    _upscaler.cancel();
  }

  @override
  Future<void> cleanup() async {
    // Released however the task ended (L1).
    _precomputed = null;
    _upscaledBytes = null;
    final file = _upscaledFile;
    _upscaledFile = null;
    await file?.delete();
    final enlarging = _enlarging;
    _enlarging = null;
    if (_output case final output?) {
      // A cancelled one stops after its tile; until then it writes the file.
      await enlarging;
      await AppTempCleanup.deleteFileIfExists(output.path);
    }
  }
}

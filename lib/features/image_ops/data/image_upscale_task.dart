import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:photo_manager/photo_manager.dart';

import '../../../core/capabilities/format_capabilities.dart';
import '../../../core/darklib/darklib.dart';
import '../../../core/isolates/heavy_work.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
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
import 'native_image_encoder.dart';
import 'original_replacement.dart';
import 'output_name.dart';
import 'source_facts.dart';

/// Largest source DarkLib upscales, in pixels (`MAX_INPUT_PIXELS` in
/// native/darklib/src/engine/upscale/mod.rs). The viewer dims the tool above
/// it; the user-facing text says 24 MP (user's decision, 2026-12-09).
const upscaleMaxPixels = 25000000;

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
  final TrashRepository? _trash;
  final FormatCapabilities _caps;

  // Released as soon as taken so a finished task never retains whole images.
  EncodedImage? _precomputed;
  Uint8List? _upscaledBytes;

  /// Whether the preview's encode or upscaled pixels are still held (L1).
  @visibleForTesting
  bool get holdsPayload => _precomputed != null || _upscaledBytes != null;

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
    return EncodedImage(
      carried,
      result.format,
      backend: result.backend,
      requestedFormat: result.requestedFormat,
      diagnostics: result.diagnostics,
      hdr: result.hdr,
    );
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
    EncodedImage? encoded = _precomputed;
    _precomputed = null;
    Uint8List? upscaledPng = _upscaledBytes;
    _upscaledBytes = null;

    if (encoded == null) {
      if (upscaledPng == null) {
        if (!await DarkLibCore.ensureReady()) throw ImageUpscaleFailure.engine;
        final ImageUpscalePlan plan;
        try {
          plan = await planImageUpscale(source: source);
        } on String catch (code) {
          throw ImageUpscaleFailure.fromNative(code);
        }
        if (_cancelled) return;
        usedPlatformDecode = plan.platformDecode;

        yield const TaskProgress(progress: .2, phase: 'process');
        // Tiles done move the bar from .2 to .7.
        final progress = StreamController<TaskProgress>();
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
                  onProgress: (done, total) => progress.add(
                    TaskProgress(
                      progress: .2 + .5 * done / total,
                      phase: 'process',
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
        yield* progress.stream;
        upscaledPng = await done;
        if (failure case final Object error) {
          Error.throwWithStackTrace(error, failureStack!);
        }
        if (_cancelled || upscaledPng == null) return;
      }

      yield const TaskProgress(progress: .7, phase: 'encode');
      encoded = await encodeUpscaled(
        upscaledPng: upscaledPng,
        originalSource: source,
        platformDecode: usedPlatformDecode,
        format: format,
        quality: quality,
        keepMetadata: keepMetadata,
        keepOriginalTime: keepTime,
        bitDepth: bitDepth,
        caps: _caps,
        allowFormatFallback: format == DefaultFormat.auto,
      );
      upscaledPng = null;
      if (_cancelled) return;
    }

    yield const TaskProgress(progress: .9, phase: 'save');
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
  }
}

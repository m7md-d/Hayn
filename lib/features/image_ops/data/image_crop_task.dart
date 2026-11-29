import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' show Rect;
import 'dart:ui' as ui;

import 'package:image/image.dart' as img;
import 'package:photo_manager/photo_manager.dart';

import '../../../core/capabilities/format_capabilities.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/heavy_work.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
import '../../settings/providers/preferences_providers.dart';
import '../../trash/data/trash_repository.dart';
import '../domain/image_format_policy.dart';
import 'gallery_saver.dart';
import 'image_encoder.dart';
import 'image_probe.dart';
import 'native_image_encoder.dart';
import 'native_in_place_editor.dart';
import 'output_name.dart';
import 'platform_pixels.dart';
import 'source_facts.dart';

// ─────────────────────────────────────────────────────────────────────────────
// ImageCropTask — applies the editor's rotate/flip/crop to the FULL-resolution
// original (not the preview), then re-encodes via the format tree and saves a
// new gallery asset. The pixel work (decode → bake EXIF orientation → rotate →
// flip → crop → PNG) runs in a background isolate so the UI never blocks; the
// lossless PNG intermediate then goes through the normal encoder so the output
// format follows policy and transparency is preserved.
//
// Cropping necessarily re-encodes (pixels change); we do it once at high
// quality, per the golden rule.
// ─────────────────────────────────────────────────────────────────────────────

class ImageCropTask extends MediaTask {
  ImageCropTask({
    required this.assetId,
    required this.rotationQuarters,
    required this.flipH,
    required this.flipV,
    required this.cropFraction,
    this.format = DefaultFormat.auto,
    this.quality = 90,
    this.keepMetadata = true,
    this.keepOriginalTime = true,
    this.bitDepth = 0,
    this.replaceOriginal = false,
    TrashRepository? trash,
    FormatCapabilities? caps,
  }) : id = 'crop-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}',
       _trash = trash,
       _caps = caps ?? FormatCapabilities.detect();

  final String assetId;
  final int rotationQuarters; // 0..3, clockwise
  final bool flipH;
  final bool flipV;
  final Rect cropFraction; // 0..1 within the displayed (rotated) image
  final DefaultFormat format;
  final int quality;
  final bool keepMetadata;
  final bool keepOriginalTime;
  final int bitDepth;
  final bool replaceOriginal;
  final TrashRepository? _trash;
  final FormatCapabilities _caps;

  @override
  final String id;

  @override
  TaskType get type => TaskType.crop;

  @override
  String? get sourceAssetId => assetId;

  bool _cancelled = false;
  HeavyWorkTicket? _ticket;

  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: 0, phase: '0/1');

    final entity = await AssetEntity.fromId(assetId);
    // On iOS, if the asset already has non-destructive PHContentEditingOutput
    // edits, read its current edited rendition (.fullSizePhoto) so re-cropping
    // starts from what the user sees rather than the unedited original.
    final src =
        (await NativeInPlaceEditor.readCurrentBytes(assetId)) ??
        await entity?.originBytes;
    if (Platform.isIOS) {
      unawaited(PhotoManager.clearFileCache());
    }
    if (entity == null || src == null) {
      throw StateError('Crop source unavailable');
    }
    if (_cancelled) return;

    final EncodedImage? encoded;
    try {
      encoded = await crop(
        src,
        rotationQuarters: rotationQuarters,
        flipH: flipH,
        flipV: flipV,
        cropFraction: cropFraction,
        format: format,
        quality: quality,
        keepMetadata: keepMetadata,
        keepOriginalTime: keepOriginalTime,
        bitDepth: bitDepth,
        caps: _caps,
        ticket: _ticket = HeavyWorkTicket(),
        cancelled: () => _cancelled,
      );
    } on HeavyWorkWithdrawn {
      return; // cancelled while it waited its turn
    }
    if (encoded == null || _cancelled) return;

    if (replaceOriginal) {
      // On Android, overwriting via MediaStore is destructive, so back up the
      // original byte-for-byte to TrashRepository before touching the file.
      // On iOS, PHContentEditingOutput is non-destructive (Photos retains the
      // original natively for Revert to Original).
      String? trashEntryId;
      if (Platform.isAndroid && _trash != null) {
        final tid = TrashRepository.newId();
        final ext = (await entity.titleAsync).split('.').lastOrNull ?? 'bin';
        final backupPath = await _trash.writeBackup(tid, src, ext: ext);
        await _trash.insertPending(
          TrashDraft(
            id: tid,
            originalAssetId: assetId,
            filename: await entity.titleAsync,
            backupPath: backupPath,
            createdDateMs: entity.createDateTime.millisecondsSinceEpoch,
            modifiedDateMs: entity.modifiedDateTime.millisecondsSinceEpoch,
            latitude: entity.latitude,
            longitude: entity.longitude,
            mimeType: entity.mimeType,
            width: entity.width,
            height: entity.height,
            originalBytes: src.length,
            newBytes: encoded.bytes.length,
          ),
        );
        trashEntryId = tid;
      }

      final ok = await NativeInPlaceEditor.editInPlace(
        assetId: assetId,
        bytes: encoded.bytes,
        format: encoded.format.name,
      );
      if (!ok) {
        if (trashEntryId != null && _trash != null) {
          await _trash.drop(trashEntryId);
        }
        throw StateError('In-place crop edit failed');
      }
      if (trashEntryId != null && _trash != null) {
        await _trash.markCommitted(
          trashEntryId,
          newAssetId: assetId,
          newBytes: encoded.bytes.length,
        );
      }
      outputAssetIds.add(assetId);
      if (_cancelled) return;
      yield const TaskProgress(progress: 1, phase: '1/1');
      yield const TaskSucceeded();
      return;
    }

    final saved = await GallerySaver.saveImage(
      encoded.bytes,
      filename: await outputFilename(entity, encoded.extension, suffix: 'crop'),
      creationDate: keepOriginalTime ? entity.createDateTime : DateTime.now(),
      latitude: keepMetadata ? entity.latitude : null,
      longitude: keepMetadata ? entity.longitude : null,
    );
    if (saved == null) throw StateError('Crop save failed');
    outputAssetIds.add(saved.id);
    if (_cancelled) return;
    yield const TaskProgress(progress: 1, phase: '1/1');
    yield const TaskSucceeded();
  }

  /// [src] (the original's bytes) rotated, flipped, cropped and encoded with
  /// [format] / [quality] / [keepMetadata] / [keepOriginalTime] / [bitDepth].
  /// Null when [cancelled] turned true.
  ///
  /// Uses the bounded-memory native region/tiled cropper (`RegionCropperNative`
  /// on iOS, `RegionCrop` + `HeicTiles` on Android) first so even 200 MP photos
  /// crop and rotate at full resolution without decoding 4 GB of RGBA. Falls
  /// back to the full RGBA isolate path when the native bridge is unavailable
  /// or declines the format (e.g. AVIF).
  static Future<EncodedImage?> crop(
    Uint8List src, {
    required int rotationQuarters,
    required bool flipH,
    required bool flipV,
    required Rect cropFraction,
    DefaultFormat format = DefaultFormat.auto,
    required int quality,
    bool keepMetadata = false,
    bool keepOriginalTime = true,
    int bitDepth = 0,
    required FormatCapabilities caps,
    HeavyWorkTicket? ticket,
    bool Function()? cancelled,
  }) async {
    bool stop() => cancelled?.call() ?? false;
    final facts = await SourceInspector.inspect(src);
    final held = ticket ?? HeavyWorkTicket();
    try {
      return await HeavyWork.instance.run(
        estimateBytes: memoryEstimate(
          facts,
          src.length,
          format: format,
          cropFraction: cropFraction,
          caps: caps,
        ),
        ticket: held,
        body: () => _crop(
          src,
          facts,
          held,
          rotationQuarters: rotationQuarters,
          flipH: flipH,
          flipV: flipV,
          cropFraction: cropFraction,
          format: format,
          quality: quality,
          keepMetadata: keepMetadata,
          keepOriginalTime: keepOriginalTime,
          bitDepth: bitDepth,
          caps: caps,
          stop: stop,
        ),
      );
    } on InsufficientMemory {
      MediaDiagnostics.record(
        MediaBackend.imageEncoder,
        MediaOperation.encode,
        MediaDiagnosticCode.insufficientMemory,
      );
      rethrow;
    }
  }

  /// Peak memory of [crop] for a source with [facts], for [HeavyWork]:
  /// bounded-memory native tiled HEIC crop on both iOS and Android needs ~2 B/px
  /// plus twice the source bytes; smaller region crops scale with the cropped
  /// pixel area; the fallback full-RGBA isolate path budgets 21 B/px (measured
  /// at +3853 MB on 195 MP before native region cropping, docs/18-PERFORMANCE.md).
  static int memoryEstimate(
    SourceFacts facts,
    int sourceBytes, {
    DefaultFormat format = DefaultFormat.auto,
    Rect cropFraction = const Rect.fromLTRB(0, 0, 1, 1),
    FormatCapabilities? caps,
  }) {
    final w = facts.width, h = facts.height;
    if (w == null || h == null) return 0;
    final areaFrac = (cropFraction.width * cropFraction.height).clamp(0.01, 1.0);
    final outPixels = (w * h * areaFrac).round();
    final effectiveCaps = caps ?? FormatCapabilities.detect();
    final resolved = ImageFormatPolicy.resolve(
      choice: format,
      hasAlpha: facts.alpha,
      caps: effectiveCaps,
      giant: outPixels >= ImageFormatPolicy.giantPixels,
    ).format;
    // Opaque SDR HEIC crops stream in 512×512 tiles on both iOS (VideoToolbox)
    // and Android (HeicTiles MediaCodec): bounded memory at any resolution.
    if (resolved == DefaultFormat.heic &&
        facts.alpha != true &&
        facts.directHdr != true) {
      return outPixels * 2 + 2 * sourceBytes;
    }
    // Region-decoded JPEG/PNG crops allocate only the cropped pixels (~10 B/px).
    if (resolved == DefaultFormat.jpeg || resolved == DefaultFormat.png) {
      return outPixels * 10 + 2 * sourceBytes;
    }
    return w * h * _bytesPerPixel + 2 * sourceBytes;
  }

  static const _bytesPerPixel = 21;

  static Future<EncodedImage?> _crop(
    Uint8List src,
    SourceFacts facts,
    HeavyWorkTicket admission, {
    required int rotationQuarters,
    required bool flipH,
    required bool flipV,
    required Rect cropFraction,
    required DefaultFormat format,
    required int quality,
    required bool keepMetadata,
    required bool keepOriginalTime,
    required int bitDepth,
    required FormatCapabilities caps,
    required bool Function() stop,
  }) async {
    final android =
        NativeImageEncoder.bakeBackend == MediaBackend.androidDecoder;
    // Estimate cropped output dimensions from source header so format policy
    // knows whether the cropped output itself is giant.
    final rotatedOdd = rotationQuarters.isOdd;
    final srcW = facts.width;
    final srcH = facts.height;
    final dispW = srcW == null || srcH == null
        ? null
        : (rotatedOdd ? srcH : srcW);
    final dispH = srcW == null || srcH == null
        ? null
        : (rotatedOdd ? srcW : srcH);
    final estOutW = dispW == null
        ? null
        : (dispW * cropFraction.width).round().clamp(1, dispW);
    final estOutH = dispH == null
        ? null
        : (dispH * cropFraction.height).round().clamp(1, dispH);
    final estGiant = ImageFormatPolicy.isGiant(width: estOutW, height: estOutH);
    final target = ImageFormatPolicy.resolve(
      choice: format,
      hasAlpha: facts.alpha,
      caps: caps,
      giant: estGiant,
    );
    final depth = ImageEncoder.depthFor(bitDepth, facts);

    // ── Bounded-memory native region/tiled crop (RUN-01 / RV-02) ──────────
    // Try native region crop first when the target is HEIC, JPEG (opaque), or
    // PNG (or as a cropped lossless PNG intermediate for WebP/AVIF).
    final directFormat = switch (target.format) {
      DefaultFormat.heic => 'heic',
      DefaultFormat.jpeg when facts.alpha == false => 'jpeg',
      DefaultFormat.png => 'png',
      _ => null,
    };
    final canNativeDirect =
        directFormat != null && !(android && facts.directHdr == true);
    if (canNativeDirect) {
      final nativeOut = await NativeImageEncoder.cropImage(
        source: src,
        rotationQuarters: rotationQuarters,
        flipH: flipH,
        flipV: flipV,
        fl: cropFraction.left,
        ft: cropFraction.top,
        fw: cropFraction.width,
        fh: cropFraction.height,
        format: directFormat,
        quality: quality,
        bitDepth: target.format == DefaultFormat.heic ? depth : 0,
        toSdr: facts.hasHdr,
        srcOrientation: facts.orientation,
        hasAlpha: facts.alpha == true,
      );
      if (stop()) return null;
      if (nativeOut != null && nativeOut.isNotEmpty) {
        final alphaOk =
            facts.alpha != true ||
            target.format == DefaultFormat.jpeg ||
            await ImageProbe.keepsAlpha(
              source: src,
              output: nativeOut,
              backend: NativeImageEncoder.bakeBackend,
              operation: MediaOperation.encode,
            );
        if (alphaOk) {
          var bytes = nativeOut;
          // On Android, native crop writes raw colour values without ICC/EXIF,
          // so DarkLib always carries the source profile (and metadata if asked).
          // On iOS, native crop embeds the ICC profile; carry canonical metadata
          // via DarkLib when keepMetadata is requested (and strip dates if
          // keepOriginalTime is off).
          if (android || keepMetadata) {
            final carried = await ImageEncoder.carryMetadata(
              src,
              bytes,
              keepMetadata: keepMetadata,
            );
            if (carried != null && carried.isNotEmpty) {
              bytes = carried;
            } else if (android) {
              MediaDiagnostics.record(
                MediaBackend.darklib,
                MediaOperation.transplant,
                MediaDiagnosticCode.preservationUnverified,
              );
              throw StateError('Crop could not keep its colours');
            }
          }
          if (!android && keepMetadata && !keepOriginalTime) {
            final undated = await NativeImageEncoder.stripDates(bytes);
            if (undated != null && undated.isNotEmpty) bytes = undated;
          }
          if (facts.hasHdr) {
            MediaDiagnostics.record(
              MediaBackend.imageEncoder,
              MediaOperation.encode,
              MediaDiagnosticCode.hdrToSdr,
            );
          }
          return EncodedImage(
            bytes,
            target.format,
            backend: android
                ? (target.format == DefaultFormat.heic
                      ? MediaBackend.androidHeic
                      : MediaBackend.androidDecoder)
                : MediaBackend.imageIO,
            requestedFormat: target.format,
          );
        }
      }
    }

    // For WebP/AVIF (or transparent→JPEG flatten), try region-cropping to an
    // upright lossless PNG first so we never decode the uncropped whole image!
    if (!canNativeDirect && !(android && facts.directHdr == true)) {
      final croppedPng = await NativeImageEncoder.cropImage(
        source: src,
        rotationQuarters: rotationQuarters,
        flipH: flipH,
        flipV: flipV,
        fl: cropFraction.left,
        ft: cropFraction.top,
        fw: cropFraction.width,
        fh: cropFraction.height,
        format: 'png',
        quality: 100,
        toSdr: facts.hasHdr,
        srcOrientation: facts.orientation,
        hasAlpha: facts.alpha == true,
      );
      if (stop()) return null;
      if (croppedPng != null && croppedPng.isNotEmpty) {
        var named = croppedPng;
        if (android || keepMetadata) {
          final carried = await ImageEncoder.carryMetadata(
            src,
            named,
            keepMetadata: keepMetadata,
          );
          if (carried != null && carried.isNotEmpty) named = carried;
        }
        final hasAlpha = await ImageProbe.hasAlpha(named);
        final out = await ImageEncoder.encode(
          source: named,
          target: target.format,
          allowFormatFallback: format == DefaultFormat.auto,
          quality: quality,
          facts: SourceFacts.sdr(
            alpha: hasAlpha,
            width: estOutW,
            height: estOutH,
          ),
          keepMetadata: keepMetadata,
          keepOriginalTime: keepOriginalTime,
          bitDepth: bitDepth,
          ticket: admission,
          withinAdmission: true,
        );
        if (!android && keepMetadata && !keepOriginalTime) {
          final undated = await NativeImageEncoder.stripDates(out.bytes);
          if (undated != null && undated.isNotEmpty) {
            return EncodedImage(
              undated,
              out.format,
              backend: out.backend,
              requestedFormat: out.requestedFormat,
              diagnostics: out.diagnostics,
              hdr: out.hdr,
            );
          }
        }
        return out;
      }
    }

    // ── Fallback full-RGBA Dart isolate path (AVIF sources / tests) ───────
    // The crop is 8-bit SDR. For an HDR original, the platform's SDR
    // rendition is the input (upright, like the preview). PQ/HLG without it is
    // refused; a gain map without it decodes its SDR base below. On Android,
    // AVIF/HEIC always take the platform bridge: Flutter misreads their 10-bit
    // pixels (IMG-13). Not surfaced to the user.
    var pixels = src;
    var rawValues = false;
    if (android || facts.hasHdr || PlatformPixels.needsBridge(src)) {
      final baked = await NativeImageEncoder.bakeUpright(
        source: src,
        keepMetadata: false,
        keepOriginalTime: true,
        toSdr: facts.hasHdr,
        colours: android ? BakeColours.raw : BakeColours.srgb,
      );
      rawValues = android && baked != null;
      if (facts.hasHdr) {
        if (baked == null && facts.directHdr == true) {
          MediaDiagnostics.record(
            MediaBackend.imageEncoder,
            MediaOperation.encode,
            MediaDiagnosticCode.hdrToneMapUnavailable,
          );
          throw StateError('Crop source has no SDR rendition');
        }
        MediaDiagnostics.record(
          MediaBackend.imageEncoder,
          MediaOperation.encode,
          MediaDiagnosticCode.hdrToSdr,
        );
      }
      if (baked == null && facts.alpha == true && Platform.isAndroid) {
        throw StateError('Crop source lost its transparency');
      }
      if (baked != null &&
          facts.alpha == true &&
          !await ImageProbe.keepsAlpha(
            source: src,
            output: baked,
            backend: NativeImageEncoder.bakeBackend,
            operation: MediaOperation.bake,
          )) {
        throw StateError('Crop source lost its transparency');
      }
      pixels = baked ?? src;
    }
    if (stop()) return null;

    final decoded = await _decodeRgba(pixels);
    if (decoded == null) throw StateError('Crop failed to decode');
    if (stop()) return null;

    final rgba = decoded.rgba;
    final w = decoded.width;
    final h = decoded.height;
    final rq = rotationQuarters;
    final fh = flipH;
    final fv = flipV;
    final fl = cropFraction.left;
    final ft = cropFraction.top;
    final fw = cropFraction.width;
    final fhgt = cropFraction.height;
    final cropped = await Isolate.run(
      () => transformRgba(rgba, w, h, rq, fh, fv, fl, ft, fw, fhgt),
    );
    if (cropped == null) throw StateError('Crop failed to encode');
    if (stop()) return null;
    var named = cropped.png;
    if (rawValues || keepMetadata) {
      final carried = await ImageEncoder.carryMetadata(
        src,
        named,
        keepMetadata: keepMetadata,
      );
      if (carried == null && rawValues) {
        MediaDiagnostics.record(
          MediaBackend.darklib,
          MediaOperation.transplant,
          MediaDiagnosticCode.preservationUnverified,
        );
        throw StateError('Crop could not keep its colours');
      }
      if (carried != null) named = carried;
    }

    final hasAlpha = await ImageProbe.hasAlpha(named);
    final resolvedTarget = ImageFormatPolicy.resolve(
      choice: format,
      hasAlpha: hasAlpha,
      caps: caps,
      giant: ImageFormatPolicy.isGiant(
        width: cropped.width,
        height: cropped.height,
      ),
    );
    return ImageEncoder.encode(
      source: named,
      target: resolvedTarget.format,
      allowFormatFallback: format == DefaultFormat.auto,
      quality: quality,
      facts: SourceFacts.sdr(
        alpha: hasAlpha,
        width: cropped.width,
        height: cropped.height,
      ),
      keepMetadata: keepMetadata,
      keepOriginalTime: keepOriginalTime,
      bitDepth: bitDepth,
      ticket: admission,
      withinAdmission: true,
    );
  }

  /// Decode [src] to raw RGBA + dimensions via the platform engine (handles
  /// HEIC on iOS, with EXIF orientation already applied). Null on failure.
  static Future<({Uint8List rgba, int width, int height})?> _decodeRgba(
    Uint8List src,
  ) async {
    ui.Codec? codec;
    ui.Image? image;
    try {
      codec = await ui.instantiateImageCodec(src);
      final frame = await codec.getNextFrame();
      image = frame.image;
      final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final w = image.width;
      final h = image.height;
      if (bd == null) return null;
      return (rgba: bd.buffer.asUint8List(), width: w, height: h);
    } catch (_) {
      return null;
    } finally {
      image?.dispose();
      codec?.dispose();
    }
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    _ticket?.withdraw();
  }

  @override
  Future<void> cleanup() async {}
}

/// Top-level so it can run in `Isolate.run`. Builds an image from raw RGBA
/// (the engine already applied EXIF orientation — no baking) then rotate →
/// flips (matching the editor's display order) → crop, returns lossless PNG
/// and its size. Exposed (not private) so it's unit-testable with synthetic
/// raw pixels.
({Uint8List png, int width, int height})? transformRgba(
  Uint8List rgba,
  int width,
  int height,
  int rotationQuarters,
  bool flipH,
  bool flipV,
  double fl,
  double ft,
  double fw,
  double fh,
) {
  if (rgba.length < width * height * 4) return null;
  // Cheap opacity check on the raw alpha bytes. The engine always hands us
  // RGBA, but for an opaque photo (every alpha == 255) we drop the alpha so the
  // PNG → HEIC encode doesn't ship a useless alpha channel (which iOS warns
  // about and which doubles decode memory + grows the file).
  var opaque = true;
  for (var i = 3; i < rgba.length; i += 4) {
    if (rgba[i] != 255) {
      opaque = false;
      break;
    }
  }
  var im = img.Image.fromBytes(
    width: width,
    height: height,
    bytes: rgba.buffer,
    numChannels: 4,
    order: img.ChannelOrder.rgba,
  );
  if (opaque) im = im.convert(numChannels: 3);
  if (rotationQuarters % 4 != 0) {
    im = img.copyRotate(im, angle: 90 * (rotationQuarters % 4));
  }
  if (flipH) im = img.flipHorizontal(im);
  if (flipV) im = img.flipVertical(im);

  final x = (fl * im.width).round().clamp(0, im.width - 1);
  final y = (ft * im.height).round().clamp(0, im.height - 1);
  final w = (fw * im.width).round().clamp(1, im.width - x);
  final h = (fh * im.height).round().clamp(1, im.height - y);
  im = img.copyCrop(im, x: x, y: y, width: w, height: h);
  return (png: img.encodePng(im), width: w, height: h);
}

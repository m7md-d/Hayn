import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' show Rect;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:image/image.dart' as img;
import 'package:photo_manager/photo_manager.dart';

import '../../../core/capabilities/format_capabilities.dart';
import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/heavy_work.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
import '../../../core/storage/app_temp_cleanup.dart';
import '../../animated/data/image_sequence.dart';
import '../../settings/providers/preferences_providers.dart';
import '../../trash/data/trash_repository.dart';
import '../domain/image_format_policy.dart';
import 'current_asset_bytes.dart';
import 'gallery_saver.dart';
import 'image_encoder.dart';
import 'image_probe.dart';
import 'in_place_replacer.dart';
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
    this._precomputed,
    this.previewModified,
    this._trash,
    FormatCapabilities? caps,
    this._replacer,
  }) : id = 'crop-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}',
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
  final InPlaceReplacer? _replacer;
  EncodedImage? _precomputed;

  /// The photo's modification date when the preview read it.
  final DateTime? previewModified;

  /// Whether the preview's encode is still held (L1).
  @visibleForTesting
  bool get holdsPayload => _precomputed != null;

  @override
  final String id;

  @override
  TaskType get type => TaskType.crop;

  @override
  String? get sourceAssetId => assetId;

  bool _cancelled = false;
  HeavyWorkTicket? _ticket;

  @override
  bool get canRetry => true;

  @override
  MediaTask retryTask() => ImageCropTask(
    assetId: assetId,
    rotationQuarters: rotationQuarters,
    flipH: flipH,
    flipV: flipV,
    cropFraction: cropFraction,
    format: format,
    quality: quality,
    keepMetadata: keepMetadata,
    keepOriginalTime: keepOriginalTime,
    bitDepth: bitDepth,
    replaceOriginal: replaceOriginal,
    trash: _trash,
    caps: _caps,
    replacer: _replacer,
  );

  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: 0, phase: '0/1');

    final entity = await AssetEntity.fromId(assetId);
    // What the gallery shows now: on iOS an earlier in-place edit's rendition
    // (EDIT-08); an unreadable rendition throws rather than crop the unedited
    // original (EDIT-09).
    final src = entity == null ? null : await CurrentAssetBytes.read(entity);
    if (Platform.isIOS) {
      unawaited(AppTempCleanup.clearPhotoManagerFiles());
    }
    if (entity == null || src == null) {
      throw StateError('Crop source unavailable');
    }
    if (_cancelled) return;

    // iOS cannot edit a Live Photo in place, nor write HEIC before iOS 17:
    // asked before the encode, so the photo is saved as a copy (EDIT-06) or
    // encoded as JPEG (EDIT-07) instead of failing after the whole encode.
    var inPlace = replaceOriginal;
    var target = format;
    if (inPlace && NativeImageEncoder.android && await losesMotion(src)) {
      inPlace = false;
      MediaDiagnostics.record(
        MediaBackend.gallery,
        MediaOperation.save,
        MediaDiagnosticCode.inPlaceUnsupported,
      );
    }
    if (inPlace) {
      final support = await NativeInPlaceEditor.support(assetId);
      if (!support.ok) {
        inPlace = false;
        MediaDiagnostics.record(
          MediaBackend.gallery,
          MediaOperation.save,
          MediaDiagnosticCode.inPlaceUnsupported,
        );
      } else if (!support.heic &&
          (format == DefaultFormat.auto || format == DefaultFormat.heic)) {
        target = DefaultFormat.jpeg;
        MediaDiagnostics.record(
          MediaBackend.gallery,
          MediaOperation.save,
          MediaDiagnosticCode.inPlaceUnsupported,
        );
      }
    }

    final reuse =
        replaceOriginal && CurrentAssetBytes.outdated(entity, previewModified)
        ? null
        : _precomputed;
    _precomputed = null;
    final EncodedImage? encoded;
    if (reuse != null && inPlace == replaceOriginal && target == format) {
      encoded = reuse;
    } else {
      try {
        encoded = await crop(
          src,
          rotationQuarters: rotationQuarters,
          flipH: flipH,
          flipV: flipV,
          cropFraction: cropFraction,
          format: target,
          quality: quality,
          keepMetadata: keepMetadata,
          keepOriginalTime: keepOriginalTime,
          bitDepth: bitDepth,
          caps: _caps,
          ticket: _ticket = HeavyWorkTicket(),
          cancelled: () => _cancelled,
          // An in-place edit keeps the original's format family: no silent
          // fall back to another format (EDIT-13).
          allowFormatFallback: !inPlace,
        );
      } on HeavyWorkWithdrawn {
        return; // cancelled while it waited its turn
      }
    }
    if (encoded == null || _cancelled) return;
    var output = encoded;

    // Android re-derives DATE_TAKEN from the written file's DateTimeOriginal
    // and sets 0 without it, so a stripped in-place output keeps the capture
    // date or the photo jumps in the timeline (EDIT-11). With "keep info" on
    // the whole EXIF was carried already.
    if (inPlace && Platform.isAndroid && !keepMetadata) {
      final dated = await DarkLibCore.carryCaptureDate(
        source: src,
        target: encoded.bytes,
      );
      if (dated == null) throw StateError('Capture date could not be kept');
      output = EncodedImage(
        dated,
        encoded.format,
        backend: encoded.backend,
        requestedFormat: encoded.requestedFormat,
        diagnostics: encoded.diagnostics,
        hdr: encoded.hdr,
      );
    }

    if (inPlace) {
      final facts = await SourceInspector.inspect(src);
      final replaced = await (_replacer ?? InPlaceReplacer(trash: _trash))
          .replace(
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
            originalBytes: src,
            encoded: output,
            expectedSize: InPlaceReplacer.expectedCrop(
              facts,
              rotationQuarters: rotationQuarters,
              fw: cropFraction.width,
              fh: cropFraction.height,
            ),
            cancelled: () => _cancelled,
          );
      if (!replaced) {
        // Not touched: cancelled first, or the user declined the prompt.
        yield const TaskCancelled();
        return;
      }
      irreversibleDone = true;
      outputAssetIds.add(assetId);
      yield const TaskProgress(progress: 1, phase: '1/1');
      yield const TaskSucceeded();
      return;
    }

    final saved = await GallerySaver.saveImage(
      output.bytes,
      filename: await outputFilename(entity, output.extension, suffix: 'crop'),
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

  /// Whether a crop, which is a still, would drop what makes [src] move: an
  /// animation's frames, or a Motion Photo's video. On Android, where the edit
  /// overwrites the file, such a photo is cropped into a copy (AUD-09/10); on
  /// iOS Photos keeps the original under an edit.
  static Future<bool> losesMotion(Uint8List src) async =>
      await isAnimatedImage(src) || await DarkLibCore.hasMotionVideo(src);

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
    bool allowFormatFallback = true,
  }) async {
    bool stop() => cancelled?.call() ?? false;
    final facts = await SourceInspector.inspect(src);
    final held = ticket ?? HeavyWorkTicket();
    try {
      return await HeavyWork.instance.run(
        estimateBytes: memoryEstimate(
          facts,
          src.length,
          source: ImageProbe.sniff(src),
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
          allowFormatFallback: allowFormatFallback,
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

  /// Peak memory of [crop] for a source with [facts], for [HeavyWork], by the
  /// path that will run (RUN-06):
  ///  * opaque HEIC (not PQ/HLG) streams 512×512 tiles: ~2 B/px of the crop,
  ///    when the source decodes by region (JPEG/HEIC); any other source is
  ///    first decoded whole at 4 B/px (Android `HeicTiles.Whole`, iOS's lazy
  ///    CGImage of a PNG/WebP);
  ///  * JPEG/PNG decode only the crop (~10 B/px of it) from a JPEG/HEIC/PNG/
  ///    WebP source on Android (`RegionCrop`) or a JPEG/HEIC one on iOS;
  ///  * everything else is the full-RGBA path, 21 B/px of the whole source
  ///    (measured at +3853 MB on 195 MP, docs/18-PERFORMANCE.md).
  /// An unknown [source] counts as not decodable by region.
  static int memoryEstimate(
    SourceFacts facts,
    int sourceBytes, {
    DefaultFormat format = DefaultFormat.auto,
    Rect cropFraction = const Rect.fromLTRB(0, 0, 1, 1),
    FormatCapabilities? caps,
    SniffedFormat source = SniffedFormat.unknown,
    bool? android,
  }) {
    // Unknown dimensions plan for the largest image, never for nothing (G1).
    final wholePixels = ImageFormatPolicy.plannedPixels(
      facts.width,
      facts.height,
    );
    final onAndroid =
        android ??
        NativeImageEncoder.bakeBackend == MediaBackend.androidDecoder;
    final areaFrac = (cropFraction.width * cropFraction.height).clamp(
      0.01,
      1.0,
    );
    final outPixels = (wholePixels * areaFrac).round();
    final effectiveCaps = caps ?? FormatCapabilities.detect();
    final resolved = ImageFormatPolicy.resolve(
      choice: format,
      hasAlpha: facts.alpha,
      caps: effectiveCaps,
      giant:
          facts.width != null &&
          facts.height != null &&
          outPixels > ImageFormatPolicy.giantPixels,
      preferHeic: true,
    ).format;
    final byRegion =
        source == SniffedFormat.jpeg || source == SniffedFormat.heic;
    final full = wholePixels * _bytesPerPixel + 2 * sourceBytes;
    if (resolved == DefaultFormat.heic &&
        facts.alpha != true &&
        facts.directHdr != true) {
      return byRegion
          ? outPixels * 2 + 2 * sourceBytes
          : wholePixels * 4 + outPixels * 2 + 2 * sourceBytes;
    }
    // Android's transparent HEIC from a PNG/WebP (IMG-19): HeicTiles decodes
    // the source whole once and encodes the colour, then the alpha grid, from
    // it. A transparent HEIF source is declined (IMG-15) and takes the full
    // path below.
    if (resolved == DefaultFormat.heic &&
        onAndroid &&
        facts.alpha == true &&
        facts.directHdr != true &&
        (source == SniffedFormat.png || source == SniffedFormat.webp)) {
      return wholePixels * 4 + outPixels * 2 + 2 * sourceBytes;
    }
    if ((resolved == DefaultFormat.jpeg || resolved == DefaultFormat.png) &&
        !(onAndroid && facts.directHdr == true)) {
      final regionCrop = onAndroid
          ? byRegion ||
                source == SniffedFormat.png ||
                source == SniffedFormat.webp
          : byRegion;
      return regionCrop ? outPixels * 10 + 2 * sourceBytes : full;
    }
    return full;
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
    required bool allowFormatFallback,
  }) async {
    if (await NativeImageEncoder.refusesDamaged(src)) {
      throw StateError('Crop source is damaged');
    }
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
      preferHeic: true,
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
    // Android's transparent HEIC is 8 bits (its alpha grid, IMG-19): a 10-bit
    // choice is recorded as for a phone without Main10.
    final eightBitAlpha =
        android &&
        target.format == DefaultFormat.heic &&
        facts.alpha == true &&
        depth == 10;
    if (canNativeDirect && eightBitAlpha) {
      MediaDiagnostics.record(
        MediaBackend.androidHeic,
        MediaOperation.encode,
        MediaDiagnosticCode.depthReduced,
      );
    }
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
        bitDepth: target.format == DefaultFormat.heic
            ? (eightBitAlpha ? 8 : depth)
            : 0,
        // A gain-map source decodes its SDR base, which is the SDR
        // result; only PQ/HLG needs the tone-mapped rendition, and asking for
        // it sent every Ultra HDR photo off the bounded paths (RUN-06).
        toSdr: facts.directHdr == true,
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
            // The dates are what the user chose to leave out (IMG-33).
            if (undated == null) throw StateError('Dates could not be removed');
            bytes = undated;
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
        // A gain-map source decodes its SDR base, which is the SDR
        // result; only PQ/HLG needs the tone-mapped rendition, and asking for
        // it sent every Ultra HDR photo off the bounded paths (RUN-06).
        toSdr: facts.directHdr == true,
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
          // Android's PNG holds raw values with no profile: without the carry
          // a P3 photo would be read as sRGB (IMG-45), as the other paths say.
          if ((carried == null || carried.isEmpty) && android) {
            MediaDiagnostics.record(
              MediaBackend.darklib,
              MediaOperation.transplant,
              MediaDiagnosticCode.preservationUnverified,
            );
            throw StateError('Crop could not keep its colours');
          }
          if (carried != null && carried.isNotEmpty) named = carried;
        }
        final hasAlpha = await ImageProbe.hasAlpha(named);
        final out = await ImageEncoder.encode(
          source: named,
          target: target.format,
          allowFormatFallback:
              allowFormatFallback && format == DefaultFormat.auto,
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
          if (undated == null) throw StateError('Dates could not be removed');
          return EncodedImage(
            undated,
            out.format,
            backend: out.backend,
            requestedFormat: out.requestedFormat,
            diagnostics: out.diagnostics,
            hdr: out.hdr,
          );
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
    // The admission may have counted a bounded native path that declined:
    // this one holds the whole source as RGBA, so its budget is asked for
    // before any of it is allocated (RUN-06).
    // Asked for even when the size is unknown: then for the largest image a
    // decoder takes, never skipped (G1).
    final need =
        ImageFormatPolicy.plannedPixels(facts.width, facts.height) *
            _bytesPerPixel +
        2 * src.length;
    if (!await HeavyWork.instance.grow(admission, need)) {
      throw InsufficientMemory(need, 0);
    }
    var pixels = src;
    var rawValues = false;
    final androidDirectHdr = android && facts.directHdr == true;
    if (android || facts.hasHdr || PlatformPixels.needsBridge(src)) {
      final baked = await NativeImageEncoder.bakeUpright(
        source: src,
        keepMetadata: false,
        keepOriginalTime: true,
        toSdr: facts.hasHdr,
        colours: android && !androidDirectHdr
            ? BakeColours.raw
            : BakeColours.srgb,
      );
      rawValues = android && !androidDirectHdr && baked != null;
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
        keepSourceProfile: !androidDirectHdr,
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
      preferHeic: true,
    );
    return ImageEncoder.encode(
      source: named,
      target: resolvedTarget.format,
      allowFormatFallback: allowFormatFallback && format == DefaultFormat.auto,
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
  /// HEIC on iOS, with EXIF orientation already applied), not premultiplied:
  /// they become a PNG (AUD-47). Null on failure.
  static Future<({Uint8List rgba, int width, int height})?> _decodeRgba(
    Uint8List src,
  ) async {
    ui.Codec? codec;
    ui.Image? image;
    try {
      codec = await ui.instantiateImageCodec(src);
      final frame = await codec.getNextFrame();
      image = frame.image;
      final bd = await image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      );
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
  Future<void> cleanup() async {
    _precomputed = null; // released however the task ended (L1)
  }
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

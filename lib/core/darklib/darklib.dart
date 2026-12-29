import 'dart:io' show Platform;

import 'package:flutter/services.dart';

import '../diagnostics/media_diagnostics.dart';
import '../../src/rust/api/codec.dart' as rust_codec;
import '../../src/rust/api/inspect.dart' as rust_inspect;
import '../../src/rust/api/metadata.dart' as rust;
import '../../src/rust/api/region.dart' as rust_region;
import '../../src/rust/api/verify.dart' as rust_verify;
import '../../src/rust/engine/codec.dart';
import '../../src/rust/engine/codec/heif_alpha.dart';
import '../../src/rust/engine/codec/heif_hlg.dart';
import '../../src/rust/engine/inspect.dart';
import '../../src/rust/engine/metadata.dart';
import '../../src/rust/engine/verify.dart';
import '../../src/rust/frb_generated.dart';

export '../../src/rust/engine/codec.dart' show HdrOutcome, Transcoded;
export '../../src/rust/engine/codec/heif_alpha.dart' show AlphaStream;
export '../../src/rust/engine/codec/heif_hlg.dart' show HlgStream;
export '../../src/rust/api/inspect.dart' show ProfileSpace;
export '../../src/rust/api/region.dart' show RegionReader, RegionTile;
export '../../src/rust/engine/inspect.dart' show Facts, Presence, Transfer;
export '../../src/rust/engine/verify.dart' show AlphaKept;

/// Encode targets DarkLib can produce (mirrors the Rust `CodecFormat`).
typedef DarkLibFormat = rust_codec.CodecFormat;

/// Thin, lazily initialized bridge. Operational errors return null; a preservation
/// veto throws DarkLibPreservationFailure and must never trigger fallback. A bounded
/// diagnostic records why in release too. Non-empty bytes are NOT a verified
/// preservation result: Rust-side colour/HDR validation remains phase B work.
abstract final class DarkLibCore {
  static Future<bool>? _ready;

  /// Upright HDR-to-SDR rendition without the source's HDR colour profile.
  static Future<Uint8List?> toneMapPqAvif(
    Uint8List bytes, {
    required int maxEdge,
    required bool keepMetadata,
  }) => _call(
    MediaOperation.bake,
    () => rust_codec.toneMapPqAvif(
      bytes: bytes,
      maxEdge: maxEdge,
      keepMetadata: keepMetadata,
    ),
    isEmpty: (bytes) => bytes.isEmpty,
  );

  static Future<bool> ensureReady() => _ready ??= _init();

  static Future<bool> _init() async {
    try {
      final hardware = Platform.isAndroid ? _av1InHardware() : null;
      if (!DarkLib.instance.initialized) await DarkLib.init();
      // Google's software decoders take no picture with a longer side, and a
      // phone with no other showed our AVIFs in no other app (IMG-95).
      if (hardware != null && !await hardware) {
        rust_codec.limitAvifSide(side: 2048);
      }
      return true;
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.darklib,
        MediaOperation.initialize,
        MediaDiagnosticCode.exception,
      );
      return false;
    }
  }

  /// Whether Android reads AV1 in hardware; true where unknown, as before.
  static Future<bool> _av1InHardware() async {
    try {
      const channel = MethodChannel('hayn/metadata');
      return await channel.invokeMethod<bool>('av1InHardware') ?? true;
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.darklib,
        MediaOperation.probe,
        MediaDiagnosticCode.unavailable,
      );
      return true;
    }
  }

  static Future<T?> _call<T>(
    MediaOperation operation,
    Future<T> Function() body, {
    bool Function(T)? isEmpty,
  }) async {
    if (!await ensureReady()) {
      MediaDiagnostics.record(
        MediaBackend.darklib,
        operation,
        MediaDiagnosticCode.unavailable,
      );
      return null;
    }
    try {
      final result = await body();
      if (isEmpty?.call(result) ?? false) {
        MediaDiagnostics.record(
          MediaBackend.darklib,
          operation,
          MediaDiagnosticCode.emptyOutput,
        );
        return null;
      }
      return result;
    } on String catch (error) {
      // The generated Result<Vec<u8>, String> decoder throws a Dart String.
      if (error.startsWith('preservation_required:')) {
        MediaDiagnostics.record(
          MediaBackend.darklib,
          operation,
          MediaDiagnosticCode.preservationRejected,
        );
        throw const DarkLibPreservationFailure();
      }
      if (error.startsWith('unsupported:')) {
        MediaDiagnostics.record(
          MediaBackend.darklib,
          operation,
          MediaDiagnosticCode.unsupportedSource,
        );
        return null;
      }
      if (error == 'too_large') {
        MediaDiagnostics.record(
          MediaBackend.darklib,
          operation,
          MediaDiagnosticCode.tooLarge,
        );
        return null;
      }
      MediaDiagnostics.record(
        MediaBackend.darklib,
        operation,
        MediaDiagnosticCode.exception,
      );
      return null;
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.darklib,
        operation,
        MediaDiagnosticCode.exception,
      );
      return null;
    }
  }

  /// Container edit without re-encoding. Correct display/auxiliary references
  /// still need the independent checks listed in docs/12-STABILIZATION.md.
  static Future<Uint8List?> stripMetadata(
    Uint8List bytes, {
    bool stripIcc = false,
  }) => _call(
    MediaOperation.strip,
    () => rust.stripMetadata(bytes: bytes, stripIcc: stripIcc),
    isEmpty: (b) => b.isEmpty,
  );

  /// Uses the existing Rust codecs. keepMetadata is a request, not proof of
  /// semantic preservation. maxEdge > 0 permits downscaling in that backend.
  /// The result reports what happened to an HDR gain map. [bitDepth] 8 or 10
  /// is the user's choice for AVIF; 0 keeps DarkLib's default, 10.
  static Future<Transcoded?> transcode(
    Uint8List bytes, {
    required DarkLibFormat format,
    required int quality,
    bool keepMetadata = true,
    int maxEdge = 0,
    int bitDepth = 0,
  }) async {
    final out = await _call(
      MediaOperation.encode,
      () => rust_codec.transcode(
        bytes: bytes,
        format: format,
        quality: quality,
        maxEdge: maxEdge,
        keepMetadata: keepMetadata,
        bitDepth: bitDepth,
      ),
      isEmpty: (t) => t.bytes.isEmpty,
    );
    _recordDropped(out?.dropped);
    return out;
  }

  /// The JPEG [bytes] re-encoded at [quality] a band of rows at a time
  /// (RUN-01 step 6): libjpeg-turbo's settings with optimal Huffman tables,
  /// the stored orientation and every metadata segment kept as they are, a
  /// gain map included. Null for a source this path does not take
  /// (`unsupportedSource`: progressive, CMYK…), past the budget, or damaged.
  /// With [size] (upright), the picture at that size (IMG-78).
  static Future<Uint8List?> jpegReencode(
    Uint8List bytes, {
    required int quality,
    ({int width, int height})? size,
  }) => _call(
    MediaOperation.encode,
    () => size == null
        ? rust_codec.jpegReencode(bytes: bytes, quality: quality)
        : rust_codec.jpegReencodeAt(
            bytes: bytes,
            quality: quality,
            width: size.width,
            height: size.height,
          ),
    isEmpty: (b) => b.isEmpty,
  );

  /// The image upright at [width]×[height], a PNG with its metadata and
  /// profile (IMG-78). A JPEG is read by rows; null for what must be decoded
  /// whole until [whole] says there is memory for it, and for what DarkLib
  /// cannot decode.
  static Future<Uint8List?> resizeToPng(
    Uint8List bytes, {
    required int width,
    required int height,
    required bool whole,
  }) => _call(
    MediaOperation.bake,
    () => rust_codec.resizeToPng(
      bytes: bytes,
      width: width,
      height: height,
      whole: whole,
    ),
    isEmpty: (b) => b.isEmpty,
  );

  /// The opaque PNG file at [path] as JPEG, read a few rows at a time
  /// (IMG-75), with the encoder settings of [jpegReencode].
  static Future<Uint8List?> jpegFromPngFile(
    String path, {
    required int quality,
  }) => _call(
    MediaOperation.encode,
    () => rust_codec.jpegFromPngFile(path: path, quality: quality),
    isEmpty: (b) => b.isEmpty,
  );

  /// Opaque, upright PNG of [bytes] over white (JPEG of a transparent source).
  /// Null when DarkLib is unavailable or cannot decode the container.
  static Future<Uint8List?> flattenOnWhite(Uint8List bytes) => _call(
    MediaOperation.bake,
    () => rust_codec.flattenOnWhite(bytes: bytes),
    isEmpty: (b) => b.isEmpty,
  );

  /// The alpha plane of a HEIF primary image as an HEVC stream for FFmpeg
  /// (IMG-15). Null when DarkLib is unavailable, the layout is unreadable, or
  /// the image has no alpha; check [inspect] first to tell them apart.
  static Future<AlphaStream?> heifAlphaStream(Uint8List bytes) =>
      _call<AlphaStream?>(
        MediaOperation.bake,
        () => rust_codec.heifAlphaStream(bytes: bytes),
      );

  static Future<HlgStream?> heifHlgStream(Uint8List source) => _call(
    MediaOperation.bake,
    () => rust_codec.heifHlgStream(source: source),
  );

  static Future<Uint8List?> heifAssembleSdr(
    Uint8List source,
    String ppmPath,
    int maxEdge,
  ) => _call(
    MediaOperation.bake,
    () => rust_codec.heifAssembleSdr(
      source: source,
      ppmPath: ppmPath,
      maxEdge: maxEdge,
    ),
  );

  /// [base] (the platform's decode of [source]) with [grey], the stream's
  /// frames decoded to 8-bit grey, as its alpha: an RGBA PNG. Null when the
  /// plane does not fit or DarkLib is unavailable.
  static Future<Uint8List?> heifAttachAlpha({
    required Uint8List source,
    required Uint8List base,
    required Uint8List grey,
  }) => _call(
    MediaOperation.bake,
    () => rust_codec.heifAttachAlpha(source: source, base: base, grey: grey),
    isEmpty: (b) => b.isEmpty,
  );

  /// One HEIF from Android's two grids: [colour], and [alpha] whose luma is
  /// the alpha (IMG-19). Null when the grids differ or DarkLib is
  /// unavailable.
  static Future<Uint8List?> heifJoinAlpha({
    required Uint8List colour,
    required Uint8List alpha,
  }) => _call(
    MediaOperation.encode,
    () => rust_codec.heifJoinAlpha(colour: colour, alpha: alpha),
    isEmpty: (b) => b.isEmpty,
  );

  /// HDR facts read from the container, without decoding pixels. Null when
  /// DarkLib is unavailable; unreadable containers come back as unknown.
  static Future<Facts?> inspect(Uint8List bytes) => _call(
    MediaOperation.probe,
    () => rust_inspect.inspectImage(bytes: bytes),
  );

  /// The colour profile of [bytes] as an RGB space (D50 matrix and transfer
  /// for Android's `ColorSpace.Rgb`), from an ICC, `nclx` or `cICP`. Null
  /// without a matrix/TRC profile, or when DarkLib is unavailable (IMG-21).
  static Future<rust_inspect.ProfileSpace?> profileSpace(Uint8List bytes) =>
      _call<rust_inspect.ProfileSpace?>(
        MediaOperation.probe,
        () => rust_inspect.profileSpace(bytes: bytes),
      );

  /// Whether [output] keeps the transparency of [source], from decoded alpha
  /// values: a channel whose samples are all opaque is not transparency
  /// (IMG-15). Null when DarkLib is unavailable.
  static Future<AlphaKept?> alphaKept({
    required Uint8List source,
    required Uint8List output,
  }) => _call(
    MediaOperation.probe,
    () => rust_verify.alphaKept(source: source, output: output),
  );

  /// Whether an AVIF's picture data is damaged or cut short (IMG-55), from
  /// decoding it. False for other formats and for what cannot be judged; null
  /// when DarkLib is unavailable.
  static Future<bool?> avifDamaged(Uint8List bytes) =>
      _call(MediaOperation.probe, () => rust_verify.avifDamaged(bytes: bytes));

  /// An AVIF read by regions for display (PERF-03), from the file at [path]
  /// (deletable once this returns); one item is decoded whole into raw files
  /// under [cacheDir], gone when the reader is disposed. Null, recorded, for
  /// anything but an SDR AVIF whose colours convert to sRGB here.
  static Future<rust_region.RegionReader?> openRegion({
    required String path,
    required String cacheDir,
  }) => _call(
    MediaOperation.display,
    () => rust_region.RegionReader.open(path: path, cacheDir: cacheDir),
  );

  /// Tiles of [reader] for one row of a view (see `RegionReader.tiles`).
  static Future<List<rust_region.RegionTile>?> regionTiles(
    rust_region.RegionReader reader, {
    required List<int> rect,
    required List<int> cuts,
    required int sample,
  }) => _call(
    MediaOperation.display,
    () => reader.tiles(rect: rect, cuts: cuts, sample: sample),
  );

  /// Best-effort metadata transfer. Rust may return an unchanged target without
  /// an error; this facade cannot yet distinguish that from a verified transfer.
  static Future<Uint8List?> transplantMetadata({
    required Uint8List source,
    required Uint8List target,
    bool keepSourceProfile = true,
  }) async {
    final out = await _call(
      MediaOperation.transplant,
      () => keepSourceProfile
          ? rust.transplantMetadata(source: source, target: target)
          : rust.transplantDescriptiveMetadata(source: source, target: target),
      isEmpty: (t) => t.bytes.isEmpty,
    );
    _recordDropped(out?.dropped);
    return out?.bytes;
  }

  /// [target] (stripped, upright) with [source]'s capture date as its only
  /// EXIF, for an Android in-place edit with "keep info" off (EDIT-11).
  /// [target] as it was when [source] has none; null when the date cannot be
  /// carried (the caller must not write a file that zeroes DATE_TAKEN).
  static Future<Uint8List?> carryCaptureDate({
    required Uint8List source,
    required Uint8List target,
  }) => _call(
    MediaOperation.transplant,
    () => rust.carryCaptureDate(source: source, target: target),
    isEmpty: (b) => b.isEmpty,
  );

  /// Whether [bytes] carry a Motion Photo video next to the still (EDIT-15).
  /// True when DarkLib cannot tell: a replace must not risk the video.
  static Future<bool> hasMotionVideo(Uint8List bytes) async =>
      await _call(
        MediaOperation.probe,
        () => rust.hasMotionVideo(bytes: bytes),
      ) ??
      true;

  /// [bytes] without date and time tags (EXIF, GPS, XMP), every other tag and
  /// the pixels kept (IMG-33). Null when it cannot be done safely.
  static Future<Uint8List?> stripDates(Uint8List bytes) => _call(
    MediaOperation.strip,
    () => rust.stripDates(bytes: bytes),
    isEmpty: (b) => b.isEmpty,
  );

  /// What the output's container could not take at all, one record a kind
  /// (RV-04; the metadata model carries the rest).
  static void _recordDropped(List<MetaKind>? dropped) {
    for (final _ in dropped ?? const <MetaKind>[]) {
      MediaDiagnostics.record(
        MediaBackend.darklib,
        MediaOperation.transplant,
        MediaDiagnosticCode.metadataDropped,
      );
    }
  }
}

/// Terminal veto from the current String-error FFI. No source data is retained.
class DarkLibPreservationFailure implements Exception {
  const DarkLibPreservationFailure();
  @override
  String toString() => 'Image preservation requirements could not be met';
}

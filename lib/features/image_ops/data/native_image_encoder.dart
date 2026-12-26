import 'dart:io' show File, Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../settings/providers/preferences_providers.dart' show DefaultFormat;
import '../domain/image_scale.dart';
import 'heif_alpha.dart';
import 'heif_hlg.dart';
import 'image_probe.dart';

// ImageIO platform adapter. Absent plugins, failed calls and empty results
// remain distinguishable in release diagnostics. Null permits fallback.
// Preservation needs independent validation; copying properties alone is not
// proof of unchanged orientation, colour or HDR (docs/12-STABILIZATION.md).

/// The 10-bit HEIC needs the full-frame 16-bit redraw, which the caller's
/// admission did not cover: grow it, then ask again with `fullFrame` (G2).
class HeicFullFrameNeeded implements Exception {
  const HeicFullFrameNeeded();
}

/// iOS encoded the HEIC tiles but ImageIO refused to copy the metadata onto
/// them: [tiles] come without it, for DarkLib to write (G2).
class HeicMetadataPending implements Exception {
  const HeicMetadataPending(this.tiles);
  final Uint8List tiles;
}

abstract final class NativeImageEncoder {
  // Shares the lossless-strip channel; the native side multiplexes by method.
  static const MethodChannel channel = MethodChannel('hayn/metadata');

  /// Encode [source] to [format] ('heic' | 'jpeg' | 'png') at [quality] (0–100).
  /// Flags request metadata, capture time and bit depth from the native code.
  /// Their semantic preservation is not guaranteed by this adapter. [toSdr]
  /// decodes an SDR rendition (ImageIO tone mapping, iOS 17+) and never
  /// copies a gain map. With [fullFrame] false a 10-bit HEIC that needs the
  /// full-frame redraw throws [HeicFullFrameNeeded] before drawing.
  static Future<Uint8List?> encode({
    required Uint8List source,
    required String format,
    required int quality,
    required bool keepMetadata,
    bool keepOriginalTime = true,
    int bitDepth = 0,
    bool toSdr = false,
    bool bakeOrientation = false,
    bool fullFrame = true,
    ImageSize? size,
  }) async {
    try {
      final res = await channel.invokeMethod<Uint8List>('encodeImage', {
        'bytes': source,
        'format': format,
        'quality': quality,
        'keepMetadata': keepMetadata,
        'keepOriginalTime': keepOriginalTime,
        'bitDepth': bitDepth,
        'toSdr': toSdr,
        if (bakeOrientation) 'bakeOrientation': true,
        if (!fullFrame) 'fullFrame': false,
        if (size != null) ...{'width': size.width, 'height': size.height},
      });
      if (res == null || res.isEmpty) {
        MediaDiagnostics.record(
          MediaBackend.imageIO,
          MediaOperation.encode,
          MediaDiagnosticCode.emptyOutput,
        );
        return null;
      }
      return res;
    } on MissingPluginException {
      MediaDiagnostics.record(
        MediaBackend.imageIO,
        MediaOperation.encode,
        MediaDiagnosticCode.unavailable,
      );
      return null;
    } catch (e) {
      if (e is PlatformException && e.code == 'needsFullFrame') {
        throw const HeicFullFrameNeeded();
      }
      if (e is PlatformException && e.code == 'metadataPending') {
        if (e.details case final Uint8List tiles when tiles.isNotEmpty) {
          throw HeicMetadataPending(tiles);
        }
      }
      MediaDiagnostics.record(
        MediaBackend.imageIO,
        MediaOperation.encode,
        MediaDiagnosticCode.exception,
      );
      return null;
    }
  }

  /// The Android bridge writes its PNG to a file (PERF-02): read and remove.
  static Future<Uint8List?> _readTemp(String? path) async {
    if (path == null) return null;
    final file = File(path);
    try {
      return await file.readAsBytes();
    } finally {
      try {
        await file.delete();
      } catch (_) {
        // A leftover in the cache directory is not a failed image.
      }
    }
  }

  /// Android's HEIC from bands and 512 tiles (RUN-01): memory bounded by a
  /// band whatever the size, where the plugin's HeifWriter needs the whole
  /// image in one graphics buffer. Every HEIC on Android since IMG-24: the
  /// plugin fed HeifWriter RGB_565 through a GL texture, banding every
  /// image and crashing the GPU driver at an odd width. The pixels
  /// stay as stored and [orientation] (an EXIF code, 0 = none) goes into the
  /// container. No metadata and no profile are written: the caller carries
  /// them, and sends only SDR sources. With [alpha] the encoder also writes
  /// the alpha as a second grid, which DarkLib joins as the colour's alpha
  /// item (IMG-19, 8 bits only). Null when unavailable or failed, with a
  /// diagnostic.
  ///
  /// [png] in place of [source]: the path of an opaque PNG file, read row by
  /// row (IMG-75).
  static Future<HeicTilesOutput?> encodeHeicTiles({
    Uint8List? source,
    String? png,
    required int quality,
    required int orientation,
    int depth = 8,
    bool alpha = false,
    @visibleForTesting String? encoder,
    @visibleForTesting String? rateMode,
  }) async {
    String? alphaPath;
    try {
      final res = await channel.invokeMapMethod<String, Object?>(
        'encodeHeicTiles',
        {
          'bytes': ?source,
          'png': ?png,
          'quality': quality,
          'orientation': orientation,
          'depth': depth,
          // The device tests' other phones: another HEVC encoder, the rate
          // mode below Android 12.
          'encoder': ?encoder,
          'rateMode': ?rateMode,
          if (alpha) 'alpha': true,
        },
      );
      alphaPath = res?['alphaPath'] as String?;
      var bytes = await _readTemp(res?['path'] as String?);
      if (alpha && bytes != null && bytes.isNotEmpty) {
        final plane = await _readTemp(alphaPath);
        alphaPath = null;
        bytes = plane == null || plane.isEmpty
            ? null
            : await DarkLibCore.heifJoinAlpha(colour: bytes, alpha: plane);
      }
      if (bytes == null || bytes.isEmpty) {
        MediaDiagnostics.record(
          MediaBackend.androidHeic,
          MediaOperation.encode,
          MediaDiagnosticCode.emptyOutput,
        );
        return null;
      }
      return HeicTilesOutput(
        bytes,
        codec: res!['codec'] as String? ?? '',
        rateMode: res['rateMode'] as String? ?? '',
      );
    } on MissingPluginException {
      MediaDiagnostics.record(
        MediaBackend.androidHeic,
        MediaOperation.encode,
        MediaDiagnosticCode.unavailable,
      );
      return null;
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.androidHeic,
        MediaOperation.encode,
        MediaDiagnosticCode.exception,
      );
      return null;
    } finally {
      // The alpha grid's temporary file when the join never read it.
      if (alphaPath != null) {
        try {
          File(alphaPath).deleteSync();
        } catch (_) {
          // Already gone; the cache directory is the platform's to clear.
        }
      }
    }
  }

  /// The opaque PNG file at [path] as HEIC or JPEG without decoding it whole
  /// or sending it over the channel (IMG-75). The profile and metadata are the
  /// caller's to carry. Null when it failed, with a diagnostic.
  static Future<Uint8List?> encodePngFile(
    String path, {
    required DefaultFormat format,
    required int quality,
    required int depth,
  }) async {
    if (onAndroid) {
      if (format == DefaultFormat.jpeg) {
        return DarkLibCore.jpegFromPngFile(path, quality: quality);
      }
      final out = await encodeHeicTiles(
        png: path,
        quality: quality,
        orientation: 0,
        depth: depth,
      );
      return out?.bytes;
    }
    Uint8List? out;
    try {
      out = await channel.invokeMethod<Uint8List>('encodePngFile', {
        'path': path,
        'format': format.name,
        'quality': quality,
        'bitDepth': depth,
      });
    } on Exception {
      out = null;
    }
    if (out == null) {
      MediaDiagnostics.record(
        MediaBackend.imageIO,
        MediaOperation.encode,
        MediaDiagnosticCode.emptyOutput,
      );
    }
    return out;
  }

  /// Android's JPEG (IMG-24): ImageDecoder's upright ARGB_8888 pixels,
  /// encoded by Bitmap.compress (libjpeg-turbo), where flutter_image_compress
  /// decoded into RGB_565. The values stay as the decoder reads them, tagged
  /// at most with the bitmap's space: the caller carries the source's
  /// profile, which names them and replaces that tag, and on request the
  /// rest (EXIF orientation set upright).
  /// Opaque sources only (a transparent one is flattened before). Null when
  /// unavailable or failed, with a diagnostic.
  static Future<Uint8List?> encodeJpeg({
    required Uint8List source,
    required int quality,
    bool toSdr = false,
  }) async {
    try {
      final out = await _readTemp(
        await channel.invokeMethod<String>('bakeUprightFile', {
          'bytes': source,
          'toSdr': toSdr,
          'colours': BakeColours.raw.name,
          'jpegQuality': quality.clamp(1, 100),
          'orientation': _storedOrientation(await DarkLibCore.inspect(source)),
        }),
      );
      if (out == null || out.isEmpty) {
        MediaDiagnostics.record(
          MediaBackend.androidJpeg,
          MediaOperation.encode,
          MediaDiagnosticCode.emptyOutput,
        );
        return null;
      }
      return out;
    } on MissingPluginException {
      MediaDiagnostics.record(
        MediaBackend.androidJpeg,
        MediaOperation.encode,
        MediaDiagnosticCode.unavailable,
      );
      return null;
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.androidJpeg,
        MediaOperation.encode,
        MediaDiagnosticCode.exception,
      );
      return null;
    }
  }

  /// The EXIF-style code that turns a HEIF's stored pixels upright, from
  /// DarkLib's irot/imir: 1 when the container has neither, 0 when DarkLib
  /// could not read it. Android's bridge decodes a HEIF in its stored
  /// orientation and turns it by this, because its HEIF decoder ignores imir
  /// (IMG-28); with 0 it refuses the HEIF. Other formats ignore it.
  static int _storedOrientation(Facts? facts) {
    if (facts == null || facts.width == 0) return 0;
    return facts.orientation == 0 ? 1 : facts.orientation;
  }

  /// Android selects the ImageDecoder bridge; tests may flip it.
  @visibleForTesting
  static bool onAndroid = Platform.isAndroid;

  /// Whether [encodeHeicTiles] can write 10 bits (HEVC Main10, Android 13+;
  /// IMG-23). Asked once; false where unknown.
  static Future<bool> heicTenBit() => _heicTenBit ??= () async {
    try {
      return await channel.invokeMethod<bool>('heicTenBit') ?? false;
    } catch (_) {
      return false;
    }
  }();
  static Future<bool>? _heicTenBit;

  @visibleForTesting
  static void resetHeicTenBit() => _heicTenBit = null;

  /// A phone whose HEVC encoder has no Main10, for the device tests (one
  /// phone, by the user's decision): [heicTenBit] answers [available].
  @visibleForTesting
  static void simulateHeicTenBit(bool available) =>
      _heicTenBit = Future.value(available);

  /// Running on Android (flipped by tests through [onAndroid]).
  static bool get android => onAndroid;

  /// Android: whether the platform decoder reads [bytes] to their end
  /// (`PlatformDecoder.decodesFully`), the check before an in-place write
  /// (EDIT-02). False when it cannot tell.
  static Future<bool> decodesFully(Uint8List bytes) async {
    try {
      return await channel.invokeMethod<bool>('decodesFully', {
            'bytes': bytes,
          }) ==
          true;
    } catch (_) {
      return false;
    }
  }

  /// Android: HEIC comes from [encodeHeicTiles] and JPEG from [encodeJpeg],
  /// neither writing a profile or EXIF.
  static bool get androidHeic => onAndroid;

  /// Whether ImageIO must not be given [source]: an AVIF with damaged picture
  /// data, which it answers with a black picture and no error (IMG-55).
  /// Recorded when refused, and decoded once for the same bytes. Always false
  /// on Android, whose decoder fails on such a file by itself.
  static Future<bool> refusesDamaged(Uint8List source) async {
    if (onAndroid || ImageProbe.sniff(source) != SniffedFormat.avif) {
      return false;
    }
    final damaged = await (_damaged[source] ??= DarkLibCore.avifDamaged(
      source,
    ));
    if (damaged != true) return false;
    MediaDiagnostics.record(
      MediaBackend.darklib,
      MediaOperation.probe,
      MediaDiagnosticCode.damagedSource,
    );
    return true;
  }

  static final _damaged = Expando<Future<bool?>>();

  /// The engine behind [bakeUpright] on this platform.
  static MediaBackend get bakeBackend =>
      onAndroid ? MediaBackend.androidDecoder : MediaBackend.imageIO;

  /// Ask the platform for upright 8-bit PNG pixels: ImageIO on iOS, Android's
  /// ImageDecoder on Android (IMG-13). A lossless PNG encoder does not prove
  /// a lossless decode/colour/HDR conversion from the original image. [toSdr]
  /// requests an SDR rendition. ImageIO tone maps PQ/HLG (iOS 17+). On
  /// Android, DarkLib maps BT.2020 PQ AVIF and the platform maps HLG HEIC.
  /// A gain-map source decodes its SDR base. [maxEdge] > 0 lets Android sample a preview down
  /// (the long edge stays at least maxEdge); iOS ignores it.
  ///
  /// Android specifics: a transparent HEIC gets its alpha back through
  /// [HeifAlpha] (IMG-15), and [colours] decides what the values mean:
  /// [BakeColours.keep] keeps the source's values, and DarkLib carries
  /// the source's profile onto the PNG, with [keepMetadata] the rest of its
  /// metadata, the EXIF orientation set upright since the pixels already are
  /// (null when that fails). [BakeColours.srgb] converts to sRGB for display,
  /// a HEIC included: Android's decoder ignores its profile (IMG-21), so the
  /// profile's space from DarkLib goes with the call and Android names the
  /// values with it before converting. [BakeColours.raw] returns the values
  /// as the decoder reads them, untagged, for a caller that carries the
  /// source's profile itself (the crop). The PNG arrives as a file
  /// (PERF-02), so a large one never sits whole on the Java heap.
  ///
  /// iOS only: [size] draws the upright pixels at that size (IMG-78).
  static Future<Uint8List?> bakeUpright({
    required Uint8List source,
    required bool keepMetadata,
    required bool keepOriginalTime,
    bool toSdr = false,
    int maxEdge = 0,
    BakeColours colours = BakeColours.keep,
    ImageSize? size,
  }) async {
    final backend = bakeBackend;
    if (await refusesDamaged(source)) return null;
    try {
      final android = backend == MediaBackend.androidDecoder;
      final inspected = android ? await DarkLibCore.inspect(source) : null;
      final transfer = inspected?.transfer;
      if (toSdr &&
          transfer == Transfer.pq &&
          ImageProbe.sniff(source) == SniffedFormat.avif) {
        final mapped = await DarkLibCore.toneMapPqAvif(
          source,
          maxEdge: maxEdge,
          keepMetadata: keepMetadata,
        );
        if (mapped == null || !keepMetadata || keepOriginalTime) return mapped;
        return await DarkLibCore.stripDates(mapped);
      }
      final toneMapHlg =
          toSdr &&
          transfer == Transfer.hlg &&
          ImageProbe.sniff(source) == SniffedFormat.heic;
      // A platform decoder can mislabel direct HDR as SDR (IMG-14).
      if (toSdr &&
          (transfer == Transfer.pq || transfer == Transfer.hlg) &&
          !toneMapHlg) {
        MediaDiagnostics.record(
          backend,
          MediaOperation.bake,
          MediaDiagnosticCode.emptyOutput,
        );
        return null;
      }
      // Android's AVIF decoder returns a transparent picture opaque (AUD-58),
      // and refuses some (IMG-91): DarkLib's decode, upright and with its
      // profile, goes in instead.
      final avif = android && ImageProbe.sniff(source) == SniffedFormat.avif;
      Future<Uint8List?> darklib() async => (await DarkLibCore.transcode(
        source,
        format: DarkLibFormat.png,
        quality: 100,
        keepMetadata: false,
        maxEdge: maxEdge,
      ))?.bytes;
      final pixels = avif && inspected?.alpha == Presence.present
          ? await darklib()
          : null;
      // On iOS, move non-SDR metadata carrying to DarkLib's canonical metadata
      // model (IMG-26) when keepOriginalTime is on, matching Android so
      // Extended XMP and IPTC→XMP are preserved into PNG outputs.
      final iosCanonicalMeta =
          !android && keepMetadata && keepOriginalTime && !toSdr;
      final space = android && !toneMapHlg && colours == BakeColours.srgb
          ? await DarkLibCore.profileSpace(source)
          : null;
      final args = {
        'bytes': pixels ?? source,
        'keepMetadata': iosCanonicalMeta ? false : keepMetadata,
        'keepOriginalTime': keepOriginalTime,
        'toSdr': toSdr,
        'maxEdge': maxEdge,
        // Kept values are the decoder's own: converted to sRGB, the source's
        // profile carried below would mislabel them (AUD-47).
        'colours':
            (colours == BakeColours.keep ? BakeColours.raw : colours).name,
        if (space != null)
          'space': Float32List.fromList([...space.toXyzD50, ...space.transfer]),
        if (android) 'orientation': _storedOrientation(inspected),
        if (toneMapHlg) 'toneMapHlg': true,
        if (size != null) ...{'width': size.width, 'height': size.height},
      };
      Future<Uint8List?> bake(Map<String, Object?> args) async => _readTemp(
        await channel.invokeMethod<String>('bakeUprightFile', args),
      );
      var res = android
          ? await bake(args)
          : await channel.invokeMethod<Uint8List>('bakeUpright', args);
      if (avif && pixels == null && (res == null || res.isEmpty)) {
        final read = await darklib();
        if (read != null) res = await bake({...args, 'bytes': read});
      }
      if (res == null || res.isEmpty) {
        MediaDiagnostics.record(
          backend,
          MediaOperation.bake,
          MediaDiagnosticCode.emptyOutput,
        );
        if (!toneMapHlg) return null;
        res = await HeifHlg.decodeSdr(source, maxEdge);
        if (res == null) return null;
        MediaDiagnostics.record(
          MediaBackend.ffmpeg,
          MediaOperation.bake,
          MediaDiagnosticCode.hdrToSdr,
        );
      }
      if (!android) {
        if (!iosCanonicalMeta) return res;
        final carried = await DarkLibCore.transplantMetadata(
          source: source,
          target: res,
        );
        if (carried != null && carried.isNotEmpty) return carried;
        MediaDiagnostics.record(
          MediaBackend.darklib,
          MediaOperation.transplant,
          MediaDiagnosticCode.preservationUnverified,
        );
        return res;
      }
      final upright = await HeifAlpha.restore(source, res);
      if (toneMapHlg) {
        if (!keepMetadata) return upright;
        return await DarkLibCore.transplantMetadata(
          source: source,
          target: upright,
          keepSourceProfile: false,
        );
      }
      // sRGB pixels need no profile, the source's would mislabel them; raw
      // ones get it from the caller.
      if (colours != BakeColours.keep) return upright;
      // Kept pixels are in the source's colour space: its profile always
      // goes with them (IMG-08/18), the rest of its metadata on request.
      final carried = await DarkLibCore.transplantMetadata(
        source: source,
        target: upright,
      );
      final result = carried == null || keepMetadata
          ? carried
          : await DarkLibCore.stripMetadata(carried);
      if (result == null) {
        MediaDiagnostics.record(
          backend,
          MediaOperation.transplant,
          MediaDiagnosticCode.unavailable,
        );
      }
      return result;
    } on MissingPluginException {
      MediaDiagnostics.record(
        backend,
        MediaOperation.bake,
        MediaDiagnosticCode.unavailable,
      );
      return null;
    } catch (_) {
      MediaDiagnostics.record(
        backend,
        MediaOperation.bake,
        MediaDiagnosticCode.exception,
      );
      return null;
    }
  }

  /// Bounded-memory native crop + rotate + flip (RUN-01 / RV-02):
  /// - On iOS (`cropImage`): lazy `CGImage.cropping(to:)` + `HeicTilesNative`
  ///   for large/10-bit opaque HEIC, or ImageIO for JPEG/PNG/alpha crops.
  /// - On Android (`cropImageFile`): `HeicTiles` banded crop for opaque HEIC,
  ///   or `BitmapRegionDecoder.decodeRegion` for JPEG/PNG crops.
  ///
  /// Returns null when unavailable or unsupported so callers can fall back.
  /// Android's crop file, with a transparent HEIC's alpha grid joined by
  /// DarkLib (IMG-19). Null when declined or the join fails.
  static Future<Uint8List?> _androidCrop(Map<String, Object?> args) async {
    final res = await channel.invokeMapMethod<String, Object?>(
      'cropImageFile',
      args,
    );
    var alphaPath = res?['alphaPath'] as String?;
    try {
      final out = await _readTemp(res?['path'] as String?);
      if (alphaPath == null || out == null || out.isEmpty) return out;
      final plane = await _readTemp(alphaPath);
      alphaPath = null;
      if (plane == null || plane.isEmpty) return null;
      return await DarkLibCore.heifJoinAlpha(colour: out, alpha: plane);
    } finally {
      if (alphaPath != null) {
        try {
          File(alphaPath).deleteSync();
        } catch (_) {
          // Already gone; the cache directory is the platform's to clear.
        }
      }
    }
  }

  static Future<Uint8List?> cropImage({
    required Uint8List source,
    required int rotationQuarters,
    required bool flipH,
    required bool flipV,
    required double fl,
    required double ft,
    required double fw,
    required double fh,
    required String format,
    required int quality,
    int bitDepth = 0,
    bool toSdr = false,
    int srcOrientation = 1,
    bool hasAlpha = false,
  }) async {
    final backend = bakeBackend;
    try {
      final args = {
        'bytes': source,
        'rotationQuarters': rotationQuarters,
        'flipH': flipH,
        'flipV': flipV,
        'fl': fl,
        'ft': ft,
        'fw': fw,
        'fh': fh,
        'format': format,
        'quality': quality.clamp(1, 100),
        'bitDepth': bitDepth,
        'toSdr': toSdr,
        'orientation': srcOrientation,
        'hasAlpha': hasAlpha,
      };
      final out = onAndroid
          ? await _androidCrop(args)
          : await channel.invokeMethod<Uint8List>('cropImage', args);
      if (out == null || out.isEmpty) {
        // A native decline (format, HEIF alpha, PQ/HLG…): the caller falls
        // back; recorded so the fallback is not silent (RUN-17).
        MediaDiagnostics.record(
          backend,
          MediaOperation.encode,
          MediaDiagnosticCode.unsupportedSource,
        );
        return null;
      }
      return out;
    } on MissingPluginException {
      return null;
    } catch (_) {
      MediaDiagnostics.record(
        backend,
        MediaOperation.encode,
        MediaDiagnosticCode.exception,
      );
      return null;
    }
  }

  /// iOS lossless removal of in-file date/time fields (EXIF/TIFF/GPS/XMP)
  /// without re-encoding pixels, keeping camera/GPS/ICC/orientation intact:
  /// ImageIO for what it rewrites (JPEG, HEIC, PNG), DarkLib for the rest
  /// (WebP, AVIF). Null off iOS or when neither could: the caller must fail,
  /// not keep the dated bytes (IMG-33).
  static Future<Uint8List?> stripDates(Uint8List source) async {
    if (onAndroid) return null;
    try {
      final out = await channel.invokeMethod<Uint8List>('stripDates', {
        'bytes': source,
      });
      if (out != null && out.isNotEmpty) return out;
    } catch (_) {
      // ImageIO cannot write this container: DarkLib below.
    }
    final out = await DarkLibCore.stripDates(source);
    if (out == null) {
      MediaDiagnostics.record(
        MediaBackend.imageIO,
        MediaOperation.strip,
        MediaDiagnosticCode.exception,
      );
    }
    return out;
  }
}

/// What the values of [NativeImageEncoder.bakeUpright]'s PNG mean (Android;
/// iOS returns ImageIO's rendition whatever is asked).
enum BakeColours {
  /// The source's colour space, its profile carried onto the PNG.
  keep,

  /// Converted to sRGB, untagged: what Flutter shows.
  srgb,

  /// As the decoder reads them, untagged; the caller names them.
  raw,
}

/// What [NativeImageEncoder.encodeHeicTiles] made, and with which encoder
/// and rate mode (recorded with measurements, rule 6).
class HeicTilesOutput {
  const HeicTilesOutput(
    this.bytes, {
    required this.codec,
    required this.rateMode,
  });
  final Uint8List bytes;
  final String codec;

  /// "qp" (a fixed QP per tile, Android 12+), "cq" or "vbr".
  final String rateMode;
}

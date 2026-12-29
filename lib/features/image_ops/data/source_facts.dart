import 'dart:typed_data';

import '../../../core/capabilities/format_capabilities.dart';
import '../../../core/darklib/darklib.dart';
import '../domain/image_format_policy.dart';
import '../domain/image_scale.dart';
import 'image_encoder.dart';
import 'image_probe.dart';
import 'native_image_info.dart';

// Facts about the ORIGINAL source, gathered once before any engine runs, so a
// platform encoder can never succeed on bytes the plan would refuse (IMG-05).
// Every field is tri-state: null = unknown, never a guessed false.

class SourceFacts {
  const SourceFacts({
    required this.alpha,
    required this.directHdr,
    required this.gainMap,
    this.width,
    this.height,
    this.orientation = 0,
    this.bitDepth,
  });

  /// Pixels this app produced itself in SDR (crop output, an SDR rendition).
  /// They are upright: a rendition bakes the source's orientation in.
  const SourceFacts.sdr({required this.alpha, this.width, this.height})
    : directHdr = false,
      gainMap = false,
      orientation = 0,
      bitDepth = 8;

  /// Transparency present (true), confirmed absent (false) or unknown (null).
  final bool? alpha;

  /// PQ/HLG primary image: only a tone mapper turns it into a correct SDR image.
  final bool? directHdr;

  /// An HDR gain map next to the base image.
  final bool? gainMap;

  /// Stored size from the header, before orientation; null when unknown.
  final int? width;
  final int? height;

  /// EXIF-style code (1–8) that turns the stored pixels upright, from
  /// `irot`/`imir` in HEIF/AVIF or the EXIF tag; 0 when the file names none.
  final int orientation;

  /// Bits per channel as stored, from the container (IMG-23): what "match
  /// the source" means for the user's depth choice. Null when unknown.
  final int? bitDepth;

  /// The upright size; null when unknown.
  ImageSize? get upright => switch ((width, height)) {
    (final w?, final h?) when w > 0 && h > 0 =>
      orientation >= 5 ? (width: h, height: w) : (width: w, height: h),
    _ => null,
  };

  /// These facts for the same image reduced to [scale] of its sides (IMG-78);
  /// unchanged at 1 and where the size is unknown.
  SourceFacts scaled(double scale) {
    final size = upright;
    if (scale >= 1 || size == null) return this;
    final small = scaledSize(width!, height!, scale);
    return SourceFacts(
      alpha: alpha,
      directHdr: directHdr,
      gainMap: gainMap,
      width: small.width,
      height: small.height,
      orientation: orientation,
      bitDepth: bitDepth,
    );
  }

  bool get hasHdr => directHdr == true || gainMap == true;

  /// Over the giant threshold: JPEG and HEIC only (RUN-01). Unknown size is
  /// not giant.
  bool get giant => ImageFormatPolicy.isGiant(width: width, height: height);

  /// Whether Auto takes HEIC because AVIF would lose something here. On iOS
  /// only: ImageIO copies a photo's HDR gain map into a HEIC while AVIF keeps
  /// only an AVIF's own, and Photos has no thumbnail for a 10-bit AVIF
  /// (IMG-23), the depth [bitDepth] or a deeper source asks for.
  bool autoPrefersHeic({
    required FormatCapabilities caps,
    required bool sourceIsAvif,
    required bool keepMetadata,
    required int bitDepth,
  }) =>
      caps.supportsHeic &&
      (gainMap == true && !sourceIsAvif && keepMetadata ||
          ImageEncoder.depthFor(bitDepth, this) == 10);
}

abstract final class SourceInspector {
  /// DarkLib reads the container; ImageIO (iOS) adds what it decodes. Either
  /// one reporting HDR wins, so a missing probe can only leave a fact unknown.
  static Future<SourceFacts> inspect(Uint8List bytes) async {
    // One container read serves the size, HDR and the alpha (F1).
    final container = await DarkLibCore.inspect(bytes);
    final alpha = await ImageProbe.alphaOf(bytes, container);
    final native = await NativeImageProbe.probeHdr(bytes);
    // DarkLib reads the size from the header of every format it names,
    // GIF, BMP and TIFF included (REV-02); unknown stays unknown (G1).
    final known = (container?.width ?? 0) > 0 && (container?.height ?? 0) > 0;
    return SourceFacts(
      alpha: alpha,
      width: known ? container!.width : null,
      height: known ? container!.height : null,
      orientation: container?.orientation ?? 0,
      bitDepth: (container?.bitDepth ?? 0) > 0 ? container!.bitDepth : null,
      directHdr: _merge(switch (container?.transfer) {
        Transfer.pq || Transfer.hlg => true,
        Transfer.noHdrSignal => false,
        Transfer.unknown || null => null,
      }, native?.hdrTransfer),
      gainMap: _merge(switch (container?.gainMap) {
        Presence.present => true,
        Presence.absent => false,
        Presence.unknown || null => null,
      }, native?.gainMap),
    );
  }

  static bool? _merge(bool? a, bool? b) {
    if (a == true || b == true) return true;
    if (a == false || b == false) return false;
    return null;
  }
}

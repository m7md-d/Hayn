import 'dart:io' show Platform;
import 'package:flutter_riverpod/flutter_riverpod.dart';

// ─────────────────────────────────────────────────────────────────────────────
// FormatCapabilities — per-device support map for media output formats.
// The list is "what the device can ENCODE" (decoding is broader since
// software decoders can fill any gap).
//
// Real probing happens through platform channels in the implementation
// phase (e.g. MediaCodecInfo on Android, kVTProfileLevel_HEVC_* on iOS).
// The defaults here are conservative platform heuristics so the picker
// behaves sensibly out of the box.
// ─────────────────────────────────────────────────────────────────────────────

class FormatCapabilities {
  const FormatCapabilities({
    required this.supportsHeic,
    required this.supportsHeif,
    required this.supportsWebp,
    this.heicKeepsAlpha = false,
    this.heicTenBit = false,
  });

  /// Apple-style HEIF/HEVC. Avoided on app stores when not licensed.
  final bool supportsHeic;

  /// Generic HEIF (less common). When [supportsHeic] is true, we show "HEIC"
  /// (the recognised name); HEIF alone surfaces only when its sibling isn't
  /// available.
  final bool supportsHeif;

  final bool supportsWebp;

  /// The HEIC/HEIF encoder writes an alpha plane: ImageIO does, and on
  /// Android HeicTiles writes a second grid that DarkLib joins as the alpha
  /// item (IMG-19). Where it does not, a transparent image needs PNG.
  final bool heicKeepsAlpha;

  /// The HEIC/HEIF encoder writes 10 bits per channel: ImageIO does; on
  /// Android, an HEVC encoder with Main10 (Android 13+), probed once at
  /// start ([androidHeicTenBit]). The bit-depth picker offers 10 for HEIC
  /// only then (IMG-23).
  final bool heicTenBit;

  /// Android's probe, set at start (main.dart) before the first frame.
  static bool androidHeicTenBit = false;

  /// Conservative defaults based on platform. Production replaces this with
  /// a real native probe.
  ///
  /// HEIC and HEIF are mutually exclusive in the picker — HEIC is the Apple
  /// label, HEIF the generic one. iOS shows HEIC, Android (and others) HEIF.
  factory FormatCapabilities.detect() {
    if (Platform.isIOS) {
      return const FormatCapabilities(
        supportsHeic: true,
        supportsHeif: false,
        supportsWebp: true,
        heicKeepsAlpha: true,
        heicTenBit: true,
      );
    }
    if (Platform.isAndroid) {
      // Android 9 (API 28)+ writes HEIF through MediaCodec's HEVC in bands
      // (HeicTiles); below 9 there is none and a HEIF request fails (DEV-02).
      return FormatCapabilities(
        supportsHeic: false,
        supportsHeif: true,
        supportsWebp: true,
        heicKeepsAlpha: true,
        heicTenBit: androidHeicTenBit,
      );
    }
    return const FormatCapabilities(
      supportsHeic: false,
      supportsHeif: false,
      supportsWebp: true,
    );
  }
}

final formatCapabilitiesProvider = Provider<FormatCapabilities>(
  (ref) => FormatCapabilities.detect(),
);

import 'dart:io' show File;
import 'dart:math' as math;
import 'dart:typed_data';

import '../../../core/diagnostics/media_diagnostics.dart';

import 'package:flutter_avif/flutter_avif.dart' as avif;
import 'package:flutter_image_compress/flutter_image_compress.dart' as fic;
import 'package:path_provider/path_provider.dart';

import '../../../core/darklib/darklib.dart';
import '../../settings/providers/preferences_providers.dart';
import '../../../core/isolates/heavy_work.dart';
import '../../../core/storage/app_temp_cleanup.dart';
import 'alpha_flatten.dart';
import 'native_avif_encoder.dart';
import 'native_image_encoder.dart';
import '../domain/image_format_policy.dart';
import '../domain/image_scale.dart';
import 'image_probe.dart';
import 'source_facts.dart';

// Coordinates the existing backends from facts about the ORIGINAL source, read
// before any engine runs (IMG-05). HDR policy (user decision, 2026-09-28): keep
// HDR where the path exists, otherwise save a correct SDR rendition without
// asking; PQ/HLG needs the platform tone mapper or is refused. JPEG for a
// transparent source composites it onto white (user decision, 2026-09-29).
// Non-empty output
// is NOT proof that colour, orientation or metadata survived. Backend, format
// and HDR outcomes are recorded in bounded release diagnostics.

class EncodedImage {
  const EncodedImage(
    this.bytes,
    this.format, {
    this.backend,
    this.requestedFormat,
    this.diagnostics = const [],
    this.hdr,
  });

  final MediaBackend? backend;

  /// What DarkLib reported about a gain map; null for other engines.
  final HdrOutcome? hdr;
  final DefaultFormat? requestedFormat;
  final List<MediaDiagnostic> diagnostics;

  final Uint8List bytes;

  /// The format actually produced — may differ from the request if a fallback
  /// kicked in (surface this to the user).
  final DefaultFormat format;

  String get extension => switch (format) {
    DefaultFormat.avif => 'avif',
    DefaultFormat.heic => 'heic',
    DefaultFormat.webp => 'webp',
    DefaultFormat.png => 'png',
    DefaultFormat.jpeg => 'jpg',
    DefaultFormat.auto => 'jpg',
  };
}

/// How an Android JPEG is made (RUN-01 step 6). One path for a JPEG source,
/// by the user's decision (2026-10-09) after both ran on the same images:
/// the stream was faster and lighter at every size, at the same size and
/// pixels. The platform path makes JPEG from any other source, and takes a
/// JPEG source the stream declines.
enum JpegRoute {
  /// The platform decoder's whole bitmap, then `Bitmap.compress` (IMG-24).
  platform,

  /// DarkLib re-encodes a JPEG source a band of rows at a time: the same
  /// libjpeg-turbo settings and tables, memory near the compressed size.
  stream,
}

/// The streaming path declined the source (progressive, CMYK, damaged…):
/// the encode is admitted again with the platform path's estimate.
class _StreamDeclined implements Exception {
  const _StreamDeclined();
}

abstract final class ImageEncoder {
  /// The stream for an original JPEG on Android, at any size; the platform
  /// for the rest (no HDR rendition, no alpha: those are not the original).
  static JpegRoute jpegRoute(
    Uint8List source,
    DefaultFormat target,
    SourceFacts facts,
  ) {
    final stream =
        target == DefaultFormat.jpeg &&
        NativeImageEncoder.android &&
        isJpeg(source) &&
        facts.directHdr != true &&
        facts.alpha != true;
    return stream ? JpegRoute.stream : JpegRoute.platform;
  }

  /// JPEG's SOI and the first marker's prefix.
  static bool isJpeg(Uint8List b) =>
      b.length > 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF;

  /// Encode [source] to [target] at [quality] (0–100). On encoder failure walks
  /// [fallbackChain]. Returns the bytes + the format actually produced. Throws
  /// if all permitted encoders fail. Format changes require explicit permission;
  /// backend recovery within the requested format remains allowed. A preservation
  /// rejection is terminal. Diagnostics accompany success or failure. What the
  /// chosen format cannot hold (alpha in JPEG, HDR) is dropped without asking.
  ///
  /// Runs through [HeavyWork] (RUN-02) with [memoryEstimate]: it waits its
  /// turn, fails with `insufficientMemory` when it can never fit, and throws
  /// [HeavyWorkWithdrawn] when [ticket] is withdrawn before it starts. With
  /// [withinAdmission], the caller already runs in the admission [ticket]
  /// holds, whose estimate covers this encode (the crop, RV-02): it does not
  /// queue again, since a nested admission could wait on its own holder.
  ///
  /// [scale] below 1 writes the image at that fraction of its sides (IMG-78).
  static Future<EncodedImage> encode({
    required Uint8List source,
    required DefaultFormat target,
    required int quality,
    required SourceFacts facts,
    required bool keepMetadata,
    bool allowFormatFallback = false,
    bool keepOriginalTime = true,
    int bitDepth = 0,
    double scale = 1,
    HeavyWorkTicket? ticket,
    bool withinAdmission = false,
  }) => MediaDiagnostics.trace((trace) async {
    if (target == DefaultFormat.auto) {
      // Auto must be resolved by ImageFormatPolicy before encoding.
      MediaDiagnostics.record(
        MediaBackend.imageEncoder,
        MediaOperation.encode,
        MediaDiagnosticCode.preservationRejected,
      );
      throw ImageEncodingFailure(target, trace.events);
    }
    final small = scale < 1 ? facts.scaled(scale) : null;
    if (small != null && small.upright == null) {
      // The fraction of an unknown size is no size.
      MediaDiagnostics.record(
        MediaBackend.imageEncoder,
        MediaOperation.probe,
        MediaDiagnosticCode.preservationRejected,
      );
      throw ImageEncodingFailure(target, trace.events);
    }
    final job = ticket ?? HeavyWorkTicket();
    Future<EncodedImage> admitted(
      JpegRoute route,
      HeavyWorkTicket activeTicket,
    ) {
      Future<EncodedImage> body() => _admitted(
        trace: trace,
        source: source,
        target: target,
        quality: quality,
        facts: facts,
        keepMetadata: keepMetadata,
        allowFormatFallback: allowFormatFallback,
        keepOriginalTime: keepOriginalTime,
        bitDepth: bitDepth,
        jpegRoute: route,
        ticket: activeTicket,
        size: small?.upright,
      );
      if (withinAdmission) return body();
      return HeavyWork.instance.run(
        estimateBytes: small != null
            ? _resizeEstimate(
                facts,
                small,
                target,
                source,
                jpegRoute: route,
                keepMetadata: keepMetadata,
                bitDepth: depthFor(bitDepth, facts),
              )
            : memoryEstimate(
                facts,
                target,
                source.length,
                jpegRoute: route,
                // The depth the attempts give the engine (G2: the same
                // reservation).
                bitDepth: depthFor(bitDepth, facts),
                source: ImageProbe.sniff(source),
              ),
        ticket: activeTicket,
        body: body,
      );
    }

    try {
      final route = jpegRoute(source, target, facts);
      try {
        return await admitted(route, job);
      } on _StreamDeclined {
        // Recorded where it declined; use a fresh linked child ticket so
        // withdrawing the caller's ticket still cancels the waiting re-admission.
        return await admitted(JpegRoute.platform, job.child());
      }
    } on InsufficientMemory {
      MediaDiagnostics.record(
        MediaBackend.imageEncoder,
        MediaOperation.encode,
        MediaDiagnosticCode.insufficientMemory,
      );
      // Auto's AVIF does not fit this phone: HEIC, in bands, does.
      if (target == DefaultFormat.avif && allowFormatFallback) {
        MediaDiagnostics.record(
          MediaBackend.imageEncoder,
          MediaOperation.encode,
          MediaDiagnosticCode.formatFallback,
        );
        return encode(
          source: source,
          target: DefaultFormat.heic,
          quality: quality,
          facts: facts,
          keepMetadata: keepMetadata,
          allowFormatFallback: true,
          keepOriginalTime: keepOriginalTime,
          bitDepth: bitDepth,
          scale: scale,
          ticket: job.child(),
        );
      }
      throw ImageEncodingFailure(target, trace.events);
    }
  });

  static Future<EncodedImage> _admitted({
    required MediaDiagnosticTrace trace,
    required Uint8List source,
    required DefaultFormat target,
    required int quality,
    required SourceFacts facts,
    required bool keepMetadata,
    required bool allowFormatFallback,
    required bool keepOriginalTime,
    required int bitDepth,
    required JpegRoute jpegRoute,
    required HeavyWorkTicket ticket,
    ImageSize? size,
  }) async {
    // Terminal: the platform paths below would succeed with a black picture.
    if (await NativeImageEncoder.refusesDamaged(source)) {
      throw ImageEncodingFailure(target, trace.events);
    }
    // PQ/HLG samples read as sRGB are a wrong image, so no engine receives the
    // original: only a tone-mapped SDR rendition may continue.
    final androidPq =
        NativeImageEncoder.android &&
        facts.directHdr == true &&
        ImageProbe.sniff(source) == SniffedFormat.avif;
    var input = source;
    var plan = facts;
    if (facts.directHdr == true) {
      final sdr = await NativeImageEncoder.bakeUpright(
        source: source,
        keepMetadata: keepMetadata,
        keepOriginalTime: keepOriginalTime,
        toSdr: true,
      );
      if (sdr == null) {
        MediaDiagnostics.record(
          MediaBackend.imageEncoder,
          MediaOperation.encode,
          MediaDiagnosticCode.hdrToneMapUnavailable,
        );
        throw ImageEncodingFailure(target, trace.events);
      }
      MediaDiagnostics.record(
        androidPq ? MediaBackend.darklib : NativeImageEncoder.bakeBackend,
        MediaOperation.bake,
        MediaDiagnosticCode.hdrToSdr,
      );
      input = sdr;
      // The rendition keeps the size: a giant source stays giant.
      plan = SourceFacts.sdr(
        alpha: facts.alpha,
        width: facts.width,
        height: facts.height,
      );
    } else if (facts.directHdr == null || facts.gainMap == null) {
      MediaDiagnostics.record(
        MediaBackend.imageEncoder,
        MediaOperation.probe,
        MediaDiagnosticCode.hdrUnverified,
      );
    }

    // The size the user chose, before any engine but the ones that write a
    // smaller image themselves: those get [size] and the original.
    final sourceDepth = plan.bitDepth;
    var resized = false;
    var keepTime = keepOriginalTime;
    Future<bool> resize() async {
      final small = await _resizedPng(
        input,
        size!,
        plan,
        keepOriginalTime: keepTime,
        ticket: ticket,
      );
      if (small == null) return false;
      if (plan.gainMap == true) {
        MediaDiagnostics.record(
          MediaBackend.imageEncoder,
          MediaOperation.encode,
          MediaDiagnosticCode.hdrToSdr,
        );
      }
      input = small;
      plan = SourceFacts.sdr(
        alpha: plan.alpha,
        width: size!.width,
        height: size!.height,
      );
      size = null;
      resized = true;
      // Its dates are already as asked.
      keepTime = true;
      return true;
    }

    if (size != null &&
        !_resizesItself(target, plan, jpegRoute, keepMetadata) &&
        !await resize()) {
      throw ImageEncodingFailure(target, trace.events);
    }

    // JPEG cannot hold alpha: flatten onto white first, the same on every
    // platform. Metadata is carried over from the original afterwards.
    final metadataSource = androidPq || resized ? input : source;
    var flattened = false;
    if (target == DefaultFormat.jpeg && plan.alpha != false) {
      Uint8List? flat;
      try {
        flat = await AlphaFlatten.toOpaquePng(
          input,
          toSdr: plan.hasHdr,
          alpha: plan.alpha,
        );
      } on DarkLibPreservationFailure {
        flat = null;
      }
      if (flat == null) {
        MediaDiagnostics.record(
          MediaBackend.imageEncoder,
          MediaOperation.encode,
          MediaDiagnosticCode.unavailable,
        );
        throw ImageEncodingFailure(target, trace.events);
      }
      MediaDiagnostics.record(
        MediaBackend.imageEncoder,
        MediaOperation.encode,
        MediaDiagnosticCode.alphaFlattened,
      );
      if (plan.gainMap == true) {
        MediaDiagnostics.record(
          MediaBackend.imageEncoder,
          MediaOperation.encode,
          MediaDiagnosticCode.hdrToSdr,
        );
      }
      input = flat;
      // The flattened PNG keeps the size: what the plan and the gate need.
      plan = SourceFacts.sdr(
        alpha: false,
        width: plan.width,
        height: plan.height,
      );
      flattened = true;
    }
    final hasAlpha = plan.alpha;

    final candidates = allowFormatFallback
        ? fallbackChain(
            target,
            hasAlpha,
            giant: ImageFormatPolicy.isGiant(
              width: size?.width ?? plan.width,
              height: size?.height ?? plan.height,
            ),
          )
        : [target];
    // What every engine is given: the user's 8 or 10, or "match" resolved
    // from what they encode (an SDR rendition or a flattened PNG is 8; an
    // image only made smaller keeps its source's).
    final depth = resized && !flattened && (sourceDepth ?? 8) > 8
        ? depthFor(bitDepth == 0 ? 10 : bitDepth, plan)
        : depthFor(bitDepth, plan);
    for (final fmt in candidates) {
      if (fmt != target) {
        MediaDiagnostics.record(
          MediaBackend.imageEncoder,
          MediaOperation.encode,
          MediaDiagnosticCode.formatFallback,
        );
      }
      final route = fmt == target ? jpegRoute : JpegRoute.platform;
      if (size != null &&
          !_resizesItself(fmt, plan, route, keepMetadata) &&
          !await resize()) {
        continue;
      }
      // Admitted for the target's estimate of the source: a costlier fallback
      // (HEIC to WebP is 1 to 17 bytes a pixel, RV-03), or an SDR rendition or
      // flattened PNG in its place, runs only if its own fits. An 8-bit
      // rendition of a 10-bit HDR source is the full-frame 16-bit redraw for
      // a 10-bit HEIC, not the byte a pixel the source was admitted at (REV-12).
      if (fmt != target || !identical(input, source)) {
        final need = memoryEstimate(
          plan,
          fmt,
          input.length,
          bitDepth: depth,
          source: ImageProbe.sniff(input),
        );
        if (!await HeavyWork.instance.grow(ticket, need)) {
          MediaDiagnostics.record(
            MediaBackend.imageEncoder,
            MediaOperation.encode,
            MediaDiagnosticCode.insufficientMemory,
          );
          continue;
        }
      }
      EncodedImage? encoded;
      Future<EncodedImage?> attempt({required bool fullFrame}) => _tryEncode(
        source: input,
        format: fmt,
        quality: quality,
        facts: plan,
        keepMetadata: keepMetadata,
        keepOriginalTime: keepTime,
        bitDepth: depth,
        jpegRoute: route,
        fullFrameAdmitted: fullFrame,
        size: size,
        resized: resized && !flattened,
      );
      try {
        final sniffed = ImageProbe.sniff(input);
        try {
          encoded = await attempt(
            fullFrame: !tilesOnly(plan, fmt, depth, sniffed),
          );
        } on HeicFullFrameNeeded {
          // The tiles failed, or ImageIO sees what the facts did not (alpha,
          // a gain map): the full-frame redraw runs only once admitted (G2).
          final need = memoryEstimate(
            plan,
            fmt,
            input.length,
            bitDepth: depth,
            source: sniffed,
            fullFrame: true,
          );
          if (await HeavyWork.instance.grow(ticket, need)) {
            encoded = await attempt(fullFrame: true);
          } else {
            MediaDiagnostics.record(
              MediaBackend.imageIO,
              MediaOperation.encode,
              MediaDiagnosticCode.insufficientMemory,
            );
          }
        }
        // Android's decoder may refuse an AVIF that is sound: the S25 Edge's
        // does one picture wider or taller than 4096 (IMG-91). DarkLib reads it.
        if (encoded == null &&
            NativeImageEncoder.android &&
            sniffed == SniffedFormat.avif &&
            (fmt == DefaultFormat.heic || fmt == DefaultFormat.jpeg)) {
          size = plan.upright;
          if (size != null && await resize()) {
            encoded = await attempt(fullFrame: true);
          }
          size = null;
        }
      } on DarkLibPreservationFailure {
        // Retrying another codec must not turn a preservation veto into success.
        throw ImageEncodingFailure(target, trace.events);
      }
      if (encoded != null) {
        if (!_matchesFormat(encoded.bytes, fmt)) {
          MediaDiagnostics.record(
            encoded.backend ?? MediaBackend.imageEncoder,
            MediaOperation.encode,
            MediaDiagnosticCode.outputFormatMismatch,
          );
          continue;
        }
        if (!await _keepsDepth(encoded, fmt, bitDepth)) continue;
        if (hasAlpha == true) {
          // Alpha values, not channel presence: a platform decode can return
          // a channel that is opaque everywhere (IMG-15).
          if (!await ImageProbe.keepsAlpha(
            source: input,
            output: encoded.bytes,
            backend: encoded.backend ?? MediaBackend.imageEncoder,
          )) {
            continue;
          }
        } else if (hasAlpha == null) {
          MediaDiagnostics.record(
            MediaBackend.imageEncoder,
            MediaOperation.probe,
            MediaDiagnosticCode.alphaUnverified,
          );
        }
        if (plan.gainMap == true) await _recordGainMap(encoded);
        var bytes = encoded.bytes;
        // The flattened PNG came out of package:image with no profile at all:
        // carry the original's back, the colour profile even without metadata.
        if (flattened) {
          final carried = await carryMetadata(
            metadataSource,
            bytes,
            keepMetadata: keepMetadata,
            keepSourceProfile:
                androidPq ||
                resized ||
                !(NativeImageEncoder.android && facts.directHdr == true),
          );
          if (carried == null) {
            MediaDiagnostics.record(
              MediaBackend.darklib,
              MediaOperation.transplant,
              MediaDiagnosticCode.preservationUnverified,
            );
          } else {
            bytes = carried;
          }
        }
        return EncodedImage(
          bytes,
          encoded.format,
          backend: encoded.backend,
          requestedFormat: target,
          diagnostics: trace.events,
          hdr: encoded.hdr,
        );
      }
    }
    throw ImageEncodingFailure(target, trace.events);
  }

  /// Whether the engine for [format] writes a smaller image from the original,
  /// its HDR gain map with it (IMG-78): DarkLib's JPEG stream on Android, and
  /// ImageIO for a gain-map photo that keeps its metadata, as at full size.
  /// Everything else goes through a PNG at the new size.
  static bool _resizesItself(
    DefaultFormat format,
    SourceFacts facts,
    JpegRoute route,
    bool keepMetadata,
  ) =>
      facts.alpha == false &&
      facts.directHdr != true &&
      ((format == DefaultFormat.jpeg && route == JpegRoute.stream) ||
          (!NativeImageEncoder.android &&
              facts.gainMap == true &&
              keepMetadata &&
              (format == DefaultFormat.heic || format == DefaultFormat.jpeg)));

  /// [source] upright at [size]: a PNG with its metadata and colour profile,
  /// what every encoder here takes. DarkLib reads a JPEG by rows and decodes
  /// the other formats it knows whole; the platform decodes HEIC, and on iOS
  /// all but JPEG, since ImageIO keeps more than 8 bits. Null when none could.
  static Future<Uint8List?> _resizedPng(
    Uint8List source,
    ImageSize size,
    SourceFacts facts, {
    required bool keepOriginalTime,
    required HeavyWorkTicket ticket,
  }) async {
    final android = NativeImageEncoder.android;
    Future<Uint8List?> darklib(Uint8List bytes, {required bool whole}) =>
        DarkLibCore.resizeToPng(
          bytes,
          width: size.width,
          height: size.height,
          whole: whole,
        );
    Uint8List? out;
    if (isJpeg(source)) out = await darklib(source, whole: false);
    if (out == null) {
      final room = await HeavyWork.instance.grow(
        ticket,
        _wholeDecode(facts, source.length),
      );
      if (!room) {
        MediaDiagnostics.record(
          MediaBackend.imageEncoder,
          MediaOperation.bake,
          MediaDiagnosticCode.insufficientMemory,
        );
        return null;
      }
      Future<Uint8List?> platform() async {
        final baked = await NativeImageEncoder.bakeUpright(
          source: source,
          keepMetadata: true,
          keepOriginalTime: true,
          toSdr: facts.hasHdr,
          size: android ? null : size,
        );
        return baked == null || !android ? baked : darklib(baked, whole: true);
      }

      final platformFirst =
          !android || ImageProbe.sniff(source) == SniffedFormat.heic;
      out = platformFirst
          ? await platform() ?? await darklib(source, whole: true)
          : await darklib(source, whole: true) ?? await platform();
    }
    // As the platform's encoder drops them on iOS; Android keeps them (IMG-12).
    if (out == null || android || keepOriginalTime) return out;
    return DarkLibCore.stripDates(out);
  }

  /// Where a PNG's header says how many bits its channels have.
  static const _pngDepthAt = 24;

  /// Pixels ImageIO is given whole on iOS after a resize.
  static const _wholeOnIos = 24 << 20;

  /// The whole decode, and its copy as a PNG.
  static int _wholeDecode(SourceFacts facts, int sourceBytes) =>
      ImageFormatPolicy.plannedPixels(facts.width, facts.height) * 9 +
      2 * sourceBytes;

  /// [memoryEstimate] for an encode that also makes the image smaller: the
  /// larger of reading the original (by rows for a JPEG) and encoding [small].
  static int _resizeEstimate(
    SourceFacts facts,
    SourceFacts small,
    DefaultFormat target,
    Uint8List source, {
    required JpegRoute jpegRoute,
    required bool keepMetadata,
    required int bitDepth,
  }) {
    final itself = _resizesItself(target, facts, jpegRoute, keepMetadata);
    final encode = memoryEstimate(
      small,
      target,
      source.length,
      jpegRoute: itself ? jpegRoute : JpegRoute.platform,
      bitDepth: bitDepth,
      source: itself ? ImageProbe.sniff(source) : SniffedFormat.png,
    );
    if (isJpeg(source) &&
        facts.directHdr != true &&
        (!itself || jpegRoute == JpegRoute.stream)) {
      if (itself) return encode;
      // Rows in, but the smaller pixels and their PNG are held whole: 7.3
      // bytes a pixel on the S25 for 200 MP to 158 MP.
      final out = ImageFormatPolicy.plannedPixels(small.width, small.height);
      return math.max(encode, out * 8 + 2 * source.length + (64 << 20));
    }
    return math.max(encode, _wholeDecode(facts, source.length));
  }

  /// Peak memory an encode of [facts]' image into [target] needs, for
  /// [HeavyWork]: bytes per pixel above what the app held before, measured on
  /// a 195 MP source on the Galaxy S25 Edge (2026-10-09, docs/18-PERFORMANCE.md:
  /// HEIC 0.6, PNG 5.7, JPEG 6.8, WebP 17 where it failed; AVIF is
  /// [_avifPerPixel]) and
  /// rounded up, plus twice the source bytes (Dart's copy and the
  /// platform's). HEIC goes in bands (RUN-01), the rest decode whole. The
  /// streaming JPEG path holds DarkLib's copy of the source and two codings of
  /// the output (standard tables, then optimal), each under half a byte per
  /// pixel at quality 95 (+293 MB for a detailed 200 MP image, 110 MB source,
  /// docs/23-LARGE-IMAGES.md). A 10-bit HEIC of an 8-bit source off Android
  /// is drawn at 16 bits a channel first (IMG-23): holding the 8-bit source
  /// decode (~4 B/px), the 16-bit Quartz bitmap (8 B/px) and ImageIO's 10-bit
  /// HEVC encode buffer (~4 B/px) simultaneously hit iOS Jetsam SIGKILL on a
  /// 6 GB iPhone 13 Pro at 195 MP when estimated at 9 B/px (M-09, 2026-11-27),
  /// so the gate budgets 16 B/px. HEIC on iOS measured +34 MB (M-05) / +115 MB
  /// (M-09) at 200 MP otherwise, under the byte a pixel. Unknown size: 0, so
  /// only the count limits it.
  static int memoryEstimate(
    SourceFacts facts,
    DefaultFormat target,
    int sourceBytes, {
    JpegRoute jpegRoute = JpegRoute.platform,
    int bitDepth = 0,
    SniffedFormat? source,
    bool fullFrame = false,
  }) {
    // Unknown dimensions plan for the largest image, never for nothing (G1):
    // HeavyWork then refuses what can never fit before anything decodes.
    final px = ImageFormatPolicy.plannedPixels(facts.width, facts.height);
    if (target == DefaultFormat.jpeg && jpegRoute == JpegRoute.stream) {
      return 2 * sourceBytes + px + (64 << 20);
    }
    if (target == DefaultFormat.heic &&
        bitDepth == 10 &&
        (facts.bitDepth ?? 8) <= 8 &&
        !NativeImageEncoder.android) {
      // Opaque SDR 8-bit → 10-bit HEIC uses bounded-memory 512×512 VideoToolbox
      // Main10 tiles (HeicTilesNative, ~100–150 MB even at 200 MP) from a
      // source that decodes by region (JPEG/HEIC, RUN-07). Transparent,
      // gain-map or other sources still take ImageIO's full-frame 16-bit
      // redraw (16 B/px, M-09). A source not given counts as region-capable,
      // as the callers that know it pass it.
      // [fullFrame]: the redraw after the tiles failed (G2).
      if (!fullFrame && tilesOnly(facts, target, bitDepth, source)) {
        return px * 2 + 2 * sourceBytes;
      }
      return px * 16 + 2 * sourceBytes;
    }
    final perPixel = switch (target) {
      DefaultFormat.heic => 1,
      DefaultFormat.jpeg => 9,
      DefaultFormat.avif => _avifPerPixel(
        px,
        depthFor(bitDepth, facts),
        facts.alpha,
        source,
      ),
      DefaultFormat.png => 9,
      DefaultFormat.webp || DefaultFormat.auto => 17,
    };
    // A full-frame decoder and the SDR rendition need memory even if the
    // destination uses a tiled encoder. So does a transparent AVIF on its way
    // to HEIC or PNG, which DarkLib decodes for Android first (AUD-58).
    final androidWhole =
        NativeImageEncoder.android &&
        (facts.directHdr == true &&
                (source == SniffedFormat.heic ||
                    source == SniffedFormat.avif) ||
            facts.alpha == true &&
                source == SniffedFormat.avif &&
                (target == DefaultFormat.heic || target == DefaultFormat.png));
    // Off Android an AVIF is decoded whole first to see it is not damaged
    // (IMG-55), up to 6 B/px for one 10-bit 4:4:4 item.
    final checked = !NativeImageEncoder.android && source == SniffedFormat.avif;
    final budget = androidWhole && perPixel < 16
        ? 16
        : checked && perPixel < 8
        ? 8
        : perPixel;
    return px * budget + 2 * sourceBytes;
  }

  /// Bytes per pixel of an AVIF encode, over the highest peaks on the iPhone 13
  /// Pro and the S25 Edge (IMG-83, integration_test/avif_memory_test.dart).
  /// DarkLib writes an opaque picture above 16 Mpx in cells and any other
  /// whole, at 16 bits a sample for 10. A HEIC or AVIF is decoded besides.
  static int _avifPerPixel(
    int pixels,
    int depth,
    bool? alpha,
    SniffedFormat? source,
  ) {
    final cells = alpha == false && pixels > 16 << 20;
    final encode = cells
        ? 8
        : depth == 10
        ? 17
        : 10;
    return source == SniffedFormat.heic || source == SniffedFormat.avif
        ? encode + 7
        : encode;
  }

  /// Whether [memoryEstimate] admits a 10-bit HEIC for the bounded tiles
  /// only, not the full-frame redraw ImageIO falls back to (G2).
  static bool tilesOnly(
    SourceFacts facts,
    DefaultFormat target,
    int bitDepth,
    SniffedFormat? source,
  ) =>
      target == DefaultFormat.heic &&
      bitDepth == 10 &&
      (facts.bitDepth ?? 8) <= 8 &&
      !NativeImageEncoder.android &&
      facts.alpha != true &&
      facts.gainMap != true &&
      (source == null ||
          source == SniffedFormat.jpeg ||
          source == SniffedFormat.heic);

  /// Ordered formats to attempt: requested first, then alpha-aware fallbacks.
  /// PNG is the final alpha-capable candidate; JPEG is opaque. An
  /// alpha image never lists JPEG. A [giant] source falls back only within
  /// JPEG, HEIC and, for alpha, PNG (RUN-01): software WebP and AVIF take
  /// minutes at 200 MP. Pure + unit-testable.
  static List<DefaultFormat> fallbackChain(
    DefaultFormat target,
    bool? hasAlpha, {
    bool giant = false,
  }) {
    final out = <DefaultFormat>[];
    void add(DefaultFormat f) {
      if (f == DefaultFormat.auto) return;
      if (hasAlpha != false && f == DefaultFormat.jpeg) {
        return; // never flatten on fallback
      }
      if (giant &&
          out.isNotEmpty &&
          (f == DefaultFormat.webp || f == DefaultFormat.avif)) {
        return;
      }
      if (!out.contains(f)) out.add(f);
    }

    add(target);
    if (target == DefaultFormat.avif) add(DefaultFormat.heic); // was Auto's
    add(DefaultFormat.webp); // mid fallback (cheap, wide support on Android)
    if (hasAlpha != false) {
      add(DefaultFormat.png); // alpha-safe floor, always available
    } else {
      add(DefaultFormat.jpeg); // opaque floor, always available
      add(DefaultFormat.png); // last resort
    }
    return out;
  }

  /// Gain-map sources: DarkLib reports the outcome; for other engines read
  /// the output back. Presence is not proof its meaning survived (IMG-10).
  static Future<void> _recordGainMap(EncodedImage out) async {
    final outcome = out.hdr;
    if (outcome == HdrOutcome.gainMapKept) return;
    if (outcome == HdrOutcome.gainMapKeepFailed) {
      MediaDiagnostics.record(
        MediaBackend.darklib,
        MediaOperation.encode,
        MediaDiagnosticCode.hdrKeepFailed,
      );
    }
    final after = outcome == null || outcome == HdrOutcome.none
        ? (await DarkLibCore.inspect(out.bytes))?.gainMap
        : Presence.absent;
    if (after == Presence.present) return;
    MediaDiagnostics.record(
      out.backend ?? MediaBackend.imageEncoder,
      MediaOperation.encode,
      after == Presence.absent
          ? MediaDiagnosticCode.hdrToSdr
          : MediaDiagnosticCode.hdrUnverified,
    );
  }

  static Future<EncodedImage?> _tryEncode({
    required Uint8List source,
    required DefaultFormat format,
    required int quality,
    required SourceFacts facts,
    required bool keepMetadata,
    bool keepOriginalTime = true,
    int bitDepth = 0,
    JpegRoute jpegRoute = JpegRoute.platform,
    bool fullFrameAdmitted = true,
    ImageSize? size,
    bool resized = false,
  }) async {
    final hasAlpha = facts.alpha;
    // An SDR rendition of any HDR source; below iOS 17 a gain map's SDR base.
    final toSdr = facts.hasHdr;
    var backend = MediaBackend.androidAvif;
    try {
      if (format == DefaultFormat.avif) {
        // Hardware output is followed by a best-effort metadata transplant.
        // This path still needs independent preservation verification.
        // Android's bitmap/YUV path has no alpha plane and no tone mapper, so
        // it runs only on sources known to be neither transparent nor PQ/HLG.
        // A gain-map AVIF goes to DarkLib, which keeps the map (IMG-10).
        final keepsGainMap =
            facts.gainMap == true &&
            ImageProbe.sniff(source) == SniffedFormat.avif;
        // The hardware encoder takes 8-bit YUV: not for a 10-bit choice.
        final hw =
            hasAlpha == false &&
                facts.directHdr == false &&
                !keepsGainMap &&
                bitDepth != 10
            ? await NativeAvifEncoder.encode(source: source, quality: quality)
            : null;
        if (hw != null && hw.isNotEmpty) {
          final withMetadata = await carryMetadata(
            source,
            hw,
            keepMetadata: keepMetadata,
          );
          if (withMetadata == null || withMetadata.isEmpty) {
            MediaDiagnostics.record(
              MediaBackend.darklib,
              MediaOperation.transplant,
              MediaDiagnosticCode.preservationUnverified,
            );
          }
          return EncodedImage(
            withMetadata == null || withMetadata.isEmpty ? hw : withMetadata,
            format,
            backend: backend,
          );
        }

        // DarkLib software AVIF. Preservation limitations remain in phase B.
        backend = MediaBackend.darklib;
        final dark = await DarkLibCore.transcode(
          source,
          format: DarkLibFormat.avif,
          quality: quality,
          keepMetadata: keepMetadata,
          maxEdge: 0,
          bitDepth: bitDepth,
        );
        if (dark != null) {
          return EncodedImage(
            dark.bytes,
            format,
            backend: backend,
            hdr: dark.hdr,
          );
        }

        // Platform decode bridge for sources DarkLib cannot decode directly.
        // PNG encoding does not prove preservation of source HDR or colour.
        final baked = await NativeImageEncoder.bakeUpright(
          source: source,
          keepMetadata: keepMetadata,
          keepOriginalTime: keepOriginalTime,
          toSdr: toSdr,
        );
        if (baked != null && baked.isNotEmpty) {
          final bridged = await DarkLibCore.transcode(
            baked,
            format: DarkLibFormat.avif,
            quality: quality,
            keepMetadata: keepMetadata,
            maxEdge: 0,
            bitDepth: bitDepth,
          );
          if (bridged != null) {
            return EncodedImage(
              bridged.bytes,
              format,
              backend: backend,
              hdr: bridged.hdr,
            );
          }
        }

        // Lower quantizer = higher quality. Map 0–100 → ~[55..12].
        final maxQ = (63 - quality * 0.5).round().clamp(12, 55);
        final minQ = (maxQ - 12).clamp(0, maxQ);
        // Transitional software fallback; its EXIF handling is limited.
        final input = baked ?? source;
        backend = MediaBackend.flutterAvif;
        final out = await avif.encodeAvif(
          input,
          minQuantizer: minQ,
          maxQuantizer: maxQ,
          minQuantizerAlpha: minQ,
          maxQuantizerAlpha: maxQ,
          // flutter_avif is SOFTWARE libaom (no hardware path), so encoding is
          // CPU-bound — use more threads + a faster speed to cut the wait.
          maxThreads: 8,
          speed: 8,
          keepExif: baked != null && keepMetadata,
        );
        return _result(out, format, backend);
      }

      // A PNG made here goes to the encoder as a file it reads by rows
      // (IMG-75): on Android its bytes can be larger than the Java heap they
      // would cross the channel into, and on iOS ImageIO held 13 bytes a pixel
      // (2 GB for 158 MP), so a large one goes too, where it is 8-bit.
      final android = NativeImageEncoder.android;
      if (resized &&
          (android ||
              source[_pngDepthAt] == 8 &&
                  facts.width! * facts.height! > _wholeOnIos)) {
        if (format == DefaultFormat.png && android) {
          backend = MediaBackend.darklib;
          final out = keepMetadata
              ? source
              : await DarkLibCore.stripMetadata(source);
          return out == null
              ? null
              : EncodedImage(out, format, backend: backend);
        }
        if (hasAlpha == false &&
            (format == DefaultFormat.jpeg ||
                format == DefaultFormat.heic &&
                    (!android || NativeImageEncoder.androidHeic))) {
          backend = !android
              ? MediaBackend.imageIO
              : format == DefaultFormat.jpeg
              ? MediaBackend.darklibJpeg
              : MediaBackend.androidHeic;
          final path =
              '${(await getTemporaryDirectory()).path}/hayn-bake-'
              '${DateTime.now().microsecondsSinceEpoch}.png';
          try {
            await File(path).writeAsBytes(source);
            final out = await NativeImageEncoder.encodePngFile(
              path,
              format: format,
              quality: quality.clamp(1, 100),
              depth: format != DefaultFormat.heic
                  ? 8
                  : android
                  ? await _androidHeicDepth(bitDepth, facts)
                  : depthFor(bitDepth, facts),
            );
            if (out != null) {
              return EncodedImage(
                await _withMetadata(source, out, keepMetadata, backend),
                format,
                backend: backend,
              );
            }
            if (android) return null;
          } finally {
            await AppTempCleanup.deleteFileIfExists(path);
          }
        }
      }

      final cf = switch (format) {
        DefaultFormat.heic => fic.CompressFormat.heic,
        DefaultFormat.webp => fic.CompressFormat.webp,
        DefaultFormat.png => fic.CompressFormat.png,
        DefaultFormat.jpeg => fic.CompressFormat.jpeg,
        DefaultFormat.avif || DefaultFormat.auto => null,
      };
      if (cf == null) return null;

      // WebP: DarkLib first — it encodes WebP on EVERY platform (the plugin's
      // WebP encode is Android-only, so an iOS WebP request used to silently
      // fall away to another format) and it carries EXIF/XMP/ICC inside the
      // file, which the plugin never did for WebP. A HEIC source fails the
      // direct transcode and goes over the same platform-decode bridge as AVIF
      // (bakeUpright → DarkLib). Android's bridge answers only without
      // metadata; otherwise the plugin below handles HEIC platform-side.
      if (format == DefaultFormat.webp) {
        backend = MediaBackend.darklib;
        final dark = await DarkLibCore.transcode(
          source,
          format: DarkLibFormat.webp,
          quality: quality,
          keepMetadata: keepMetadata,
          maxEdge: 0,
        );
        if (dark != null) {
          return EncodedImage(
            dark.bytes,
            format,
            backend: backend,
            hdr: dark.hdr,
          );
        }
        final baked = await NativeImageEncoder.bakeUpright(
          source: source,
          keepMetadata: keepMetadata,
          keepOriginalTime: keepOriginalTime,
          toSdr: toSdr,
        );
        if (baked != null && baked.isNotEmpty) {
          final bridged = await DarkLibCore.transcode(
            baked,
            format: DarkLibFormat.webp,
            quality: quality,
            keepMetadata: keepMetadata,
            maxEdge: 0,
          );
          if (bridged != null) {
            return EncodedImage(
              bridged.bytes,
              format,
              backend: backend,
              hdr: bridged.hdr,
            );
          }
        }
      }

      // Prefer upright platform pixels for PNG; source preservation remains
      // subject to the colour/HDR limitations in the stabilization plan.
      if (format == DefaultFormat.png) {
        final baked = await NativeImageEncoder.bakeUpright(
          source: source,
          keepMetadata: keepMetadata,
          keepOriginalTime: keepOriginalTime,
          toSdr: toSdr,
        );
        if (baked != null && baked.isNotEmpty) {
          return EncodedImage(
            baked,
            format,
            backend: NativeImageEncoder.bakeBackend,
          );
        }
      }

      // Android HEIC: bands and tiles (RUN-01), at every size since IMG-24.
      // The plugin's HeifWriter took RGB_565 through a GL texture: banding,
      // and a crash in the GPU driver at an odd width (user report
      // 2026-10-09). The source's profile and, on request, its metadata
      // carried by DarkLib. A source that may be transparent also gets the
      // alpha grid, joined by DarkLib (IMG-19, docs/31-HEIC-ALPHA.md).
      if (format == DefaultFormat.heic &&
          NativeImageEncoder.androidHeic &&
          facts.directHdr != true) {
        backend = MediaBackend.androidHeic;
        final alpha = hasAlpha != false;
        // Android's decoder drops the alpha of a HEIC (IMG-15) and an AVIF
        // (AUD-58): such a source goes in as the bridge's upright PNG, its
        // alpha restored and its metadata carried, upright, so no orientation
        // goes in again. Checked here: the output is a HEIC DarkLib cannot
        // decode, so the check after the encode sees the channel only.
        final bridged =
            alpha &&
            const {
              SniffedFormat.heic,
              SniffedFormat.avif,
            }.contains(ImageProbe.sniff(source));
        final baked = bridged
            ? await NativeImageEncoder.bakeUpright(
                source: source,
                keepMetadata: keepMetadata,
                keepOriginalTime: keepOriginalTime,
              )
            : null;
        final input = baked ?? source;
        final lost =
            bridged &&
            hasAlpha == true &&
            (baked == null ||
                !await ImageProbe.keepsAlpha(
                  source: source,
                  output: baked,
                  backend: NativeImageEncoder.bakeBackend,
                  operation: MediaOperation.bake,
                ));
        final tiles = lost || baked != null && baked.isEmpty
            ? null
            : await NativeImageEncoder.encodeHeicTiles(
                source: input,
                quality: quality.clamp(1, 100),
                orientation: baked == null ? facts.orientation : 0,
                depth: await _androidHeicDepth(bitDepth, facts, alpha: alpha),
                alpha: alpha,
              );
        if (tiles != null) {
          return EncodedImage(
            await _withMetadata(input, tiles.bytes, keepMetadata, backend),
            format,
            backend: backend,
          );
        }
      }

      // Android JPEG from a JPEG, streaming (RUN-01 step 6): DarkLib
      // re-encodes it in bands with the stored orientation and the metadata
      // as it is (the EXIF orientation with it); a strip when the user asked.
      // Declined, the encode is admitted again for the platform path.
      if (format == DefaultFormat.jpeg && jpegRoute == JpegRoute.stream) {
        backend = MediaBackend.darklibJpeg;
        var out = isJpeg(source)
            ? await DarkLibCore.jpegReencode(
                source,
                quality: quality.clamp(1, 100),
                size: size,
              )
            : null;
        if (out != null && !keepMetadata) {
          out = await DarkLibCore.stripMetadata(out);
        }
        if (out == null) {
          MediaDiagnostics.record(
            backend,
            MediaOperation.encode,
            MediaDiagnosticCode.formatFallback,
          );
          throw const _StreamDeclined();
        }
        return EncodedImage(out, format, backend: backend);
      }

      // Android JPEG from any other source, or a JPEG the stream declined
      // (IMG-24): 8-bit pixels from the platform decoder and libjpeg-turbo,
      // the source's profile and metadata carried by DarkLib.
      if (format == DefaultFormat.jpeg && NativeImageEncoder.android) {
        backend = MediaBackend.androidJpeg;
        final jpeg = await NativeImageEncoder.encodeJpeg(
          source: source,
          quality: quality,
          toSdr: toSdr,
        );
        if (jpeg != null) {
          return EncodedImage(
            await _withMetadata(source, jpeg, keepMetadata, backend),
            format,
            backend: backend,
          );
        }
      }

      // Never flutter_image_compress on Android: it decodes into RGB_565
      // (IMG-24). What the paths above could not encode fails here.
      if (NativeImageEncoder.android) return null;

      // Prefer our own ImageIO encoder for HEIC/JPEG: it avoids the plugin's
      // "opaque image with AlphaLast" warning and carries real camera metadata
      // (the plugin only did EXIF for JPEG), keeping the orientation TAG (which
      // HEIC/JPEG viewers honour). Native returns null off-iOS / on failure, so
      // the plugin below stays the safety net.
      const nativeFormats = {DefaultFormat.heic, DefaultFormat.jpeg};
      if (nativeFormats.contains(format)) {
        // Move iOS non-gain-map metadata carrying onto DarkLib's canonical
        // metadata model (IMG-26) so Extended XMP, IPTC→XMP and PNG→HEIC EXIF
        // survive instead of being dropped silently by ImageIO. Keep ImageIO's
        // native copy for HDR gain-map photos (preserving Apple/ISO auxiliary
        // gain maps and MakerNotes without shifting JPEG MPF offsets), for
        // keepOriginalTime == false (IMG-12 date stripping lives in Swift), and
        // for keepMetadata == false (ImageIO already embeds the ICC profile).
        final canonicalMeta =
            keepMetadata &&
            keepOriginalTime &&
            facts.gainMap == false &&
            !toSdr;
        final Uint8List? native;
        try {
          native = await NativeImageEncoder.encode(
            source: source,
            format: format == DefaultFormat.heic ? 'heic' : 'jpeg',
            quality: quality.clamp(1, 100),
            keepMetadata: canonicalMeta ? false : keepMetadata,
            keepOriginalTime: keepOriginalTime,
            bakeOrientation: canonicalMeta,
            // Only HEIC honours a forced depth; JPEG is 8-bit anyway.
            bitDepth: format == DefaultFormat.heic ? bitDepth : 0,
            // With metadata, ImageIO copies a gain map next to its base;
            // without it the map is dropped, so decode the SDR rendition.
            toSdr: toSdr && !keepMetadata,
            fullFrame: fullFrameAdmitted,
            size: size,
          );
        } on HeicMetadataPending catch (pending) {
          // The tiles are right; only ImageIO's metadata copy failed. DarkLib
          // writes it into the container without touching the pixels, and the
          // dates go as Swift's copy would have dropped them. If DarkLib
          // cannot either, the encode fails: no redraw, no file without the
          // metadata asked for (G2).
          final carried = await carryMetadata(
            source,
            pending.tiles,
            keepMetadata: true,
          );
          final out = carried == null || keepOriginalTime
              ? carried
              : await DarkLibCore.stripDates(carried);
          MediaDiagnostics.record(
            MediaBackend.imageIO,
            MediaOperation.encode,
            out == null
                ? MediaDiagnosticCode.preservationRejected
                : MediaDiagnosticCode.metadataByDarkLib,
          );
          return out == null
              ? null
              : EncodedImage(out, format, backend: MediaBackend.imageIO);
        }
        if (native != null && native.isNotEmpty) {
          final out = canonicalMeta
              ? await _withMetadata(source, native, true, MediaBackend.imageIO)
              : native;
          return EncodedImage(out, format, backend: MediaBackend.imageIO);
        }
        // The plugin decodes the whole frame, which an admission for the
        // tiles does not cover; nor can it write the 10 bits asked (G2).
        // Nor does it know the size asked.
        if (!fullFrameAdmitted || size != null) return null;
      }

      // Huge bounds = "keep original dimensions": flutter_image_compress
      // scales DOWN to fit them.
      backend = MediaBackend.imageCompress;
      final out = await fic.FlutterImageCompress.compressWithList(
        source,
        format: cf,
        quality: quality.clamp(1, 100),
        minWidth: 1000000,
        minHeight: 1000000,
        keepExif: keepMetadata && _supportsKeepExif(format),
      );
      return _result(out, format, backend);
    } on DarkLibPreservationFailure {
      rethrow;
    } on _StreamDeclined {
      rethrow;
    } on HeicFullFrameNeeded {
      rethrow;
    } catch (_) {
      MediaDiagnostics.record(
        backend,
        MediaOperation.encode,
        MediaDiagnosticCode.exception,
      );
      return null;
    }
  }

  /// Whether [out] has the depth the user chose, 8 or 10, for HEIC or AVIF:
  /// the choice binds (IMG-23), and an engine writes what it is given — iOS
  /// ImageIO wrote an 8-bit HEIC for a 10-bit request (M-08), the transitional
  /// AVIF plugin takes no depth at all. A mismatch is recorded and the output
  /// is not this format's result. "Match" (0) and unread headers pass.
  static Future<bool> _keepsDepth(
    EncodedImage out,
    DefaultFormat format,
    int bitDepth,
  ) async {
    if (bitDepth != 8 && bitDepth != 10) return true;
    if (format != DefaultFormat.heic && format != DefaultFormat.avif) {
      return true;
    }
    final written = (await DarkLibCore.inspect(out.bytes))?.bitDepth ?? 0;
    if (written == 0 || written == bitDepth) return true;
    MediaDiagnostics.record(
      out.backend ?? MediaBackend.imageEncoder,
      MediaOperation.encode,
      MediaDiagnosticCode.depthMismatch,
    );
    return false;
  }

  // Container identity only, not proof of complete decoding or HDR fidelity.
  static bool _matchesFormat(Uint8List bytes, DefaultFormat format) =>
      ImageProbe.sniff(bytes) ==
      switch (format) {
        DefaultFormat.avif => SniffedFormat.avif,
        DefaultFormat.heic => SniffedFormat.heic,
        DefaultFormat.webp => SniffedFormat.webp,
        DefaultFormat.png => SniffedFormat.png,
        DefaultFormat.jpeg => SniffedFormat.jpeg,
        DefaultFormat.auto => SniffedFormat.unknown,
      };

  static EncodedImage? _result(
    Uint8List bytes,
    DefaultFormat format,
    MediaBackend backend,
  ) {
    if (bytes.isEmpty) {
      MediaDiagnostics.record(
        backend,
        MediaOperation.encode,
        MediaDiagnosticCode.emptyOutput,
      );
      return null;
    }
    return EncodedImage(bytes, format, backend: backend);
  }

  /// [carryMetadata] onto a platform encoder's output; when DarkLib fails,
  /// the output as it is, with a diagnostic (as for hardware AVIF).
  static Future<Uint8List> _withMetadata(
    Uint8List source,
    Uint8List out,
    bool keepMetadata,
    MediaBackend backend,
  ) async {
    final carried = await carryMetadata(
      source,
      out,
      keepMetadata: keepMetadata,
    );
    if (carried != null && carried.isNotEmpty) return carried;
    MediaDiagnostics.record(
      MediaBackend.darklib,
      MediaOperation.transplant,
      MediaDiagnosticCode.preservationUnverified,
    );
    return out;
  }

  /// The depth an encode writes for the user's [chosen] one (IMG-23): 8 or
  /// 10 as chosen, and "match" (0) the depth of the image the user picked
  /// (user decision 2026-10-09): 10 for a deeper source, 8 otherwise and
  /// when the header does not say. Before, "match" was the engine's own
  /// default: AVIF 10 from DarkLib whatever the source, 8 from the AV1
  /// hardware.
  static int depthFor(int chosen, SourceFacts facts) =>
      chosen == 8 || chosen == 10
      ? chosen
      : ((facts.bitDepth ?? 8) > 8 ? 10 : 8);

  /// The HEIC depth on Android: [depthFor]. 10 needs HEVC Main10; a device
  /// without it writes 8, recorded (the picker offers 10 only where it
  /// exists, so this is a "match" of a deep source).
  static Future<int> _androidHeicDepth(
    int bitDepth,
    SourceFacts facts, {
    bool alpha = false,
  }) async {
    final want = depthFor(bitDepth, facts);
    // The alpha grid is 8 bits, and a 10-bit band keeps only 2 of alpha.
    if (want == 8 || (!alpha && await NativeImageEncoder.heicTenBit())) {
      return want;
    }
    MediaDiagnostics.record(
      MediaBackend.androidHeic,
      MediaOperation.encode,
      MediaDiagnosticCode.depthReduced,
    );
    return 8;
  }

  /// The plugin can request JPEG EXIF copying. This is not a full metadata,
  /// orientation, colour or HDR preservation contract.
  static bool _supportsKeepExif(DefaultFormat f) => f == DefaultFormat.jpeg;

  /// The source's metadata onto [target]: all of it, or with [keepMetadata]
  /// off only the colour profile. It says what the pixel values mean, so
  /// dropping it recolours a P3 image as sRGB (IMG-08); DarkLib's strip keeps
  /// it and removes EXIF/XMP/IPTC. Set [keepSourceProfile] to false after
  /// converting the pixels to another colour space. Null when either step failed.
  static Future<Uint8List?> carryMetadata(
    Uint8List source,
    Uint8List target, {
    required bool keepMetadata,
    bool keepSourceProfile = true,
  }) async {
    final carried = await DarkLibCore.transplantMetadata(
      source: source,
      target: target,
      keepSourceProfile: keepSourceProfile,
    );
    if (carried == null || carried.isEmpty || keepMetadata) return carried;
    return DarkLibCore.stripMetadata(carried);
  }
}

class ImageEncodingFailure implements Exception {
  ImageEncodingFailure(this.requestedFormat, List<MediaDiagnostic> diagnostics)
    : diagnostics = List.unmodifiable(diagnostics);
  final DefaultFormat requestedFormat;
  final List<MediaDiagnostic> diagnostics;

  @override
  String toString() => 'No image encoder succeeded for ${requestedFormat.name}';
}

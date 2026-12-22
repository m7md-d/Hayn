import 'dart:async';
import 'dart:collection';
import 'dart:developer' as developer;

enum MediaBackend {
  taskRunner,
  imageEncoder,
  ffmpeg,
  imageIO,
  androidAvif,
  androidDecoder,
  androidHeic,
  androidJpeg,
  androidRegion,
  darklib,

  /// DarkLib's streaming JPEG re-encode of a JPEG source (RUN-01 step 6).
  darklibJpeg,
  flutterAvif,
  imageCompress,
  gallery,

  /// Fallin Soft on Core ML (iOS) or the LiteRT GPU (Android), docs/28.
  upscaleModel,

  /// The platform's video encoder: Media3 (Android), AVAssetWriter (iOS).
  videoEncoder,
}

enum MediaOperation {
  initialize,
  probe,
  encode,
  bake,
  strip,
  transplant,
  task,
  cancel,
  cleanup,
  save,

  /// Reading an asset's bytes from the gallery.
  read,
  thumbnail,
  display,

  /// One upscale tile through the model.
  upscale,
}

enum MediaDiagnosticCode {
  unavailable,
  videoAccessDenied,
  videoDownload,
  videoPhotosUnavailable,
  videoFileRead,
  videoSourceChanged,
  videoEncoderUnavailable,
  videoCompressionSettings,
  exception,
  emptyOutput,
  formatFallback,
  preservationUnverified,
  preservationRejected,
  outputFormatMismatch,
  alphaUnverified,
  alphaLost,

  /// JPEG was chosen for a transparent (or unknown) source: composited onto
  /// white by the user's choice (2026-09-29); the user is not warned.
  alphaFlattened,

  /// The viewer's tools waited past their deadline for the asset's facts;
  /// the bar ignored taps all that time (UI-45).
  toolsLate,

  /// HDR policy outcomes (user decision 2026-09-28): the saved file is a
  /// correct SDR rendition; the user is not warned.
  hdrToSdr,

  /// The HDR-keeping path failed and the SDR base was saved instead.
  hdrKeepFailed,

  /// PQ/HLG source with no platform tone mapper: refused before any engine.
  hdrToneMapUnavailable,

  /// The source's picture data is damaged: refused before ImageIO, which
  /// would answer with a black picture (IMG-55).
  damagedSource,

  /// The source's HDR facts could not be established.
  hdrUnverified,
  incompleteBatch,
  missingResult,

  /// The source's header claims more pixels than the engine decodes; refused
  /// before any pixel buffer (RUN-01).
  tooLarge,
  insufficientMemory,

  /// An engine whose peak depends on content took more than its estimate;
  /// the gate raised it while it ran (ANIM-12).
  estimateExceeded,
  depthReduced,

  /// An output whose depth is not the 8 or 10 the user chose (IMG-23): not
  /// taken as that format's result.
  depthMismatch,

  /// A valid source the engine's path does not take (a progressive or CMYK
  /// JPEG for the streaming re-encode): another path takes it.
  unsupportedSource,

  /// A kind of the source's metadata the output's container could not take
  /// (a JPEG segment past 64 KB, IPTC outside JPEG): the rest was carried
  /// (RV-04).
  metadataDropped,

  /// ImageIO refused to copy the metadata onto the HEIC tiles; DarkLib wrote
  /// it instead, the pixels untouched (G2).
  metadataByDarkLib,

  /// An in-place output that did not read back at the expected size or did
  /// not decode: refused before the original was touched (EDIT-02).
  verificationFailed,

  /// The encoder took no picture as small as planned and wrote the smallest
  /// it takes, at the planned shape; kept (VID-51, user decision 2026-12-22).
  encoderResized,

  /// An in-place edit the platform cannot take for this asset (a Live Photo,
  /// HEIC before iOS 17): saved as a new copy instead (EDIT-06/07).
  inPlaceUnsupported,

  /// "Replace original" kept the original: the new encode was not smaller
  /// (EDIT-15).
  notSmaller,

  /// "Replace original" left a photo as it was: a Live Photo or Motion Photo
  /// whose video a still would drop (EDIT-15).
  replaceSkipped,

  /// This Android device recorded a HEIF's prefixed little-endian EXIF with
  /// wrong dimensions: that photo was rewritten with its Exif item at offset
  /// 0, and later ones are written so (EDIT-16).
  exifFormAdjusted,
}

/// Codes only: never retain media, paths, asset IDs, metadata or raw exceptions.
class MediaDiagnostic {
  MediaDiagnostic(this.backend, this.operation, this.code)
    : timestamp = DateTime.now().toUtc();

  final DateTime timestamp;
  final MediaBackend backend;
  final MediaOperation operation;
  final MediaDiagnosticCode code;

  @override
  String toString() => '${backend.name}.${operation.name}.${code.name}';
}

class MediaDiagnosticTrace {
  final _events = ListQueue<MediaDiagnostic>();
  List<MediaDiagnostic> get events => List.unmodifiable(_events);

  void _add(MediaDiagnostic event) {
    if (_events.length == MediaDiagnostics.capacity) _events.removeFirst();
    _events.add(event);
  }
}

/// Bounded, in-memory diagnostics in debug AND release. No disk or network I/O.
abstract final class MediaDiagnostics {
  static const capacity = 100;
  static final _history = MediaDiagnosticTrace();
  static final _zoneKey = Object();

  static List<MediaDiagnostic> get recent => _history.events;

  /// Each asynchronous operation owns its trace, even when encodes overlap.
  static Future<T> trace<T>(Future<T> Function(MediaDiagnosticTrace) body) {
    final trace = MediaDiagnosticTrace();
    return runZoned(() => body(trace), zoneValues: {_zoneKey: trace});
  }

  static void record(
    MediaBackend backend,
    MediaOperation operation,
    MediaDiagnosticCode code,
  ) {
    final event = MediaDiagnostic(backend, operation, code);
    _history._add(event);
    (Zone.current[_zoneKey] as MediaDiagnosticTrace?)?._add(event);
    developer.log(event.toString(), name: 'hayn.media', level: 900);
  }
}

import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../../../core/capabilities/format_capabilities.dart';
import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/heavy_work.dart';
import '../../../core/storage/app_temp_cleanup.dart';
import '../../settings/providers/preferences_providers.dart';
import '../domain/image_format_policy.dart';
import 'image_encoder.dart';
import 'image_probe.dart';
import 'native_image_encoder.dart';
import 'source_facts.dart';

// The upscale of a photo above the limit, when the user turned the limit off
// (IMG-75, docs/28): the enlarged picture stays in a PNG file, written and read
// a few rows at a time, because at 48 MP it is already 265 MB as a PNG and
// 770 MB as pixels. Photos under the limit never come here.

/// An enlarged photo in its temporary PNG file: opaque, upright, 8-bit SDR.
/// Whoever holds it deletes it.
class LargeUpscale {
  const LargeUpscale(this.png, this.width, this.height);

  final File png;
  final int width;
  final int height;

  SourceFacts get facts =>
      SourceFacts.sdr(alpha: false, width: width, height: height);

  static Future<File> newFile() async {
    final dir = await AppTempCleanup.temporaryDirectory();
    final name = 'hayn-upscale-${DateTime.now().microsecondsSinceEpoch}.png';
    return File('${dir.path}/$name');
  }

  /// The size is the file's own, from its header.
  static Future<LargeUpscale> read(File png) async {
    final file = await png.open();
    try {
      final header = ByteData.sublistView(await file.read(24));
      return LargeUpscale(png, header.getUint32(16), header.getUint32(20));
    } finally {
      await file.close();
    }
  }

  Future<void> delete() => AppTempCleanup.deleteFileIfExists(png.path);

  /// Encodes to HEIC or JPEG, the formats a giant image gets (RUN-01), without
  /// decoding the PNG whole. No metadata is on the result yet.
  Future<EncodedImage> encode({
    required DefaultFormat format,
    required int quality,
    required int bitDepth,
    required FormatCapabilities caps,
    HeavyWorkTicket? ticket,
  }) => MediaDiagnostics.trace((trace) async {
    final target = ImageFormatPolicy.resolve(
      choice: format,
      hasAlpha: false,
      caps: caps,
      giant: true,
    ).format;
    final depth = ImageEncoder.depthFor(bitDepth, facts);
    void record(MediaDiagnosticCode code) => MediaDiagnostics.record(
      MediaBackend.imageEncoder,
      MediaOperation.encode,
      code,
    );
    try {
      return await HeavyWork.instance.run(
        ticket: ticket,
        // A row of tiles, and the output twice: two codings of the JPEG, or
        // the HEIC and its copy.
        estimateBytes: (128 << 20) + width * height ~/ 2,
        body: () async {
          for (final to in {
            target,
            if (format == DefaultFormat.auto) DefaultFormat.jpeg,
          }) {
            if (to != target) record(MediaDiagnosticCode.formatFallback);
            final bytes = await NativeImageEncoder.encodePngFile(
              png.path,
              format: to,
              quality: quality,
              depth: depth,
            );
            if (bytes == null) continue;
            final written = await DarkLibCore.inspect(bytes);
            final expected = to == DefaultFormat.heic
                ? SniffedFormat.heic
                : SniffedFormat.jpeg;
            if (ImageProbe.sniff(bytes) != expected ||
                written?.width != width ||
                written?.height != height) {
              record(MediaDiagnosticCode.outputFormatMismatch);
              continue;
            }
            if (to == DefaultFormat.heic && written?.bitDepth != depth) {
              record(MediaDiagnosticCode.depthMismatch);
              continue;
            }
            return EncodedImage(
              bytes,
              to,
              requestedFormat: target,
              diagnostics: trace.events,
            );
          }
          throw ImageEncodingFailure(target, trace.events);
        },
      );
    } on InsufficientMemory {
      record(MediaDiagnosticCode.insufficientMemory);
      throw ImageEncodingFailure(target, trace.events);
    }
  });
}

/// The time left from the pace of the last tiles on this phone, which slows as
/// it warms up: an average from the start would promise too little.
class TilePace {
  TilePace({@visibleForTesting Duration Function()? clock})
    : _clock = clock ?? _stopwatch();

  static Duration Function() _stopwatch() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  static const _tiles = 24;

  final Duration Function() _clock;
  final _ends = Queue<Duration>();

  /// Called as each tile ends; null until the pace is known. The first tile's
  /// own time is not counted: the model loads in it.
  Duration? left(int done, int total) {
    if (done < 1) return null;
    _ends.addLast(_clock());
    if (_ends.length > _tiles + 1) _ends.removeFirst();
    final timed = _ends.length - 1;
    if (timed < 3) return null;
    return (_ends.last - _ends.first) * ((total - done) / timed);
  }
}

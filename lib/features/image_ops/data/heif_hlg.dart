import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../video_ops/data/ffmpeg_runner.dart';

/// Android's software fallback when the platform cannot decode HLG HEIC.
/// DarkLib extracts and lays out the HEIF items. The bundled FFmpeg decoder
/// tone maps the Main10 samples before quantizing them to RGB8.
abstract final class HeifHlg {
  static Future<Uint8List?> decodeSdr(Uint8List source, int maxEdge) async {
    final plan = await DarkLibCore.heifHlgStream(source);
    if (plan == null) return null;
    final cache = await getTemporaryDirectory();
    final dir = await cache.createTemp('hayn-hlg-');
    final input = File('${dir.path}/items.hevc');
    final output = File('${dir.path}/sdr.ppm');
    try {
      await input.writeAsBytes(plan.hevc);
      final run = await FfmpegRunner.run([
        '-hide_banner',
        '-nostdin',
        '-xerror',
        '-threads',
        '2',
        '-filter_threads',
        '2',
        '-max_pixels',
        '${plan.framePixels}',
        '-f',
        'hevc',
        '-i',
        input.path,
        '-frames:v',
        '${plan.frames}',
        '-fps_mode',
        'passthrough',
        '-vf',
        'setparams=color_primaries=bt2020:color_trc=arib-std-b67,'
            'scale=out_primaries=bt709:out_transfer=iec61966-2-1:intent=perceptual,'
            'format=rgb24',
        '-c:v',
        'ppm',
        '-f',
        'image2pipe',
        output.path,
      ]);
      if (!await run.success) return null;
      return await DarkLibCore.heifAssembleSdr(source, output.path, maxEdge);
    } finally {
      try {
        await dir.delete(recursive: true);
      } on FileSystemException {
        MediaDiagnostics.record(
          MediaBackend.ffmpeg,
          MediaOperation.bake,
          MediaDiagnosticCode.exception,
        );
      }
    }
  }
}

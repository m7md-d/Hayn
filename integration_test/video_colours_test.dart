import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

// AUD-63: a video that names no colour matrix is read as players read it,
// BT.709 above SD and BT.601 up to it. The videos are made here.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final (size, matrix) in [('1280x720', 'bt709'), ('640x360', 'bt601')]) {
    testWidgets('a frame of an unnamed $size video has its colour', (_) async {
      final dir = await (await getTemporaryDirectory()).createTemp('colours-');
      addTearDown(() => dir.delete(recursive: true));
      final video = '${dir.path}/video.mp4';
      final made = await FfmpegRunner.run([
        ...['-f', 'lavfi', '-i', 'color=c=0x28B43C:s=$size:d=1,format=rgb24'],
        '-vf',
        'scale=out_color_matrix=$matrix:out_range=tv,format=yuv420p,'
            'setparams=colorspace=unknown:color_primaries=unknown'
            ':color_trc=unknown',
        ...['-c:v', 'mpeg4', '-q:v', '2', video],
      ]);
      expect(await made.success, isTrue);
      final png = await FfmpegRunner.videoStill(video, timestampUs: 0);
      final pixel = img.decodePng(png)!.getPixel(100, 100);
      expect(pixel.r, closeTo(40, 3));
      expect(pixel.g, closeTo(180, 3));
      expect(pixel.b, closeTo(60, 3));
    });
  }
}

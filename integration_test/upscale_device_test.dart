import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/image_ops/data/image_upscale_task.dart';
import 'package:hayn/features/image_ops/data/image_upscaler.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/src/rust/engine/inspect.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

// Upscale on a phone (UI-35, UI-36, T-23): the accelerator's tile against
// ONNX Runtime's on the Mac (tile_608_*.bin from
// tool/upscale/convert_fallin.py), time by size, and HDR sources (HLG HEIC,
// PQ AVIF, gain-map JPEG) through the whole task. Profile mode: Rust is
// unoptimized in debug. The HDR sources and their results stay in the
// phone's gallery (hayn-upscale-*).
const _fixturesUrl = String.fromEnvironment('HAYN_FIXTURES');

Future<Uint8List> _fixture(String name) async {
  if (_fixturesUrl.isEmpty) {
    final docs = await getApplicationDocumentsDirectory();
    return File('${docs.path}/preservation-fixtures/$name').readAsBytes();
  }
  final client = HttpClient();
  try {
    final res = await (await client.getUrl(
      Uri.parse('$_fixturesUrl/$name'),
    )).close();
    expect(res.statusCode, HttpStatus.ok, reason: name);
    final b = BytesBuilder(copy: false);
    await for (final chunk in res) {
      b.add(chunk);
    }
    return b.takeBytes();
  } finally {
    client.close();
  }
}

Uint8List _png(int w, int h) {
  final image = img.Image(width: w, height: h);
  for (final p in image) {
    final v = (p.x * 7) ^ (p.y * 13);
    p.setRgb(v & 0xff, (p.x + p.y) & 0xff, ((p.x * p.y) >> 3) & 0xff);
  }
  return img.encodePng(image, level: 1);
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('upscale on the phone: time by size and HDR sources', (
    tester,
  ) async {
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    expect(await DarkLibCore.ensureReady(), isTrue);
    final report = <String, Object>{
      'platform': Platform.operatingSystem,
      'os': Platform.operatingSystemVersion,
      'cpus': Platform.numberOfProcessors,
    };
    await tester.runAsync(() async {
      // One real-photo tile against ONNX Runtime (FP32 on the Mac): FP16 on
      // the accelerator stays within a few 8-bit steps.
      const channel = MethodChannel('hayn/upscale');
      final tile = await _fixture('tile_608_rgb.bin');
      final reference = await _fixture('tile_608_onnxruntime_rgb.bin');
      var watch = Stopwatch()..start();
      final first = (await channel.invokeMethod<Uint8List>('run', tile))!;
      final firstMs = watch.elapsedMilliseconds;
      watch = Stopwatch()..start();
      final enlarged = (await channel.invokeMethod<Uint8List>('run', tile))!;
      final steadyMs = watch.elapsedMilliseconds;
      await channel.invokeMethod<void>('release');
      expect(enlarged, first, reason: 'the same tile twice');
      expect(enlarged.length, reference.length);
      var squares = 0.0;
      var worst = 0;
      for (var i = 0; i < enlarged.length; i++) {
        final d = (enlarged[i] - reference[i]).abs();
        squares += d * d;
        worst = math.max(worst, d);
      }
      final mse = squares / enlarged.length;
      final psnr = mse == 0 ? 99.0 : 10 * math.log(255 * 255 / mse) / math.ln10;
      report['tile'] =
          'PSNR ${psnr.toStringAsFixed(1)} dB, max ${worst}/255, '
          'first $firstMs ms (with load), then $steadyMs ms';
      // ignore: avoid_print
      print('UPSCALE_TILE ${report['tile']}');
      expect(psnr, greaterThan(50), reason: '${report['tile']}');
      expect(worst, lessThanOrEqualTo(8), reason: '${report['tile']}');

      final hdr = <String, String>{};
      for (final (name, file, ext) in [
        ('HLG HEIC', 'apple_heic_hlg.heic', 'heic'),
        ('PQ AVIF', 'seine_hdr_rec2020.avif', 'avif'),
        ('gain-map JPEG', 'apple_gainmap_new.jpg', 'jpg'),
      ]) {
        final asset = await PhotoManager.editor.saveImage(
          await _fixture(file),
          filename: 'hayn-upscale-${name.replaceAll(' ', '-')}.$ext',
        );
        final task = ImageUpscaleTask(
          sourceAssetId: asset.id,
          format: DefaultFormat.png,
        );
        final watch = Stopwatch()..start();
        try {
          expect((await task.run().toList()).last, isA<TaskSucceeded>());
        } catch (error) {
          hdr[name] = 'failed: $error';
          continue;
        }
        final saved = await AssetEntity.fromId(task.outputAssetIds.single);
        final out = (await saved!.originBytes)!;
        final facts = (await DarkLibCore.inspect(out))!;
        final png = img.decodePng(out)!;
        final (w, h) = (asset.orientatedWidth, asset.orientatedHeight);
        final sdr =
            facts.transfer != Transfer.pq &&
            facts.transfer != Transfer.hlg &&
            facts.gainMap != Presence.present &&
            png.bitsPerChannel == 8 &&
            png.width == w * 2 &&
            png.height == h * 2;
        hdr[name] =
            '${sdr ? 'ok' : 'WRONG'} ${w}x$h -> ${png.width}x${png.height} '
            '${png.bitsPerChannel}-bit ${facts.transfer.name} '
            '${watch.elapsedMilliseconds} ms';
      }
      report['hdr'] = hdr;

      final times = <String, String>{};
      for (final (w, h) in [
        (512, 512),
        (1024, 768),
        (1795, 1170),
        (2048, 1536),
        (4032, 3024),
      ]) {
        final source = _png(w, h);
        var tiles = 0;
        final watch = Stopwatch()..start();
        final png = await ImageUpscaler().run(
          source: source,
          onProgress: (_, total) => tiles = total,
        );
        final ms = watch.elapsedMilliseconds;
        expect(png, isNotNull);
        times['${w}x$h'] =
            '${(ms / 1000).toStringAsFixed(1)} s, $tiles tiles, '
            '${(ms / tiles).round()} ms/tile';
        // ignore: avoid_print
        print('UPSCALE_TIME ${w}x$h ${times['${w}x$h']}');
      }
      report['times'] = times;
    });
    binding.reportData = report;
    // ignore: avoid_print
    print('UPSCALE_DEVICE $report');
  }, timeout: const Timeout(Duration(minutes: 40)));
}

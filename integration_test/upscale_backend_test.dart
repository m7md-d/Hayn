import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/image_ops/data/image_upscaler.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';

Future<Uint8List> _fixture(String name) async {
  const base = String.fromEnvironment('HAYN_FIXTURES');
  final client = HttpClient();
  try {
    final response = await (await client.getUrl(
      Uri.parse('$base/$name'),
    )).close();
    expect(response.statusCode, HttpStatus.ok);
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  } finally {
    client.close();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('upscale backend matches the reference and releases on cancel', (
    tester,
  ) async {
    await tester.runAsync(() async {
      expect(await DarkLibCore.ensureReady(), isTrue);
      final tile = await _fixture('tile_608_rgb.bin');
      final reference = await _fixture('tile_608_onnxruntime_rgb.bin');
      const channel = MethodChannel('hayn/upscale');
      try {
        final first = (await channel.invokeMethod<Uint8List>('run', tile))!;
        expect(first.length, reference.length);
        expect(await channel.invokeMethod<Uint8List>('run', tile), first);
        var squaredError = 0;
        var maxError = 0;
        for (var i = 0; i < first.length; i++) {
          final error = (first[i] - reference[i]).abs();
          squaredError += error * error;
          maxError = math.max(maxError, error);
        }
        final psnr = squaredError == 0
            ? double.infinity
            : 10 *
                  math.log(255 * 255 * first.length / squaredError) /
                  math.ln10;
        expect(psnr, greaterThan(50));
        expect(maxError, lessThanOrEqualTo(8));
      } finally {
        await channel.invokeMethod<void>('release');
      }

      final image = img.Image(width: 550, height: 53);
      for (final pixel in image) {
        pixel.setRgb(pixel.x % 256, pixel.y * 4, (pixel.x + pixel.y) % 256);
      }
      final source = img.encodePng(image);
      final cancelled = ImageUpscaler();
      Future<Uint8List?>? next;
      final progress = <int>[];
      expect(
        await cancelled.run(
          source: source,
          onProgress: (done, total) {
            expect(total, 2);
            progress.add(done);
            if (done == 0) {
              next = ImageUpscaler().run(
                source: source,
                onProgress: (done, _) => progress.add(10 + done),
              );
            }
            if (done == 1) cancelled.cancel();
          },
        ),
        isNull,
      );
      final complete = await next!;
      expect(progress, [0, 1, 10, 11, 12]);
      final decoded = img.decodePng(complete!);
      expect((decoded?.width, decoded?.height), (1100, 106));
    });
  }, timeout: const Timeout(Duration(minutes: 3)));
}

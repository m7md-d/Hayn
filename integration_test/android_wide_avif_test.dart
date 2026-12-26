import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/image_probe.dart';
import 'package:hayn/features/image_ops/data/platform_pixels.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';

// IMG-91: the Galaxy S25 Edge's AV1 decoder refuses an AVIF of one picture
// wider or taller than 4096, so it became neither a HEIC nor a JPEG. Nothing
// is saved on the phone.
//   HAYN_TEST_TARGET=integration_test/android_wide_avif_test.dart \
//   tool/test_android_device.sh <serial>

/// Upright, 8 bits: [size], and the pixel at each end.
Future<((int, int), List<int>, List<int>)> _seen(Uint8List bytes) async {
  final shown = await PlatformPixels.forDisplay(bytes, maxEdge: 0);
  final codec = await ui.instantiateImageCodec(shown);
  final image = (await codec.getNextFrame()).image;
  final data = (await image.toByteData())!.buffer.asUint8List();
  final size = (image.width, image.height);
  List<int> at(int x, int y) =>
      data.sublist((y * size.$1 + x) * 4).sublist(0, 3);
  final ends = (at(8, 8), at(size.$1 - 8, size.$2 - 8));
  image.dispose();
  codec.dispose();
  return (size, ends.$1, ends.$2);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final (width, height) in [(4608, 96), (96, 4608), (1600, 1200)]) {
    testWidgets('AVIF of $width×$height to HEIC, JPEG and the screen', (
      tester,
    ) async {
      await tester.runAsync(() async {
        expect(Platform.isAndroid, isTrue);
        final picture = img.Image(width: width, height: height);
        for (final p in picture) {
          final first = p.x * height + p.y * width < width * height;
          first ? p.setRgb(200, 60, 40) : p.setRgb(40, 90, 200);
        }
        final avif = (await DarkLibCore.transcode(
          Uint8List.fromList(img.encodePng(picture)),
          format: DarkLibFormat.avif,
          quality: 90,
          bitDepth: 10,
        ))!.bytes;
        final facts = await SourceInspector.inspect(avif);
        expect(
          (facts.width, facts.height, facts.bitDepth),
          (width, height, 10),
        );

        void same(((int, int), List<int>, List<int>) seen, String of) {
          expect(seen.$1, (width, height), reason: of);
          for (final (got, want) in [
            (seen.$2, [200, 60, 40]),
            (seen.$3, [40, 90, 200]),
          ]) {
            for (var c = 0; c < 3; c++) {
              expect(got[c], closeTo(want[c], 10), reason: '$of $got');
            }
          }
        }

        same(await _seen(avif), 'shown');
        for (final to in [DefaultFormat.heic, DefaultFormat.jpeg]) {
          final out = await ImageEncoder.encode(
            source: avif,
            target: to,
            quality: 90,
            facts: facts,
            keepMetadata: true,
          );
          expect(out.format, to);
          expect(ImageProbe.sniff(out.bytes).name, to.name);
          debugPrintSynchronously(
            '$width×$height ${to.name}: ${out.bytes.length} bytes, '
            '${out.diagnostics}',
          );
          same(await _seen(out.bytes), to.name);
        }
      });
    });
  }
}

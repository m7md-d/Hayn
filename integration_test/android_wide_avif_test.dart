import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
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
// wider or taller than 4096, so it became neither a HEIC nor a JPEG. IMG-94:
// DarkLib writes such an image in cells, which that decoder takes. IMG-95: on a
// phone with no AV1 in hardware, as the emulator, past 2048 already: all that
// Google's software decoder takes. Nothing is saved on the phone.
//   HAYN_TEST_TARGET=integration_test/android_wide_avif_test.dart \
//   tool/test_android_device.sh <serial>

/// One picture each, 10 bits, by `avifenc -q 80 -d 10 -y 444`: the colours of
/// [main]'s pictures, half and half along the long side.
const _onePicture = {
  (4608, 96):
      'AAAAIGZ0eXBhdmlmAAAAAGF2aWZtaWYxbWlhZk1BMUEAAADrbWV0YQAAAAAAAAAhaGRscg'
      'AAAAAAAAAAcGljdAAAAAAAAAAAAAAAAAAAAAAOcGl0bQAAAAAAAQAAAB5pbG9jAAAAAEQA'
      'AAEAAQAAAAEAAAETAAAAhAAAAChpaW5mAAAAAAABAAAAGmluZmUCAAAAAAEAAGF2MDFDb2'
      'xvcgAAAABqaXBycAAAAEtpcGNvAAAAFGlzcGUAAAAAAAASAAAAAGAAAAAQcGl4aQAAAAAD'
      'CgoKAAAADGF2MUOBJUAAAAAAE2NvbHJuY2x4AAEADQAGgAAAABdpcG1hAAAAAAAAAAEAAQ'
      'QBAoMEAAAAjG1kYXQSAAoKOXGj/328BDQaQDJ0EB4TGTQAB4QAAAAIADJMYrwf5uCxaIAX'
      'dmYkL5hDlhCw6n/d5fU1Tcuru5540X6zYujLRiiW+vlLxDlTpeVmemBMYrwf5qaelxQTF8'
      'TdSrtNlgMtGVvd5fU1Tcuru5540X6zYujLRiiW+vlLxDlTpeVmemA=',
  (96, 4608):
      'AAAAIGZ0eXBhdmlmAAAAAGF2aWZtaWYxbWlhZk1BMUEAAADrbWV0YQAAAAAAAAAhaGRscg'
      'AAAAAAAAAAcGljdAAAAAAAAAAAAAAAAAAAAAAOcGl0bQAAAAAAAQAAAB5pbG9jAAAAAEQA'
      'AAEAAQAAAAEAAAETAAAAggAAAChpaW5mAAAAAAABAAAAGmluZmUCAAAAAAEAAGF2MDFDb2'
      'xvcgAAAABqaXBycAAAAEtpcGNvAAAAFGlzcGUAAAAAAAAAYAAAEgAAAAAQcGl4aQAAAAAD'
      'CgoKAAAADGF2MUOBMEAAAAAAE2NvbHJuY2x4AAEADQAGgAAAABdpcG1hAAAAAAAAAAEAAQ'
      'QBAoMEAAAAim1kYXQSAAoKPBsvx/28BDQaQDJyFA8JjJoAA8IAAAAEADFMYrwf5uCxaIAX'
      'dmYkL5hEOMp8Edh17f+1XWRF35zdW+KlYq5BNTCibQZblMVX4YfJoExivB/mpp6XFBMXxN'
      '1Ku05XCXTdYjgjwP9bP5DRWel6iKZRGr5kY6JtBluUxVfhh8mg',
};

/// Decoded by the system alone, as another app shows it.
Future<(int, int)?> _bySystem(Uint8List avif) async {
  try {
    final codec = await ui.instantiateImageCodec(avif);
    final image = (await codec.getNextFrame()).image;
    final size = (image.width, image.height);
    image.dispose();
    codec.dispose();
    return size;
  } catch (_) {
    return null;
  }
}

Future<Uint8List> _written(img.Image picture) async =>
    (await DarkLibCore.transcode(
      Uint8List.fromList(img.encodePng(picture)),
      format: DarkLibFormat.avif,
      quality: 90,
      bitDepth: 10,
    ))!.bytes;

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

  // A screenshot, photos of 9 and 12 megapixels, and each side of the limit.
  for (final (width, height) in [
    (1170, 2532),
    (4080, 2295),
    (3024, 4032),
    (2048, 2048),
    (2056, 1536),
  ]) {
    for (final depth in [8, 10]) {
      testWidgets('the system opens our AVIF of $width×$height at $depth bits '
          '(IMG-95)', (tester) async {
        await tester.runAsync(() async {
          final picture = img.Image(width: width, height: height);
          for (final p in picture) {
            p.setRgb(
              p.x * 255 ~/ width,
              p.y * 255 ~/ height,
              (p.x ^ p.y) & 255,
            );
          }
          final avif = await DarkLibCore.transcode(
            Uint8List.fromList(img.encodePng(picture, level: 1)),
            format: DarkLibFormat.avif,
            quality: 80,
            bitDepth: depth,
          );
          expect(await _bySystem(avif!.bytes), (width, height));
          // A phone that has it gets one picture, as ever.
          final hardware = await const MethodChannel(
            'hayn/metadata',
          ).invokeMethod<bool>('av1InHardware');
          final cells = latin1.decode(avif.bytes).contains('grid');
          debugPrintSynchronously('hardware $hardware, cells $cells');
          expect(cells, !hardware! && (width > 2048 || height > 2048));
        });
      });
    }
  }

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
        final written = await _written(picture);
        expect(await _bySystem(written), (width, height), reason: 'IMG-94');
        final one = _onePicture[(width, height)];
        final avif = one == null ? written : base64Decode(one);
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

        same(await _seen(written), 'written');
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

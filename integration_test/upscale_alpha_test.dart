import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/image_ops/data/image_upscaler.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';

// Transparency through the real model (IMG-53). It reads and saves no photo,
// so it asks for no access and leaves nothing in the phone's gallery.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a transparent shape keeps a sharp clean edge (IMG-53)', (
    tester,
  ) async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    // A disc, antialiased at the source's size, with black hidden outside.
    const size = 300, centre = 150.0, radius = 110.0;
    double cover(double x, double y, double centre, double radius) =>
        (radius +
                .5 -
                math.sqrt(math.pow(x - centre, 2) + math.pow(y - centre, 2)))
            .clamp(0, 1)
            .toDouble();
    final disc = img.Image(width: size, height: size, numChannels: 4);
    for (final p in disc) {
      final a = cover(p.x + .5, p.y + .5, centre, radius);
      a == 0
          ? p.setRgba(0, 0, 0, 0)
          : p.setRgba(230, 120, 40, (a * 255).round());
    }
    late final Uint8List? png;
    await tester.runAsync(() async {
      png = await ImageUpscaler().run(source: img.encodePng(disc));
    });
    final out = img.decodePng(png!)!;
    expect((out.width, out.height), (size * 2, size * 2));
    var squares = 0.0, edge = 0, partial = 0, dark = 0;
    for (final p in out) {
      final distance = math.sqrt(
        math.pow(p.x + .5 - centre * 2, 2) + math.pow(p.y + .5 - centre * 2, 2),
      );
      if (distance < radius * 2 - 5) {
        expect(p.a, 255, reason: 'inside at ${p.x},${p.y}');
      } else if (distance > radius * 2 + 5) {
        expect(p.a, 0, reason: 'outside at ${p.x},${p.y}');
      } else {
        final truth = cover(p.x + .5, p.y + .5, centre * 2, radius * 2) * 255;
        squares += math.pow(p.a - truth, 2);
        edge++;
        if (p.a > 8 && p.a < 247) partial++;
        if (p.a > 128 && p.r < 190) dark++;
      }
    }
    final error = math.sqrt(squares / edge);
    // ignore: avoid_print
    print('UPSCALE_ALPHA edge error $error, partial $partial, dark $dark');
    // Plain stretching gives 27.7 here.
    expect(error, lessThan(15));
    expect(dark, 0);
  });

  testWidgets('a fully transparent image needs no model and no progress', (
    tester,
  ) async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    final progress = <(int, int)>[];
    late final Uint8List? png;
    await tester.runAsync(() async {
      png = await ImageUpscaler().run(
        source: img.encodePng(img.Image(width: 90, height: 70, numChannels: 4)),
        onProgress: (done, total) => progress.add((done, total)),
      );
    });
    final out = img.decodePng(png!)!;
    expect((out.width, out.height), (180, 140));
    expect(out.every((p) => p.a == 0), isTrue);
    expect(progress, isEmpty);
  });

  // T-32. A debug build would time unoptimized Rust.
  testWidgets(
    'a 12 MP transparent image takes at most twice the opaque one',
    (tester) async {
      expect(await DarkLibCore.ensureReady(), isTrue);
      const width = 4000, height = 3000;
      Uint8List source(String kind) {
        final image = img.Image(width: width, height: height, numChannels: 4);
        for (final p in image) {
          final visible = switch (kind) {
            // Holes everywhere: every tile holds an alpha edge, the worst case.
            'holes' => (p.x % 200 - 100).abs() + (p.y % 200 - 100).abs() >= 60,
            // A logo in the middle of an empty canvas, the usual case.
            'logo' =>
              math.pow(p.x - width / 2, 2) + math.pow(p.y - height / 2, 2) <
                  700 * 700,
            _ => true,
          };
          p.setRgba(
            (p.x ~/ 16) & 0xff,
            (p.y ~/ 12) & 0xff,
            ((p.x + p.y) ~/ 28) & 0xff,
            visible ? 255 : 0,
          );
        }
        return img.encodePng(image, level: 1);
      }

      final report = <String, Object>{'os': Platform.operatingSystemVersion};
      await tester.runAsync(() async {
        // The model's first load is not either image's own time.
        await ImageUpscaler().run(
          source: img.encodePng(img.Image(width: 64, height: 64)),
        );
        // Mirrored order: a warming phone slows every kind equally.
        const kinds = ['opaque', 'holes', 'logo'];
        for (final name in [...kinds, ...kinds.reversed]) {
          final bytes = source(name);
          var tiles = 0;
          final watch = Stopwatch()..start();
          final png = await ImageUpscaler().run(
            source: bytes,
            onProgress: (_, total) => tiles = total,
          );
          (report.putIfAbsent(name, () => <int>[]) as List<int>).add(
            watch.elapsedMilliseconds,
          );
          report['$name tiles'] = tiles;
          expect(png, isNotNull);
        }
      });
      report['rss peak MB'] = ProcessInfo.maxRss ~/ (1 << 20);
      binding.reportData = {'upscale_alpha': report};
      // ignore: avoid_print
      print('UPSCALE_ALPHA_TIME $report');
      expect(report['opaque tiles'], 48);
      expect(report['holes tiles'], 96);
      // The disc reaches 13 of the 48 tiles, and its edge crosses 12.
      expect(report['logo tiles'], 25);
      int total(String name) =>
          (report[name]! as List<int>).reduce((a, b) => a + b);
      expect(total('holes'), lessThan(total('opaque') * 2.2));
      expect(total('logo'), lessThan(total('opaque')));
    },
    timeout: const Timeout(Duration(minutes: 10)),
    skip: kDebugMode,
  );
}

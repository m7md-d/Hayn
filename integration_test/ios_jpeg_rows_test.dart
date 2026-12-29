import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/storage/app_temp_cleanup.dart';
import 'package:hayn/features/image_ops/data/image_crop_task.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/region_image.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

// IMG-77: a large JPEG without restart markers to 10-bit HEIC, and cropped to
// HEIC, on an iPhone: ImageIO decodes such a file from its start for every
// tile. The time of each, and the result against the source at full size. The
// files are read from Documents/video-research (HAYN_VIDEO_FIXTURE_DIR of
// tool/test_ios_device.sh) and removed after; the gallery is not touched.
const _files = String.fromEnvironment(
  'HAYN_JPEGS',
  defaultValue: 'photo-200mp.jpg,p48.jpg,p108.jpg',
);

typedef _Pick = (int, int) Function(int x, int y);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final caps = FormatCapabilities.detect();

  Future<File> file(String name) async {
    final docs = await getApplicationDocumentsDirectory();
    return File('${docs.path}/video-research/$name');
  }

  Future<Uint8List> square(RegionImage image, int x, int y) async {
    final tile = (await image.tile(
      ui.Rect.fromLTWH(x.toDouble(), y.toDouble(), 512, 512),
      1,
    ))!;
    final data = await tile.toByteData(format: ui.ImageByteFormat.rawRgba);
    tile.dispose();
    return data!.buffer.asUint8List();
  }

  /// [source] is the upright pixel of the original that (x, y) of [result]
  /// shows. Five squares, among them the corners.
  Future<void> compare(
    String name,
    RegionImage original,
    Uint8List result,
    int width,
    int height,
    _Pick source,
  ) async {
    final image = (await RegionImage.open(result))!;
    expect((image.width, image.height), (width, height), reason: name);
    final values = <String>[];
    for (final (fx, fy) in [(0, 0), (2, 0), (1, 1), (0, 2), (2, 2)]) {
      final x = (width - 512) * fx ~/ 2;
      final y = (height - 512) * fy ~/ 2;
      final (ax, ay) = source(x, y);
      final (bx, by) = source(x + 511, y + 511);
      final (left, top) = (math.min(ax, bx), math.min(ay, by));
      final a = await square(original, left, top);
      final b = await square(image, x, y);
      var squares = 0.0;
      for (var j = 0; j < 512; j++) {
        for (var i = 0; i < 512; i++) {
          final (sx, sy) = source(x + i, y + j);
          final from = ((sy - top) * 512 + sx - left) * 4;
          final to = (j * 512 + i) * 4;
          for (var c = 0; c < 3; c++) {
            final d = a[from + c] - b[to + c];
            squares += d * d;
          }
        }
      }
      final psnr =
          10 *
          math.log(255 * 255 / math.max(1e-6, squares / (512 * 512 * 3))) /
          math.ln10;
      values.add(psnr.toStringAsFixed(1));
      expect(psnr, greaterThan(34), reason: '$name at $x,$y');
    }
    await image.close();
    debugPrint('ROWS $name ${width}x$height ${result.length} $values');
  }

  setUpAll(() async => expect(await DarkLibCore.ensureReady(), isTrue));
  tearDownAll(() async {
    for (final name in _files.split(',')) {
      await AppTempCleanup.deleteFileIfExists((await file(name)).path);
    }
  });

  for (final name in _files.split(',')) {
    testWidgets(name, (tester) async {
      await tester.runAsync(() async {
        final source = await (await file(name)).readAsBytes();
        final original = (await RegionImage.open(source))!;
        final (w, h) = (original.width, original.height);

        // What the viewer reads when zoomed in: a row of tiles in the middle.
        final clock = Stopwatch()..start();
        for (final tile in (await original.tiles(
          ui.Rect.fromLTWH(w / 2, h / 2, 1024, 512),
          [w / 2 + 512],
          1,
        ))!) {
          tile.dispose();
        }
        debugPrint('ROWS $name zoom ${clock.elapsedMilliseconds} ms');

        clock.reset();
        final encoded = await ImageEncoder.encode(
          source: source,
          target: DefaultFormat.heic,
          quality: 85,
          facts: await SourceInspector.inspect(source),
          keepMetadata: true,
          bitDepth: 10,
        );
        debugPrint('ROWS $name 10-bit ${clock.elapsedMilliseconds} ms');
        final facts = (await DarkLibCore.inspect(encoded.bytes))!;
        expect((encoded.format, facts.bitDepth), (DefaultFormat.heic, 10));
        await compare('$name 10-bit', original, encoded.bytes, w, h, (x, y) {
          return (x, y);
        });

        // A crop in from every side, plain, mirrored and turned to the right.
        for (final (quarters, flip) in [(0, false), (0, true), (1, false)]) {
          final (dw, dh) = quarters == 1 ? (h, w) : (w, h);
          final (l, t) = (dw ~/ 10, dh ~/ 20);
          final (cw, ch) = (dw * 4 ~/ 5 - 3, dh * 4 ~/ 5 - 5);
          clock.reset();
          final crop = (await ImageCropTask.crop(
            source,
            rotationQuarters: quarters,
            flipH: flip,
            flipV: false,
            cropFraction: ui.Rect.fromLTWH(l / dw, t / dh, cw / dw, ch / dh),
            format: DefaultFormat.heic,
            quality: 85,
            caps: caps,
          ))!;
          final label = '$name crop turn $quarters${flip ? ' mirrored' : ''}';
          debugPrint('ROWS $label ${clock.elapsedMilliseconds} ms');
          await compare(label, original, crop.bytes, cw, ch, (x, y) {
            final (dx, dy) = (l + x, t + y);
            if (quarters == 1) return (dy, h - 1 - dx);
            return (flip ? w - 1 - dx : dx, dy);
          });
        }
        await original.close();
      });
    }, timeout: const Timeout(Duration(minutes: 25)));
  }
}

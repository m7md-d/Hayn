import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/diagnostics/media_diagnostics.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/image_ops/data/image_crop_task.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/image_upscale_task.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/src/rust/api/metadata.dart' as metadata;
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';

const _fixtures = String.fromEnvironment(
  'HAYN_FIXTURES',
  defaultValue: 'http://127.0.0.1:18772',
);
const _hasHlgDecoder = bool.fromEnvironment(
  'HAYN_TEST_HLG_DECODER',
  defaultValue: true,
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    expect(Platform.isAndroid, isTrue);
    expect(await DarkLibCore.ensureReady(), isTrue);
  });

  testWidgets('HLG grid converts on the expected HEIC decode path', (_) async {
    final source = await _fixture('android_hlg_grid.heic');
    await MediaDiagnostics.trace((trace) async {
      final image = img.decodePng(await _bake(source))!;
      expect((image.width, image.height), (3840, 1280));
      _expectHighlights(image);
      final software = trace.events.any(
        (event) =>
            event.backend == MediaBackend.ffmpeg &&
            event.operation == MediaOperation.bake &&
            event.code == MediaDiagnosticCode.hdrToSdr,
      );
      expect(software, !_hasHlgDecoder);
    });
  });
  testWidgets('HLG HEIC exports SDR without losing highlights or EXIF', (
    _,
  ) async {
    final source = await DarkLibCore.transplantMetadata(
      source: await _fixture('meta_rich.jpg'),
      target: await _fixture('android_hlg_chart.heic'),
      keepSourceProfile: false,
    );
    expect(source, isNotNull);
    final facts = await SourceInspector.inspect(source!);
    expect(facts.directHdr, isTrue);
    final package = await ImageEncoder.encode(
      source: source,
      target: DefaultFormat.png,
      facts: facts,
      quality: 95,
      keepMetadata: true,
    );
    final output = img.decodePng(package.bytes)!;
    expect((output.width, output.height), (768, 256));
    _expectSdr(await DarkLibCore.inspect(package.bytes));
    _expectHighlights(output);
    final info = metadata.readMetadataSummary(bytes: package.bytes);
    expect(info.hasDate, isTrue);
    expect(info.orientation, anyOf(0, 1));
  });

  testWidgets('HLG grid uses the full canvas and supports preview sampling', (
    _,
  ) async {
    final source = await _fixture('android_hlg_grid.heic');
    final full = img.decodePng(await _bake(source))!;
    expect((full.width, full.height), (3840, 1280));
    _expectHighlights(full);
    final preview = img.decodePng(await _bake(source, maxEdge: 1000))!;
    expect((
      preview.width,
      preview.height,
    ), _hasHlgDecoder ? (1920, 640) : (1000, 333));
    _expectHighlights(preview);
  });

  testWidgets('HLG SDR keeps the HEIF rotation and mirror', (_) async {
    final chart = await _fixture('android_hlg_chart.heic');
    final base = img.decodePng(await _bake(chart))!;
    final rotated = img.decodePng(await _bake(_orient(chart, 'irot', 1)))!;
    final mirrored = img.decodePng(await _bake(_orient(chart, 'imir', 1)))!;
    expect((rotated.width, rotated.height), (256, 768));
    expect((mirrored.width, mirrored.height), (768, 256));
    for (final (x, y) in [(24, 48), (120, 100), (600, 88), (720, 212)]) {
      expect(_rgb(rotated, y, base.width - 1 - x), _rgb(base, x, y));
      expect(_rgb(mirrored, base.width - 1 - x, y), _rgb(base, x, y));
    }
  });

  testWidgets('Cropping HLG uses the mapped pixels and keeps capture date', (
    _,
  ) async {
    final source = await DarkLibCore.transplantMetadata(
      source: await _fixture('meta_rich.jpg'),
      target: await _fixture('android_hlg_chart.heic'),
      keepSourceProfile: false,
    );
    final base = img.decodePng(await _bake(source!))!;
    final cropped = await ImageCropTask.crop(
      source,
      rotationQuarters: 0,
      flipH: false,
      flipV: false,
      cropFraction: const Rect.fromLTWH(.5, 0, .5, 1),
      format: DefaultFormat.png,
      quality: 95,
      keepMetadata: true,
      caps: FormatCapabilities.detect(),
    );
    expect(cropped, isNotNull);
    final png = img.decodePng(cropped!.bytes)!;
    expect((png.width, png.height), (384, 256));
    for (final (x, y) in [(24, 48), (120, 100), (336, 212)]) {
      expect(_rgb(png, x, y), _rgb(base, x + 384, y));
    }
    _expectSdr(await DarkLibCore.inspect(cropped.bytes));
    expect(metadata.readMetadataSummary(bytes: cropped.bytes).hasDate, isTrue);
  });

  testWidgets('Apple HLG exports SDR WebP at the original size', (_) async {
    final source = await _fixture('apple_heic_hlg.heic');
    final package = await ImageEncoder.encode(
      source: source,
      target: DefaultFormat.webp,
      facts: await SourceInspector.inspect(source),
      quality: 85,
      keepMetadata: false,
    );
    final decoded = img.decodeWebP(package.bytes)!;
    expect((decoded.width, decoded.height), (400, 300));
    _expectSdr(await DarkLibCore.inspect(package.bytes));
  });

  testWidgets('PQ AVIF exports sRGB PNG against an ImageIO reference', (
    _,
  ) async {
    final source = await _fixture('seine_hdr_rec2020.avif');
    final encoded = await ImageEncoder.encode(
      source: source,
      target: DefaultFormat.png,
      facts: await SourceInspector.inspect(source),
      quality: 95,
      keepMetadata: true,
    );
    _expectSdr(await DarkLibCore.inspect(encoded.bytes));
    expect(metadata.readMetadataSummary(bytes: encoded.bytes).hasIcc, isTrue);
    final actual = img.decodePng(encoded.bytes)!;
    final reference = img.decodePng(
      await _fixture('pq_seine_imageio_sdr.png'),
    )!;
    expect((actual.width, actual.height), (400, 300));
    var error = 0.0;
    for (final p in actual) {
      final q = reference.getPixel(p.x, p.y);
      error +=
          math.pow(p.r - q.r, 2) +
          math.pow(p.g - q.g, 2) +
          math.pow(p.b - q.b, 2);
    }
    final mse = error / (actual.width * actual.height * 3);
    expect(10 * math.log(255 * 255 / mse) / math.ln10, greaterThan(26));
  });

  testWidgets('PQ grid retains dimensions and all six neutral highlights', (
    _,
  ) async {
    for (final file in ['pq_chart_limited_10.avif', 'pq_grid_rgb_12.avif']) {
      final png = img.decodePng(await _bake(await _fixture(file)))!;
      expect((png.width, png.height), (3840, 1280));
      final levels = <int>[];
      for (var i = 10; i < 16; i++) {
        final p = png.getPixel(png.width * (2 * i + 1) ~/ 32, png.height ~/ 4);
        expect(p.r, p.g);
        expect(p.r, p.b);
        levels.add(p.r.toInt());
      }
      expect(levels, orderedEquals(levels.toSet().toList()..sort()));
    }
  });

  testWidgets('PQ crop follows rotation and mirror before selecting pixels', (
    _,
  ) async {
    final base = img.decodePng(
      await _bake(await _fixture('pq_chart_rgb_12.avif')),
    )!;
    final cropped = await ImageCropTask.crop(
      await _fixture('pq_rotated_rgb_12.avif'),
      rotationQuarters: 0,
      flipH: false,
      flipV: false,
      cropFraction: const Rect.fromLTWH(0, .5, 1, .5),
      format: DefaultFormat.png,
      quality: 95,
      caps: FormatCapabilities.detect(),
    );
    final png = img.decodePng(cropped!.bytes)!;
    expect((png.width, png.height), (256, 384));
    _expectSdr(await DarkLibCore.inspect(cropped.bytes));
    for (final (x, y) in [(24, 48), (120, 100), (222, 300)]) {
      expect(_rgb(png, x, y), _rgb(base, 383 - y, 255 - x));
    }
  });

  testWidgets('PQ WebP keeps the four alpha levels', (_) async {
    final source = await _fixture('pq_alpha_12.avif');
    final output = await ImageEncoder.encode(
      source: source,
      target: DefaultFormat.webp,
      facts: await SourceInspector.inspect(source),
      quality: 95,
      keepMetadata: false,
    );
    final webp = img.decodeWebP(output.bytes)!;
    expect((webp.width, webp.height), (768, 256));
    _expectSdr(await DarkLibCore.inspect(output.bytes));
    for (final (x, alpha) in [(96, 0), (288, 64), (480, 128), (672, 255)]) {
      expect(webp.getPixel(x, 128).a, alpha);
    }
  });

  for (final (name, file, ext, hasAlpha) in [
    ('PQ straight alpha', 'pq_alpha_12.avif', 'avif', true),
    ('PQ premultiplied alpha', 'pq_premultiplied_12.avif', 'avif', true),
    ('HLG HEIC', 'android_hlg_chart.heic', 'heic', false),
  ]) {
    testWidgets(
      '$name upscale task saves an SDR image and preserves the date',
      (tester) async {
        await tester.runAsync(() async {
          final original = (await DarkLibCore.transplantMetadata(
            source: await _fixture('meta_rich.jpg'),
            target: await _fixture(file),
            keepSourceProfile: false,
          ))!;
          const gallery = MethodChannel('com.fluttercandies/photo_manager');
          final asset = {
            'id': 'hdr-source',
            'type': 1,
            'width': 768,
            'height': 256,
            'title': 'hdr.$ext',
          };
          final messenger =
              TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
          Uint8List? saved;
          messenger.setMockMethodCallHandler(gallery, (call) async {
            switch (call.method) {
              case 'fetchEntityProperties':
                return asset;
              case 'getOriginBytes':
                return original;
              case 'systemVersion':
                return '35';
              case 'getTitleAsync':
                return 'hdr.$ext';
              case 'saveImage':
                saved = (call.arguments as Map)['image'] as Uint8List;
                return {
                  ...asset,
                  'id': 'hdr-output',
                  'width': 1536,
                  'height': 512,
                };
              default:
                throw StateError('Unexpected gallery call: ${call.method}');
            }
          });
          try {
            final task = ImageUpscaleTask(
              sourceAssetId: 'hdr-source',
              format: DefaultFormat.png,
              keepOriginalTime: true,
            );
            expect((await task.run().toList()).last, isA<TaskSucceeded>());
            final bytes = saved!;
            expect(task.outputAssetIds, ['hdr-output']);
            _expectSdr(await DarkLibCore.inspect(bytes));
            expect(metadata.readMetadataSummary(bytes: bytes).hasDate, isTrue);
            final png = img.decodePng(bytes)!;
            expect((png.width, png.height), (1536, 512));
            if (!hasAlpha) {
              _expectHighlights(png);
              return;
            }
            for (final (x, alpha) in [
              (192, 0),
              (576, 64),
              (960, 128),
              (1344, 255),
            ]) {
              expect(png.getPixel(x, 256).a, alpha);
            }
          } finally {
            messenger.setMockMethodCallHandler(gallery, null);
          }
        });
      },
    );
  }

  testWidgets('AVIF with a contradictory PQ range is refused', (_) async {
    final bytes = Uint8List.fromList(await _fixture('pq_grid_rgb_12.avif'));
    final offset = String.fromCharCodes(bytes).indexOf('colrnclx');
    expect(offset, isNonNegative);
    bytes[offset + 14] ^= 0x80;
    final facts = await SourceInspector.inspect(bytes);
    expect(facts.directHdr, isTrue);
    await expectLater(
      ImageEncoder.encode(
        source: bytes,
        target: DefaultFormat.png,
        quality: 95,
        facts: facts,
        keepMetadata: false,
      ),
      throwsA(isA<ImageEncodingFailure>()),
    );
  });

  testWidgets('PQ JPEG composites alpha onto white and drops an unkept date', (
    _,
  ) async {
    final source = (await DarkLibCore.transplantMetadata(
      source: await _fixture('meta_rich.jpg'),
      target: await _fixture('pq_alpha_12.avif'),
      keepSourceProfile: false,
    ))!;
    expect(metadata.readMetadataSummary(bytes: source).hasDate, isTrue);
    final output = await ImageEncoder.encode(
      source: source,
      target: DefaultFormat.jpeg,
      facts: await SourceInspector.inspect(source),
      quality: 95,
      keepMetadata: true,
      keepOriginalTime: false,
    );
    final jpeg = img.decodeJpg(output.bytes)!;
    expect((jpeg.width, jpeg.height), (768, 256));
    final matte = jpeg.getPixel(96, 128);
    expect([
      matte.r,
      matte.g,
      matte.b,
    ], everyElement(greaterThanOrEqualTo(250)));
    expect(metadata.readMetadataSummary(bytes: output.bytes).hasDate, isFalse);
    _expectSdr(await DarkLibCore.inspect(output.bytes));
  });
}

Future<Uint8List> _bake(Uint8List bytes, {int maxEdge = 0}) async {
  final sdr = await NativeImageEncoder.bakeUpright(
    source: bytes,
    keepMetadata: false,
    keepOriginalTime: false,
    toSdr: true,
    maxEdge: maxEdge,
  );
  expect(sdr, isNotNull);
  _expectSdr(await DarkLibCore.inspect(sdr!));
  return sdr;
}

void _expectSdr(Facts? facts) {
  expect(facts, isNotNull);
  expect(facts!.transfer, isNot(anyOf(Transfer.pq, Transfer.hlg)));
  expect(facts.bitDepth, 8);
  expect(facts.gainMap, Presence.absent);
}

void _expectHighlights(img.Image image) {
  final levels = [
    for (var i = 0; i < 16; i++)
      image
          .getPixel(image.width * (2 * i + 1) ~/ 32, image.height ~/ 4)
          .r
          .toInt(),
  ];
  // Four of the six brightest steps must survive (ImageIO SDR preserves five).
  expect(levels.sublist(10).toSet().length, greaterThanOrEqualTo(4));
  expect(levels[4], inInclusiveRange(65, 135));
  expect(levels[9], inInclusiveRange(180, 225));
  expect(levels.last, greaterThan(240));
}

List<int> _rgb(img.Image frame, int x, int y) {
  final p = frame.getPixel(x, y);
  return [p.r.toInt(), p.g.toInt(), p.b.toInt()];
}

Uint8List _orient(Uint8List bytes, String type, int value) {
  final out = Uint8List.fromList(bytes);
  const signature = '\x00\x00\x00\x09irot\x00';
  final container = String.fromCharCodes(bytes);
  final offset = container.indexOf(signature);
  expect(offset, isNonNegative);
  expect(container.lastIndexOf(signature), offset);
  out.setRange(offset + 4, offset + 9, [...type.codeUnits, value]);
  return out;
}

Future<Uint8List> _fixture(String name) async {
  final client = HttpClient();
  try {
    final response = await (await client.getUrl(
      Uri.parse('$_fixtures/$name'),
    )).close();
    expect(response.statusCode, HttpStatus.ok, reason: name);
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  } finally {
    client.close();
  }
}

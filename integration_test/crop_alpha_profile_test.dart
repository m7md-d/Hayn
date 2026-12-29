import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/image_ops/data/image_crop_task.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/src/rust/api/metadata.dart' as dl;
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';

// AUD-47, on the device's own decoder and DarkLib: a crop that goes through
// the full-image path keeps the colour of translucent pixels, and an Adobe RGB
// photo converted to PNG shows the same colours. No gallery, no network.

/// A matrix/TRC RGB profile with Adobe RGB (1998)'s D50 primaries and gamma,
/// written here from its published numbers.
///
/// [sampled] writes the gamma as a table, which Android applies while it
/// decodes instead of naming the space.
Uint8List _adobeRgb({required bool sampled}) {
  final tags = <(String, List<int>)>[];
  List<int> u32(int v) => [v >> 24 & 255, v >> 16 & 255, v >> 8 & 255, v & 255];
  List<int> xyz(double x, double y, double z) => [
    ...'XYZ '.codeUnits,
    ...u32(0),
    for (final v in [x, y, z]) ...u32((v * 65536).round()),
  ];
  final text = 'Test RGB'.codeUnits;
  final desc = [
    ...'desc'.codeUnits, ...u32(0), ...u32(text.length + 1), ...text, 0, //
    ...List.filled(78, 0),
  ];
  while (desc.length % 4 != 0) {
    desc.add(0);
  }
  List<int> u16(int v) => [v >> 8 & 255, v & 255];
  final gamma = [
    ...'curv'.codeUnits, ...u32(0), //
    ...u32(sampled ? 256 : 1),
    if (sampled)
      for (var i = 0; i < 256; i++)
        ...u16((65535 * pow(i / 255, 2.19921875)).round())
    else ...[...u16(0x0233), 0, 0],
  ];
  tags
    ..add(('desc', desc))
    ..add((
      'cprt',
      [...'text'.codeUnits, ...u32(0), ...'None'.codeUnits, 0, 0, 0, 0],
    ))
    ..add(('wtpt', xyz(.9642, 1, .8249)))
    ..add(('rXYZ', xyz(.60974, .31111, .01947)))
    ..add(('gXYZ', xyz(.20528, .62567, .06087)))
    ..add(('bXYZ', xyz(.14919, .06322, .74457)))
    ..add(('rTRC', gamma))
    ..add(('gTRC', gamma))
    ..add(('bTRC', gamma));
  final table = <int>[...u32(tags.length)];
  final data = <int>[];
  for (final (sig, body) in tags) {
    table
      ..addAll(sig.codeUnits)
      ..addAll(u32(128 + 4 + 12 * tags.length + data.length))
      ..addAll(u32(body.length));
    data.addAll(body);
  }
  final header = [
    ...u32(128 + table.length + data.length),
    ...u32(0), ...u32(0x02100000), //
    ...'mntrRGB XYZ '.codeUnits,
    ...[0x07, 0xD0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0],
    ...'acsp'.codeUnits,
    ...List.filled(28, 0),
    ...u32(0xF6D6), ...u32(0x10000), ...u32(0xD32D), //
    ...List.filled(48, 0),
  ];
  return Uint8List.fromList([...header, ...table, ...data]);
}

/// Four flat patches of Adobe RGB values, and what they are in sRGB (computed
/// from the two spaces' matrices, not by any code under test).
const _patches = [
  ((150, 110, 90), (164, 110, 89)),
  ((110, 130, 150), (101, 131, 152)),
  ((128, 128, 128), (129, 129, 129)),
  ((180, 60, 140), (208, 57, 144)),
];

img.Image _adobePicture({int alpha = 255, bool sampled = false}) {
  final out = img.Image(width: 64, height: 64, numChannels: 4)
    ..iccProfile = img.IccProfile(
      'Test RGB',
      img.IccProfileCompression.none,
      _adobeRgb(sampled: sampled),
    );
  for (final p in out) {
    final (r, g, b) = _patches[(p.x ~/ 32) + 2 * (p.y ~/ 32)].$1;
    p.setRgba(r, g, b, alpha);
  }
  return out;
}

/// [bytes] as Android's colour-managed decoder shows them.
Future<img.Image> _managed(Uint8List bytes) async => img.decodePng(
  (await NativeImageEncoder.bakeUpright(
    source: bytes,
    keepMetadata: false,
    keepOriginalTime: true,
    colours: BakeColours.srgb,
  ))!,
)!;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => expect(await DarkLibCore.ensureReady(), isTrue));

  for (final format in [DefaultFormat.png, DefaultFormat.webp]) {
    testWidgets('a cropped transparent HEIC keeps its colours '
        '(${format.name})', (tester) async {
      await tester.runAsync(() async {
        final picture = img.Image(width: 128, height: 128, numChannels: 4);
        for (final p in picture) {
          p.setRgba(200, 100, 50, p.x < 64 ? 128 : 32);
        }
        // Transparent HEIC is what the bounded crop declines (IMG-15).
        final png = img.encodePng(picture);
        final source = (await ImageEncoder.encode(
          source: png,
          target: DefaultFormat.heic,
          quality: 100,
          facts: await SourceInspector.inspect(png),
          keepMetadata: false,
        )).bytes;
        final out = (await ImageCropTask.crop(
          source,
          rotationQuarters: 0,
          flipH: false,
          flipV: false,
          cropFraction: const Rect.fromLTWH(0, 0, 1, .5),
          format: format,
          quality: 100,
          caps: FormatCapabilities.detect(),
        ))!;
        final decoded = format == DefaultFormat.png
            ? img.decodePng(out.bytes)!
            : img.decodeWebP(out.bytes)!;
        expect((decoded.width, decoded.height), (128, 64));
        for (final (x, alpha, near) in [(32, 128, 5), (96, 32, 12)]) {
          final p = decoded.getPixel(x, 16);
          debugPrint('CROP ${format.name} ${p.r},${p.g},${p.b},${p.a}');
          expect(p.a, closeTo(alpha, 3));
          expect(p.r, closeTo(200, near));
          expect(p.g, closeTo(100, near));
          expect(p.b, closeTo(50, near));
        }
      });
    });
  }

  for (final keep in [true, false]) {
    for (final kind in [
      'jpg',
      'png',
      'translucent.png',
      '16-bit.png',
      'avif',
      'sampled.jpg',
      'heic',
    ]) {
      testWidgets(
        'an Adobe RGB $kind to PNG keeps its colours '
        '(metadata $keep)',
        skip: !Platform.isAndroid,
        (tester) async {
          await tester.runAsync(() async {
            final alpha = kind == 'translucent.png' ? 128 : 255;
            final picture = _adobePicture(
              alpha: alpha,
              sampled: kind == 'sampled.jpg',
            );
            var source = img.encodePng(picture);
            if (kind.endsWith('jpg')) {
              source = (await DarkLibCore.transplantMetadata(
                source: source,
                target: img.encodeJpg(picture, quality: 100),
              ))!;
            }
            if (kind == '16-bit.png') {
              source = img.encodePng(
                picture.convert(format: img.Format.uint16),
              );
              expect((await DarkLibCore.inspect(source))!.bitDepth, 16);
            }
            if (kind == 'avif') {
              source = (await DarkLibCore.transcode(
                source,
                format: DarkLibFormat.avif,
                quality: 100,
                keepMetadata: true,
              ))!.bytes;
            }
            if (kind == 'heic') {
              // No alpha channel: an opaque one in a HEIC is refused (AUD-59).
              source = img.encodePng(picture.convert(numChannels: 3));
              source = (await ImageEncoder.encode(
                source: source,
                target: DefaultFormat.heic,
                quality: 100,
                facts: await SourceInspector.inspect(source),
                keepMetadata: true,
              )).bytes;
            }
            expect(dl.readMetadataSummary(bytes: source).hasIcc, isTrue);
            final facts = await SourceInspector.inspect(source);
            final out = await ImageEncoder.encode(
              source: source,
              target: DefaultFormat.png,
              quality: 100,
              facts: facts,
              keepMetadata: keep,
            );
            final raw = img.decodePng(out.bytes)!;
            final before = await _managed(source);
            final after = await _managed(out.bytes);
            for (var i = 0; i < _patches.length; i++) {
              final x = 16 + 32 * (i % 2), y = 16 + 32 * (i ~/ 2);
              final (r, g, b) = _patches[i].$2;
              final stored = raw.getPixel(x, y);
              debugPrint(
                'PNG $kind $i stored ${stored.r},${stored.g},${stored.b} '
                'icc ${dl.readMetadataSummary(bytes: out.bytes).hasIcc} '
                'want $r,$g,$b',
              );
              for (final (name, shown) in [
                ('before', before),
                ('after', after),
              ]) {
                final p = shown.getPixel(x, y);
                debugPrint('  $name ${p.r},${p.g},${p.b},${p.a}');
                expect(p.r, closeTo(r, 4), reason: '$name $i');
                expect(p.g, closeTo(g, 4), reason: '$name $i');
                expect(p.b, closeTo(b, 4), reason: '$name $i');
                expect(p.a, closeTo(alpha, 1));
              }
            }
          });
        },
      );
    }
  }
}

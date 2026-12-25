import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/image_ops/data/image_crop_task.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/data/platform_pixels.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';

// AUD-58 and AUD-59, on the device's engines: every format to every format,
// converted and cropped. A transparent picture keeps its alpha values, and a
// HEIC whose alpha channel is opaque everywhere is an ordinary opaque one.
// The values are read back, not the channel. No gallery.

/// 64×64 of (200, 100, 50), all opaque, as Hayn's Android HEIC writes a PNG
/// with an alpha channel: an alpha grid of 255s.
final _opaqueChannelHeic = base64Decode(
  'AAAAGGZ0eXBoZWljAAAAAG1pZjFoZWljAAACoW1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAHBp'
  'Y3QAAAAAAAAAAAAAAAAAAAAADnBpdG0AAAAAAAEAAABiaWluZgAAAAAABAAAABVpbmZlAgAA'
  'AAABAABncmlkAAAAABVpbmZlAgAAAQACAABodmMxAAAAABVpbmZlAgAAAQADAABncmlkAAAA'
  'ABVpbmZlAgAAAQAEAABodmMxAAAAADZpcmVmAAAAAAAAAA5kaW1nAAEAAQACAAAADmRpbWcA'
  'AwABAAQAAAAOYXV4bAADAAEAAQAAAWZpcHJwAAABO2lwY28AAAAUaXNwZQAAAAAAAABAAAAA'
  'QAAAAHJodmNDAQFAAAAAoAAAAAAAXfAA/P34+AAAAwOgAAEAGEABDAH//wFAAAADAKAAAAMA'
  'AAMAXRsCQKEAAQAjQgEBAUAAAAMAoAAAAwAAAwBdoAQCAIB/nG5JCJLmoKAgwhCiAAEACUQB'
  'wBjHJMDMkAAAABRpc3BlAAAAAAAAAgAAAAIAAAAAJ2F1eEMAAAAAdXJuOm1wZWc6aGV2Yzoy'
  'MDE1OmF1eGlkOjEAAAAAcmh2Y0MBAUAAAACgAAAAAABd8AD8/fj4AAADA6AAAQAYQAEMAf//'
  'AUAAAAMAoAAAAwAAAwBdGwJAoQABACNCAQEBQAAAAwCgAAADAAADAF2gBAIAgH+cbkkIkubg'
  'oCDCEKIAAQAJRAHAGMckwMyQAAAAI2lwbWEAAAAAAAAABAABAQEAAgKCAwADAgEEAAQChQMA'
  'AAAYaWRhdAAAAAAAQABAAAAAAABAAEAAAABQaWxvYwEAAABEAAAEAAEAAQAAAAEAAAAAAAAA'
  'CAACAAAAAAABAAACwQAAAH8AAwABAAAAAQAAAAgAAAAIAAQAAAAAAAEAAANAAAAAfAAAAQNt'
  'ZGF0AAAAGEABDAH//wFAAAADAKAAAAMAAAMAXRsCQAAAACNCAQEBQAAAAwCgAAADAAADAF2g'
  'BAIAgH+cbkkIkuagoCDCEAAAAAlEAcAYxyTAzJAAAAArJgGvgDew/QTfryQaqJdeqiJT+gHM'
  'YWQAAEFAAAADAAADAAADAAADAAAMiAAAABhAAQwB//8BQAAAAwCgAAADAAADAF0bAkAAAAAj'
  'QgEBAUAAAAMAoAAAAwAAAwBdoAQCAIB/nG5JCJLm4KAgwhAAAAAJRAHAGMckwMyQAAAAKCYB'
  'r4A5eML2VnoR5eS2LZsFVZAAAP8AAAMAAAMAAAMAAAMAAAMAYUA=',
);

Uint8List _png({required int alpha}) {
  final out = img.Image(width: 64, height: 64, numChannels: 4);
  for (final p in out) {
    p.setRgba(200, 100, 50, p.x < 32 ? alpha : 255);
  }
  return img.encodePng(out);
}

/// [bytes] through the app's own display path: its values, alpha included.
Future<img.Pixel> _shown(Uint8List bytes) async {
  final png = await NativeImageEncoder.bakeUpright(
    source: bytes,
    keepMetadata: false,
    keepOriginalTime: true,
    colours: BakeColours.srgb,
  );
  return img.decodePng(png!)!.getPixel(12, 12);
}

Future<Uint8List> _encode(Uint8List source, DefaultFormat format) async =>
    (await ImageEncoder.encode(
      source: source,
      target: format,
      quality: 95,
      facts: await SourceInspector.inspect(source),
      keepMetadata: true,
    )).bytes;

Future<Uint8List> _crop(Uint8List source, DefaultFormat format) async =>
    (await ImageCropTask.crop(
      source,
      rotationQuarters: 0,
      flipH: false,
      flipV: false,
      cropFraction: const Rect.fromLTWH(0, 0, 1, .5),
      format: format,
      quality: 95,
      caps: FormatCapabilities.detect(),
      allowFormatFallback: false,
    ))!.bytes;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => expect(await DarkLibCore.ensureReady(), isTrue));

  final sources = <String, (int, Future<Uint8List> Function())>{
    'an opaque channel in a HEIC': (255, () async => _opaqueChannelHeic),
    'an opaque channel in a PNG': (255, () async => _png(alpha: 255)),
    for (final format in [
      DefaultFormat.png,
      DefaultFormat.heic,
      DefaultFormat.webp,
      DefaultFormat.avif,
    ])
      'a transparent ${format.name}': (
        128,
        () => format == DefaultFormat.png
            ? Future.value(_png(alpha: 128))
            : _encode(_png(alpha: 128), format),
      ),
  };

  for (final MapEntry(key: name, value: (alpha, make)) in sources.entries) {
    testWidgets('$name goes to every format, whole and cropped', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final source = await make();
        final wrong = <String>[];
        for (final format in DefaultFormat.values.skip(1)) {
          for (final (op, run) in [('convert', _encode), ('crop', _crop)]) {
            String got;
            try {
              final p = await _shown(await run(source, format));
              got = '${p.r},${p.g},${p.b},${p.a}';
              // JPEG has no alpha: half over white.
              final want = format == DefaultFormat.jpeg && alpha == 128
                  ? [227, 177, 152, 255]
                  : [200, 100, 50, alpha];
              if ([
                for (final (i, v) in [p.r, p.g, p.b, p.a].indexed)
                  if ((v - want[i]).abs() > (i == 3 ? 3 : 6)) i,
              ].isEmpty) {
                continue;
              }
            } catch (e) {
              got = '$e';
            }
            wrong.add('$op to ${format.name}: $got');
          }
        }
        expect(wrong, isEmpty);
      });
    });
  }

  testWidgets('a transparent AVIF is shown transparent', (tester) async {
    await tester.runAsync(() async {
      final avif = await _encode(_png(alpha: 128), DefaultFormat.avif);
      final shown = await PlatformPixels.forDisplay(avif, maxEdge: 0);
      final p = PlatformPixels.needsBridge(avif)
          ? img.decodePng(shown)!.getPixel(12, 12)
          : await _shown(avif);
      expect(p.a, closeTo(128, 3));
    });
  });
}

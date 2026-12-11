// IMG-19 on an Android phone: a transparent image to HEIC through the app's
// encoder (HeicTiles writes the colour and alpha grids, DarkLib joins them),
// read back through the app's Android decode with the alpha restored. The
// HEIC files come back as artifacts for ImageIO on the Mac and the iPhone
// (tool/heic_alpha/read_alpha.swift). Run with
// HAYN_TEST_TARGET=integration_test/heic_alpha_device_test.dart
// tool/test_android_device.sh. On an iPhone the same file reads those
// artifacts through ImageIO, copied into Documents/preservation-fixtures/
// heic-alpha/ with Apple's apple_heic_alpha.heic (tool/test_ios_device.sh).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

const _fixturesUrl = String.fromEnvironment('HAYN_FIXTURES');
const _w = 1100;
const _h = 700;

Future<Uint8List> _fixture(String name) async {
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

/// Alpha: a left-to-right ramp on top, 50 px blocks of 0 and 255 below; the
/// colour is (200, rows, 60) everywhere, transparent pixels included.
int _alpha(int x, int y) => y < _h ~/ 2
    ? (x * 255 / (_w - 1)).round()
    : ((x ~/ 50 + y ~/ 50).isEven ? 0 : 255);

Uint8List _source() {
  final image = img.Image(width: _w, height: _h, numChannels: 4);
  for (final p in image) {
    p.setRgba(200, p.y * 255 ~/ _h, 60, _alpha(p.x.toInt(), p.y.toInt()));
  }
  return img.encodePng(image, level: 1);
}

/// The app's Android decode of [heic]: the platform's pixels with the HEIF
/// alpha restored (HeifAlpha), as an image.
Future<img.Image> _read(Uint8List heic) async {
  final png = await NativeImageEncoder.bakeUpright(
    source: heic,
    keepMetadata: false,
    keepOriginalTime: false,
  );
  expect(png, isNotNull);
  return img.decodePng(png!)!;
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final report = <String, Object>{};
  final artifacts = <String, Uint8List>{};

  setUpAll(() async => expect(await DarkLibCore.ensureReady(), isTrue));
  tearDownAll(
    () => binding.reportData = {
      ...report,
      'artifacts': {
        for (final e in artifacts.entries) e.key: base64Encode(e.value),
      },
    },
  );

  for (final keepMetadata in [false, true]) {
    testWidgets('a transparent PNG to HEIC keeps its alpha and colours '
        '(metadata $keepMetadata)', (_) async {
      if (!Platform.isAndroid) return;
      final source = _source();
      final watch = Stopwatch()..start();
      final result = await ImageEncoder.encode(
        source: source,
        target: DefaultFormat.heic,
        quality: 90,
        facts: await SourceInspector.inspect(source),
        keepMetadata: keepMetadata,
      );
      report['png-ms-$keepMetadata'] = watch.elapsedMilliseconds;
      report['png-bytes-$keepMetadata'] = result.bytes.length;
      artifacts['transparent-png${keepMetadata ? '-meta' : ''}.heic'] =
          result.bytes;
      expect(result.format, DefaultFormat.heic);
      expect(
        (await DarkLibCore.inspect(result.bytes))!.alpha,
        Presence.present,
      );

      final out = await _read(result.bytes);
      expect((out.width, out.height), (_w, _h));
      var worst = 0;
      var sum = 0;
      var colourWorst = 0;
      var colourSum = 0;
      var colourCount = 0;
      for (final p in out) {
        final x = p.x.toInt();
        final y = p.y.toInt();
        final a = p.a.toInt();
        final d = (a - _alpha(x, y)).abs();
        worst = d > worst ? d : worst;
        sum += d;
        // The ramp, its last rows included: they border clear blocks, whose
        // colour the decoder zeroed, and 4:2:0 upsampling mixes the two.
        if (a >= 64 && y < _h ~/ 2) {
          final r = (p.r.toInt() - 200).abs();
          colourWorst = r > colourWorst ? r : colourWorst;
          colourSum += r;
          colourCount++;
        }
      }
      final mean = sum / (_w * _h);
      final colourMean = colourSum / colourCount;
      report['png-alpha-$keepMetadata'] = {
        'worst': worst,
        'mean': mean,
        'redWorst': colourWorst,
        'redMean': colourMean,
      };
      expect(mean, lessThan(0.5));
      expect(worst, lessThanOrEqualTo(16));
      // Premultiplied colour stored as straight halves red at alpha 128 (100
      // off); compression at quality 90 is a level or two on average, as
      // Apple's encoder on the same image (docs/31).
      expect(colourMean, lessThan(3));
      expect(colourWorst, lessThanOrEqualTo(20));
    });
  }

  // Apple's transparent HEIC (an alpha item and `irot`) through Android to
  // HEIC: the output's alpha, upright, matches the source's.
  testWidgets('a transparent HEIC to HEIC keeps its alpha upright', (_) async {
    if (!Platform.isAndroid) return;
    final source = await _fixture('apple_heic_alpha.heic');
    final result = await ImageEncoder.encode(
      source: source,
      target: DefaultFormat.heic,
      quality: 95,
      facts: await SourceInspector.inspect(source),
      keepMetadata: true,
    );
    artifacts['apple-alpha.heic'] = result.bytes;
    final before = await _read(source);
    final after = await _read(result.bytes);
    expect((after.width, after.height), (before.width, before.height));
    var worst = 0;
    for (final p in after) {
      final d = (p.a.toInt() - before.getPixel(p.x, p.y).a.toInt()).abs();
      worst = d > worst ? d : worst;
    }
    report['apple-alpha-worst'] = worst;
    expect(worst, lessThanOrEqualTo(16));
  });

  // ImageIO reads Android's files: the pattern's alpha, and Apple's own
  // image through Android with its alpha upright.
  testWidgets('the iPhone reads the Android HEIC with its alpha', (_) async {
    if (!Platform.isIOS) return;
    final docs = await getApplicationDocumentsDirectory();
    final dir = '${docs.path}/preservation-fixtures/heic-alpha';
    for (final name in ['transparent-png.heic', 'transparent-png-meta.heic']) {
      final out = await _read(await File('$dir/$name').readAsBytes());
      expect((out.width, out.height), (_w, _h));
      var worst = 0;
      var sum = 0;
      for (final p in out) {
        final d = (p.a.toInt() - _alpha(p.x.toInt(), p.y.toInt())).abs();
        worst = d > worst ? d : worst;
        sum += d;
      }
      report['ios-$name'] = {'worst': worst, 'mean': sum / (_w * _h)};
      expect(sum / (_w * _h), lessThan(0.5));
      expect(worst, lessThanOrEqualTo(16));
    }
    final before = await _read(
      await File('$dir/apple_heic_alpha.heic').readAsBytes(),
    );
    final after = await _read(
      await File('$dir/apple-alpha.heic').readAsBytes(),
    );
    expect((after.width, after.height), (before.width, before.height));
    var worst = 0;
    for (final p in after) {
      final d = (p.a.toInt() - before.getPixel(p.x, p.y).a.toInt()).abs();
      worst = d > worst ? d : worst;
    }
    report['ios-apple-alpha-worst'] = worst;
    expect(worst, lessThanOrEqualTo(16));
  });
}

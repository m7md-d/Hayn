// IMG-19 on an Android phone: a transparent image to HEIC through the app's
// encoder (HeicTiles writes the colour and alpha grids, DarkLib joins them),
// read back through the app's Android decode with the alpha restored. The
// HEIC files come back as artifacts for ImageIO on the Mac and the iPhone
// (tool/heic_alpha/read_alpha.swift). Run with
// HAYN_TEST_TARGET=integration_test/heic_alpha_device_test.dart
// tool/test_android_device.sh. On an iPhone the same file reads those
// artifacts through ImageIO, copied into Documents/preservation-fixtures/
// heic-alpha/ with Apple's apple_heic_alpha.heic (tool/test_ios_device.sh).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:flutter/painting.dart' show Rect;
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/core/diagnostics/media_diagnostics.dart';
import 'package:hayn/features/image_ops/data/image_crop_task.dart';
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

/// [name] when the computer serves it, else null.
Future<Uint8List?> _optionalFixture(String name) async {
  final client = HttpClient();
  try {
    final res = await (await client.getUrl(
      Uri.parse('$_fixturesUrl/$name'),
    )).close();
    if (res.statusCode != HttpStatus.ok) return null;
    final b = BytesBuilder(copy: false);
    await for (final chunk in res) {
      b.add(chunk);
    }
    return b.takeBytes();
  } finally {
    client.close();
  }
}

/// The process's resident memory now, in MB (VmRSS). The peak counter
/// cannot be reset by an app, so the test samples this while it works.
int _rssMb() {
  final line = File(
    '/proc/self/status',
  ).readAsLinesSync().firstWhere((l) => l.startsWith('VmRSS:'));
  return int.parse(line.split(RegExp(r'\s+'))[1]) ~/ 1024;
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
Future<img.Image> _read(Uint8List heic, {int maxEdge = 0}) async {
  final png = await NativeImageEncoder.bakeUpright(
    source: heic,
    keepMetadata: false,
    keepOriginalTime: false,
    maxEdge: maxEdge,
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

  // A transparent PNG cropped to HEIC on Android: RegionCrop sends the crop
  // to HeicTiles with the alpha grid, joined by DarkLib (IMG-19). The
  // reference is the same crop by the app's Dart transform of the source.
  testWidgets('a transparent PNG cropped to HEIC keeps its alpha', (_) async {
    if (!Platform.isAndroid) return;
    final source = _source();
    const fraction = Rect.fromLTWH(0.1, 0.2, 0.7, 0.6);
    final result = await ImageCropTask.crop(
      source,
      rotationQuarters: 1,
      flipH: true,
      flipV: false,
      cropFraction: fraction,
      format: DefaultFormat.heic,
      quality: 90,
      keepMetadata: true,
      caps: FormatCapabilities.detect(),
    );
    expect(result, isNotNull);
    expect(result!.format, DefaultFormat.heic);
    expect(result.backend, MediaBackend.androidHeic);
    artifacts['crop-transparent.heic'] = result.bytes;
    expect((await DarkLibCore.inspect(result.bytes))!.alpha, Presence.present);

    final decoded = img.decodePng(source)!;
    final want = transformRgba(
      decoded.getBytes(order: img.ChannelOrder.rgba),
      _w,
      _h,
      1,
      true,
      false,
      fraction.left,
      fraction.top,
      fraction.width,
      fraction.height,
    )!;
    final expected = img.decodePng(want.png)!;
    final out = await _read(result.bytes);
    expect((out.width, out.height), (expected.width, expected.height));
    var worst = 0;
    var sum = 0;
    for (final p in out) {
      final d = (p.a.toInt() - expected.getPixel(p.x, p.y).a.toInt()).abs();
      worst = d > worst ? d : worst;
      sum += d;
    }
    final mean = sum / (out.width * out.height);
    report['crop-alpha'] = {
      'size': '${out.width}x${out.height}',
      'worst': worst,
      'mean': mean,
    };
    // One pixel of rounding at the crop's edges is allowed; the ramp moves
    // a level per 4 px, the blocks are 0 or 255.
    expect(mean, lessThan(1));
  });

  // Large images (docs/31): time and peak memory of a 24 MP transparent PNG
  // and Apple's transparent HEIC of it, against the same picture opaque, and
  // the output's alpha against the source's (both read at 1500 px). Runs when
  // the computer serves the large-*.png/heic made by the study script.
  testWidgets('large transparent images to HEIC: time, memory, alpha', (
    _,
  ) async {
    if (!Platform.isAndroid) return;
    for (final name in [
      'large-rgb.png',
      'large-opaque-rgba.png',
      'large-alpha.png',
      'large-alpha.heic',
    ]) {
      final source = await _optionalFixture(name);
      if (source == null) {
        report['large'] = 'not served';
        return;
      }
      final facts = await SourceInspector.inspect(source);
      // Three runs: a phone's timings move with its temperature.
      final times = <int>[];
      final peaks = <int>[];
      late EncodedImage result;
      for (var run = 0; run < 3; run++) {
        final before = _rssMb();
        var peak = before;
        final sampler = Timer.periodic(const Duration(milliseconds: 20), (_) {
          final now = _rssMb();
          if (now > peak) peak = now;
        });
        final watch = Stopwatch()..start();
        try {
          result = await ImageEncoder.encode(
            source: source,
            target: DefaultFormat.heic,
            quality: 90,
            facts: facts,
            keepMetadata: true,
          );
        } finally {
          sampler.cancel();
        }
        times.add(watch.elapsedMilliseconds);
        peaks.add(peak - before);
      }
      final entry = <String, Object>{
        'ms': times,
        'rssRiseMb': peaks,
        'bytes': result.bytes.length,
        'alpha': '${(await DarkLibCore.inspect(result.bytes))!.alpha}',
      };
      if (facts.alpha == true) {
        final a = await _read(source, maxEdge: 1500);
        final b = await _read(result.bytes, maxEdge: 1500);
        expect((b.width, b.height), (a.width, a.height));
        var worst = 0;
        var sum = 0;
        for (final p in b) {
          final d = (p.a.toInt() - a.getPixel(p.x, p.y).a.toInt()).abs();
          worst = d > worst ? d : worst;
          sum += d;
        }
        entry['alphaWorst'] = worst;
        entry['alphaMean'] = sum / (b.width * b.height);
        expect(sum / (b.width * b.height), lessThan(0.5));
        expect(worst, lessThanOrEqualTo(24));
      }
      report['large $name'] = entry;
    }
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

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';

// Orientation as the device album shows it (docs/26-ORIENTATION-TESTS.md).
//
// The fixtures are four-colour quadrant images written by Apple ImageIO
// (test_native/orientation_quadrants.swift): red top-left, green top-right,
// blue bottom-left, yellow bottom-right, landscape, at every orientation.
// What the original must look like is fixed by the formats, not by any one
// reader (_expected): JPEG and HEIC show their EXIF / irot+imir orientation,
// so they show the canonical picture; AVIF readers apply irot/imir only and
// ignore an EXIF tag (HEIF/MIAF), so Apple's EXIF-only AVIF (irot 0) shows its
// stored pixels. iOS Photos and Google Photos both show them so (2026-11-29,
// docs/26). For each fixture:
//   1. save it to the gallery and read back the gallery's thumbnail, which
//      must match _expected (Android's MediaStore thumbnail applies EXIF to
//      AVIF, unlike Google Photos: that is reported, it is also Hayn's grid);
//   2. convert it the way Hayn does (ImageEncoder.encode) to each target,
//      save the result to the gallery, and read back its thumbnail;
//   3. require the result to show the same picture as _expected.
// The thumbnails and outputs are exported for an independent check on the Mac
// (orientation_quadrants.swift check). On iOS each original is followed by its
// outputs in a "Hayn Orientation" album, to look at in Photos.
// Runners: tool/test_ios_preservation.sh (iOS simulator, fixtures copied into
// Documents) and tool/test_android_device.sh (fixtures served over adb
// reverse, artifacts returned in the drive report). Never run on a personal
// library: everything is saved to the gallery and left there.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late List<String> fixtures;
  AssetPathEntity? album;
  final report = <Map<String, Object?>>[];

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    final permission = await PhotoManager.requestPermissionExtend();
    expect(
      permission.isAuth,
      isTrue,
      reason: 'Runner must grant Photos access',
    );
    fixtures = [
      for (final (fmt, ext) in [
        ('avif', 'avif'),
        ('heic', 'heic'),
        ('jpeg', 'jpg'),
      ])
        for (var o = 1; o <= 8; o++) 'q-$fmt-o$o.$ext',
      for (final o in [3, 6, 8]) 'q-avifirot-o$o.avif',
    ];
    if (Platform.isIOS) {
      album = await PhotoManager.editor.darwin.createAlbum('Hayn Orientation');
    }
  });

  tearDownAll(() async {
    await _artifact(
      'orientation-report.json',
      utf8.encode(const JsonEncoder.withIndent('  ').convert(report)),
    );
    if (Platform.isAndroid) {
      binding.reportData = {
        'artifacts': {
          for (final e in _artifacts.entries) e.key: base64Encode(e.value),
        },
      };
    }
  });

  testWidgets(
    'gallery shows each original and conversion as its format means',
    (_) async {
      final targets = [
        DefaultFormat.jpeg,
        DefaultFormat.png,
        DefaultFormat.avif,
        if (Platform.isIOS) DefaultFormat.heic,
      ];
      final failures = <String>[];
      for (final name in fixtures) {
        final stem = name.substring(0, name.lastIndexOf('.'));
        final bytes = await _fixture(name);

        final source = await GallerySaver.saveImage(bytes, filename: name);
        expect(
          source,
          isNotNull,
          reason: '$name: gallery refused the original',
        );
        await _group(album, source!);
        final shownSource = await _albumLayout(source, 'album-$stem.png');
        final expected = _expected(stem);
        final entry = <String, Object?>{
          'fixture': name,
          'expected': expected.describe(),
          'album': shownSource.describe(),
          'outputs': <String, Object?>{},
        };
        report.add(entry);
        if (shownSource != expected) {
          failures.add(
            '$stem: gallery thumbnail shows ${shownSource.describe()}, '
            'the format means ${expected.describe()}',
          );
        }

        final facts = await SourceInspector.inspect(bytes);
        for (final target in targets) {
          final label = '$stem-to-${target.name}';
          EncodedImage encoded;
          try {
            encoded = await ImageEncoder.encode(
              source: bytes,
              target: target,
              quality: 90,
              facts: facts,
              keepMetadata: true,
            );
          } catch (e) {
            failures.add('$label: encode failed ($e)');
            (entry['outputs'] as Map)[target.name] = 'encode failed: $e';
            continue;
          }
          await _artifact('out-$label.${encoded.extension}', encoded.bytes);
          final saved = await GallerySaver.saveImage(
            encoded.bytes,
            filename: 'orientation-$label.${encoded.extension}',
          );
          if (saved == null) {
            failures.add('$label: gallery refused the output');
            continue;
          }
          await _group(album, saved);
          final shownOut = await _albumLayout(saved, 'album-$label.png');
          (entry['outputs'] as Map)[target.name] = {
            'album': shownOut.describe(),
            'backend': encoded.backend?.name,
            'format': encoded.format.name,
          };
          if (shownOut != expected) {
            failures.add(
              '$label: shows ${shownOut.describe()}, '
              'the original means ${expected.describe()}',
            );
          }
        }
      }
      expect(failures, isEmpty, reason: failures.join('\n'));
    },
  );
}

const _names = ['red', 'green', 'blue', 'yellow'];
const _canonical = _Layout(true, _names);

/// The picture each fixture means. `q-avif-oN` is Apple ImageIO's AVIF: EXIF
/// orientation N and irot 0, so an AVIF reader shows the stored pixels, which
/// make_ wrote as the canonical picture under the inverse of N (layouts as
/// ImageIO and Google Photos showed them, 2026-11-29). Every other fixture
/// means the canonical picture.
_Layout _expected(String stem) {
  final avif = RegExp(r'^q-avif-o(\d)$').firstMatch(stem);
  if (avif == null) return _canonical;
  return switch (int.parse(avif.group(1)!)) {
    2 => const _Layout(true, ['green', 'red', 'yellow', 'blue']),
    3 => const _Layout(true, ['yellow', 'blue', 'green', 'red']),
    4 => const _Layout(true, ['blue', 'yellow', 'red', 'green']),
    5 => const _Layout(false, ['red', 'blue', 'green', 'yellow']),
    6 => const _Layout(false, ['green', 'yellow', 'red', 'blue']),
    7 => const _Layout(false, ['yellow', 'green', 'blue', 'red']),
    8 => const _Layout(false, ['blue', 'red', 'yellow', 'green']),
    _ => _canonical,
  };
}

const _rgb = [
  [230, 20, 20],
  [20, 200, 20],
  [20, 40, 230],
  [240, 220, 20],
];

/// What the album thumbnail shows: landscape or portrait, and the colour at
/// each quadrant centre (top-left, top-right, bottom-left, bottom-right).
class _Layout {
  const _Layout(this.landscape, this.quads);
  final bool landscape;
  final List<String> quads;

  String describe() =>
      '${landscape ? 'landscape' : 'portrait'} ${quads.join(' ')}';

  @override
  bool operator ==(Object other) =>
      other is _Layout && other.describe() == describe();

  @override
  int get hashCode => describe().hashCode;
}

Future<_Layout> _albumLayout(AssetEntity asset, String artifact) async {
  final png = await asset.thumbnailDataWithSize(
    const ThumbnailSize(400, 400),
    format: ThumbnailFormat.png,
  );
  expect(png, isNotNull, reason: '$artifact: album gave no thumbnail');
  await _artifact(artifact, png!);
  final image = img.decodePng(png)!;
  final quads = <String>[];
  for (final (fx, fy) in [
    (0.25, 0.25),
    (0.75, 0.25),
    (0.25, 0.75),
    (0.75, 0.75),
  ]) {
    final p = image.getPixel(
      (image.width * fx).floor(),
      (image.height * fy).floor(),
    );
    var best = 0;
    var bestD = 1 << 30;
    for (var k = 0; k < _rgb.length; k++) {
      final dr = p.r.toInt() - _rgb[k][0];
      final dg = p.g.toInt() - _rgb[k][1];
      final db = p.b.toInt() - _rgb[k][2];
      final d = dr * dr + dg * dg + db * db;
      if (d < bestD) {
        bestD = d;
        best = k;
      }
    }
    quads.add(_names[best]);
  }
  return _Layout(image.width > image.height, quads);
}

/// iOS: link the asset into the test album (a link, not a copy).
Future<void> _group(AssetPathEntity? album, AssetEntity asset) async {
  if (album == null) return;
  await PhotoManager.editor.copyAssetToPath(asset: asset, pathEntity: album);
}

const _served = String.fromEnvironment('HAYN_FIXTURES');

/// iOS: copied into Documents by the runner. Android: served from the host.
Future<Uint8List> _fixture(String name) async {
  if (Platform.isIOS) {
    final documents = await getApplicationDocumentsDirectory();
    return File('${documents.path}/orientation-fixtures/$name').readAsBytes();
  }
  expect(_served, isNotEmpty, reason: 'Run via tool/test_android_device.sh');
  final client = HttpClient();
  try {
    final response = await (await client.getUrl(
      Uri.parse('$_served/orientation-fixtures/$name'),
    )).close();
    expect(response.statusCode, HttpStatus.ok, reason: name);
    return await consolidateHttpClientResponseBytes(response);
  } finally {
    client.close();
  }
}

final _artifacts = <String, List<int>>{};

/// iOS: written to Documents (the runner exports them). Android: returned in
/// the drive report.
Future<void> _artifact(String name, List<int> bytes) async {
  if (Platform.isAndroid) {
    _artifacts[name] = bytes;
    return;
  }
  final documents = await getApplicationDocumentsDirectory();
  final directory = Directory('${documents.path}/orientation-results');
  await directory.create(recursive: true);
  await File('${directory.path}/$name').writeAsBytes(bytes);
}

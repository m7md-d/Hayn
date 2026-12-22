import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/diagnostics/media_diagnostics.dart';
import 'package:hayn/core/isolates/heavy_work.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/image_probe.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/src/rust/api/metadata.dart' show readMetadataSummary;

// G2 (docs/perf-audit-handoff.md) on iOS: an 8-bit JPEG to a 10-bit HEIC is
// admitted for the VideoToolbox tiles (2 B/px). When the tiles fail (forced
// by `debugHeicTilesFailure`, debug builds only), ImageIO's full-frame 16-bit
// redraw runs only once the admission grew to 16 B/px, and never past 50 MP.
// When only ImageIO's metadata copy after the tiles fails, DarkLib writes the
// metadata into the tiles and nothing is redrawn (user decision 2026-12-20).
// The output is read back by DarkLib, not by ImageIO that wrote it. Fixtures:
// 8000x6000 and 8250x6200 from ffmpeg testsrc2 (the first also with EXIF:
// camera, dates, GPS, orientation 6), from Documents/batch-fixtures or
// HAYN_FIXTURES.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('hayn/metadata');
  final ios = Platform.isIOS;
  late Uint8List p48;
  late Uint8List p48exif;
  late Uint8List p51;
  late Uint8List gainMap;

  setUpAll(() async {
    if (!ios) return;
    expect(await DarkLibCore.ensureReady(), isTrue);
    p48 = await _fixture('photo-48mp.jpg');
    p48exif = await _fixture('photo-48mp-exif.jpg');
    p51 = await _fixture('photo-51mp.jpg');
    gainMap = await _fixture('seine_sdr_gainmap_srgb.jpg');
  });
  tearDownAll(() async {
    if (!ios) return;
    await _dropFixtures([
      'photo-48mp.jpg',
      'photo-48mp-exif.jpg',
      'photo-51mp.jpg',
      'seine_sdr_gainmap_srgb.jpg',
    ]);
  });
  tearDown(() async {
    if (!ios) return;
    await channel.invokeMethod('debugHeicTilesFailure', {'mode': null});
  });

  Future<void> failing(String mode) =>
      channel.invokeMethod('debugHeicTilesFailure', {'mode': mode});

  Future<Object> encode(
    Uint8List source, {
    bool keepMetadata = false,
    bool keepOriginalTime = true,
  }) async {
    final facts = await SourceInspector.inspect(source);
    final watch = Stopwatch()..start();
    try {
      return await ImageEncoder.encode(
        source: source,
        target: DefaultFormat.heic,
        quality: 80,
        facts: facts,
        keepMetadata: keepMetadata,
        keepOriginalTime: keepOriginalTime,
        bitDepth: 10,
      );
    } on ImageEncodingFailure catch (e) {
      return e;
    } finally {
      debugPrint('G2 device: encode ${watch.elapsedMilliseconds} ms');
    }
  }

  Future<void> tenBit(Object result, int width, int height) async {
    if (result is ImageEncodingFailure) {
      debugPrint(
        'G2 device: failed with ${result.diagnostics.map((e) => '${e.backend.name}/${e.operation.name}/${e.code.name}')}',
      );
    }
    expect(result, isA<EncodedImage>(), reason: '$result');
    final out = (result as EncodedImage).bytes;
    expect(ImageProbe.sniff(out), SniffedFormat.heic);
    final read = await DarkLibCore.inspect(out);
    debugPrint(
      'G2 device: ${read?.width}x${read?.height} '
      '${read?.bitDepth} bit, ${out.length} bytes',
    );
    expect((read?.width, read?.height, read?.bitDepth), (width, height, 10));
  }

  void refused(Object result, {bool memory = false}) {
    expect(result, isA<ImageEncodingFailure>(), reason: '$result');
    final events = (result as ImageEncodingFailure).diagnostics;
    debugPrint(
      'G2 device: ${events.map((e) => '${e.backend.name}/${e.code.name}')}',
    );
    if (memory) {
      expect(
        events.map((e) => e.code),
        contains(MediaDiagnosticCode.insufficientMemory),
      );
    }
    expect(
      events.map((e) => e.backend),
      isNot(contains(MediaBackend.imageCompress)),
      reason: 'the plugin ran',
    );
  }

  testWidgets('48 MP: the tiles', (_) async {
    await tenBit(await encode(p48), 8000, 6000);
  }, skip: !ios);

  testWidgets('48 MP, tiles failed, room for the tiles only: refused', (
    _,
  ) async {
    await failing('tiles');
    final old = HeavyWork.instance;
    addTearDown(() => HeavyWork.instance = old);
    // 300 MB: the tiles' 91 MiB fit, the redraw's 732 MiB do not.
    HeavyWork.instance = HeavyWork(
      memory: () async => const DeviceMemory(available: 300 << 20, reserve: 0),
    );
    refused(await encode(p48), memory: true);
  }, skip: !ios);

  testWidgets('48 MP, tiles failed, room for the redraw: redrawn', (_) async {
    await failing('tiles');
    await tenBit(await encode(p48), 8000, 6000);
  }, skip: !ios);

  testWidgets('48 MP, metadata copy failed after the tiles: DarkLib writes '
      'it, nothing redrawn', (_) async {
    await failing('metadata');
    // Room for the tiles only: a redraw would be refused.
    final old = HeavyWork.instance;
    addTearDown(() => HeavyWork.instance = old);
    HeavyWork.instance = HeavyWork(
      memory: () async => const DeviceMemory(available: 300 << 20, reserve: 0),
    );
    // Not DarkLib's metadata model (keepOriginalTime false): ImageIO copies,
    // and here refuses.
    final result = await encode(
      p48exif,
      keepMetadata: true,
      keepOriginalTime: false,
    );
    await tenBit(result, 8000, 6000);
    final out = (result as EncodedImage).bytes;
    final source = readMetadataSummary(bytes: p48exif);
    final kept = readMetadataSummary(bytes: out);
    debugPrint(
      'G2 device: metadata source camera ${source.hasCamera} gps '
      '${source.hasGps} date ${source.hasDate} ori ${source.orientation}; '
      'output camera ${kept.hasCamera} gps ${kept.hasGps} date '
      '${kept.hasDate} ori ${kept.orientation}, irot '
      '${(await DarkLibCore.inspect(out))?.orientation}',
    );
    expect(
      (source.hasCamera, source.hasGps, source.hasDate),
      (true, true, true),
    );
    expect((kept.hasCamera, kept.hasGps), (true, true), reason: 'carried');
    expect(kept.hasDate, isFalse, reason: 'keepOriginalTime off');
    // Upright through the container's irot, not drawn upright.
    expect((await DarkLibCore.inspect(out))?.orientation, 6);
    expect(
      MediaDiagnostics.recent.map((d) => d.code),
      contains(MediaDiagnosticCode.metadataByDarkLib),
    );
    // The simulator's VideoToolbox refuses Main10: no tiles to carry onto.
  }, skip: !ios || const bool.fromEnvironment('HAYN_TEST_SIMULATOR'));

  // IMG-68: with ImageIO carrying the metadata, the source's 8-bit Depth
  // went into the redrawn 16-bit image's properties and the HEIC came out
  // 8-bit. A gain-map source with metadata always takes this path.
  testWidgets('gain map with metadata: the redraw keeps 10 bits', (_) async {
    expect((await SourceInspector.inspect(gainMap)).gainMap, isTrue);
    final result = await encode(gainMap, keepMetadata: true);
    await tenBit(result, 400, 300);
    final read = await DarkLibCore.inspect((result as EncodedImage).bytes);
    debugPrint('G2 device: gain map in the output: ${read?.gainMap}');
  }, skip: !ios);

  testWidgets('51 MP, tiles failed: no full-frame fallback at all', (_) async {
    await failing('tiles');
    refused(await encode(p51));
  }, skip: !ios);
}

const _served = String.fromEnvironment('HAYN_FIXTURES');

/// What devicectl put in Documents does not stay after the test.
Future<void> _dropFixtures(List<String> names) async {
  final dir = (await getApplicationDocumentsDirectory()).path;
  for (final name in names) {
    final f = File('$dir/batch-fixtures/$name');
    if (f.existsSync()) await f.delete();
  }
}

Future<Uint8List> _fixture(String name) async {
  final docs = File(
    '${(await getApplicationDocumentsDirectory()).path}/batch-fixtures/$name',
  );
  if (docs.existsSync()) return docs.readAsBytes();
  expect(_served, isNotEmpty, reason: 'no $name in Documents/batch-fixtures');
  final client = HttpClient();
  try {
    final response = await (await client.getUrl(
      Uri.parse('$_served/$name'),
    )).close();
    expect(response.statusCode, HttpStatus.ok, reason: name);
    return await consolidateHttpClientResponseBytes(response);
  } finally {
    client.close();
  }
}

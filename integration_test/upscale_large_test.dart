import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/core/storage/app_temp_cleanup.dart';
import 'package:hayn/features/image_ops/data/image_upscale_task.dart';
import 'package:hayn/features/image_ops/data/region_image.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

// IMG-75: photos above the upscale's limit, with the limit turned off, through
// the app's own task: the memory it takes, how good its time left is, and the
// saved picture against the source in the same places. The gallery is neither
// read nor written: photo_manager's channel is answered here.
//
// HAYN_FIXTURES serves the files of HAYN_LARGE ("name.jpg:heic,name.jpg:jpeg")
// and takes the results by PUT; without it (an iPhone) they are read from
// Documents/video-research and the results stay on the phone's temp folder
// until the test ends.
const _served = String.fromEnvironment('HAYN_FIXTURES');
const _cases = String.fromEnvironment(
  'HAYN_LARGE',
  defaultValue:
      'p26r.jpg:heic,p26r.jpg:jpeg,p48.jpg:heic,p48.heic:heic,'
      'p108.jpg:jpeg',
);

/// Doubles the pixels in place of the model, for an emulator whose graphics
/// take half an hour for one photo: the strips and the encoders are the same.
const _standIn = bool.fromEnvironment('HAYN_STAND_IN');

Uint8List _double(Uint8List tile) {
  const side = 608;
  final out = Uint8List(tile.length * 4);
  for (var y = 0; y < side * 2; y++) {
    for (var x = 0; x < side * 2; x++) {
      final from = ((y >> 1) * side + (x >> 1)) * 3;
      final to = (y * side * 2 + x) * 3;
      out[to] = tile[from];
      out[to + 1] = tile[from + 1];
      out[to + 2] = tile[from + 2];
    }
  }
  return out;
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final report = <String, Object?>{};
  Uint8List? current;
  Uint8List? kept;

  Future<Uint8List> sample(String name) async {
    if (_served.isEmpty) {
      final docs = await getApplicationDocumentsDirectory();
      return File('${docs.path}/video-research/$name').readAsBytes();
    }
    final client = HttpClient();
    final response = await (await client.getUrl(
      Uri.parse('$_served/$name'),
    )).close();
    expect(response.statusCode, HttpStatus.ok, reason: name);
    final bytes = BytesBuilder(copy: false);
    await response.forEach(bytes.add);
    client.close();
    return bytes.takeBytes();
  }

  Future<void> send(String name, Uint8List bytes) async {
    if (_served.isEmpty) return;
    final client = HttpClient();
    final request = await client.putUrl(Uri.parse('$_served/$name'));
    request.contentLength = bytes.length;
    request.add(bytes);
    await (await request.close()).drain<void>();
    client.close();
  }

  Future<Uint8List> pixels(RegionImage image, Rect rect, int sample) async {
    final tile = (await image.tile(rect, sample))!;
    final data = await tile.toByteData(format: ui.ImageByteFormat.rawRgba);
    tile.dispose();
    return data!.buffer.asUint8List();
  }

  /// The same places of both pictures, the result at half its size.
  Future<List<String>> compare(Uint8List source, Uint8List result) async {
    final before = (await RegionImage.open(source))!;
    final after = (await RegionImage.open(result))!;
    expect((after.width, after.height), (before.width * 2, before.height * 2));
    final out = <String>[];
    for (final (fx, fy) in [(0.0, 0.0), (.5, .3), (.3, .7), (1.0, 1.0)]) {
      const side = 1024.0;
      final x = ((before.width - side) * fx / 8).floor() * 8.0;
      final y = ((before.height - side) * fy / 8).floor() * 8.0;
      final a = await pixels(before, Rect.fromLTWH(x, y, side, side), 2);
      final b = await pixels(
        after,
        Rect.fromLTWH(x * 2, y * 2, side * 2, side * 2),
        4,
      );
      expect(a.length, b.length);
      var squares = 0.0;
      for (var i = 0; i < a.length; i++) {
        if (i % 4 != 3) squares += (a[i] - b[i]) * (a[i] - b[i]);
      }
      final mse = squares / (a.length * 3 / 4);
      out.add(
        (mse == 0 ? 99 : 10 * math.log(255 * 255 / mse) / math.ln10)
            .toStringAsFixed(1),
      );
    }
    await before.close();
    await after.close();
    return out;
  }

  Future<int> leftFiles() async =>
      (await (await AppTempCleanup.temporaryDirectory()).list().toList())
          .where((f) => f.path.split('/').last.startsWith('hayn-upscale-'))
          .length;

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.fluttercandies/photo_manager'),
      (call) async {
        switch (call.method) {
          case 'fetchEntityProperties':
            return {
              'id': 'large',
              'type': 1,
              'width': 16,
              'height': 16,
              'duration': 0,
              'title': 'large.jpg',
              'createDt': 1741064767,
            };
          case 'systemVersion':
            return '35';
          case 'getOriginBytes':
            return current;
          case 'getFullFile':
            final dir = await getTemporaryDirectory();
            final file = File('${dir.path}/large-source');
            return (await file.writeAsBytes(current!)).path;
          case 'getTitleAsync':
            return 'large.jpg';
          case 'saveImage':
            kept = (call.arguments as Map)['image'] as Uint8List;
            return {'id': 'kept', 'type': 1, 'width': 1, 'height': 1};
        }
        throw MissingPluginException('not expected: ${call.method}');
      },
    );
    if (_standIn) {
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('hayn/upscale'),
        (call) async =>
            call.method == 'run' ? _double(call.arguments as Uint8List) : null,
      );
    }
    if (Platform.isIOS) {
      // The gallery has no such photo; every other call is the app's own.
      final messenger = binding.defaultBinaryMessenger;
      const channel = MethodChannel('hayn/metadata');
      messenger.setMockMessageHandler(channel.name, (message) async {
        final call = channel.codec.decodeMethodCall(message);
        return call.method == 'readCurrentAssetBytes'
            ? channel.codec.encodeSuccessEnvelope(null)
            : messenger.delegate.send(channel.name, message);
      });
    }
  });
  tearDownAll(() async {
    binding.reportData = report;
    final temp = await getTemporaryDirectory();
    await AppTempCleanup.deleteFileIfExists('${temp.path}/large-source');
    if (_served.isNotEmpty) return;
    final docs = await getApplicationDocumentsDirectory();
    for (final entry in _cases.split(',')) {
      await AppTempCleanup.deleteFileIfExists(
        '${docs.path}/video-research/${entry.split(':').first}',
      );
    }
  });

  for (final entry in _cases.split(',')) {
    final [name, format] = entry.split(':');
    testWidgets('$entry upscales above the limit', (tester) async {
      await tester.runAsync(() async {
        final source = current = await sample(name);
        ImageUpscaleTask task({bool large = true}) => ImageUpscaleTask(
          sourceAssetId: 'large',
          format: DefaultFormat.values.byName(format),
          quality: 80,
          allowLarge: large,
        );
        // Off, it is refused as before.
        await expectLater(
          task(large: false).run().toList(),
          throwsA(ImageUpscaleFailure.tooLarge),
        );

        final before = await leftFiles();
        final base = ProcessInfo.currentRss;
        var peak = base;
        final sampler = Timer.periodic(
          const Duration(milliseconds: 50),
          (_) => peak = math.max(peak, ProcessInfo.currentRss),
        );
        final clock = Stopwatch()..start();
        final estimates = <(int, int)>[];
        var tilesEnd = 0;
        var last = -1.0;
        TaskEvent? end;
        final job = task();
        await for (final event in job.run()) {
          end = event;
          if (event is! TaskProgress) continue;
          expect(event.progress, greaterThanOrEqualTo(last));
          last = event.progress;
          if (event.phase == 'process') tilesEnd = clock.elapsedMilliseconds;
          if (event.estimatedRemaining case final left?) {
            estimates.add((clock.elapsedMilliseconds, left.inMilliseconds));
          }
          if (event.phase != 'process' || estimates.length % 100 == 1) {
            debugPrint(
              'LARGE $entry ${event.phase} ${event.progress} '
              'left ${event.estimatedRemaining}',
            );
          }
        }
        sampler.cancel();
        expect(end, isA<TaskSucceeded>());
        await job.cleanup();
        expect(await leftFiles(), before);
        final total = clock.elapsedMilliseconds;
        // The worst miss of the time left over the tiles' own time.
        final misses = [
          for (final (at, left) in estimates)
            ((at + left - tilesEnd).abs() / tilesEnd * 100),
        ];

        final saved = kept!;
        kept = null;
        final facts = (await DarkLibCore.inspect(saved))!;
        report[entry] = {
          'size': '${facts.width}x${facts.height}',
          'bytes': saved.length,
          'totalMs': total,
          'tilesMs': tilesEnd,
          'estimates': estimates.length,
          'worstMissPercent': misses.reduce(math.max).round(),
          'baseMb': base >> 20,
          'peakMb': (peak - base) >> 20,
          'psnr': await compare(source, saved),
        };
        debugPrint('LARGE $entry ${report[entry]}');
        await send('large-$name.$format', saved);
        // Readers shrink HEIC and JPEG differently: 26 dB on the emulator for
        // files that are 37 dB alike at full size. A tile out of place or wrong
        // colours give under 20.
        for (final value in (report[entry]! as Map)['psnr'] as List<String>) {
          expect(double.parse(value), greaterThan(24));
        }
      });
    }, timeout: const Timeout(Duration(minutes: 30)));
  }
}

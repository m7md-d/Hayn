import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/image_ops/data/compress_estimate_controller.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

// T-41: what estimating a selection costs a real phone: the time to the first
// number, to the looks, the memory they take and how long they hold the UI.
// The gallery is a fake one over files served by the computer, so the phone's
// own is neither read nor written. Run in profile mode:
//   HAYN_TEST_TARGET=integration_test/estimate_phone_test.dart \
//   HAYN_EXTRA_FIXTURES=<folder>/estimate tool/test_android_device.sh <serial>
// or, on an iPhone:
//   HAYN_EXTRA_FIXTURES=<folder>/estimate tool/test_ios_device.sh \
//   integration_test/estimate_phone_test.dart <udid>
// The folder has photos by kind, listed in `estimate/list.csv`:
// kind,file,width,height.

const _base = String.fromEnvironment('HAYN_FIXTURES');

Future<Uint8List> _fixture(String name) async {
  if (Platform.isIOS) {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/estimate/$name').readAsBytes();
  }
  final client = HttpClient();
  try {
    final request = await client.getUrl(Uri.parse('$_base/estimate/$name'));
    final response = await request.close();
    expect(response.statusCode, HttpStatus.ok, reason: name);
    return await consolidateHttpClientResponseBytes(response);
  } finally {
    client.close();
  }
}

typedef _File = ({String path, int width, int height, int bytes});

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  // iOS is asked first whether a photo was edited, and has none of these. The
  // rest, the memory left too, is the phone's to answer.
  const native = MethodChannel('hayn/metadata');
  messenger.setMockMessageHandler(native.name, (message) async {
    final call = native.codec.decodeMethodCall(message);
    return call.method == 'readCurrentAssetBytes'
        ? native.codec.encodeSuccessEnvelope(null)
        : messenger.delegate.send(native.name, message);
  });

  testWidgets('estimating 64 and 1000 photos of each kind', (tester) async {
    final report = <String, String>{};
    void say(String what, String value) {
      report[what] = value;
      debugPrint('T41 $what: $value');
    }

    final index = MediaIndexDatabase(NativeDatabase.memory());
    late WidgetRef ref;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [mediaIndexDatabaseProvider.overrideWithValue(index)],
        child: Consumer(
          builder: (_, r, _) {
            ref = r;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.runAsync(() async {
      final temp = await getTemporaryDirectory();
      final dir = Directory('${temp.path}/estimate-test')..createSync();
      final kinds = <String, List<_File>>{};
      final list = String.fromCharCodes(await _fixture('list.csv'));
      for (final line in list.trim().split('\n')) {
        final [kind, name, width, height] = line.split(',');
        final bytes = await _fixture(name);
        final file = File('${dir.path}/$name')..writeAsBytesSync(bytes);
        (kinds[kind] ??= []).add((
          path: file.path,
          width: int.parse(width),
          height: int.parse(height),
          bytes: bytes.length,
        ));
      }

      for (final MapEntry(key: kind, value: files) in kinds.entries) {
        _File of(String id) => files[int.parse(id) % files.length];
        var read = 0;
        messenger.setMockMethodCallHandler(
          const MethodChannel('com.fluttercandies/photo_manager'),
          (call) async {
            if (call.method == 'systemVersion') return '37';
            final id = (call.arguments as Map)['id'] as String;
            switch (call.method) {
              case 'fetchEntityProperties':
                final (:width, :height, path: _, bytes: _) = of(id);
                return {'id': id, 'type': 1, 'width': width, 'height': height};
              case 'isLocallyAvailable':
                return true;
              case 'getFullFile':
                read++;
                return of(id).path;
              case 'getOriginBytes':
                read++;
                return File(of(id).path).readAsBytes();
            }
            return null;
          },
        );
        for (final count in [64, 1000]) {
          await index.clearAll();
          final ids = [for (var i = 0; i < count; i++) '$i'];
          await index.upsertAll([
            for (final id in ids)
              MediaAssetsCompanion.insert(
                id: id,
                type: 1,
                width: Value(of(id).width),
                height: Value(of(id).height),
                title: Value(of(id).path.split('/').last),
                // Its own, or the batch takes them all for copies.
                sizeBytes: Value(of(id).bytes + int.parse(id)),
              ),
          ]);
          await Future<void>.delayed(const Duration(seconds: 1));

          read = 0;
          final watch = Stopwatch()..start();
          final before = ProcessInfo.currentRss;
          var peak = before, last = 0;
          final gaps = <int>[];
          final beat = Timer.periodic(const Duration(milliseconds: 2), (_) {
            final now = watch.elapsedMicroseconds;
            gaps.add(now - last);
            last = now;
            peak = math.max(peak, ProcessInfo.currentRss);
          });
          final eight = Completer<int>(), all = Completer<int>();
          final estimator = CompressEstimateController(
            ref,
            onLooked: () => (eight.isCompleted ? all : eight).complete(
              watch.elapsedMilliseconds,
            ),
          );
          Future<EstimateResult?> ask(int quality) => estimator.estimate(
            ids: ids,
            target: DefaultFormat.avif,
            quality: quality,
          );
          expect(await ask(80), isNotNull);
          final first = watch.elapsedMicroseconds / 1000;
          final at8 = await eight.future, atAll = await all.future;
          beat.cancel();
          expect(read, greaterThan(0), reason: 'no photo was read');
          final again = Stopwatch()..start();
          await ask(60);
          final other = again.elapsedMicroseconds / 1000;
          gaps.sort();
          final late = gaps.where((g) => g > 16700).length;
          say(
            '$kind of $count',
            'first ${first.toStringAsFixed(1)} ms, 8 looks $at8 ms, '
                '$read looks $atAll ms, another quality '
                '${other.toStringAsFixed(1)} ms; UI held '
                '${(gaps.last / 1000).toStringAsFixed(1)} ms at most, '
                '$late times over a 60 Hz frame; memory '
                '${before >> 20} MB, ${peak >> 20} at most',
          );
          estimator.close();
        }
      }
      dir.deleteSync(recursive: true);
      await index.close();
    });
    binding.reportData = {...report};
  }, timeout: const Timeout(Duration(minutes: 10)));
}

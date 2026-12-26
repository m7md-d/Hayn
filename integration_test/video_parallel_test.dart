import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

// AUD-73 (docs/17 T-40): the app starts every video task at once. One, two and
// three 4K compressions together on a real phone: whether they finish, how long
// they take, and the memory. The gallery is neither read nor written, as in
// phone_media_test.dart, which says how to run it. The sample is
// `cam4k.mp4`: 4K HEVC with sound, 10 s.
const _served = String.fromEnvironment('HAYN_FIXTURES');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final report = <String, Object?>{};

  testWidgets('4K compressions together all finish (AUD-73)', (_) async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    final work = await (await getTemporaryDirectory()).createTemp('par-');
    addTearDown(() => work.delete(recursive: true));
    binding.reportData = report;
    final input = File('${work.path}/cam4k.mp4');
    if (Platform.isIOS) {
      final docs = await getApplicationDocumentsDirectory();
      await File('${docs.path}/video-research/cam4k.mp4').rename(input.path);
    } else {
      final client = HttpClient();
      final response = await (await client.getUrl(
        Uri.parse('$_served/cam4k.mp4'),
      )).close();
      expect(response.statusCode, HttpStatus.ok);
      await response.pipe(input.openWrite());
      client.close();
    }
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.fluttercandies/photo_manager'),
      (call) async => switch (call.method) {
        'fetchEntityProperties' => {
          'id': 'cam4k',
          'type': 2,
          'width': 3840,
          'height': 2160,
          'duration': 10,
          'title': 'cam4k.mp4',
        },
        'getFullFile' => input.path,
        'getTitleAsync' => 'cam4k.mp4',
        _ => throw MissingPluginException('not expected: ${call.method}'),
      },
    );

    final failures = <String>[];
    // One again at the end: how much of a difference is the heat.
    for (final (round, count) in [1, 2, 3, 1].indexed) {
      final baseRss = ProcessInfo.currentRss;
      final baseFree = _availableMb();
      var peak = baseRss;
      var free = baseFree;
      final sampler = Timer.periodic(const Duration(milliseconds: 50), (_) {
        peak = math.max(peak, ProcessInfo.currentRss);
        if (_availableMb() case final now?) free = math.min(free!, now);
      });
      final clock = Stopwatch()..start();
      final outcomes = await Future.wait([
        for (var i = 0; i < count; i++)
          () async {
            // Ids are times in microseconds.
            await Future<void>.delayed(Duration(milliseconds: 5 * i));
            final task = VideoCompressTask(
              assetId: 'cam4k',
              stagedInput: input,
              reviewBeforeSave: true,
              request: rust.VideoCompressRequest(
                codec: rust.VideoCodec.hevc,
                shortSide: 0,
                fps: 0,
                videoBitrate: BigInt.zero,
                quality: rust.VideoQuality.medium,
                audioBitrate: BigInt.zero,
              ),
            );
            try {
              final events = await task.run().toList();
              expect(events.last, isA<TaskSucceeded>());
              final facts = await rust.videoFacts(
                path: task.review!.output.path,
              );
              expect(task.review!.mismatch, isNull);
              expect((facts.width, facts.height), (3840, 2160));
              expect(facts.durationUs, closeTo(10e6, 200000));
              return '${clock.elapsedMilliseconds} ms '
                  '${task.encoderReport?['encoder'] ?? ''}';
            } catch (e) {
              failures.add('$count together, #$i: $e');
              return 'FAILED at ${clock.elapsedMilliseconds} ms: $e';
            } finally {
              if (task.hasRetainedResult) await task.discardResult();
              await task.cleanup();
            }
          }(),
      ]);
      sampler.cancel();
      report['$round: $count together'] = {
        'ms': clock.elapsedMilliseconds,
        'each': outcomes,
        'app peak MB over start': (peak - baseRss) >> 20,
        'device free MB': '$baseFree -> $free',
      };
      debugPrint('PARALLEL $count ${report['$round: $count together']}');
      await Future<void>.delayed(const Duration(seconds: 3));
    }
    expect(failures, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 8)));
}

/// Android's MemAvailable; null elsewhere.
int? _availableMb() {
  if (!Platform.isAndroid) return null;
  final line = File(
    '/proc/meminfo',
  ).readAsLinesSync().firstWhere((l) => l.startsWith('MemAvailable'));
  return int.parse(line.replaceAll(RegExp('[^0-9]'), '')) ~/ 1024;
}

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/isolates/heavy_work.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/audio/data/music_removal_task.dart';
import 'package:hayn/features/audio/data/native_music_remover.dart';
import 'package:hayn/features/audio/presentation/smooth_progress.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('hayn/music_removal');
  const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory tmpDir;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('hayn_music_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, (call) async {
          if (call.method == 'getTemporaryDirectory') return tmpDir.path;
          return tmpDir.path;
        });
    HeavyWork.instance = HeavyWork(memory: () async => null);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, null);
    if (await tmpDir.exists()) {
      await tmpDir.delete(recursive: true);
    }
  });

  test(
    'NativeMusicRemover parses capabilities and handles missing plugin',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'capabilities') {
              return <String, Object>{
                'available': true,
                'model': 'TIGER-DnR (music branch, 1.4M)',
                'accelerator': 'CoreML (Apple Neural Engine)',
                'sampleRate': 44100,
                'chunkSamples': 130560,
                'hopSamples': 65536,
              };
            }
            return null;
          });

      final caps = await NativeMusicRemover.capabilities();
      expect(caps.available, isTrue);
      expect(caps.sampleRate, 44100);
      expect(caps.chunkSamples, 130560);
      expect(caps.accelerator, contains('CoreML'));

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      final unavailable = await NativeMusicRemover.capabilities();
      expect(unavailable.available, isFalse);
    },
  );

  test(
    'NativeMusicRemover clamps strength and converts cancel PlatformException',
    () async {
      double? seenStrength;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'process') {
              final args = (call.arguments as Map).cast<String, Object?>();
              seenStrength = (args['strength'] as num).toDouble();
              throw PlatformException(code: 'cancelled', message: 'cancelled');
            }
            return null;
          });

      await expectLater(
        NativeMusicRemover.process(
          id: 'job-1',
          inputPath: '/in.m4a',
          outputAudioPath: '/out.m4a',
          strength: 1.5,
        ),
        throwsA(isA<MusicRemovalCancelled>()),
      );
      expect(seenStrength, 1.0);
    },
  );

  test(
    'MusicRemovalTask succeeds for audio file and returns result metrics',
    () async {
      final src = File('${tmpDir.path}/sample.m4a');
      await src.writeAsBytes(List<int>.filled(128, 1));

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            switch (call.method) {
              case 'process':
                final args = (call.arguments as Map).cast<String, Object?>();
                final outPath = args['outputAudioPath']! as String;
                await File(outPath).writeAsBytes(List<int>.filled(64, 2));
                return <String, Object>{
                  'outputPath': outPath,
                  'sampleRate': 44100,
                  'samples': 44100 * 10,
                  'chunks': 7,
                  'elapsedMs': 950,
                  'accelerator': 'CoreML (ANE)',
                  'timingsMs': {
                    'modelLoad': 20,
                    'audioRead': 10,
                    'inference': 880,
                    'audioWrite': 30,
                  },
                };
              case 'progress':
                return 0.5;
              default:
                return null;
            }
          });

      final task = MusicRemovalTask(
        input: MusicRemovalInput.audioFile(
          audioFilePath: src.path,
          displayName: 'sample.m4a',
        ),
        strength: 0.9,
        saveToGallery: false,
        keepResultFiles: true,
      );

      final events = await task.run().toList();
      expect(events.last, isA<TaskSucceeded>());
      final res = task.completedResult;
      expect(res, isNotNull);
      expect(res!.isVideo, isFalse);
      expect(res.accelerator, 'CoreML (ANE)');
      expect(res.elapsedMs, 950);
      expect(res.timingsMs, {
        'modelLoad': 20,
        'audioRead': 10,
        'inference': 880,
        'audioWrite': 30,
      });
      expect(await File(res.outputPath).exists(), isTrue);
    },
  );

  test('MusicRemovalTask propagates cancellation to native engine', () async {
    final src = File('${tmpDir.path}/long.m4a');
    await src.writeAsBytes(List<int>.filled(128, 1));

    final processCompleter = Completer<Map<String, Object>>();
    String? cancelledId;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          switch (call.method) {
            case 'process':
              return processCompleter.future;
            case 'cancel':
              cancelledId = ((call.arguments as Map)['id']) as String?;
              if (!processCompleter.isCompleted) {
                processCompleter.completeError(
                  PlatformException(code: 'cancelled', message: 'cancelled'),
                );
              }
              return null;
            case 'progress':
              return 0.2;
            default:
              return null;
          }
        });

    final task = MusicRemovalTask(
      input: MusicRemovalInput.audioFile(audioFilePath: src.path),
      saveToGallery: false,
    );

    final streamDone = task.run().toList();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await task.cancel();
    final events = await streamDone;
    await task.cleanup();

    expect(cancelledId, task.id);
    expect(events.whereType<TaskSucceeded>(), isEmpty);
    expect(task.completedResult, isNull);
  });

  test('KeyframeProgressInterpolator glides smoothly across coarse keyframes', () {
    final interp = KeyframeProgressInterpolator(estimatedDurationSeconds: 5.0);
    // Simulate coarse chunk updates: 0 -> 0.05 -> 0.24 -> 0.57 -> 0.87 -> done
    final schedule = <int, double>{
      400: 0.05,
      1200: 0.24,
      2300: 0.57,
      3400: 0.87,
    };

    var prev = 0.0;
    var maxStep = 0.0;
    var distinctFrames = 0;

    for (var ms = 0; ms <= 4500; ms += 16) {
      final now = Duration(milliseconds: ms);
      for (final entry in schedule.entries) {
        if (ms >= entry.key && ms - 16 < entry.key) {
          interp.pushKeyframe(entry.value, now);
        }
      }
      if (ms >= 3800 && ms - 16 < 3800) {
        interp.markCompleted(now);
      }

      final cur = interp.tick(now);
      expect(
        cur,
        greaterThanOrEqualTo(prev),
        reason: 'must never go backwards',
      );
      expect(cur, lessThanOrEqualTo(1.0));
      final step = cur - prev;
      if (step > maxStep) maxStep = step;
      if (step > 0.0005) distinctFrames++;
      prev = cur;
    }

    // No single 16ms frame should jump abruptly (like a raw 0.24 -> 0.57 snap).
    expect(maxStep, lessThan(0.05));
    // Must animate continuously across many frames rather than jumping 5 times.
    expect(distinctFrames, greaterThan(100));
    expect(interp.isSettledAtDone, isTrue);
    expect(interp.value, 1.0);
  });

  test('KeyframeProgressInterpolator stays below 1.0 until markCompleted', () {
    final interp = KeyframeProgressInterpolator(estimatedDurationSeconds: 2.0);
    interp.pushKeyframe(0.87, const Duration(milliseconds: 500));

    for (var ms = 0; ms <= 5000; ms += 16) {
      interp.tick(Duration(milliseconds: ms));
    }

    expect(interp.value, lessThan(1.0));
    expect(interp.isSettledAtDone, isFalse);

    interp.markCompleted(const Duration(milliseconds: 5016));
    for (var ms = 5032; ms <= 5600; ms += 16) {
      interp.tick(Duration(milliseconds: ms));
    }

    expect(interp.isSettledAtDone, isTrue);
    expect(interp.value, 1.0);
  });
}

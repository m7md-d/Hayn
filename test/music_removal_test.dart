import 'dart:async';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new_min/abstract_session.dart';
import 'package:ffmpeg_kit_flutter_new_min/src/ffmpeg_kit_factory.dart';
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
    'a second removal waits without a place from the photos (AUD-41)',
    () async {
      final src = File('${tmpDir.path}/song.m4a')..writeAsBytesSync([1]);
      final running = <String>[];
      final release = Completer<void>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method != 'process') return 0.0;
            running.add((call.arguments as Map)['id'] as String);
            await release.future;
            throw PlatformException(code: 'process');
          });
      MusicRemovalTask removal() => MusicRemovalTask(
        input: MusicRemovalInput.audioFile(audioFilePath: src.path),
        saveToGallery: false,
      );
      final tasks = [removal(), removal(), removal()];
      Future<bool> run(MusicRemovalTask task) =>
          task.run().drain<void>().then((_) => true, onError: (_) => false);
      // The first has its place before the others ask: side by side, whichever
      // made its folder first got it.
      final ends = [run(tasks[0])];
      while (running.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      ends.add(run(tasks[1]));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      ends.add(run(tasks[2]));
      var photo = false;
      await HeavyWork.instance
          .run(estimateBytes: 0, body: () async => photo = true)
          .timeout(const Duration(seconds: 2), onTimeout: () => false);
      expect(photo, isTrue, reason: 'one place is left for a photo');
      expect(running, [tasks[0].id]);

      // One cancelled while it waits never starts; the next takes its turn.
      await tasks[1].cancel();
      release.complete();
      await Future.wait(ends);
      expect(running, [tasks[0].id, tasks[2].id]);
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

  // N1: on Android the engine's PCM was encoded to AAC inside the video, then
  // again into the M4A, and that second session was out of cancel's reach.
  group('the FFmpeg sessions after the engine', () {
    int aacEncodes(List<List<String>> commands) => commands.where((c) {
      final i = c.indexOf('-c:a');
      return i >= 0 && c[i + 1] == 'aac';
    }).length;

    for (final android in [true, false]) {
      for (final video in [true, false]) {
        for (final offsetUs in [0, 480000]) {
          for (final durationMs in [null, 7983]) {
            test('android $android, video $video, offset $offsetUs, '
                'duration $durationMs', () {
              final commands = MusicRemovalTask.finishCommands(
                pcmPath: android ? '/t/a.wav' : null,
                cleanAudioPath: '/t/a.m4a',
                sourcePath: video ? '/s/v.mp4' : null,
                muxedPath: video ? '/t/v.mp4' : null,
                movieDurationMs: durationMs,
                audioOffsetUs: offsetUs,
              );
              expect(aacEncodes(commands), android ? 1 : 0);
              // The M4A is the encode's own output, made once.
              expect(
                commands.where((c) => c.last == '/t/a.m4a'),
                hasLength(android ? 1 : 0),
              );
              if (!video) {
                expect(commands, hasLength(android ? 1 : 0));
                return;
              }
              final mux = commands.last;
              expect(mux.last, '/t/v.mp4');
              // Video, audio and subtitles copied; the audio is the M4A.
              for (final kind in ['-c:v', '-c:a', '-c:s']) {
                expect(mux[mux.indexOf(kind) + 1], 'copy', reason: kind);
              }
              final audioInput = mux.lastIndexOf('-i');
              expect(mux[audioInput + 1], '/t/a.m4a');
              // VID-21: the offset and the bound apply to the audio input.
              final before = mux.sublist(mux.indexOf('-i') + 2, audioInput);
              expect(before.contains('-itsoffset'), offsetUs > 0);
              if (offsetUs > 0) {
                expect(before[before.indexOf('-itsoffset') + 1], '0.480000');
              }
              expect(before.contains('-t'), durationMs != null);
              if (durationMs != null) {
                expect(before[before.indexOf('-t') + 1], '7.983');
              }
            });
          }
        }
      }
    }
  });

  // REV-28a: an MKV with subtitles failed at the last step, as an MP4.
  test('an MKV stays an MKV with its subtitles and fonts', () {
    expect(MusicRemovalTask.muxedExtension('/s/v.MKV'), '.mkv');
    for (final other in ['/s/v.mp4', '/s/v.mov', '/s/v.webm']) {
      expect(MusicRemovalTask.muxedExtension(other), '.mp4');
    }
    expect(
      MusicRemovalTask.muxedExtension('/s/v.mkv', forCompression: true),
      '.mp4',
    );
    List<String> maps(String muxed, {bool subtitles = true}) {
      final mux = MusicRemovalTask.finishCommands(
        pcmPath: null,
        cleanAudioPath: '/t/a.m4a',
        sourcePath: '/s/v.mkv',
        muxedPath: muxed,
        subtitles: subtitles,
      ).single;
      return [
        for (final (i, arg) in mux.indexed)
          if (arg == '-map') mux[i + 1],
      ];
    }

    expect(maps('/t/v.mkv'), ['0:v', '1:a', '0:s?', '0:t?']);
    expect(maps('/t/v.mp4'), ['0:v', '1:a', '0:s?']);
    expect(maps('/t/v.mp4', subtitles: false), ['0:v', '1:a']);
  });

  // N3 and N4 with FFmpeg sessions the test finishes.
  group('fallback and ownership', () {
    const ffmpeg = MethodChannel('flutter.arthenica.com/ffmpeg_kit');
    const ffmpegEvents = MethodChannel(
      'flutter.arthenica.com/ffmpeg_kit_event',
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late List<List<String>> sessions;
    late Set<int> cancelledSessions;
    late int processCalls;
    var nextSession = 1000;
    Completer<void>? holdFfmpeg;
    Completer<void>? holdLaunch;

    setUp(() {
      sessions = [];
      cancelledSessions = {};
      processCalls = 0;
      holdFfmpeg = null;
      holdLaunch = null;
      messenger.setMockMethodCallHandler(ffmpegEvents, (_) async => null);
      messenger.setMockMethodCallHandler(ffmpeg, (call) async {
        switch (call.method) {
          case 'ffmpegSession':
            final id = ++nextSession;
            final args = ((call.arguments as Map)['arguments'] as List)
                .cast<String>();
            sessions.add(args);
            await holdLaunch?.future;
            // FFmpeg opens its output as it starts.
            await File(args.last).writeAsBytes([0]);
            // The session writes its output, then completes.
            unawaited(() async {
              await holdFfmpeg?.future;
              if (!cancelledSessions.contains(id)) {
                await File(args.last).writeAsBytes([1, 2, 3]);
              }
              FFmpegKitFactory.getFFmpegSessionCompleteCallback(id)!(
                AbstractSession.createFFmpegSessionFromMap({
                  'sessionId': id,
                  'command': '',
                }),
              );
            }());
            return {'sessionId': id, 'createTime': 0};
          case 'cancelSession':
            final id = (call.arguments as Map)['sessionId'] as int?;
            if (id != null) cancelledSessions.add(id);
            holdFfmpeg?.complete();
            return null;
          case 'abstractSessionGetReturnCode':
            final id = (call.arguments as Map)['sessionId'] as int?;
            return cancelledSessions.contains(id) ? 255 : 0;
          default:
            return null;
        }
      });
    });
    tearDown(() {
      messenger.setMockMethodCallHandler(ffmpeg, null);
      messenger.setMockMethodCallHandler(ffmpegEvents, null);
      MusicRemovalTask.androidEngine = Platform.isAndroid;
    });

    /// The engine fails the first run with [code] (none: succeeds), then
    /// writes its output; [onSecond] runs when a second run starts.
    void engine({String? code, Future<void> Function()? onSecond}) {
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'process':
            processCalls++;
            final args = (call.arguments as Map).cast<String, Object?>();
            if (processCalls == 1 && code != null) {
              throw PlatformException(code: code, message: '$code reason');
            }
            if (processCalls == 2) await onSecond?.call();
            final out = args['outputAudioPath']! as String;
            await File(out).writeAsBytes(List<int>.filled(64, 2));
            return <String, Object>{'outputPath': out};
          case 'progress':
            return 0.5;
          default:
            return null;
        }
      });
    }

    Future<File> source() async {
      final src = File('${tmpDir.path}/picked.ogg');
      await src.writeAsBytes(List<int>.filled(128, 1));
      return src;
    }

    MusicRemovalTask task(File src) => MusicRemovalTask(
      input: MusicRemovalInput.audioFile(audioFilePath: src.path),
      saveToGallery: false,
    );

    /// What is left in the temporary folder besides the picked source.
    Future<List<String>> leftovers() async => [
      for (final e in tmpDir.listSync())
        if (!e.path.endsWith('picked.ogg')) e.path.split('/').last,
    ];

    test('a refused source: one PCM extraction, one more engine run', () async {
      engine(code: 'source');
      final t = task(await source());
      final events = await t.run().toList();
      expect(events.last, isA<TaskSucceeded>());
      expect(processCalls, 2);
      expect(sessions, hasLength(1));
      expect(sessions.single, contains('pcm_s16le'));
      await t.cleanup();
      expect(await leftovers(), isEmpty, reason: 'nothing handed over');
    });

    for (final code in ['process', 'args']) {
      test('a $code failure is not retried from PCM', () async {
        engine(code: code);
        final t = task(await source());
        await expectLater(
          t.run().toList(),
          throwsA(
            isA<MusicRemovalFailure>()
                .having((f) => f.code, 'code', code)
                .having((f) => f.message, 'message', '$code reason'),
          ),
        );
        expect(processCalls, 1);
        expect(sessions, isEmpty);
        await t.cleanup();
        expect(await leftovers(), isEmpty);
      });
    }

    test('a cancel during the PCM extraction starts no engine run', () async {
      engine(code: 'source');
      holdFfmpeg = Completer<void>();
      final t = task(await source());
      final run = t.run().toList();
      while (sessions.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await t.cancel();
      final events = await run;
      expect(events.whereType<TaskSucceeded>(), isEmpty);
      expect(processCalls, 1);
      expect(cancelledSessions, isNotEmpty);
      await t.cleanup();
      expect(await leftovers(), isEmpty);
    });

    test('a cancel between the extraction and the engine run', () async {
      late MusicRemovalTask t;
      engine(code: 'source', onSecond: () => t.cancel());
      t = task(await source());
      final events = await t.run().toList();
      // The engine finished before it saw the cancel: no success is shown.
      expect(events.whereType<TaskSucceeded>(), isEmpty);
      expect(t.completedResult, isNull);
      await t.cleanup();
      expect(await leftovers(), isEmpty);
    });

    // N4: with keepResultFiles the result was nobody's until the result
    // screen opened, so a screen closed before left it behind.
    test('the result is the task\'s until it is handed over', () async {
      engine();
      final kept = task(await source());
      await kept.run().toList();
      final result = kept.handOver()!;
      await kept.cleanup();
      // A standalone audio: one file, both paths.
      expect(result.outputPath, result.cleanAudioPath);
      expect(await File(result.cleanAudioPath).exists(), isTrue);
      await File(result.cleanAudioPath).delete();

      final dropped = task(await source());
      await dropped.run().toList();
      expect(dropped.completedResult, isNotNull);
      await dropped.cleanup(); // never handed over: a screen closed first
      expect(await leftovers(), isEmpty);
    });

    // N1 review: cleanup waited on the FFmpeg session only once it was
    // launched, so one still starting wrote its output after the sweep.
    test('cleanup waits for a session still being launched', () async {
      MusicRemovalTask.androidEngine = true; // PCM, then the AAC encode
      engine();
      holdLaunch = Completer<void>();
      final t = task(await source());
      final run = t.run().toList();
      while (sessions.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(sessions.single, containsAllInOrder(['-c:a', 'aac']));
      final cancel = t.cancel();
      var cleaned = false;
      final cleanup = t.cleanup().then((_) => cleaned = true);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(cleaned, isFalse, reason: 'its session has not ended');
      holdLaunch!.complete();
      await cancel;
      await cleanup;
      expect((await run).whereType<TaskSucceeded>(), isEmpty);
      expect(await leftovers(), isEmpty);
    });
  });
}

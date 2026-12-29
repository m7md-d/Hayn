import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/audio/data/music_removal_task.dart';
import 'package:hayn/features/audio/data/native_music_remover.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

// VID-38 and VID-39 on a real phone, no gallery: the music engine's inputs are made in the
// app's temporary folder.
// - VID-38 (Android, debug build): a failure injected after each resource,
//   20 times, then a healthy run; every resource made is closed.
// - VID-39: the platform's code. A file AVFoundation stops reading half-way
//   is `source` on iOS (it used to end the audio there and report success).
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('hayn/music_removal');
  late Directory dir;
  var runs = 0;

  setUpAll(() async {
    dir = await (await getTemporaryDirectory()).createTemp('t27-');
  });
  tearDownAll(() => dir.delete(recursive: true));

  String out() =>
      '${dir.path}/out-${runs++}.${Platform.isAndroid ? 'wav' : 'm4a'}';

  Future<File> tone(String name, int seconds) async {
    final file = File('${dir.path}/$name');
    final run = await FfmpegRunner.run([
      '-v', 'error', '-y', //
      '-f', 'lavfi', '-i', 'sine=f=330:d=$seconds:sample_rate=44100',
      '-c:a', 'aac', '-b:a', '128k', '-movflags', '+faststart', file.path,
    ]);
    expect(await run.success, isTrue);
    return file;
  }

  /// [source] with 2% of its AAC frames scrambled at 60%: the tables stay
  /// whole, so a reader gets that far and then fails.
  Future<File> scrambled(File source) async {
    final b = await source.readAsBytes();
    var at = -1;
    for (var i = 4; i + 4 <= b.length; i++) {
      if (b[i] == 0x6d &&
          b[i + 1] == 0x64 &&
          b[i + 2] == 0x61 &&
          b[i + 3] == 0x74) {
        at = i - 4;
        break;
      }
    }
    expect(at, greaterThanOrEqualTo(0), reason: 'mdat');
    final size = ByteData.sublistView(b, at, at + 4).getUint32(0);
    final start = at + 8;
    final end = min(b.length, at + size);
    final data = end - start;
    final random = Random(7);
    for (var k = start + data * 60 ~/ 100; k < start + data * 62 ~/ 100; k++) {
      b[k] = random.nextInt(256);
    }
    return File('${dir.path}/scrambled.m4a')..writeAsBytesSync(b);
  }

  Future<Object> process(File input, String output) async {
    try {
      return await NativeMusicRemover.process(
        id: 't27-${runs++}',
        inputPath: input.path,
        outputAudioPath: output,
      );
    } on MusicRemovalFailure catch (failure) {
      return failure;
    }
  }

  if (Platform.isAndroid) {
    Future<(Map<String, int>, Map<String, int>)> hooks({
      String? failAt,
      bool reset = false,
      bool enabled = true,
    }) async {
      final raw = (await channel.invokeMapMethod<String, dynamic>(
        'debugMusicHooks',
        {'failAt': failAt, 'reset': reset, 'enabled': enabled},
      ))!;
      return (
        Map<String, int>.from(raw['created'] as Map),
        Map<String, int>.from(raw['closed'] as Map),
      );
    }

    Future<int> open(String kind) async {
      final (created, closed) = await hooks();
      return (created[kind] ?? 0) - (closed[kind] ?? 0);
    }

    // First, before anything loads the shared engine in this process.
    testWidgets('an engine that fails to build closes what it made', (_) async {
      await hooks(reset: true);
      final input = await tone('engine.m4a', 4);
      for (final point in ['model-2', 'buffer-last']) {
        for (var i = 0; i < 20; i++) {
          await hooks(failAt: point);
          final output = out();
          final result = await process(input, output);
          expect(
            result,
            isA<MusicRemovalFailure>().having((f) => f.code, 'code', 'process'),
            reason: '$point #$i',
          );
          expect(File(output).existsSync(), isFalse);
          await hooks();
          expect(await open('model'), 0, reason: '$point #$i models');
          expect(await open('buffer'), 0, reason: '$point #$i buffers');
        }
        final (created, _) = await hooks();
        debugPrint('device $point: created $created');
        expect(created['model'], greaterThan(0), reason: 'injection fired');
      }
      final (created, _) = await hooks();
      expect(created['buffer'], greaterThan(0), reason: 'buffers were made');
    }, timeout: const Timeout(Duration(minutes: 20)));

    testWidgets('a run that fails at any resource releases them all', (
      _,
    ) async {
      await hooks(reset: true);
      final input = await tone('steps.m4a', 4);
      // Loads the shared engine, which stays.
      expect(await process(input, out()), isA<MusicRemovalNativeResult>());
      final models = await open('model'), buffers = await open('buffer');
      expect(models, 3);
      expect(buffers, greaterThan(0));
      for (final (point, code) in [
        ('open', 'source'),
        ('configure', 'source'),
        ('start', 'source'),
        ('decode', 'source'),
        ('writer', 'process'),
      ]) {
        for (var i = 0; i < 20; i++) {
          await hooks(failAt: point);
          final output = out();
          final result = await process(input, output);
          expect(
            result,
            isA<MusicRemovalFailure>().having((f) => f.code, 'code', code),
            reason: '$point #$i',
          );
          expect(File(output).existsSync(), isFalse);
          await hooks();
          for (final kind in ['extractor', 'decoder', 'wav']) {
            expect(await open(kind), 0, reason: '$point #$i $kind');
          }
          expect(await open('model'), models, reason: 'the engine stays');
          expect(await open('buffer'), buffers);
        }
      }
      // A decoder whose stop fails is still released; the run itself is done.
      await hooks(failAt: 'stop');
      expect(await process(input, out()), isA<MusicRemovalNativeResult>());
      await hooks();
      expect(await open('decoder'), 0, reason: 'stop failed, release ran');

      // Then a healthy task.
      final output = out();
      final healthy = await process(input, output);
      expect(healthy, isA<MusicRemovalNativeResult>());
      expect(
        (healthy as MusicRemovalNativeResult).samples,
        closeTo(4 * 44100, 2048),
      );
      for (final kind in ['extractor', 'decoder', 'wav']) {
        expect(await open(kind), 0, reason: 'healthy $kind');
      }
      final (created, closed) = await hooks(enabled: false);
      debugPrint('device ledger: created $created, closed $closed');
    }, timeout: const Timeout(Duration(minutes: 20)));
  }

  testWidgets('a file no demuxer reads is a source failure', (_) async {
    final junk = File('${dir.path}/junk.m4a')
      ..writeAsBytesSync(List.generate(4096, (i) => i * 31 % 251));
    final result = await process(junk, out());
    expect(
      result,
      isA<MusicRemovalFailure>().having((f) => f.code, 'code', 'source'),
    );
  });

  testWidgets('a file that stops reading half-way', (_) async {
    final bad = await scrambled(await tone('whole.m4a', 12));
    final result = await process(bad, out());
    debugPrint('device scrambled, engine: $result');
    if (Platform.isIOS) {
      // AVAssetReader fails at 60%: no audio cut there and called done.
      expect(
        result,
        isA<MusicRemovalFailure>().having((f) => f.code, 'code', 'source'),
      );
    } else if (result is MusicRemovalNativeResult) {
      // MediaCodec may conceal the frames; then the whole length is there.
      expect(result.samples, greaterThan(11 * 44100));
    } else {
      expect(
        result,
        isA<MusicRemovalFailure>().having((f) => f.code, 'code', 'source'),
      );
    }

    // Through the task, a refused source takes FFmpeg's PCM: never a part.
    final task = MusicRemovalTask(
      input: MusicRemovalInput.audioFile(audioFilePath: bad.path),
      saveToGallery: false,
    );
    try {
      final events = await task.run().toList();
      expect(events.last, isA<TaskSucceeded>());
      final ms = await FfmpegRunner.durationMs(
        task.completedResult!.outputPath,
      );
      debugPrint('device scrambled, task: $ms ms');
      expect(ms, greaterThan(11000));
    } finally {
      await task.cleanup();
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}

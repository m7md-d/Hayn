import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

// RUN-03: cleanup after a cancel waits for FFmpeg's own completion, so it
// must come, on the real engine: mid-run, at once, twice, after the end, for
// a bad command and for several sessions. Once it has come, the output file
// must not change any more: that is what makes deleting it safe.

/// A run long enough to be cancelled in the middle: ten minutes of video.
List<String> _long(String out) => [
  '-y',
  '-f',
  'lavfi',
  '-i',
  'testsrc2=size=1280x720:rate=30:duration=600',
  '-c:v',
  'mpeg4',
  out,
];

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUp(() async {
    dir = await (await getTemporaryDirectory()).createTemp('ffmpeg-cancel-');
  });
  tearDown(() => dir.delete(recursive: true));

  /// [run]'s completion, which must come within [limit].
  Future<(bool, Duration)> settle(
    FfmpegRun run, {
    Duration limit = const Duration(seconds: 15),
  }) async {
    final watch = Stopwatch()..start();
    final ok = await run.success.timeout(limit);
    return (ok, watch.elapsed);
  }

  /// The file stays as it is once the session has completed.
  Future<void> expectStill(File file) async {
    if (!file.existsSync()) return;
    final before = file.lengthSync();
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(file.lengthSync(), before, reason: 'written after completion');
  }

  testWidgets('cancelled mid-run, it completes and stops writing', (_) async {
    final out = File('${dir.path}/long.mp4');
    var progressed = 0;
    final run = await FfmpegRunner.run(
      _long(out.path),
      onProgress: (ms) => progressed = ms,
    );
    for (var i = 0; i < 100 && progressed == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(progressed, greaterThan(0), reason: 'it was running');
    final watch = Stopwatch()..start();
    await run.cancel().timeout(const Duration(seconds: 15));
    debugPrint(
      'RUN03 mid-run: cancel returned after ${watch.elapsedMilliseconds} ms, '
      'at ${progressed / 1000} s of 600',
    );
    expect(await run.success, isFalse);
    await expectStill(out);
  });

  testWidgets('cancelled twice at once, both return', (_) async {
    final out = File('${dir.path}/twice.mp4');
    final run = await FfmpegRunner.run(_long(out.path));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final watch = Stopwatch()..start();
    await Future.wait([
      run.cancel(),
      run.cancel(),
    ]).timeout(const Duration(seconds: 15));
    debugPrint('RUN03 twice: ${watch.elapsedMilliseconds} ms');
    expect(await run.success, isFalse);
    await expectStill(out);
  });

  testWidgets('cancelled as soon as it starts, it completes', (_) async {
    final out = File('${dir.path}/at-once.mp4');
    final run = await FfmpegRunner.run(_long(out.path));
    final watch = Stopwatch()..start();
    await run.cancel().timeout(const Duration(seconds: 15));
    debugPrint('RUN03 at once: ${watch.elapsedMilliseconds} ms');
    expect(await run.success, isFalse);
    await expectStill(out);
  });

  testWidgets('cancelled after it finished, it keeps its success', (_) async {
    final out = File('${dir.path}/short.mp4');
    final run = await FfmpegRunner.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=64x64:rate=10:duration=1',
      '-c:v',
      'mpeg4',
      out.path,
    ]);
    final (ok, took) = await settle(run);
    expect(ok, isTrue);
    final watch = Stopwatch()..start();
    await run.cancel().timeout(const Duration(seconds: 5));
    debugPrint(
      'RUN03 after the end: ran ${took.inMilliseconds} ms, '
      'cancel ${watch.elapsedMilliseconds} ms',
    );
    expect(await run.success, isTrue);
    expect(out.lengthSync(), greaterThan(0));
  });

  testWidgets('a command FFmpeg refuses completes as a failure', (_) async {
    for (final args in [
      ['-i', '${dir.path}/missing.mp4', '${dir.path}/out.mp4'],
      ['-no-such-option'],
      <String>[],
    ]) {
      final run = await FfmpegRunner.run(args);
      final (ok, took) = await settle(run);
      debugPrint('RUN03 refused $args: ${took.inMilliseconds} ms');
      expect(ok, isFalse);
      await run.cancel().timeout(const Duration(seconds: 5));
    }
  });

  testWidgets('five sessions cancelled together all complete', (_) async {
    final outs = [for (var i = 0; i < 5; i++) File('${dir.path}/many$i.mp4')];
    final runs = [for (final f in outs) await FfmpegRunner.run(_long(f.path))];
    await Future<void>.delayed(const Duration(seconds: 1));
    final watch = Stopwatch()..start();
    await Future.wait([
      for (final r in runs) r.cancel(),
    ]).timeout(const Duration(seconds: 20));
    debugPrint('RUN03 five at once: ${watch.elapsedMilliseconds} ms');
    for (final r in runs) {
      expect(await r.success, isFalse);
    }
    for (final f in outs) {
      await expectStill(f);
    }
  });
}

import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:ffmpeg_kit_flutter_new_min/ffprobe_kit.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/heavy_work.dart';
import 'package:hayn/features/animated/data/image_sequence.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:hayn/features/animated/data/still_frame_source.dart';
import 'package:hayn/features/animated/presentation/animation_comparison_player.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:hayn/features/video_ops/data/frame_times.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

// The first group of docs/37-DEV-AUDIT-REVIEW.md on a device, with the real
// DarkLib, FFprobe, decoders and rav1e, and real files:
//   REV-03/04  the frame index and the still-frame HDR verdict, against
//              FFprobe decoding the same file on the same device;
//   REV-05     closing "extract a frame" while FFprobe indexes a long file;
//   REV-13     a finite comparison whose decoding falls behind its clock;
//   REV-07     cancelling an AVIF encode between two rav1e frames.
// Samples: tool/video_research/make_audit_fixtures.py, from
// Documents/audit-fixtures (iPhone, devicectl) or HAYN_FIXTURES over HTTP:
//   python3 -m http.server 8791 --bind 127.0.0.1   (in the samples folder)
//   simulator: flutter test <this> -d <udid> --no-uninstall
//              --dart-define=HAYN_FIXTURES=http://127.0.0.1:8791
//   Android:   the same after adb reverse tcp:8791 tcp:8791
//   iPhone:    devicectl copy to Documents/audit-fixtures, then flutter
//              drive --profile --keep-app-running (the app stays).
// Nothing is written to the gallery. On iOS the video is handed over by
// answering hayn/video's currentFile with the sample's path; everything
// after that (the private-copy release included) is the app's own code.

const _served = String.fromEnvironment('HAYN_FIXTURES');

/// A video asset whose file is a sample: VideoSource reads it as it reads
/// the gallery's file (Android) or the private copy (iOS, via currentFile).
class _SampleAsset extends AssetEntity {
  _SampleAsset(this.sample)
    : super(id: 'audit', typeInt: 2, width: 0, height: 0);
  final File sample;

  @override
  Future<File?> get file async => sample;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory work;
  String? current; // what currentFile answers on iOS

  Future<File> sample(String name, {Directory? into}) async {
    final file = File('${(into ?? work).path}/$name');
    await file.writeAsBytes(await _fixture(name));
    return file;
  }

  Future<StillFrameSource> open(File video, {bool defer = false}) {
    current = video.path;
    return StillFrameSource.open(_SampleAsset(video), deferVideoIndex: defer);
  }

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    work = await (await getTemporaryDirectory()).createTemp('audit-g1-');
    if (Platform.isIOS) {
      messenger.setMockMethodCallHandler(const MethodChannel('hayn/video'), (
        call,
      ) async {
        if (call.method == 'currentFile') return current;
        throw MissingPluginException(call.method);
      });
    }
  });
  tearDownAll(() async {
    messenger.setMockMethodCallHandler(const MethodChannel('hayn/video'), null);
    if (work.existsSync()) await work.delete(recursive: true);
    await _dropFixtures();
  });

  // ── REV-03 / REV-04 ───────────────────────────────────────────────────
  // DarkVid answers only where its times are FFprobe's; what it leaves goes
  // to FFprobe. Either way "extract a frame" must end with FFprobe's times,
  // or refuse what FFprobe refuses, on every sample.
  const samples = {
    'video_x264_bf.mp4': (tables: true, hdr: false),
    'video_vt_hevc_rot90.mov': (tables: true, hdr: false),
    'iphone_recording.mp4': (tables: true, hdr: false),
    'hevc_pq_colr_unspecified.mp4': (tables: true, hdr: true),
    // PQ only in the H.264 SPS VUI, no colr (REV-03).
    'avc_pq_no_colr.mp4': (tables: true, hdr: true),
    // No edit list, first frame before 0 (REV-04).
    'neg_pts_no_elst.mp4': (tables: false, hdr: false),
    'frac_rate_elst.mp4': (tables: false, hdr: false),
    'dolby_vision.mov': (tables: true, hdr: true),
  };
  for (final MapEntry(key: name, value: expected) in samples.entries) {
    testWidgets('$name: the index and HDR verdict are FFprobe\'s', (_) async {
      final file = await sample(name);
      // FFprobe decoding every frame on this device: the reference.
      final reference = await FfmpegRunner.stillFrameTimes(
        file.path,
        allowHdr: true,
      );
      final tables = await VideoFrameTimes.fromTables(
        file.path,
        allowHdr: true,
      );
      expect(tables != null, expected.tables, reason: 'who answers');
      if (tables != null) expect(tables, reference, reason: 'DarkVid times');

      String verdict(Object? e) => e == null
          ? 'shown'
          : e is UnsupportedError
          ? 'refused (HDR)'
          : 'failed: $e';
      Object? ffError, appError;
      try {
        await FfmpegRunner.stillFrameTimes(file.path);
      } catch (e) {
        ffError = e;
      }
      StillFrameSource? source;
      try {
        source = await open(file);
      } catch (e) {
        appError = e;
      }
      expect(verdict(appError), expected.hdr ? 'refused (HDR)' : 'shown');
      // Dolby Vision is refused by the app (a still needs tone mapping)
      // whatever FFprobe reports for its base layer.
      if (name != 'dolby_vision.mov') {
        expect(verdict(appError), verdict(ffError), reason: 'FFprobe agrees');
      }
      if (source != null) {
        expect(source.times, reference, reason: 'the frames offered');
        await source.close();
      }
      debugPrint(
        'REV-03/04 $name: ${reference.length} frames, '
        '${tables != null ? 'DarkVid' : 'FFprobe'} index, '
        'app ${verdict(appError)}, FFprobe ${verdict(ffError)}',
      );
      await file.delete();
    });
  }

  // ── REV-05 ────────────────────────────────────────────────────────────
  testWidgets('closing while FFprobe indexes keeps the video until it ends', (
    _,
  ) async {
    // A private copy's folder, as VideoSource makes on iOS: releasing it
    // deletes it there.
    final copy = Directory('${work.path}/hayn-video-source-audit')
      ..createSync();
    final video = await sample('long_frag.mp4', into: copy);

    final full = Stopwatch()..start();
    final all = await FfmpegRunner.stillFrameTimes(video.path);
    full.stop();
    expect(all, hasLength(600));

    final source = await open(video, defer: true);
    final events = <String>[];
    final indexing = source.indexVideo().then(
      (_) => events.add('index done'),
      onError: (Object e) => events.add('index ${e.runtimeType}'),
    );
    // FFprobe is decoding: a session of ours is running.
    await _until(() async {
      final sessions = await FFprobeKit.listFFprobeSessions();
      return sessions.isNotEmpty &&
          (await sessions.last.getState()).name == 'running';
    });
    await Future<void>.delayed(const Duration(milliseconds: 300));

    final closing = Stopwatch()..start();
    var closed = false;
    final close = source.close().then((_) {
      closing.stop();
      events.add('closed');
      closed = true;
    });
    var missing = 0;
    while (!closed) {
      if (!video.existsSync()) missing++;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (events.isNotEmpty && events.first.startsWith('index')) break;
    }
    await Future.wait([indexing, close]);

    debugPrint(
      'REV-05: full index ${full.elapsedMilliseconds} ms; close while '
      'indexing ${closing.elapsedMilliseconds} ms; ${events.join(' → ')}',
    );
    expect(missing, 0, reason: 'the file went while FFprobe read it');
    expect(events.first, startsWith('index'), reason: 'closed first');
    expect(events.last, 'closed');
    expect(copy.existsSync(), !Platform.isIOS, reason: 'released (iOS)');

    // Closed before FFprobe starts: no session at all.
    final copy2 = Directory('${work.path}/hayn-video-source-audit2')
      ..createSync();
    final video2 = await sample('long_frag.mp4', into: copy2);
    final before = (await FFprobeKit.listFFprobeSessions()).length;
    final source2 = await open(video2, defer: true);
    final indexing2 = source2.indexVideo().then((_) {}, onError: (_) {});
    await source2.close();
    await indexing2;
    expect((await FFprobeKit.listFFprobeSessions()).length, before);
    expect(copy2.existsSync(), !Platform.isIOS);
    if (copy.existsSync()) copy.deleteSync(recursive: true);
    if (copy2.existsSync()) copy2.deleteSync(recursive: true);
  });

  // T2 / D-END: FFprobe's own stop, when the index is cancelled.
  testWidgets('a cancelled FFprobe index stops before decoding it all', (
    _,
  ) async {
    final video = await sample('long_frag.mp4');
    final full = Stopwatch()..start();
    await FfmpegRunner.stillFrameTimes(video.path);
    full.stop();
    FfmpegRun? run;
    final clock = Stopwatch()..start();
    final index =
        FfmpegRunner.stillFrameTimes(
          video.path,
          onStarted: (r) => run = r,
        ).then<Object>(
          (t) => 'finished, ${t.length} frames',
          onError: (Object e) => e,
        );
    await _until(() async => run != null);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final asked = clock.elapsed;
    await run!.cancel();
    final outcome = await index;
    clock.stop();
    debugPrint(
      'T2: full ${full.elapsedMilliseconds} ms; cancel at '
      '${asked.inMilliseconds} ms, ended at ${clock.elapsedMilliseconds} '
      'ms: $outcome',
    );
    expect(outcome, isFormatException, reason: 'ran to the end');
    expect(clock.elapsed, lessThan(full.elapsed * .6));
    await video.delete();
  });

  // ── REV-13 ────────────────────────────────────────────────────────────
  testWidgets('a finite comparison that decodes behind its clock ends on '
      'the last frame', (tester) async {
    const frames = 8;
    // An original and its AVIF, as the compression screen compares them,
    // read from the files frame by frame (B1's stream mode, used when the
    // decoded frames do not fit): the device's own decode speed.
    final player = await AnimationComparisonPlayer.prepare(
      await _fixture('heavy_twice.gif'),
      await _fixture('heavy_twice.avif'),
      room: () async => 1,
    );
    addTearDown(player.dispose);
    expect(player.frames, ComparisonFrames.stream);
    expect(player.frameCount, frames);
    player.play(const TestVSync());
    final shown = <int>[0];
    final clock = Stopwatch()..start();
    // Two plays of 160 ms; then time for the last decodes to land.
    while (clock.elapsed < const Duration(seconds: 4)) {
      await tester.pump(const Duration(milliseconds: 5));
      if (player.index != shown.last) shown.add(player.index);
    }
    // Frames the clock passed while a decode was under way.
    var skipped = 0;
    for (var i = 1; i < shown.length; i++) {
      skipped += (shown[i] - shown[i - 1]) % frames - 1;
    }
    debugPrint('REV-13: shown ${shown.join(',')}; $skipped skipped');
    expect(skipped, greaterThan(0), reason: 'decoding kept up with the clock');
    expect(player.index, frames - 1);
    expect(await _centre(player.before!), frames - 1);
    expect(await _centre(player.after!), frames - 1);
  });

  // ── REV-07 ────────────────────────────────────────────────────────────
  testWidgets('cancelling an AVIF encode returns within the rav1e frame', (
    _,
  ) async {
    final gif = await compute(_noiseGif, 6);
    final size = await animationDimensions(gif);
    final tmp = await getTemporaryDirectory();
    int leftovers() => tmp
        .listSync()
        .where((e) => e.path.split('/').last.startsWith('photo-animation-'))
        .length;
    final dirsBefore = leftovers();

    final task = PhotoAnimationTask.recompress(
      sourceAssetId: 'audit',
      format: PhotoFormat.avif,
      maxEdge: null,
      quality: 75,
    );
    final progress = <Duration>[];
    final clock = Stopwatch()..start();
    task.onEncodeProgress = (_) => progress.add(clock.elapsed);
    Object? outcome;
    final encoding = task
        .preview(gif, size)
        .then<void>(
          (_) => outcome = 'finished',
          onError: (Object e) => outcome = e,
        );
    await _until(
      () async => progress.length >= 3,
      timeout: const Duration(minutes: 5),
    );
    // rav1e has just begun a frame: the old cancel waited for it.
    final frame = progress[2] - progress[1];
    final cancelled = Stopwatch()..start();
    await task.cancel();
    final cancelReturned = cancelled.elapsedMilliseconds;
    await encoding;
    cancelled.stop();
    debugPrint('REV-07: cancel() returned in $cancelReturned ms');

    expect(outcome, isA<HeavyWorkWithdrawn>());
    expect(cancelled.elapsed, lessThan(frame * .25));
    expect(leftovers(), dirsBefore, reason: 'its temporary folder');

    // The encoder is usable again at once.
    final small = await compute(_noiseGif, 2);
    final next = await PhotoAnimationTask.recompress(
      sourceAssetId: 'audit',
      format: PhotoFormat.avif,
      maxEdge: 64,
      quality: 75,
    ).preview(small, await animationDimensions(small));
    expect((await animationDimensions(next)).width, 64);
    debugPrint(
      'REV-07: rav1e frame ${frame.inMilliseconds} ms; cancel returned in '
      '${cancelled.elapsedMilliseconds} ms',
    );
  });
}

/// [frames] frames of 384×384 noise, 100 ms each: rav1e works on each.
Uint8List _noiseGif(int frames) {
  final random = math.Random(frames);
  final encoder = img.GifEncoder(samplingFactor: 30);
  for (var f = 0; f < frames; f++) {
    final image = img.Image(width: 384, height: 384);
    for (final p in image) {
      p.setRgb(random.nextInt(256), random.nextInt(256), random.nextInt(256));
    }
    encoder.addFrame(image, duration: 10);
  }
  return encoder.finish()!;
}

(int, int, int) _colour(int f) =>
    (f & 1 == 0 ? 255 : 0, f & 2 == 0 ? 255 : 0, f & 4 == 0 ? 255 : 0);

/// Which frame's colour the centre of [image] carries, or -1.
Future<int> _centre(ui.Image image) async {
  final rgba = (await image.toByteData())!;
  final at = (image.height ~/ 2 * image.width + image.width ~/ 2) * 4;
  final (r, g, b) = (
    rgba.getUint8(at),
    rgba.getUint8(at + 1),
    rgba.getUint8(at + 2),
  );
  for (var f = 0; f < 8; f++) {
    final c = _colour(f);
    if ((c.$1 - r).abs() < 40 &&
        (c.$2 - g).abs() < 40 &&
        (c.$3 - b).abs() < 40) {
      return f;
    }
  }
  return -1;
}

Future<void> _until(
  Future<bool> Function() done, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  final clock = Stopwatch()..start();
  while (!await done()) {
    if (clock.elapsed > timeout) fail('timed out after $timeout');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<Uint8List> _fixture(String name) async {
  final docs = File(
    '${(await getApplicationDocumentsDirectory()).path}/audit-fixtures/$name',
  );
  if (docs.existsSync()) return docs.readAsBytes();
  expect(_served, isNotEmpty, reason: 'no $name in Documents/audit-fixtures');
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

/// What devicectl put in Documents does not stay after the test.
Future<void> _dropFixtures() async {
  final dir = Directory(
    '${(await getApplicationDocumentsDirectory()).path}/audit-fixtures',
  );
  if (dir.existsSync()) await dir.delete(recursive: true);
}

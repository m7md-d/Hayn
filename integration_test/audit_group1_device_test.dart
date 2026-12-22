import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:ffmpeg_kit_flutter_new_min/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min/ffprobe_session.dart';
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
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;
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

  // ── REV-03 / REV-04, VID-47 ───────────────────────────────────────────
  // The reference is every frame FFprobe decodes on this device. The app's
  // index (DarkVid's tables, else FFprobe's packets, else its decoding)
  // must give the same frames, the packet index alone too; and a still
  // must be refused where the stream is PQ, HLG or Dolby Vision.
  const samples = {
    'video_x264_bf.mp4': (tables: true, hdr: false),
    'video_vt_hevc_rot90.mov': (tables: true, hdr: false),
    'iphone_recording.mp4': (tables: true, hdr: false),
    'copy_cut_midgop.mp4': (tables: true, hdr: false),
    'hevc_pq_colr_unspecified.mp4': (tables: true, hdr: true),
    // PQ only in the H.264 SPS VUI, no colr (REV-03).
    'avc_pq_no_colr.mp4': (tables: true, hdr: true),
    'dolby_vision.mov': (tables: true, hdr: true),
    // No edit list, first frame before 0 (REV-04).
    'neg_pts_no_elst.mp4': (tables: false, hdr: false),
    'frac_rate_elst.mp4': (tables: false, hdr: false),
    'mkv_x264_bframes.mkv': (tables: false, hdr: false),
    'webm_vp9.webm': (tables: false, hdr: false),
    // No presentation time in AVI packets for B-frames: decoded.
    'avi_mpeg4_bframes.avi': (tables: false, hdr: false),
  };
  for (final MapEntry(key: name, value: expected) in samples.entries) {
    testWidgets('$name: the frames and HDR verdict match a full decode', (
      _,
    ) async {
      final file = await sample(name);
      final (decoded, transfer, attached) = await _decoded(file.path);
      // Made by rewriting ctts against its bitstream (no muxer writes a
      // time before 0 without an edit list): the decoder outputs the
      // container's 90 times out of order, and two of them give way to
      // FFmpeg's guess (one past the end). The packets keep the 90 the
      // decoder attaches to the frames it outputs.
      final contradicts = name == 'neg_pts_no_elst.mp4';
      final tables = await VideoFrameTimes.fromTables(
        file.path,
        allowHdr: true,
      );
      expect(tables != null, expected.tables, reason: 'who answers');
      if (tables != null) expect(tables, decoded, reason: 'DarkVid');
      final packets = await FfmpegRunner.stillFrameTimes(
        file.path,
        allowHdr: true,
      );
      if (contradicts) {
        expect(decoded, hasLength(88));
        expect(packets, hasLength(90));
        expect(packets, attached, reason: 'the frames the decoder outputs');
      } else {
        expect(packets, decoded, reason: 'FFprobe index');
      }

      String verdict(Object? e) => e == null
          ? 'shown'
          : e is UnsupportedError
          ? 'refused (HDR)'
          : 'failed: $e';
      final want = expected.hdr ? 'refused (HDR)' : 'shown';
      if (name != 'dolby_vision.mov') {
        // The decoded frame's own transfer agrees with the sample.
        expect(
          transfer == 'smpte2084' || transfer == 'arib-std-b67',
          expected.hdr,
        );
      }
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
      expect(verdict(appError), want, reason: 'the app');
      // Dolby Vision is the app's refusal (a still needs tone mapping),
      // whatever its base layer signals.
      if (name != 'dolby_vision.mov') {
        expect(verdict(ffError), want, reason: 'FFprobe on its own');
      }
      if (source != null) {
        expect(source.times, packets, reason: 'the frames offered');
        await source.close();
      }
      debugPrint(
        'INDEX $name: ${packets.length} frames, '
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
    // AVI with B-frames: the one index FFprobe still decodes, for seconds.
    final video = await sample('long_avi.avi', into: copy);

    final full = Stopwatch()..start();
    final all = await FfmpegRunner.stillFrameTimes(video.path);
    full.stop();
    expect(all, (await _decoded(video.path)).$1);

    final source = await open(video, defer: true);
    final events = <String>[];
    final indexing = source.indexVideo().then(
      (_) => events.add('index done'),
      onError: (Object e) => events.add('index ${e.runtimeType}'),
    );
    // The index reaches its decoding session (after the first frame and
    // the packets): close now, while it decodes.
    late FFprobeSession decoding;
    await _until(() async {
      final sessions = await FFprobeKit.listFFprobeSessions();
      if (sessions.isEmpty) return false;
      decoding = sessions.last;
      return (decoding.getArguments() ?? const <String>[]).contains(
        'frame=best_effort_timestamp_time:format=start_time',
      );
    });

    final closing = Stopwatch()..start();
    final stateAtClose = (await decoding.getState()).name;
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
    expect(
      stateAtClose,
      anyOf('created', 'running'),
      reason: 'closed while FFprobe decodes',
    );
    expect(missing, 0, reason: 'the file went while FFprobe read it');
    expect(events.first, startsWith('index'), reason: 'closed first');
    expect(events.last, 'closed');
    expect(copy.existsSync(), !Platform.isIOS, reason: 'released (iOS)');

    // Closed before FFprobe starts: no session at all.
    final copy2 = Directory('${work.path}/hayn-video-source-audit2')
      ..createSync();
    final video2 = await sample('long_avi.avi', into: copy2);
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

  // VID-47: a long file DarkVid leaves to FFprobe is indexed from its
  // packets, not decoded: nothing long to cancel when the screen goes.
  testWidgets('a long fragmented file is indexed without decoding it', (
    _,
  ) async {
    final video = await sample('long_frag.mp4');
    final decoding = Stopwatch()..start();
    final (reference, _, _) = await _decoded(video.path);
    decoding.stop();
    Future<List<FFprobeSession>> sessions() => FFprobeKit.listFFprobeSessions();
    final known = {for (final s in await sessions()) s.getSessionId()};
    final indexing = Stopwatch()..start();
    final times = await FfmpegRunner.stillFrameTimes(video.path);
    indexing.stop();
    expect(times, reference);
    // What the index ran: the first frame for its transfer, then packets.
    final ran = [
      for (final s in await sessions())
        if (!known.contains(s.getSessionId())) s.getArguments() ?? <String>[],
    ];
    final took = [
      for (final s in await sessions())
        if (!known.contains(s.getSessionId())) await s.getDuration(),
    ];
    expect(ran, hasLength(2));
    expect(ran.first, containsAllInOrder(['-read_intervals', '%+#1']));
    expect(ran.last, contains('-show_packets'));
    expect(ran.last, isNot(contains('-show_frames')));

    // "Extract a frame" closed right after it starts indexing: once closed,
    // no FFprobe session is left running.
    final source = await open(video, defer: true);
    final index = source.indexVideo().then((_) {}, onError: (_) {});
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final closing = Stopwatch()..start();
    await source.close();
    closing.stop();
    for (final s in await sessions()) {
      expect((await s.getState()).name, isNot('running'));
    }
    await index;
    debugPrint(
      'VID-47: decoding ${decoding.elapsedMilliseconds} ms, index '
      '${indexing.elapsedMilliseconds} ms (sessions ${took.join(' + ')} ms), close '
      'while indexing ${closing.elapsedMilliseconds} ms',
    );
    await video.delete();
  });

  // V3 (user decision 2026-12-20): the previews of one editor session share
  // one re-wrapped copy of a fragmented video, deleted when the editor goes.
  testWidgets('two previews of a fragmented video re-wrap it once', (_) async {
    final video = await sample('frag_av.mov');
    final facts = await rust.videoFacts(path: video.path);
    expect((facts.fragmented, facts.hasAudio), (true, true));
    const photos = MethodChannel('com.fluttercandies/photo_manager');
    messenger.setMockMethodCallHandler(photos, (call) async {
      if (call.method == 'fetchEntityProperties') {
        return {'id': 'v3', 'type': 2, 'width': facts.width, 'height': 0};
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(photos, null));
    // The iOS simulator lists no hardware encoder, yet AVFoundation exports
    // there; an Android emulator has no encoder at all (14-ISSUES).
    const channel = VideoEncoderChannel.channel;
    final native = MethodChannel(
      channel.name,
      channel.codec,
      messenger.delegate,
    );
    final listed = await native.invokeMethod<Map<Object?, Object?>>('encoders');
    final none = listed?['avc'] != true && listed?['hevc'] != true;
    if (none && Platform.isAndroid) {
      debugPrint('V3: not run, this device has no video encoder');
      return;
    }
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'encoders' && none) return {'avc': true};
      return native.invokeMethod<Object?>(call.method, call.arguments);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Future<Set<int>> sessions() async => {
      for (final s in await FFmpegKit.listSessions())
        if ((s.getArguments() ?? const []).contains('-movie_timescale'))
          s.getSessionId()!,
    };
    final before = await sessions();
    final temp = await getTemporaryDirectory();
    Set<String> copies() => {
      for (final e in temp.listSync())
        if (e.path.split('/').last.startsWith('hayn-video-normalize-')) e.path,
    };
    final earlier = copies(); // left by a run that was killed
    final shared = NormalizedSource();
    addTearDown(shared.release);
    for (final at in [0, 1]) {
      final preview = VideoCompressTask(
        assetId: 'v3',
        stagedInput: video,
        request: rust.VideoCompressRequest(
          codec: rust.VideoCodec.avc,
          shortSide: 0,
          fps: 0,
          videoBitrate: BigInt.zero,
          quality: rust.VideoQuality.low,
          audioBitrate: BigInt.zero,
        ),
        reviewBeforeSave: true,
        sample: (start: Duration(seconds: at), end: Duration(seconds: at + 1)),
        normalized: shared,
      );
      try {
        final events = await preview.run().toList();
        expect(events.last, isA<TaskSucceeded>(), reason: '$events');
        expect(preview.outputMedia!.durationUs, closeTo(1000000, 50000));
      } finally {
        await preview.discardResult();
      }
    }
    final remuxed = (await sessions()).difference(before);
    bool kept() => copies().difference(earlier).isNotEmpty;
    expect(remuxed, hasLength(1), reason: 're-wrapped for each preview');
    expect(kept(), isTrue, reason: 'the editor is still open');
    await shared.release(); // the editor closes
    expect(kept(), isFalse);
    debugPrint('V3: two previews, ${remuxed.length} re-wrap');
    await video.delete();
  });

  // T2 (user decision 2026-12-20): a trim-strip thumbnail is the keyframe
  // at or before its time, the one frame decoded; long_frag.mp4 has one
  // every 8.33 s, so 16.5 s shows the one at 8.33 s.
  testWidgets('a strip thumbnail is the keyframe before its time', (_) async {
    final video = await sample('long_frag.mp4');
    Future<(Uint8List, int)> still(double s, {required bool keyframe}) async {
      final watch = Stopwatch()..start();
      final png = await FfmpegRunner.videoStill(
        video.path,
        timestampUs: (s * Duration.microsecondsPerSecond).round(),
        maxEdge: 160,
        keyframe: keyframe,
      );
      return (png, watch.elapsedMilliseconds);
    }

    final (strip, stripMs) = await still(16.5, keyframe: true);
    final (key, _) = await still(8.333333, keyframe: false);
    final (exact, exactMs) = await still(16.5, keyframe: false);
    // The same picture, to the rounding of two decoder set-ups.
    final (toKey, keyMax) = _difference(await _rgba(strip), await _rgba(key));
    final (toExact, _) = _difference(await _rgba(strip), await _rgba(exact));
    debugPrint(
      'T2: mean difference to the keyframe $toKey (max $keyMax), to the '
      'frame at 16.5 s $toExact',
    );
    expect(keyMax, lessThanOrEqualTo(3), reason: 'not the keyframe');
    expect(toExact, greaterThan(toKey), reason: 'the exact frame');
    debugPrint(
      'T2: strip thumbnail at 16.5 s $stripMs ms (keyframe), the exact '
      'frame $exactMs ms',
    );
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

/// Every frame FFprobe decodes on this device: its times less the start,
/// sorted, duplicates dropped; the first frame's transfer; and the pts the
/// decoder attached to each frame, the same way.
/// Mean and largest absolute difference of two same-sized pictures.
(double, int) _difference(List<int> a, List<int> b) {
  expect(a.length, b.length);
  var sum = 0, most = 0;
  for (var i = 0; i < a.length; i++) {
    final d = (a[i] - b[i]).abs();
    sum += d;
    if (d > most) most = d;
  }
  return (sum / a.length, most);
}

Future<List<int>> _rgba(Uint8List png) async {
  final codec = await ui.instantiateImageCodec(png);
  final image = (await codec.getNextFrame()).image;
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  codec.dispose();
  return data!.buffer.asUint8List();
}

Future<(List<int>, String?, List<int>)> _decoded(String path) async {
  final session = await FFprobeKit.executeWithArguments([
    '-v',
    'error',
    '-select_streams',
    'V:0',
    '-show_frames',
    '-show_entries',
    'frame=pts_time,best_effort_timestamp_time,color_transfer'
        ':format=start_time',
    '-of',
    'json',
    path,
  ]);
  final json = jsonDecode(await session.getOutput() ?? '{}') as Map;
  final start = double.tryParse('${json['format']?['start_time']}') ?? 0;
  final frames = json['frames'] as List? ?? [];
  List<int> times(String key) {
    final kept = <int>{};
    for (final frame in frames) {
      final t = double.tryParse('${frame[key]}');
      final us = t == null ? -1 : ((t - start) * 1000000).round();
      if (us >= 0) kept.add(us);
    }
    return kept.toList()..sort();
  }

  return (
    times('best_effort_timestamp_time'),
    frames.firstOrNull?['color_transfer'] as String?,
    times('pts_time'),
  );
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

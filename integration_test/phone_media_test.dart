import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:ffmpeg_kit_flutter_new_min/ffprobe_kit.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/animated/data/animation_files.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:hayn/features/audio/data/music_removal_task.dart';
import 'package:hayn/features/image_ops/data/region_image.dart';
import 'package:hayn/features/library/presentation/widgets/video_playback.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:hayn/features/video_ops/data/frame_times.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/features/video_ops/data/video_selection.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_review_panel.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_timeline.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

// The app's own tasks on a real phone, on made samples (docs/17 T-25, T-26,
// T-33 and VID-56). The gallery is neither read nor written: photo_manager's
// channel is answered here, so no permission is asked for either.
// Run it in profile mode, on Android as the package app.naqaa.hayn.upscaleqa
// (as tool/test_avif_arsenal.sh does), on an iPhone with
// HAYN_VIDEO_FIXTURE_DIR=<samples> tool/test_ios_device.sh. The report comes
// back in build/integration_response_data.json.
const _served = String.fromEnvironment('HAYN_FIXTURES');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final report = <String, Object?>{};
  late Directory work;
  File? current; // the "asset" the tasks open
  File? kept; // what a task saved

  void note(String name, Object? value) {
    report[name] = value;
    if (value is! String || value.length < 500)
      debugPrint('PHONE $name $value');
  }

  Future<File> sample(String name) async {
    final file = File('${work.path}/$name');
    if (Platform.isIOS) {
      final docs = await getApplicationDocumentsDirectory();
      await File('${docs.path}/video-research/$name').rename(file.path);
    } else {
      final client = HttpClient();
      final response = await (await client.getUrl(
        Uri.parse('$_served/$name'),
      )).close();
      expect(response.statusCode, HttpStatus.ok, reason: name);
      await response.pipe(file.openWrite());
      client.close();
    }
    return file;
  }

  /// [body], with its time and the memory above where it started.
  Future<Map<String, Object?>> measured(Future<void> Function() body) async {
    final base = ProcessInfo.currentRss;
    var peak = base;
    final sampler = Timer.periodic(
      const Duration(milliseconds: 25),
      (_) => peak = math.max(peak, ProcessInfo.currentRss),
    );
    final clock = Stopwatch()..start();
    try {
      await body();
    } finally {
      sampler.cancel();
    }
    return {
      'ms': clock.elapsedMilliseconds,
      'peakMb': (peak - base) >> 20,
      'baseMb': base >> 20,
    };
  }

  Future<void> frame(String name, File video, double seconds) async {
    final png = await FfmpegRunner.videoStill(
      video.path,
      timestampUs: (seconds * 1e6).round(),
      maxEdge: 480,
    );
    report['png:$name'] = base64Encode(png);
  }

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    work = await (await getTemporaryDirectory()).createTemp('phone-media-');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.fluttercandies/photo_manager'),
      (call) async {
        final file = current!;
        switch (call.method) {
          case 'fetchEntityProperties':
            return {
              'id': 'phone-media',
              'type': 2,
              'width': 16,
              'height': 16,
              'duration': 1,
              'title': file.path.split('/').last,
            };
          case 'getFullFile':
            return file.path;
          case 'getTitleAsync':
            return file.path.split('/').last;
          case 'saveImageWithPath':
            kept = await File(
              (call.arguments as Map)['path'] as String,
            ).copy('${work.path}/kept');
            return {'id': 'kept', 'type': 1, 'width': 1, 'height': 1};
        }
        throw MissingPluginException('not expected: ${call.method}');
      },
    );
  });
  tearDownAll(() async {
    await work.delete(recursive: true);
    binding.reportData = report;
  });

  /// A task run to its reviewed output, with how good its time left was.
  Future<VideoCompressTask> encode(
    String name,
    File input,
    VideoCompressTask Function() make,
  ) async {
    current = input;
    final task = make();
    final clock = Stopwatch()..start();
    final estimates = <(int, int)>[];
    final cost = await measured(() async {
      TaskEvent? last;
      await for (final event in task.run()) {
        last = event;
        if (event is TaskProgress && event.estimatedRemaining != null) {
          estimates.add((
            clock.elapsedMilliseconds,
            event.estimatedRemaining!.inMilliseconds,
          ));
        }
      }
      expect(last, isA<TaskSucceeded>());
    });
    final total = clock.elapsedMilliseconds;
    final plan = task.plan!;
    final facts = await rust.videoFacts(path: task.review!.output.path);
    note(name, {
      ...cost,
      'plan': '${plan.width}x${plan.height}@${plan.fps} hdr=${plan.hdr}',
      'out':
          '${facts.codec} ${facts.width}x${facts.height} t=${facts.transfer} '
          '10bit=${facts.tenBit} ${facts.durationUs}us audio=${facts.hasAudio}',
      'encoder': '${task.encoderReport}',
      'mismatch': '${task.review!.mismatch}',
      // Total time each estimate meant, against the real one.
      'estimated/real': [
        for (final share in [.25, .5, .75])
          if (estimates.isNotEmpty)
            () {
              final (at, left) =
                  estimates[(estimates.length * share).floor().clamp(
                    0,
                    estimates.length - 1,
                  )];
              return ((at + left) / total).toStringAsFixed(2);
            }(),
      ],
    });
    expect(task.review!.mismatch, isNull);
    expect((facts.width, facts.height), (plan.width, plan.height));
    return task;
  }

  rust.VideoCompressRequest request(rust.VideoCodec codec) =>
      rust.VideoCompressRequest(
        codec: codec,
        shortSide: 0,
        fps: 0,
        videoBitrate: BigInt.zero,
        quality: rust.VideoQuality.high,
        audioBitrate: BigInt.zero,
      );

  // VID-56: the real engine, then the MKV with every subtitle.
  testWidgets('music removal keeps an MKV with its subtitles', (_) async {
    Future<void> ffmpeg(List<String> args) async {
      final run = await FfmpegRunner.run(['-v', 'error', '-y', ...args]);
      expect(await run.success, isTrue, reason: args.join(' '));
    }

    Future<List<String>> streams(String path) async => [
      for (final s in (await FFprobeKit.getMediaInformation(
        path,
      )).getMediaInformation()!.getStreams())
        s.getCodec()!,
    ];

    final video = await sample('sdr1080.mp4');
    final srt = File('${work.path}/s.srt')
      ..writeAsStringSync('1\n00:00:00,200 --> 00:00:05,000\nمرحبا\n');
    final source = current = File('${work.path}/film.mkv');
    await ffmpeg([
      '-i', video.path, '-i', srt.path, '-map', '0', '-map', '1', //
      '-map', '1', '-c', 'copy', '-c:s:0', 'srt', '-c:s:1', 'ass', source.path,
    ]);
    final before = await streams(source.path);
    expect(before, ['h264', 'aac', 'subrip', 'ass']);
    final task = MusicRemovalTask(
      input: const MusicRemovalInput.video(assetId: 'phone-media'),
      saveToGallery: false,
    );
    final cost = await measured(() async {
      expect((await task.run().toList()).last, isA<TaskSucceeded>());
    });
    final result = task.completedResult!;
    note('mkv', {...cost, 'accelerator': result.accelerator});
    expect(result.outputPath, endsWith('.mkv'));
    expect(await streams(result.outputPath), before);
    final playback = await VideoPlayback.open(File(result.outputPath));
    expect(playback.value.duration.inMilliseconds, closeTo(12000, 200));
    await playback.play();
    final clock = Stopwatch()..start();
    while (playback.value.position.inMilliseconds < 1000 &&
        clock.elapsed.inSeconds < 15) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(playback.value.position.inMilliseconds, greaterThan(900));
    await playback.close();
    await task.cleanup();
  }, skip: !Platform.isAndroid); // Photos on iOS holds no MKV.

  // T-25: HDR through the upscaler becomes SDR, as the plain export's colours.
  for (final name in ['hlg540', 'pq1080']) {
    testWidgets('upscaling $name', (_) async {
      final input = await sample('$name.mp4');
      final task = await encode(
        '$name upscaled',
        input,
        () => VideoCompressTask.upscale(
          assetId: 'phone-media',
          stagedInput: input,
          reviewBeforeSave: true,
        ),
      );
      final plain = await encode(
        '$name to H.264',
        input,
        () => VideoCompressTask(
          assetId: 'phone-media',
          stagedInput: input,
          request: request(rust.VideoCodec.avc),
          reviewBeforeSave: true,
        ),
      );
      final facts = await rust.videoFacts(path: task.review!.output.path);
      expect(facts.transfer, isNot(anyOf(16, 18)));
      await frame('$name-upscaled', task.review!.output, 2);
      await frame('$name-plain', plain.review!.output, 2);
      final [a, b] = [
        for (final kind in ['upscaled', 'plain'])
          img.copyResize(
            img.decodePng(base64Decode(report['png:$name-$kind']! as String))!,
            width: 48,
            height: 27,
            interpolation: img.Interpolation.average,
          ),
      ];
      var sum = 0.0;
      for (final p in a) {
        final q = b.getPixel(p.x, p.y);
        sum += (p.r - q.r).abs() + (p.g - q.g).abs() + (p.b - q.b).abs();
      }
      final difference = sum / (48 * 27 * 3);
      note('$name colour difference of 255', difference.toStringAsFixed(2));
      expect(difference, lessThan(3));
      await task.discardResult();
      await plain.discardResult();
    });
  }

  // T-33, VID-45: H.264 whose stream alone says PQ, at a real length.
  testWidgets('H.264 PQ without colr is planned and written as HDR', (_) async {
    final input = await sample('avc_pq_nocolr_20s.mp4');
    expect((await rust.videoFacts(path: input.path)).transfer, 16);
    for (final codec in [rust.VideoCodec.hevc, rust.VideoCodec.avc]) {
      final task = await encode(
        'avc pq to ${codec.name}',
        input,
        () => VideoCompressTask(
          assetId: 'phone-media',
          stagedInput: input,
          request: request(codec),
          reviewBeforeSave: true,
        ),
      );
      final facts = await rust.videoFacts(path: task.review!.output.path);
      expect(facts.transfer == 16, task.plan!.hdr);
      if (!task.plan!.hdr) {
        await frame('avcpq-${codec.name}', task.review!.output, 2);
      }
      await task.discardResult();
    }
  });

  // T-26: the hardware's HEVC keeps the plan's size, alone and upscaled, and
  // the two players of the comparison stay together.
  testWidgets('HEVC at the planned size, compared', (tester) async {
    final small = await sample('small.mov');
    for (final (name, make) in [
      (
        'small HEVC',
        () => VideoCompressTask(
          assetId: 'phone-media',
          stagedInput: small,
          request: request(rust.VideoCodec.hevc),
          reviewBeforeSave: true,
        ),
      ),
      (
        'small upscaled HEVC',
        () => VideoCompressTask.upscale(
          assetId: 'phone-media',
          stagedInput: small,
          request: request(rust.VideoCodec.hevc),
          reviewBeforeSave: true,
        ),
      ),
      (
        'small upscaled',
        () => VideoCompressTask.upscale(
          assetId: 'phone-media',
          stagedInput: small,
          reviewBeforeSave: true,
        ),
      ),
    ]) {
      await (await encode(name, small, make)).discardResult();
    }

    final film = File('${work.path}/sdr1080.mp4');
    if (!film.existsSync()) await sample('sdr1080.mp4');
    final task = await encode(
      '1080p HEVC',
      film,
      () => VideoCompressTask(
        assetId: 'phone-media',
        stagedInput: film,
        request: request(rust.VideoCodec.hevc),
        reviewBeforeSave: true,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SingleChildScrollView(
            child: VideoComparisonPlayer(files: task.review!),
          ),
        ),
      ),
    );
    final viewer = find.byWidgetPredicate((w) => w is VideoComparisonPlayer);
    List<VideoPlayback> players() =>
        (tester.state(viewer) as dynamic).players as List<VideoPlayback>;
    Future<void> until(bool Function() done) async {
      final clock = Stopwatch()..start();
      while (!done() && clock.elapsed.inSeconds < 20) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(done(), isTrue);
    }

    await until(() => players().length == 2);
    final l = AppLocalizations.of(tester.element(viewer));
    final play = find.byTooltip(l.photoPlay);
    await until(() => play.evaluate().isNotEmpty);
    await tester.tap(play);
    await until(
      () => players().every((p) => p.value.position.inMilliseconds > 500),
    );
    final offsets = <int>[];
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 200));
      final [a, b] = await Future.wait([
        for (final p in players()) p.currentPosition(),
      ]);
      offsets.add((a - b).inMilliseconds);
    }
    note('comparison offsets ms', offsets);
    offsets.sort((a, b) => a.abs().compareTo(b.abs()));
    expect(offsets[offsets.length ~/ 2].abs(), lessThan(50));
    await tester.pumpWidget(const SizedBox.shrink());
    await task.discardResult();
  });

  // T-33, VID-44: the strip's first picture does not wait for the index.
  for (final name in ['strip_tables.mp4', 'strip_probe.mkv']) {
    testWidgets('the strip of $name', (tester) async {
      final video = await sample(name);
      final clock = Stopwatch()..start();
      int? first, all;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Center(
              child: VideoTimeline(
                path: video.path,
                duration: 60,
                start: 0,
                end: 60,
                onChanged: (_, _, _) {},
              ),
            ),
          ),
        ),
      );
      while (all == null && clock.elapsed.inSeconds < 20) {
        await tester.pump(const Duration(milliseconds: 8));
        final shown = tester
            .widgetList<RawImage>(find.byType(RawImage))
            .where((w) => w.image != null)
            .length;
        if (shown > 0) first ??= clock.elapsedMilliseconds;
        if (shown >= 8) all = clock.elapsedMilliseconds;
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 500));
      final index = Stopwatch()..start();
      final tables = await VideoFrameTimes.fromTables(
        video.path,
        allowHdr: true,
      );
      final tablesMs = index.elapsedMilliseconds;
      index.reset();
      final probed = tables == null
          ? await FfmpegRunner.stillFrameTimes(video.path, allowHdr: true)
          : null;
      note('strip $name', {
        'firstMs': first,
        'allMs': all,
        'tables': tables?.length,
        'tablesMs': tablesMs,
        'probe': probed?.length,
        'probeMs': probed == null ? null : index.elapsedMilliseconds,
      });
      expect(first, isNotNull);
      expect(all, isNotNull);
    });
  }

  // T-33, IMG-69: a single-item 48 MP AVIF in the viewer's reader.
  testWidgets('the first tile of a 48 MP AVIF', (_) async {
    final bytes = await (await sample('single48.avif')).readAsBytes();
    final before = work.parent.listSync().length;
    RegionImage? region;
    note(
      'avif48 open',
      await measured(() async => region = await RegionImage.open(bytes)),
    );
    expect((region!.width, region!.height), (8000, 6000));
    note(
      'avif48 first tile',
      await measured(() async {
        final tile = await region!.tile(
          const Rect.fromLTWH(3584, 2560, 512, 512),
          1,
        );
        expect(tile, isNotNull);
        tile!.dispose();
      }),
    );
    await region!.close();
    expect(work.parent.listSync().length, before, reason: 'files left');
  });

  // T-33, ANIM-15: 240 frames, held by the app until the file is written.
  testWidgets('a 240-frame WebP', (_) async {
    final film = File('${work.path}/sdr1080.mp4');
    if (!film.existsSync()) await sample('sdr1080.mp4');
    current = film;
    kept = null;
    final task = PhotoAnimationTask.fromVideo(
      sourceAssetId: 'phone-media',
      stagedInput: film,
      selection: const VideoSelection(
        trim: (start: Duration.zero, end: Duration(seconds: 12)),
      ),
      fps: 20,
      format: PhotoFormat.webp,
      maxEdge: 720,
      quality: 80,
    );
    final cost = await measured(() async {
      expect((await task.run().toList()).last, isA<TaskSucceeded>());
    });
    await task.cleanup();
    final facts = readAnimationFileFacts(kept!.path)!;
    note('webp240', {...cost, 'kb': await kept!.length() >> 10});
    expect(facts.delaysMs, List.filled(240, 50));
  });
}

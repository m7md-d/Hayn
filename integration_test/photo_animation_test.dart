import 'dart:io';
import 'dart:typed_data';
import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:hayn/features/library/presentation/widgets/animated_asset_image.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:path_provider/path_provider.dart';
import 'package:image/image.dart' as img;
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/heavy_work.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:hayn/features/animated/data/export_still_frame_task.dart';
import 'package:hayn/features/animated/data/still_frame_source.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/animated/data/image_sequence.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:hayn/features/video_ops/data/video_selection.dart';
import 'package:hayn/features/video_ops/data/video_source.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final frames = <PhotoFrame>[];
  setUpAll(() async {
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    for (var i = 0; i < 3; i++) {
      final image = img.Image(
        width: i == 1 ? 24 : 64,
        height: 48,
        numChannels: 4,
      );
      for (final p in image) {
        p.setRgba(
          i == 0 ? 255 : 0,
          i == 1 ? 255 : 0,
          i == 2 ? 255 : 0,
          p.x < 4 ? 0 : 255,
        );
      }
      final asset = await PhotoManager.editor.saveImage(
        img.encodePng(image),
        filename: 'photo-animation-$i.png',
      );
      frames.add(PhotoFrame(asset.id, [121, 375, 809][i]));
    }
  });
  for (final format in PhotoFormat.values) {
    for (final repeat in [false, true]) {
      testWidgets('gallery round trip ${format.name}, loop=$repeat', (
        tester,
      ) async {
        final task = PhotoAnimationTask(
          PhotoAnimation(
            frames: frames,
            format: format,
            looping: repeat,
            width: 64,
            height: 48,
          ),
        );
        try {
          final events = await task.run().toList();
          expect(events.last, isA<TaskSucceeded>());
          _expectEncodeProgress(events, format, from: .7);
          expect(task.outputAssetIds, hasLength(1));
          final asset = (await AssetEntity.fromId(task.outputAssetIds.single))!;
          final bytes = await asset.originBytes;
          expect(bytes, isNotNull);
          if (!repeat) {
            final provider = await loadAnimatedAsset(asset);
            expect(provider, isNotNull);
            await _expectViewerFrames(tester, provider!);
          }
          final root = await getApplicationDocumentsDirectory();
          final dir = await Directory(
            '${root.path}/photo-animation-results',
          ).create(recursive: true);
          await File(
            '${dir.path}/${repeat ? "loop" : "once"}.${format.name}',
          ).writeAsBytes(bytes!);
        } finally {
          await task.cleanup();
        }
      });
    }
  }
  testWidgets(
    'export applies a crop and shifts the frame against the right edge',
    (_) async {
      final task = PhotoAnimationTask(
        PhotoAnimation(
          frames: [
            frames.first,
            frames[1].withFraming(
              const PhotoFraming(
                crop: ui.Rect.fromLTRB(.25, 0, .75, 1),
                position: ui.Offset(1, 0),
              ),
            ),
          ],
          width: 64,
          height: 48,
          looping: false,
        ),
      );
      try {
        expect((await task.run().toList()).last, isA<TaskSucceeded>());
        final asset = (await AssetEntity.fromId(task.outputAssetIds.single))!;
        final bytes = (await asset.originBytes)!;
        final root = await getApplicationDocumentsDirectory();
        final dir = await Directory(
          '${root.path}/photo-animation-results',
        ).create(recursive: true);
        await File('${dir.path}/positioned.webp').writeAsBytes(bytes);
      } finally {
        await task.cleanup();
      }
    },
  );
  testWidgets(
    'recompression preserves the selected animated container and timeline',
    (_) async {
      final initial = PhotoAnimationTask(
        PhotoAnimation(frames: frames, width: 64, height: 48, looping: false),
      );
      try {
        expect((await initial.run().toList()).last, isA<TaskSucceeded>());
        for (final format in PhotoFormat.values) {
          final task = PhotoAnimationTask.recompress(
            sourceAssetId: initial.outputAssetIds.single,
            format: format,
            maxEdge: 48,
            quality: 65,
          );
          try {
            final events = await task.run().toList();
            expect(events.last, isA<TaskSucceeded>());
            _expectEncodeProgress(events, format, from: 0);
            final asset = (await AssetEntity.fromId(
              task.outputAssetIds.single,
            ))!;
            final source = await StillFrameSource.open(asset);
            try {
              expect(source.count, 3);
              _expectGreen(await source.read(1), 48, 36);
              final root = await getApplicationDocumentsDirectory();
              final dir = await Directory(
                '${root.path}/photo-animation-results',
              ).create(recursive: true);
              await File(
                '${dir.path}/compressed.${format.name}',
              ).writeAsBytes((await asset.originBytes)!);
            } finally {
              await source.close();
            }
          } finally {
            await task.cleanup();
          }
        }
        for (final format in [DefaultFormat.png, DefaultFormat.jpeg]) {
          final task = ExportStillFrameTask(
            sourceAssetId: initial.outputAssetIds.single,
            index: 1,
            format: format,
          );
          try {
            expect((await task.run().toList()).last, isA<TaskSucceeded>());
            final asset = (await AssetEntity.fromId(
              task.outputAssetIds.single,
            ))!;
            _expectGreen((await asset.originBytes)!, 64, 48);
          } finally {
            await task.cleanup();
          }
        }
      } finally {
        await initial.cleanup();
      }
    },
  );

  testWidgets('memory running out mid AVIF encode stops it cleanly, and the '
      'next encode runs (ANIM-12)', (_) async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    final dir = await (await getTemporaryDirectory()).createTemp('oom-');
    final normal = HeavyWork.instance;
    try {
      // Four seconds of detailed picture at 10 fps: long enough to encode
      // for the watch to see it.
      final video = File('${dir.path}/busy.mov');
      final made = await FfmpegRunner.run([
        '-f', 'lavfi', '-i', 'testsrc2=s=640x360:r=10:d=4', //
        '-c:v', 'mjpeg', '-q:v', '3', video.path,
      ]);
      expect(await made.success, isTrue);
      final asset = await GallerySaver.saveVideo(video, filename: 'busy.mov');
      expect(asset, isNotNull);
      Future<PhotoAnimationTask> task() async => PhotoAnimationTask.fromVideo(
        sourceAssetId: asset!.id,
        stagedInput: await VideoSource.current(asset),
        selection: const VideoSelection(),
        fps: 10,
        format: PhotoFormat.avif,
        maxEdge: null,
        quality: 75,
      );
      Future<List<String>> leftovers() async => [
        for (final e in (await getTemporaryDirectory()).listSync())
          if (e.path.contains('photo-animation-')) e.path,
      ];
      final before = await leftovers();

      final gate = HeavyWork.instance = _RunsOutWhileEncoding();
      final starved = await task();
      final clock = Stopwatch()..start();
      Object? failure;
      final events = <TaskEvent>[];
      try {
        await for (final e in starved.run()) {
          events.add(e);
        }
      } catch (e) {
        failure = e;
      } finally {
        await starved.cleanup();
      }
      final stoppedAfter = clock.elapsed;
      expect(
        gate.watched,
        isTrue,
        reason: 'the encode was followed: $failure $events',
      );
      expect(failure, isA<InsufficientMemory>(), reason: '$events');
      expect(events.whereType<TaskSucceeded>(), isEmpty);
      expect(starved.outputAssetIds, isEmpty, reason: 'nothing saved');
      expect(await leftovers(), before, reason: 'temporary files removed');

      HeavyWork.instance = normal;
      final next = await task();
      clock.reset();
      try {
        final run = await next.run().toList();
        expect(run.last, isA<TaskSucceeded>());
      } finally {
        await next.cleanup();
      }
      final whole = clock.elapsed;
      // ignore: avoid_print
      print(
        'ANIM12 stopped after ${stoppedAfter.inMilliseconds} ms, '
        'whole encode ${whole.inMilliseconds} ms',
      );
      expect(stoppedAfter, lessThan(whole), reason: 'stopped, not finished');
    } finally {
      HeavyWork.instance = normal;
      await dir.delete(recursive: true);
    }
  });

  testWidgets('VFR video exports the selected presentation frame', (_) async {
    final dir = await (await getTemporaryDirectory()).createTemp(
      'frame-fixture-',
    );
    try {
      final video = File('${dir.path}/frames.mov');
      final run = await FfmpegRunner.run([
        '-f',
        'lavfi',
        '-i',
        'color=red:s=64x48:r=2:d=0.5',
        '-f',
        'lavfi',
        '-i',
        'color=lime:s=64x48:r=2:d=0.5',
        '-f',
        'lavfi',
        '-i',
        'color=blue:s=64x48:r=2:d=0.5',
        '-filter_complex',
        "[0:v][1:v][2:v]concat=n=3:v=1:a=0,settb=1/1000,setpts='if(eq(N,0),0,if(eq(N,1),375,1000))'",
        '-fps_mode',
        'vfr',
        '-enc_time_base',
        '1/1000',
        '-c:v',
        'mjpeg',
        video.path,
      ]);
      expect(await run.success, isTrue);
      final asset = await GallerySaver.saveVideo(video, filename: 'frames.mov');
      expect(asset, isNotNull);
      final source = await StillFrameSource.open(asset!);
      try {
        expect(source.times, [0, 375000, 1000000]);
        _expectGreen(await source.read(1), 64, 48);
        final task = ExportStillFrameTask(
          sourceAssetId: asset.id,
          index: 1,
          videoTimestampUs: source.times[1],
          format: DefaultFormat.jpeg,
          maxEdge: 32,
        );
        try {
          expect((await task.run().toList()).last, isA<TaskSucceeded>());
          final result = (await AssetEntity.fromId(
            task.outputAssetIds.single,
          ))!;
          _expectGreen((await result.originBytes)!, 32, 24);
        } finally {
          await task.cleanup();
        }
      } finally {
        await source.close();
      }
    } finally {
      await dir.delete(recursive: true);
    }
  });

  for (final format in PhotoFormat.values) {
    testWidgets('video stretch exports trimmed and cropped ${format.name}', (
      _,
    ) async {
      final dir = await (await getTemporaryDirectory()).createTemp(
        'video-animation-',
      );
      try {
        // Magenta left half; the right half is red, then green, then blue,
        // one second each at 10 fps.
        final video = File('${dir.path}/stretch.mov');
        final run = await FfmpegRunner.run([
          for (final colour in ['red', 'lime', 'blue']) ...[
            '-f',
            'lavfi',
            '-i',
            'color=$colour:s=64x96:r=10:d=1',
          ],
          '-f',
          'lavfi',
          '-i',
          'color=magenta:s=64x96:r=10:d=3',
          '-filter_complex',
          '[0:v][1:v][2:v]concat=n=3:v=1:a=0[r];[3:v][r]hstack',
          '-c:v',
          'mjpeg',
          video.path,
        ]);
        expect(await run.success, isTrue);
        final asset = await GallerySaver.saveVideo(
          video,
          filename: 'stretch.mov',
        );
        expect(asset, isNotNull);
        final staged = await VideoSource.current(asset!);
        final task = PhotoAnimationTask.fromVideo(
          sourceAssetId: asset.id,
          stagedInput: staged,
          selection: const VideoSelection(
            trim: (
              start: Duration(milliseconds: 1000),
              end: Duration(milliseconds: 2000),
            ),
            crop: Rect.fromLTRB(.5, 0, 1, 1),
          ),
          fps: 10,
          format: format,
          maxEdge: null,
          quality: 90,
        );
        try {
          final events = await task.run().toList();
          expect(events.last, isA<TaskSucceeded>());
          _expectEncodeProgress(events, format, from: 0);
          final result = (await AssetEntity.fromId(
            task.outputAssetIds.single,
          ))!;
          final bytes = (await result.originBytes)!;
          final codec = await openImageSequence(bytes);
          try {
            expect(codec.frameCount, 10);
            for (var i = 0; i < codec.frameCount; i++) {
              final frame = await codec.getNextFrame();
              try {
                expect((frame.image.width, frame.image.height), (64, 96));
                expect(frame.duration, const Duration(milliseconds: 100));
                final pixels = (await frame.image.toByteData(
                  format: ui.ImageByteFormat.rawRgba,
                ))!;
                for (final x in [2, 32, 61]) {
                  final at = (48 * 64 + x) * 4;
                  expect(pixels.getUint8(at + 1), greaterThan(200));
                  expect(pixels.getUint8(at), lessThan(60));
                  expect(pixels.getUint8(at + 2), lessThan(60));
                }
              } finally {
                frame.image.dispose();
              }
            }
          } finally {
            codec.dispose();
          }
          await task.cleanup();
          // iOS stages a copy of the video, which cleanup releases. Android
          // reads the library's own file: cleanup must leave it (TEST-03).
          expect(await staged.exists(), Platform.isIOS ? isFalse : isTrue);
        } finally {
          await task.cleanup();
        }
      } finally {
        await dir.delete(recursive: true);
      }
    });
  }
}

Future<void> _expectViewerFrames(
  WidgetTester tester,
  ImageProvider provider,
) async {
  final stream = provider.resolve(ImageConfiguration.empty);
  final colors = <int>[];
  final done = Completer<void>();
  final listener = ImageStreamListener(
    (info, _) async {
      try {
        final pixels = (await info.image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        final offset = (info.image.width * 24 + 32) * 4;
        final channels = List.generate(3, (i) => pixels.getUint8(offset + i));
        colors.add(channels.indexOf(channels.reduce((a, b) => a > b ? a : b)));
        if (colors.length == 3 && !done.isCompleted) done.complete();
      } catch (error, trace) {
        if (!done.isCompleted) done.completeError(error, trace);
      } finally {
        info.dispose();
      }
    },
    onError: (error, trace) {
      if (!done.isCompleted) done.completeError(error, trace);
    },
  );
  stream.addListener(listener);
  try {
    final deadline = Stopwatch()..start();
    while (!done.isCompleted &&
        deadline.elapsed < const Duration(seconds: 10)) {
      await tester.pump(const Duration(milliseconds: 25));
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    await done.future.timeout(const Duration(seconds: 1));
    expect(colors.take(3), [0, 1, 2]);
  } finally {
    stream.removeListener(listener);
  }
}

void _expectGreen(List<int> bytes, int width, int height) {
  final image = img.decodeImage(Uint8List.fromList(bytes))!;
  expect((image.width, image.height), (width, height));
  final pixel = image.getPixel(width ~/ 2, height ~/ 2);
  expect(pixel.g, greaterThan(225));
  expect(pixel.r, lessThan(35));
  expect(pixel.b, lessThan(35));
}

/// AVIF saves report the encode between [from] and .95, rising (ANIM-11);
/// the other formats report none.
void _expectEncodeProgress(
  List<TaskEvent> events,
  PhotoFormat format, {
  required double from,
}) {
  final progress = events.whereType<TaskProgress>().toList();
  for (var i = 1; i < progress.length; i++) {
    expect(
      progress[i].progress,
      greaterThanOrEqualTo(progress[i - 1].progress),
    );
  }
  final encode = [
    for (final p in progress)
      if (p.phase == 'encode') p.progress,
  ];
  if (format != PhotoFormat.avif) {
    expect(encode, isEmpty);
    return;
  }
  debugPrint('AVIF save progress from $from: $encode');
  expect(encode.length, greaterThan(2));
  expect(encode.first, greaterThanOrEqualTo(from));
  expect(encode.last, closeTo(.95, 1e-9));
}

/// Plenty of memory until an encode is followed, then less than the
/// platform's reserve: what the system reports just before it kills the app.
class _RunsOutWhileEncoding extends HeavyWork {
  _RunsOutWhileEncoding() : super(memory: () => _report());

  static var _low = false;
  bool get watched => _low;

  static Future<DeviceMemory> _report() async => _low
      ? const DeviceMemory(available: 50 << 20, reserve: 100 << 20)
      : const DeviceMemory(available: 8 << 30, reserve: 100 << 20);

  @override
  HeavyWorkWatch watch(
    HeavyWorkTicket ticket, {
    required int Function() used,
    Duration every = const Duration(milliseconds: 250),
  }) {
    _low = true;
    return super.watch(ticket, used: used, every: every);
  }
}

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:ffmpeg_kit_flutter_new_min/ffmpeg_kit.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/animated/data/animation_files.dart';
import 'package:hayn/features/animated/data/image_sequence.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:hayn/features/video_ops/data/video_selection.dart';
import 'package:hayn/features/video_ops/data/video_source.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

// M1 (user decision 2026-12-20) on the device's FFmpeg: a video becomes an
// animation one frame at a time.
//  1. What the frames used to go through and what they go through now give
//     the same pixels: FFmpeg's PNGs decoded by Flutter against its piped
//     RGBA (AVIF); the frames' GIF against the one-command GIF; the PNG
//     files against the piped PNGs (WebP). The arguments are the task's.
//  2. A 60 s stretch takes what a 10 s one does, on disk beyond its output
//     and in memory.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late Directory work;

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    work = await (await getTemporaryDirectory()).createTemp('anim-stream-');
  });
  tearDownAll(() async {
    if (work.existsSync()) await work.delete(recursive: true);
  });

  Future<void> ffmpeg(List<String> args) async {
    final run = await FfmpegRunner.run(['-y', ...args]);
    expect(await run.success, isTrue, reason: args.join(' '));
  }

  Future<File> clip(
    String name,
    int seconds,
    List<String> codec, {
    String size = '320x180',
  }) async {
    final file = File('${work.path}/$name');
    await ffmpeg([
      '-f', 'lavfi', '-i', 'testsrc2=s=$size:r=25:d=$seconds', //
      ...codec, file.path,
    ]);
    return file;
  }

  const filters = 'fps=10';
  const pngFormats =
      'rgb24|rgba|rgb48be|rgba64be|pal8|gray|ya8|gray16be|ya16be|monob';

  group('the same pixels as the frames gave', () {
    final sources = {
      '8-bit MJPEG': ('mjpeg.mov', ['-c:v', 'mjpeg', '-q:v', '3']),
      '8-bit MPEG-4': ('mpeg4.mp4', ['-c:v', 'mpeg4', '-q:v', '3']),
      '10-bit FFV1': ('ffv1.mkv', ['-c:v', 'ffv1', '-pix_fmt', 'yuv420p10le']),
    };
    for (final MapEntry(key: label, value: (name, codec)) in sources.entries) {
      testWidgets('$label: AVIF, GIF and WebP inputs', (_) async {
        final video = await clip(name, 2, codec);
        final dir = await work.createTemp('same-');
        final input = ['-i', video.path, '-map', '0:V:0', '-an'];
        // Before: PNG files.
        await ffmpeg([...input, '-vf', filters, '${dir.path}/%06d.png']);
        final pngs = dir.listSync().whereType<File>().toList()
          ..sort((a, b) => a.path.compareTo(b.path));
        expect(pngs.length, 20);

        // AVIF: piped RGBA against the PNGs as Flutter decodes them.
        final raw = File('${dir.path}/frames.rgba');
        await ffmpeg([
          ...input,
          '-vf',
          '$filters,format=$pngFormats,format=rgba',
          '-f',
          'rawvideo',
          '-pix_fmt',
          'rgba',
          raw.path,
        ]);
        final piped = await raw.readAsBytes();
        var most = 0, differing = 0, frameBytes = 0;
        for (final (i, png) in pngs.indexed) {
          final codec = await ui.instantiateImageCodec(await png.readAsBytes());
          final image = (await codec.getNextFrame()).image;
          final rgba = (await image.toByteData(
            format: ui.ImageByteFormat.rawStraightRgba,
          ))!.buffer.asUint8List();
          frameBytes = rgba.length;
          image.dispose();
          codec.dispose();
          for (var k = 0; k < rgba.length; k++) {
            final d = (rgba[k] - piped[i * rgba.length + k]).abs();
            if (d > 0) differing++;
            if (d > most) most = d;
          }
        }
        expect(piped.length, frameBytes * pngs.length);

        // WebP: the piped PNGs are the files' bytes.
        final stream = File('${dir.path}/frames.pngs');
        await ffmpeg([
          ...input,
          '-vf',
          filters,
          '-f',
          'image2pipe',
          '-c:v',
          'png',
          stream.path,
        ]);
        final splitter = PngStreamSplitter();
        final split = splitter.add(await stream.readAsBytes());
        splitter.close();
        expect(split.length, pngs.length);
        for (final (i, png) in pngs.indexed) {
          expect(split[i], await png.readAsBytes(), reason: 'PNG $i');
        }

        // GIF: the frames' GIF and the one command's, byte for byte.
        final list = File('${dir.path}/frames.ffconcat');
        await list.writeAsString(
          '${[
            'ffconcat version 1.0',
            for (final png in pngs) ...["file '${png.path.split('/').last}'", 'option framerate 1000', 'duration 0.100'],
          ].join('\n')}\n',
        );
        const palette =
            'split[a][b];[a]palettegen=stats_mode=single[p];'
            '[b][p]paletteuse=new=1';
        final before = File('${dir.path}/before.gif');
        final after = File('${dir.path}/after.gif');
        await ffmpeg([
          '-f', 'concat', '-safe', '0', '-i', list.path, //
          '-filter_complex', palette, '-fps_mode', 'vfr',
          '-enc_time_base', '1/100', '-loop', '0', '-final_delay', '10',
          before.path,
        ]);
        await ffmpeg([
          '-i', video.path, '-an', //
          '-filter_complex',
          '[0:V:0]$filters,format=$pngFormats,settb=1/100,setpts=N*10,'
              '$palette',
          '-fps_mode', 'passthrough', '-enc_time_base', '1/100', '-loop', '0',
          '-final_delay', '10', after.path,
        ]);
        final gifSame = listEquals(
          await before.readAsBytes(),
          await after.readAsBytes(),
        );
        debugPrint(
          'M1 $label: RGBA $differing values differ (max $most) of '
          '${piped.length}; GIF ${gifSame ? 'identical' : 'DIFFERENT'}',
        );
        expect(gifSame, isTrue);
        if (!label.startsWith('10-bit')) {
          expect(differing, 0, reason: 'max difference $most');
        }
        await dir.delete(recursive: true);
      });
    }
  });

  group('a 60 s stretch takes what a 10 s one does', () {
    final assets = <int, AssetEntity>{};
    setUpAll(() async {
      for (final seconds in [10, 60]) {
        // Small, so 600 frames of AVIF stay within a debug build's time.
        final video = await clip('long-$seconds.mov', seconds, [
          '-c:v',
          'mjpeg',
          '-q:v',
          '5',
        ], size: '128x72');
        assets[seconds] = (await GallerySaver.saveVideo(
          video,
          filename: 'm1-$seconds.mov',
        ))!;
        await video.delete();
      }
    });

    // Cancelled while FFmpeg and the encoder pass frames: the run ends, no
    // FFmpeg session is left, nothing is saved, and no file stays.
    for (final format in PhotoFormat.values) {
      testWidgets('${format.name} cancelled midway', (_) async {
        final temp = await getTemporaryDirectory();
        List<String> leftovers() => [
          for (final e in temp.listSync())
            if (e.path.contains('photo-animation-')) e.path,
        ];
        final before = leftovers();
        final asset = assets[60]!;
        final task = PhotoAnimationTask.fromVideo(
          sourceAssetId: asset.id,
          stagedInput: await VideoSource.current(asset),
          selection: const VideoSelection(),
          fps: 10,
          format: format,
          maxEdge: null,
          quality: 70,
        );
        final events = <TaskEvent>[];
        Object? failure;
        final running = task.run().listen(
          events.add,
          onError: (Object e) => failure = e,
        );
        final ended = running.asFuture<void>().catchError((_) {});
        await Future<void>.delayed(
          Duration(milliseconds: format == PhotoFormat.avif ? 3000 : 800),
        );
        final watch = Stopwatch()..start();
        await task.cancel();
        await ended.timeout(const Duration(seconds: 30));
        final stopped = watch.elapsedMilliseconds;
        await task.cleanup();
        debugPrint(
          'M1 ${format.name} cancelled: ended $stopped ms after cancel, '
          '${events.length} events, failure $failure',
        );
        expect(events.whereType<TaskSucceeded>(), isEmpty);
        expect(task.outputAssetIds, isEmpty);
        expect(leftovers(), before);
        for (final s in await FFmpegKit.listSessions()) {
          expect((await s.getState()).name, isNot('running'));
        }
      });
    }

    // ANIM-21: cancelled as the pipe is made, before both sides opened it.
    // The Android emulator hung at 0 ms.
    for (final format in [PhotoFormat.avif, PhotoFormat.webp]) {
      testWidgets('${format.name} cancelled as its pipe is made', (_) async {
        final cache = await getApplicationCacheDirectory();
        final temp = await getTemporaryDirectory();
        Set<String> pipes() => {
          for (final root in {cache.path, temp.path})
            if (Directory('$root/pipes') case final dir when dir.existsSync())
              for (final pipe in dir.listSync()) pipe.path,
        };
        for (final ms in [0, 0, 0, 0, 1, 2, 5, 15, 40]) {
          final before = pipes();
          final task = PhotoAnimationTask.fromVideo(
            sourceAssetId: assets[10]!.id,
            stagedInput: await VideoSource.current(assets[10]!),
            selection: const VideoSelection(),
            fps: 10,
            format: format,
            maxEdge: null,
            quality: 70,
          );
          final ended = task
              .run()
              .listen((_) {}, onError: (Object _) {})
              .asFuture<void>()
              .catchError((_) {});
          final watch = Stopwatch()..start();
          while (pipes().difference(before).isEmpty) {
            expect(watch.elapsedMilliseconds, lessThan(10000));
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
          await Future<void>.delayed(Duration(milliseconds: ms));
          watch.reset();
          await Future.wait([
            task.cancel(),
            ended,
          ]).timeout(const Duration(seconds: 10));
          await task.cleanup();
          debugPrint(
            'ANIM21 ${format.name} +$ms ms: ${watch.elapsedMilliseconds} ms',
          );
          expect(task.outputAssetIds, isEmpty);
          expect(pipes().difference(before), isEmpty);
        }
      });
    }

    for (final format in PhotoFormat.values) {
      testWidgets(format.name, (_) async {
        final temp = await getTemporaryDirectory();
        final peaks = <int, (int, int, int)>{};
        for (final seconds in [10, 60]) {
          final asset = assets[seconds]!;
          final task = PhotoAnimationTask.fromVideo(
            sourceAssetId: asset.id,
            stagedInput: await VideoSource.current(asset),
            selection: const VideoSelection(),
            fps: 10,
            format: format,
            maxEdge: null,
            quality: 70,
          );
          int used() {
            var bytes = 0;
            for (final d in temp.listSync()) {
              if (d is Directory && d.path.contains('photo-animation-')) {
                for (final f in d.listSync(recursive: true)) {
                  if (f is File) {
                    try {
                      bytes += f.lengthSync();
                    } on FileSystemException {
                      // gone between the listing and the size
                    }
                  }
                }
              }
            }
            return bytes;
          }

          final rss = ProcessInfo.currentRss;
          final earlier = used(); // left by runs that were killed
          var disk = 0, memory = 0;
          final sample = Timer.periodic(const Duration(milliseconds: 25), (_) {
            final now = used() - earlier;
            if (now > disk) disk = now;
            final grown = ProcessInfo.currentRss - rss;
            if (grown > memory) memory = grown;
          });
          final watch = Stopwatch()..start();
          try {
            final events = await task.run().toList();
            expect(events.last, isA<TaskSucceeded>(), reason: '$events');
          } finally {
            sample.cancel();
            await task.cleanup();
          }
          final saved = (await AssetEntity.fromId(task.outputAssetIds.single))!;
          final bytes = (await saved.originBytes)!;
          final codec = await openImageSequence(bytes);
          try {
            expect(codec.frameCount, seconds * 10);
            expect(codec.frameCount, task.plan.delays.length);
          } finally {
            codec.dispose();
          }
          peaks[seconds] = (disk - bytes.length, memory, bytes.length);
          debugPrint(
            'M1 ${format.name} ${seconds}s: ${watch.elapsedMilliseconds} ms, '
            'output ${bytes.length >> 10} KiB, disk beyond the output '
            '${(disk - bytes.length) >> 10} KiB, memory grew '
            '${memory >> 20} MiB',
          );
        }
        // Before M1 every frame was on disk first: 60 s of 128x72 at 10 fps
        // is 21 MiB of RGBA for AVIF. Now what is on disk beside the output
        // is parts of it (AVIF's two streams, WebP's frames) or nothing (GIF).
        for (final (disk, _, out) in peaks.values) {
          expect(disk, lessThan(out * 3 ~/ 2 + (8 << 20)));
        }
        expect(peaks[60]!.$2, lessThan(peaks[10]!.$2 * 2 + (64 << 20)));
      });
    }
  });
}

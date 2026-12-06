import 'dart:io';
import 'dart:typed_data';
import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/painting.dart';
import 'package:hayn/features/library/presentation/widgets/animated_asset_image.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:path_provider/path_provider.dart';
import 'package:image/image.dart' as img;
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:hayn/features/animated/data/export_still_frame_task.dart';
import 'package:hayn/features/animated/data/still_frame_source.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';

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
          expect((await task.run().toList()).last, isA<TaskSucceeded>());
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
            expect((await task.run().toList()).last, isA<TaskSucceeded>());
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

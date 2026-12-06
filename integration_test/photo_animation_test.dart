import 'dart:io';
import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/painting.dart';
import 'package:hayn/features/library/presentation/widgets/animated_asset_image.dart';
import 'package:hayn/features/library/data/native_share.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:path_provider/path_provider.dart';
import 'package:image/image.dart' as img;
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final frames = <PhotoFrame>[];
  File? avifFile;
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
          final asset = task.outputAssetIds.isEmpty
              ? null
              : await AssetEntity.fromId(task.outputAssetIds.single);
          final bytes = asset != null
              ? await asset.originBytes
              : await task.shareableFile!.readAsBytes();
          expect(bytes, isNotNull);
          if (Platform.isIOS && format == PhotoFormat.avif) {
            expect(task.outputAssetIds, isEmpty);
            expect(task.shareableFile?.path, endsWith('.avif'));
            avifFile = task.shareableFile;
          } else {
            expect(task.outputAssetIds, hasLength(1));
          }
          if (!repeat) {
            final provider = asset != null
                ? await loadAnimatedAsset(asset)
                : animatedAssetImage(bytes!);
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
  if (Platform.isIOS) {
    testWidgets('AVIF export opens the Files destination picker', (_) async {
      expect(avifFile, isNotNull);
      expect(await NativeShare.exportFile(avifFile!.path), isTrue);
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

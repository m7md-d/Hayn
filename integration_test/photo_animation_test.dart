import 'dart:io';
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
      testWidgets('gallery round trip ${format.name}, loop=$repeat', (_) async {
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
          final bytes = task.shareableFile == null
              ? await (await AssetEntity.fromId(
                  task.outputAssetIds.single,
                ))!.originBytes
              : await task.shareableFile!.readAsBytes();
          expect(bytes, isNotNull);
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
}

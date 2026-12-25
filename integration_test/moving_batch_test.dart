import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/data/index/media_size_channel.dart';
import 'package:hayn/features/animated/data/image_sequence.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:hayn/features/image_ops/data/current_asset_bytes.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/image_ops/data/image_compress_task.dart';
import 'package:hayn/features/image_ops/data/image_probe.dart';
import 'package:hayn/features/image_ops/data/native_in_place_editor.dart';
import 'package:hayn/features/image_ops/data/original_replacement.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/features/trash/data/trash_repository.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

// AUD-57: photos and moving images in one batch, on the device's engine and
// its own gallery: every moving image keeps its frames, their times and its
// size, as a copy and in the original's place, and a cancel stops one midway.
// It adds photos of its own to the gallery: for a simulator or an emulator.

const _frames = 6;
const _ms = 120;

img.Image _picture(int seed) {
  final random = Random(seed);
  final image = img.Image(width: 160, height: 96);
  for (final p in image) {
    final v = (p.x * 3 + p.y * 2 + seed * 40) % 256;
    final n = random.nextInt(40);
    p.setRgb((v + n) % 256, (v * 2 + n) % 256, (255 - v + n) % 256);
  }
  return image;
}

Uint8List _gif() {
  final first = _picture(0)..frameDuration = _ms;
  for (var i = 1; i < _frames; i++) {
    first.addFrame(_picture(i)..frameDuration = _ms);
  }
  return Uint8List.fromList(img.encodeGif(first));
}

Future<Uint8List> _as(PhotoFormat format, Uint8List gif) =>
    PhotoAnimationTask.recompress(
      sourceAssetId: 'x',
      format: format,
      maxEdge: null,
      quality: 95,
    ).preview(gif, const Size(160, 96));

Future<void> _expectMoves(
  AssetEntity asset,
  SniffedFormat format, {
  int width = 160,
}) async {
  final bytes = (await CurrentAssetBytes.read(asset))!;
  expect(ImageProbe.sniff(bytes), format);
  final codec = await openImageSequence(bytes);
  expect(codec.frameCount, _frames);
  for (var i = 0; i < _frames; i++) {
    final frame = await codec.getNextFrame();
    expect(frame.image.width, width);
    expect(frame.duration.inMilliseconds, _ms);
    frame.image.dispose();
  }
  codec.dispose();
}

Future<List<TaskEvent>> _run(ImageCompressTask task) async {
  final events = <TaskEvent>[];
  try {
    await for (final event in task.run()) {
      events.add(event);
    }
  } finally {
    await task.cleanup();
  }
  return events;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late Uint8List gif;
  late Uint8List webp;
  late Uint8List avif;
  late Uint8List photo;

  Future<String> save(Uint8List bytes, String name) async {
    final asset = await GallerySaver.saveImage(
      bytes,
      filename: 'hayn-aud57-${DateTime.now().microsecondsSinceEpoch}-$name',
      creationDate: DateTime(2021, 3, 4, 5, 6),
    );
    expect(asset, isNotNull, reason: name);
    return asset!.id;
  }

  setUpAll(() async {
    await PhotoManager.requestPermissionExtend();
    expect(await DarkLibCore.ensureReady(), isTrue);
    gif = _gif();
    webp = await _as(PhotoFormat.webp, gif);
    avif = await _as(PhotoFormat.avif, gif);
    photo = Uint8List.fromList(img.encodeJpg(_picture(9), quality: 100));
  });

  testWidgets('the first bytes tell a moving image', (tester) async {
    await tester.runAsync(() async {
      final still = (await DarkLibCore.transcode(
        photo,
        format: DarkLibFormat.webp,
        quality: 80,
        keepMetadata: false,
      ))!.bytes;
      final ids = [
        await save(webp, 'm.webp'),
        await save(avif, 'm.avif'),
        await save(still, 's.webp'),
      ];
      final heads = await MediaSizeChannel.getHeads([...ids, '999999999']);
      expect(
        [for (final id in ids) isAnimationContainer(heads[id]!)],
        [true, true, false],
      );
      expect(heads, hasLength(3));
    });
  });

  for (final (format, made) in [
    (DefaultFormat.auto, SniffedFormat.webp),
    (DefaultFormat.avif, SniffedFormat.avif),
  ]) {
    testWidgets('a mixed batch keeps what moves moving (${format.name})', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final task = ImageCompressTask(
          assetIds: [
            await save(gif, 'a.gif'),
            await save(photo, 'b.jpg'),
            await save(webp, 'c.webp'),
            await save(avif, 'd.avif'),
          ],
          format: format,
          quality: 60,
          keepMetadata: true,
          keepOriginalTime: true,
          scale: .5,
        );
        final events = await _run(task);
        expect(events.last, isA<TaskSucceeded>());
        expect(task.outputAssetIds, hasLength(4));
        for (final (i, id) in task.outputAssetIds.indexed) {
          final asset = (await AssetEntity.fromId(id))!;
          if (Platform.isIOS) {
            expect(asset.createDateTime, DateTime(2021, 3, 4, 5, 6));
          }
          if (i != 1) await _expectMoves(asset, made, width: 80);
        }
        if (format == DefaultFormat.avif) {
          // The bar moves while a moving AVIF is encoded.
          expect(
            events.whereType<TaskProgress>().map((p) => p.progress).toSet(),
            hasLength(greaterThan(5)),
          );
        }
      });
    });
  }

  testWidgets('moving images take their originals\' place', (tester) async {
    await tester.runAsync(() async {
      final db = MediaIndexDatabase(NativeDatabase.memory());
      final folder = await Directory.systemTemp.createTemp('aud57-');
      final deleted = <String>[];
      final ids = [await save(gif, 'r.gif'), await save(webp, 'r.webp')];
      final task = ImageCompressTask(
        assetIds: ids,
        format: DefaultFormat.avif,
        quality: 40,
        keepMetadata: false,
        replaceOriginal: true,
        replacement: OriginalReplacement(
          trash: TrashRepository(db, backupRoot: folder),
          // iOS asks before a deletion; what it would delete is enough here.
          deleteAssets: (ids) async {
            deleted.addAll(ids);
            return InPlaceStatus.ok;
          },
        ),
      );
      final events = await _run(task);
      expect(events.last, isA<TaskSucceeded>());
      expect(task.outputAssetIds, hasLength(2));
      for (final id in task.outputAssetIds) {
        await _expectMoves((await AssetEntity.fromId(id))!, SniffedFormat.avif);
      }
      if (Platform.isAndroid) {
        expect(task.outputAssetIds, ids);
      } else {
        expect(deleted, ids);
      }
      await db.close();
    });
  });

  testWidgets('a cancel stops a moving image midway', (tester) async {
    await tester.runAsync(() async {
      final task = ImageCompressTask(
        assetIds: [await save(gif, 'x.gif'), await save(gif, 'y.gif')],
        format: DefaultFormat.avif,
        quality: 80,
        keepMetadata: true,
      );
      final events = <TaskEvent>[];
      var midway = false;
      await for (final event in task.run()) {
        events.add(event);
        final p = event is TaskProgress ? event.progress : 0;
        if (p > 0 && p < .5) {
          midway = true;
          await task.cancel();
        }
      }
      expect(midway, isTrue);
      await task.cleanup();
      expect(events.last, isNot(isA<TaskSucceeded>()));
      expect(task.outputAssetIds, isEmpty);
      final left = (await getTemporaryDirectory()).listSync().where(
        (e) => e.path.contains('photo-animation-'),
      );
      expect(left, isEmpty);
    });
  });
}

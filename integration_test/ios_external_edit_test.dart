import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/data/index/media_index_service.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/image_ops/data/native_in_place_editor.dart';
import 'package:hayn/features/library/presentation/providers/asset_entity_cache.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:hayn/features/library/presentation/providers/thumbnail_cache.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:photo_manager/photo_manager.dart';

// IMG-51/52 on a real iPhone (docs/17-TODO T-29): a photo edited outside
// Hayn, as Photos does, through a PhotoKit content edit that does not pass
// through Hayn's task (so nothing evicts it but the library sync). The photo
// is left in the library. Runner: tool/test_ios_device.sh.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  Future<(int, int)> dims(Uint8List bytes) async {
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    return (frame.image.width, frame.image.height);
  }

  testWidgets('a photo edited outside Hayn drops the old one and keeps the '
      'library size (IMG-51/52)', (_) async {
    expect(Platform.isIOS, isTrue);
    expect((await PhotoManager.requestPermissionExtend()).isAuth, isTrue);

    // A tall screenshot-shaped photo with a different colour per half, so the
    // crop (the top 945 rows) is recognisable.
    final tall = img.Image(width: 1170, height: 2532);
    img.fill(tall, color: img.ColorRgb8(30, 60, 200));
    img.fillRect(
      tall,
      x1: 0,
      y1: 1266,
      x2: 1169,
      y2: 2531,
      color: img.ColorRgb8(220, 40, 40),
    );
    final asset = (await GallerySaver.saveImage(
      Uint8List.fromList(img.encodePng(tall)),
      filename: 'hayn-test-external-edit.png',
    ))!;
    final id = asset.id;

    final db = MediaIndexDatabase(NativeDatabase.memory());
    final service = MediaIndexService(db: db);
    final container = ProviderContainer(
      overrides: [
        mediaIndexDatabaseProvider.overrideWithValue(db),
        mediaIndexServiceProvider.overrideWithValue(service),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(db.close);
    final library = container.read(libraryProvider.notifier)..markIndexReady();
    await library.syncAfterLibraryChange();
    await service.resolveSizesFor([id]);
    final sizeBefore = (await db.sizesFor([id]))[id];

    // What the grid and the viewer hold after showing the photo.
    final shown = (await AssetEntity.fromId(id))!;
    AssetEntityCache.put(id, shown);
    final oldThumb = (await shown.thumbnailDataWithSize(
      ThumbnailCache.thumbSize,
    ))!;
    ThumbnailCache.put(id, oldThumb);
    final (ow, oh) = await dims(oldThumb);
    expect(oh, greaterThan(ow), reason: 'the thumbnail is the tall photo');

    // The edit lands in another second than the save (modification seconds).
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    final cropped = img.copyCrop(tall, x: 0, y: 0, width: 1170, height: 945);
    final edit = await NativeInPlaceEditor.editInPlace(
      assetId: id,
      bytes: Uint8List.fromList(img.encodeJpg(cropped, quality: 90)),
      format: 'jpeg',
    );
    expect(edit.status, InPlaceStatus.ok, reason: edit.reason);

    await library.syncAfterLibraryChange();
    expect(AssetEntityCache.get(id), isNull, reason: 'entity dropped');
    expect(ThumbnailCache.get(id), isNull, reason: 'thumbnail dropped');

    final fresh = (await AssetEntity.fromId(id))!;
    debugPrint(
      'IMG-52 size after the edit: '
      '${fresh.orientatedWidth}x${fresh.orientatedHeight}',
    );
    expect((fresh.orientatedWidth, fresh.orientatedHeight), (1170, 945));
    final (nw, nh) = await dims(
      (await fresh.thumbnailDataWithSize(ThumbnailCache.thumbSize))!,
    );
    expect(nw, greaterThan(nh), reason: 'the new thumbnail is the crop');

    // IMG-51: the library keeps listing the original's size, not the size of
    // the edit compress reads (here the flat PNG is the smaller of the two);
    // that listed size is the compare base.
    await service.resolveSizesFor([id]);
    final listed = (await db.factsFor([id])).single.sizeBytes;
    final current = (await NativeInPlaceEditor.readCurrentBytes(id))!.length;
    debugPrint(
      'IMG-51 listed $listed (before the edit $sizeBefore), '
      'edited rendition $current',
    );
    expect(listed, sizeBefore);
    expect(listed, isNot(current));
  });
}

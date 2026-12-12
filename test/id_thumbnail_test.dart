import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/library/presentation/providers/asset_entity_cache.dart';
import 'package:hayn/features/library/presentation/providers/thumbnail_cache.dart';
import 'package:hayn/features/library/presentation/widgets/id_thumbnail.dart';
import 'package:image/image.dart' as img;
import 'package:photo_manager/photo_manager.dart';

/// A photo whose thumbnail the test replaces, as an edit in Photos does.
class _Photo extends Fake implements AssetEntity {
  _Photo(this.id, Uint8List thumb) : _thumb = [thumb];

  @override
  final String id;
  final List<Uint8List> _thumb; // AssetEntity is immutable: a held slot

  set thumb(Uint8List value) => _thumb[0] = value;

  @override
  Future<Uint8List?> thumbnailDataWithSize(
    ThumbnailSize size, {
    ThumbnailFormat format = ThumbnailFormat.jpeg,
    int quality = 95,
    PMProgressHandler? progressHandler,
    int frame = 0,
    PMCancelToken? cancelToken,
  }) async => _thumb[0];
}

Uint8List _png(int width, int height) =>
    Uint8List.fromList(img.encodePng(img.Image(width: width, height: height)));

void main() {
  testWidgets('a tile loads the thumbnail again once it is evicted (IMG-52)', (
    tester,
  ) async {
    final before = _png(4, 8);
    final after = _png(8, 4);
    final photo = _Photo('p', before);
    AssetEntityCache.put('p', photo);
    ThumbnailCache.put('p', before);
    addTearDown(() {
      AssetEntityCache.evict('p');
      ThumbnailCache.evict('p');
    });

    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: IdThumbnail(id: 'p'),
      ),
    );
    Uint8List shown() =>
        (tester.widget<Image>(find.byType(Image)).image as MemoryImage).bytes;
    expect(shown(), before);

    // Cropped outside Hayn: the library sync evicts the old thumbnail.
    photo.thumb = after;
    ThumbnailCache.evict('p');
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();

    expect(shown(), after);
    expect(ThumbnailCache.get('p'), after);
  });
}

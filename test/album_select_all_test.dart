import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:photo_manager/photo_manager.dart';

// "Select all" inside an album takes the whole album, not only the pages the
// grid has loaded (the grid loads an album page by page).
void main() {
  // 2,500 items: even ids are photos, odd ones videos.
  final album = [
    for (var i = 0; i < 2500; i++)
      ('a$i', i.isEven ? AssetType.image : AssetType.video),
  ];
  final asked = <(int, int)>[];
  Future<List<(String, AssetType)>> page(int start, int end) async {
    asked.add((start, end));
    return album.sublist(start, end);
  }

  setUp(asked.clear);

  test('every photo of the album, read in pages', () async {
    final ids = await LibraryNotifier.albumSelection(
      total: album.length,
      page: page,
      type: AssetType.image,
    );
    expect(ids, hasLength(1250));
    expect(ids, contains('a2498'), reason: 'past the first page');
    expect(ids.any((id) => int.parse(id.substring(1)).isOdd), isFalse);
    expect(asked, [(0, 1000), (1000, 2000), (2000, 2500)]);
  });

  test('kept to what the size/format filter allows', () async {
    final ids = await LibraryNotifier.albumSelection(
      total: album.length,
      page: page,
      type: AssetType.image,
      allowed: {'a0', 'a1', 'a2400', 'zz'},
    );
    expect(ids, {'a0', 'a2400'});
  });

  test('an album shorter than it said stops', () async {
    final ids = await LibraryNotifier.albumSelection(
      total: 5000,
      page: (s, e) async => s >= 2500 ? [] : album.sublist(s, e.clamp(0, 2500)),
      type: AssetType.video,
    );
    expect(ids, hasLength(1250));
  });
}

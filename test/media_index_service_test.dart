import 'dart:math' as math;

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/data/index/media_index_service.dart';
import 'package:photo_manager/photo_manager.dart';

AssetEntity _a(
  String id, {
  int type = 1,
  int created = 0,
  int modified = 0,
  String? title,
}) => AssetEntity(
  title: title,
  id: id,
  typeInt: type,
  width: 100,
  height: 100,
  createDateSecond: created,
  modifiedDateSecond: modified,
);

class _FakeSource implements AssetMetadataSource {
  _FakeSource(this.assets);
  List<AssetEntity> assets;
  int invalidateCalls = 0;

  @override
  Future<int> count() async => assets.length;

  @override
  Future<List<AssetEntity>> range(int start, int end) async =>
      assets.sublist(start, math.min(end, assets.length));

  @override
  Future<List<AssetEntity>> newest(int count) async =>
      assets.take(count).toList();

  @override
  void invalidate() => invalidateCalls++;
}

void main() {
  late MediaIndexDatabase db;
  setUp(() => db = MediaIndexDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  test('syncNewest adds only what the index lacks (AUD-02)', () async {
    final source = _FakeSource([_a('old', modified: 1)]);
    final index = MediaIndexService(
      db: db,
      source: source,
      sizeLookup: (_) async => const {},
    );
    await index.syncMetadata();
    source.assets = [_a('new', modified: 5), _a('old', modified: 9)];
    expect(await index.syncNewest(), isTrue);
    expect(await index.syncNewest(), isFalse);
    expect(await db.totalCount(), 2);
    // The edit of a known photo is still the full pass's to find.
    expect((await index.syncMetadata()).edited, {'old'});
  });

  test('syncMetadata indexes every asset from the source', () async {
    final source = _FakeSource([_a('a'), _a('b'), _a('c')]);
    final svc = MediaIndexService(
      db: db,
      source: source,
      sizeLookup: (_) async => {},
    );

    await svc.syncMetadata(batch: 2); // exercises multi-batch paging
    expect((await db.modifiedDates()).keys.toSet(), {'a', 'b', 'c'});
  });

  test('re-sync prunes assets that disappeared from the library', () async {
    final source = _FakeSource([_a('a'), _a('b'), _a('c')]);
    final svc = MediaIndexService(
      db: db,
      source: source,
      sizeLookup: (_) async => {},
    );
    await svc.syncMetadata();

    source.assets = [_a('a'), _a('c')]; // 'b' deleted on device
    final sync = await svc.syncMetadata();

    expect((await db.modifiedDates()).keys.toSet(), {'a', 'c'});
    expect(sync.removed, {'b'}); // surfaced so callers can evict caches at once
    expect(sync.edited, isEmpty);
  });

  test('invalidateSource forwards to the asset source', () async {
    final source = _FakeSource([_a('a')]);
    final svc = MediaIndexService(
      db: db,
      source: source,
      sizeLookup: (_) async => {},
    );
    svc.invalidateSource();
    expect(source.invalidateCalls, 1);
  });

  test('re-sync preserves an already-resolved byte size', () async {
    final source = _FakeSource([_a('a')]);
    final svc = MediaIndexService(
      db: db,
      source: source,
      sizeLookup: (_) async => {},
    );
    await svc.syncMetadata();
    await db.setSize('a', 4242);

    await svc.syncMetadata(); // metadata refresh must not wipe the size
    final row = (await db.page(limit: 1, offset: 0)).single;
    expect(row.sizeBytes, 4242);
  });

  test('a name the platform now gives fills the row (AUD-07)', () async {
    // Indexed before iOS was asked for names: the format filter found nothing.
    final source = _FakeSource([_a('a', modified: 1), _a('b', modified: 1)]);
    final service = MediaIndexService(db: db, source: source);
    await service.syncMetadata();
    await db.setSizes({'a': 10, 'b': 20});
    expect(await db.matchingIds(formatNeedles: ['heic']), isEmpty);

    source.assets = [
      _a('a', modified: 1, title: 'IMG_0001.HEIC'),
      _a('b', modified: 1, title: 'IMG_0002.PNG'),
    ];
    final (:removed, :edited) = await service.syncMetadata();
    expect(await db.matchingIds(formatNeedles: ['heic']), ['a']);
    expect(await db.untitledIds(), isEmpty);
    expect(edited, isEmpty, reason: 'the photo itself did not change');
    expect(await db.sizesFor(['a', 'b']), {'a': 10, 'b': 20});
    expect(removed, isEmpty);
  });

  test('an asset edited on the device is read again, with its size', () async {
    final source = _FakeSource([_a('a', modified: 10), _a('b', modified: 10)]);
    final svc = MediaIndexService(
      db: db,
      source: source,
      sizeLookup: (_) async => {},
    );
    await svc.syncMetadata();
    await db.setSizes({'a': 100, 'b': 200});

    // 'a' is edited in Photos: same id, newer modification time.
    source.assets = [_a('a', modified: 20), _a('b', modified: 10)];
    final sync = await svc.syncMetadata();
    // Surfaced so the caller drops the old photo's caches (IMG-52); a new
    // asset is not an edit.
    expect(sync.edited, {'a'});
    final rows = {for (final r in await db.page(limit: 10, offset: 0)) r.id: r};
    expect(rows['a']!.modifiedDate, 20);
    expect(rows['a']!.sizeBytes, isNull);
    expect(rows['b']!.sizeBytes, 200);
  });

  test(
    'resolveSizes takes native sizes, sentinels the rest (no asset.file)',
    () async {
      final source = _FakeSource([_a('a'), _a('b'), _a('c')]);
      final svc = MediaIndexService(
        db: db,
        source: source,
        sizeLookup: (ids) async => {
          'a': 10,
          'b': 20,
        }, // native resolves a,b only
      );
      await svc.syncMetadata();

      await svc.resolveSizes(batch: 10);

      final byId = {
        for (final r in await db.page(limit: 10, offset: 0)) r.id: r.sizeBytes,
      };
      expect(byId['a'], 10);
      expect(byId['b'], 20);
      expect(byId['c'], MediaIndexService.unknownSize); // 0 = tried, unknown
      // The pass terminated — nothing left marked missing, no file ever opened.
      expect(await db.idsMissingSize(), isEmpty);
    },
  );

  test('resolveSizesFor fills a specific page and persists', () async {
    final source = _FakeSource([_a('a'), _a('b')]);
    final svc = MediaIndexService(
      db: db,
      source: source,
      sizeLookup: (ids) async => {for (final id in ids) id: id.length},
    );
    await svc.syncMetadata();

    final fresh = await svc.resolveSizesFor(['a']);
    expect(fresh, {'a': 1});
    expect(await db.sizesFor(['a', 'b']), {'a': 1}); // 'b' untouched
  });
}

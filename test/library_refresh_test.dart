import 'dart:async';
import 'dart:math' as math;

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/library/domain/entities/library_sort_filter.dart';
import 'package:hayn/features/library/domain/entities/media_filter.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/data/index/media_index_service.dart';
import 'package:hayn/features/image_ops/data/native_in_place_editor.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:photo_manager/photo_manager.dart';

// Pull to refresh ends once the list is current: it neither waits for the
// whole size pass nor returns early while another index pass is running.

AssetEntity _a(String id) =>
    AssetEntity(id: id, typeInt: 1, width: 10, height: 10);

class _Source implements AssetMetadataSource {
  _Source(this.assets);
  List<AssetEntity> assets;
  Completer<void>? gate;
  int counts = 0;

  @override
  Future<int> count() async {
    counts++;
    final g = gate;
    if (g != null) {
      gate = null;
      await g.future;
    }
    return assets.length;
  }

  @override
  Future<List<AssetEntity>> range(int start, int end) async =>
      assets.sublist(start, math.min(end, assets.length));

  @override
  Future<List<AssetEntity>> newest(int count) async =>
      assets.take(count).toList();

  @override
  void invalidate() {}
}

void main() {
  late MediaIndexDatabase db;
  late _Source source;
  late ProviderContainer container;
  late Completer<void> sizes;
  var lookups = 0;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    db = MediaIndexDatabase(NativeDatabase.memory());
    source = _Source([_a('old')]);
    sizes = Completer<void>();
    lookups = 0;
    final index = MediaIndexService(
      db: db,
      source: source,
      // The first screens' lookups answer at once (with nothing), one for
      // the new photos and one for the full list; the background size pass
      // then waits.
      sizeLookup: (ids) async {
        if (++lookups > 2) await sizes.future;
        return {};
      },
    );
    await index.syncMetadata();
    source.counts = 0;
    container = ProviderContainer(
      overrides: [
        mediaIndexDatabaseProvider.overrideWithValue(db),
        mediaIndexServiceProvider.overrideWithValue(index),
      ],
    );
    container.read(libraryProvider.notifier).markIndexReady();
  });

  tearDown(() async {
    if (!sizes.isCompleted) sizes.complete();
    await pumpEventQueue();
    container.dispose();
    await db.close();
  });

  List<String> ids() =>
      container.read(libraryProvider).entries.map((e) => e.id).toList();

  test('refresh shows new photos without waiting for every size', () async {
    source.assets = [_a('new'), _a('old')];
    await container
        .read(libraryProvider.notifier)
        .refresh()
        .timeout(const Duration(seconds: 2));
    expect(ids(), containsAll(['new', 'old']));
    await pumpEventQueue();
    expect(lookups, greaterThan(2), reason: 'the size pass is still running');
  });

  test('a new photo shows before the library is read (AUD-02)', () async {
    sizes.complete(); // sizes are not the point here
    final release = Completer<void>();
    source.gate = release;
    source.assets = [_a('new'), _a('old')];
    final sync = container
        .read(libraryProvider.notifier)
        .syncAfterLibraryChange();
    await pumpEventQueue(times: 100);
    expect(ids(), containsAll(['new', 'old']));
    release.complete();
    await sync;
    expect(ids(), hasLength(2));
  });

  test('a new photo shows while an older pass still runs (AUD-02)', () async {
    sizes.complete(); // sizes are not the point here
    final library = container.read(libraryProvider.notifier);
    final release = Completer<void>();
    source.gate = release;
    final first = library.syncAfterLibraryChange();
    await pumpEventQueue();
    source.assets = [_a('new'), _a('old')];
    final second = library.syncAfterLibraryChange();
    await pumpEventQueue(times: 100);
    expect(ids(), containsAll(['new', 'old']));
    release.complete();
    await first;
    await second;
    expect(ids(), hasLength(2));
  });

  test('a launch never hides the new photo again (AUD-03)', () async {
    sizes.complete(); // sizes are not the point here
    const photos = MethodChannel('com.fluttercandies/photo_manager');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    Map<String, Object?>? asked;
    messenger.setMockMethodCallHandler(photos, (call) async {
      switch (call.method) {
        case 'requestPermissionExtend':
          asked = (call.arguments as Map).cast<String, Object?>();
          return PermissionState.authorized.index;
        case 'getAssetPathList':
          return {
            'data': [
              {'id': 'isAll', 'name': 'Recent', 'isAll': true, 'albumType': 1},
            ],
          };
        case 'getAssetCountFromPath':
          return 2;
        case 'getAssetListRange':
          return {
            'data': [
              for (final id in ['new', 'old'])
                {'id': id, 'type': 1, 'width': 10, 'height': 10},
            ],
          };
      }
      return null;
    });
    addTearDown(() {
      container.dispose(); // stops the change notices over the channel
      messenger.setMockMethodCallHandler(photos, null);
    });
    source.assets = [_a('new'), _a('old')];
    final release = Completer<void>();
    source.gate = release; // the whole-library pass does not end
    final shown = <List<String>>[];
    container.listen(libraryProvider, (_, next) {
      if (next.entries.isNotEmpty)
        shown.add([for (final e in next.entries) e.id]);
    });
    await container.read(libraryProvider.notifier).init();
    await pumpEventQueue(times: 100);
    expect(shown, isNotEmpty);
    // The stored list may come first (AUD-13); once shown, 'new' stays.
    expect(shown.skipWhile((ids) => !ids.contains('new')), isNotEmpty);
    expect(
      shown.skipWhile((ids) => !ids.contains('new')),
      everyElement(contains('new')),
    );
    // The same prompt covers the photos' places (AUD-01).
    expect((asked!['androidPermission'] as Map)['mediaLocation'], isTrue);
    release.complete();
    await pumpEventQueue(times: 100);
  });

  test('the album strip follows the filter (AUD-66)', () async {
    sizes.complete(); // sizes are not the point here
    const photos = MethodChannel('com.fluttercandies/photo_manager');
    final messenger =
        TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
    // The device's albums of each type: only photos have Screenshots.
    messenger.setMockMethodCallHandler(photos, (call) async {
      final type = (call.arguments as Map?)?['type'];
      return switch (call.method) {
        'getAssetPathList' => {
          'data': [
            {'id': 'isAll', 'name': 'Recent', 'isAll': true, 'albumType': 1},
            if (type != RequestType.video.value)
              {'id': 'shots', 'name': 'Shots', 'isAll': false, 'albumType': 1},
          ],
        },
        'getAssetCountFromPath' => 1,
        'getAssetListRange' => {
          'data': [
            {'id': 'old', 'type': 1, 'width': 10, 'height': 10},
          ],
        },
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(photos, null));
    LibraryState state() => container.read(libraryProvider);
    List<String> albums() => [for (final a in state().albums) a.id];
    final library = container.read(libraryProvider.notifier);
    await library.syncAfterLibraryChange();
    expect(albums(), ['isAll', 'shots']);

    await library.setFilter(MediaFilter.videos);
    expect(albums(), ['isAll']);

    // Tapped before the strip followed: the strip says what the grid shows.
    await library.selectAlbum('shots');
    expect(state().selectedAlbumId, isNull);
    expect(state().isLoading, isFalse);

    await library.setFilter(MediaFilter.photos);
    expect(albums(), ['isAll', 'shots']);
    await library.selectAlbum('shots');
    expect(state().selectedAlbumId, 'shots');
    expect(ids(), ['old']);
  });

  test('a deleted photo leaves the list before the index (UI-72)', () async {
    sizes.complete(); // sizes are not the point here
    final library = container.read(libraryProvider.notifier);
    source.assets = [_a('new'), _a('old')];
    await library.syncAfterLibraryChange();
    final done = library.removeAssets({'old'});
    expect(ids(), ['new'], reason: 'in the same frame');
    await done;
    expect(ids(), ['new']);
  });

  test(
    'a replaced original gives its place to its copy at once (UI-72)',
    () async {
      sizes.complete(); // sizes are not the point here
      const photos = MethodChannel('com.fluttercandies/photo_manager');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        photos,
        (call) async => call.method == 'fetchEntityProperties'
            ? {'id': 'copy', 'type': 1, 'width': 10, 'height': 10}
            : null,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(photos, null));
      final library = container.read(libraryProvider.notifier);
      source.assets = [_a('new'), _a('old'), _a('zero')];
      await library.syncAfterLibraryChange();
      expect(ids(), ['new', 'old', 'zero']);
      final done = library.replaceAssets({'old': 'copy'}, ['copy']);
      expect(ids(), ['new', 'copy', 'zero'], reason: 'in the same frame');
      expect(library.standInFor('old'), 'copy');
      await done;
      expect(ids()..sort(), ['copy', 'new', 'zero']);

      // The copy was listed already (a sync during the batch): once, not twice.
      await library.replaceAssets({'zero': 'copy'}, const []);
      expect(ids()..sort(), ['copy', 'new']);
    },
  );

  test(
    'only a return from another app reads the library again (UI-72)',
    () async {
      sizes.complete(); // sizes are not the point here
      const photos = MethodChannel('com.fluttercandies/photo_manager');
      final binding = TestWidgetsFlutterBinding.ensureInitialized();
      final messenger = binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(photos, (call) async {
        return switch (call.method) {
          'requestPermissionExtend' => PermissionState.authorized.index,
          'getAssetPathList' => {'data': <Object?>[]},
          'notify' => true,
          _ => null,
        };
      });
      addTearDown(() {
        container.dispose(); // stops the change notices over the channel
        messenger.setMockMethodCallHandler(photos, null);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      });
      await container.read(libraryProvider.notifier).init();
      await pumpEventQueue(times: 100);
      void go(List<AppLifecycleState> states) =>
          states.forEach(binding.handleAppLifecycleStateChanged);

      // The system's delete prompt, or Control Center.
      source.counts = 0;
      go([AppLifecycleState.inactive, AppLifecycleState.resumed]);
      await pumpEventQueue(times: 100);
      expect(source.counts, 0);
      // Another app.
      go([
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]);
      await pumpEventQueue(times: 100);
      expect(source.counts, greaterThan(0));

      // A change while iOS asks about a delete is read after the answer.
      Future<void> change() => messenger.handlePlatformMessage(
        'com.fluttercandies/photo_manager/notify',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('change'),
        ),
        (_) {},
      );
      source.counts = 0;
      NativeInPlaceEditor.asking.value = true;
      await change();
      await Future<void>.delayed(const Duration(milliseconds: 2100));
      expect(source.counts, 0);
      NativeInPlaceEditor.asking.value = false;
      await Future<void>.delayed(const Duration(milliseconds: 2100));
      expect(source.counts, greaterThan(0));
    },
  );

  test('the stored list shows before the albums are read (AUD-13)', () async {
    sizes.complete(); // sizes are not the point here
    const photos = MethodChannel('com.fluttercandies/photo_manager');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final albums = Completer<void>();
    messenger.setMockMethodCallHandler(photos, (call) async {
      switch (call.method) {
        case 'requestPermissionExtend':
          return PermissionState.authorized.index;
        case 'getAssetPathList':
          await albums.future;
          return {
            'data': [
              {'id': 'isAll', 'name': 'Recent', 'isAll': true, 'albumType': 1},
            ],
          };
        case 'getAssetCountFromPath':
          return 1;
      }
      return null;
    });
    addTearDown(() {
      container.dispose(); // stops the change notices over the channel
      messenger.setMockMethodCallHandler(photos, null);
    });
    // More than photo_manager's first page: the albums' read must not cut it.
    await db.upsertAll([
      for (var i = 0; i < 150; i++)
        MediaAssetsCompanion.insert(id: 'p$i', type: 1),
    ]);
    source.assets = [_a('old'), for (var i = 0; i < 150; i++) _a('p$i')];
    final launch = container.read(libraryProvider.notifier).init();
    await pumpEventQueue(times: 100);
    expect(ids(), hasLength(151));
    expect(container.read(libraryProvider).isLoading, isFalse);
    final lengths = <int>{};
    container.listen(
      libraryProvider,
      (_, next) => lengths.add(next.entries.length),
    );
    albums.complete();
    await launch;
    await pumpEventQueue(times: 100);
    expect(container.read(libraryProvider).albums, hasLength(1));
    expect(lengths, {151});
  });

  test('an Android album is ordered by the capture date (AUD-17)', () {
    for (final (sort, asc) in [
      (LibrarySort.newestFirst, false),
      (LibrarySort.oldestFirst, true),
    ]) {
      final order =
          LibraryNotifier.filterOptionFor(
                LibrarySortFilter(sort: sort),
                byCaptureDate: true,
              ).toMap()['child']['orderBy']
              as List;
      expect(order.single['column'], contains('datetaken'));
      expect(order.single['isAsc'], asc);
    }
  });

  test('a saved copy keeps an open album at its place (AUD-08)', () async {
    sizes.complete(); // sizes are not the point here
    const photos = MethodChannel('com.fluttercandies/photo_manager');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final album = [for (var i = 0; i < 450; i++) 'p$i'];
    Map<Object?, Object?>? options;
    Completer<void>? slow;
    Map<String, Object?> photo(String id) => {
      'id': id,
      'type': 1,
      'width': 10,
      'height': 10,
    };
    messenger.setMockMethodCallHandler(photos, (call) async {
      final args = call.arguments is Map ? call.arguments as Map : const {};
      switch (call.method) {
        case 'getAssetPathList':
          options = args['option'] as Map;
          await slow?.future;
          return {
            'data': [
              {'id': 'all', 'name': 'Recent', 'isAll': true, 'albumType': 1},
              {'id': 'trip', 'name': 'Trip', 'isAll': false, 'albumType': 1},
            ],
          };
        case 'getAssetCountFromPath':
          return album.length;
        case 'getAssetListRange':
          return {
            'data': [
              for (final id in album.sublist(
                args['start'] as int,
                args['end'] as int,
              ))
                photo(id),
            ],
          };
        case 'fetchEntityProperties':
          return photo(args['id'] as String);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(photos, null));

    final library = container.read(libraryProvider.notifier);
    await library.selectAlbum('trip');
    await library.loadMore();
    await library.loadMore();
    expect(ids(), hasLength(300));

    // The copy lands in this album, before everything already loaded.
    album.insert(0, 'copy');
    await library.ingestNewAssets(['copy']);
    expect(ids(), hasLength(301));
    expect(ids().first, 'copy');
    expect(ids().last, 'p299');
    expect(container.read(libraryProvider).hasMore, isTrue);

    await library.loadMore();
    expect(ids(), hasLength(401));
    expect(ids().toSet(), hasLength(401), reason: 'no page read twice');

    // A photo added outside Hayn shows on the return to it (AUD-15).
    album.insert(0, 'camera');
    await library.syncAfterLibraryChange();
    expect(ids().first, 'camera');
    expect(ids(), hasLength(402));

    // A replaced original gives its place to its copy before the album is read
    // again, which can take seconds (UI-72).
    slow = Completer();
    album[album.indexOf('p5')] = 'small';
    final at = ids().indexOf('p5');
    final done = library.replaceAssets({'p5': 'small'}, ['small']);
    await pumpEventQueue();
    expect(ids()[at], 'small');
    expect(ids(), hasLength(402));
    slow.complete();
    await done;
    expect(ids()[at], 'small');
    expect(ids(), hasLength(402));

    // Another album starts from its first page.
    await library.selectAlbum('all');
    expect(container.read(libraryProvider).selectedAlbumId, 'all');
    expect(ids(), hasLength(100));

    // The format filter reads names, which iOS gives only when asked (AUD-07).
    final image = ((options!['child'] ?? options) as Map)['image'] as Map;
    expect(image['title'], isTrue);
  });

  test('refresh during a running pass waits and reads again', () async {
    sizes.complete(); // sizes are not the point here
    final library = container.read(libraryProvider.notifier);
    final release = Completer<void>();
    source.gate = release;
    final first = library.refresh();
    await pumpEventQueue();
    source.assets = [_a('new'), _a('old')];
    var done = false;
    final second = library.refresh().then((_) => done = true);
    await pumpEventQueue();
    expect(done, isFalse, reason: 'a pass is still reading the library');
    release.complete();
    await first;
    await second;
    expect(source.counts, 2);
    expect(ids(), containsAll(['new', 'old']));
  });
}

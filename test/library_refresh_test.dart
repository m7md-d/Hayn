import 'dart:async';
import 'dart:math' as math;

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/data/index/media_index_service.dart';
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
      // The first screens' lookup answers at once (with nothing); the
      // background size pass then waits.
      sizeLookup: (ids) async {
        if (++lookups > 1) await sizes.future;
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
    expect(lookups, greaterThan(1), reason: 'the size pass is still running');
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

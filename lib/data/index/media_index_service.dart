import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:drift/drift.dart' show Value;
import 'package:photo_manager/photo_manager.dart';

import 'media_index_database.dart';
import 'media_size_channel.dart';

// ─────────────────────────────────────────────────────────────────────────────
// MediaIndexService — keeps the on-device index in step with the real library.
//
//  • syncMetadata(): batched enumerate → upsert metadata → delete rows whose
//    assets vanished. Cheap fields only; never opens a file. Re-running is
//    idempotent and PRESERVES already-resolved byte sizes (the size pass owns
//    that column).
//  • resolveSizes(): fills the missing `sizeBytes` — native batch first
//    (MediaSizeChannel), the slow per-file fallback only for the leftovers,
//    bounded so it can never stampede the platform.
//
// The asset source is abstracted so the heavy logic is unit-testable without a
// device; production wires it to photo_manager.
// ─────────────────────────────────────────────────────────────────────────────

abstract interface class AssetMetadataSource {
  Future<int> count();
  Future<List<AssetEntity>> range(int start, int end);

  /// The [count] items added last, newest first.
  Future<List<AssetEntity>> newest(int count);

  /// Drop any cached handle so the next [count]/[range] re-reads the live
  /// library. Called after the device library changes (or the app resumes) so
  /// a stale handle can't report an out-of-date count.
  void invalidate();
}

class PhotoManagerAssetSource implements AssetMetadataSource {
  AssetPathEntity? _all;

  Future<AssetPathEntity?> _allPath() async {
    final cached = _all;
    if (cached != null) return cached;
    final paths = await PhotoManager.getAssetPathList(
      type: RequestType.common,
      hasAll: true,
      onlyAll: true,
      // iOS leaves file names out unless asked, and the format filter reads
      // them (AUD-07). An empty custom filter: FilterOptionGroup's defaults
      // would drop photos dated in the future.
      filterOption: Platform.isIOS
          ? (CustomFilter.sql(where: '')..needTitle = true)
          : null,
    );
    final path = paths.isNotEmpty ? paths.first : null;
    _all = path;
    return path;
  }

  @override
  void invalidate() => _all = null;

  @override
  Future<List<AssetEntity>> newest(int count) async {
    // Its own handle: a full pass may be reading through [_all]. Android's
    // createDate order is the date added, so a photo saved today with an old
    // capture date is found too.
    final paths = await PhotoManager.getAssetPathList(
      type: RequestType.common,
      hasAll: true,
      onlyAll: true,
      filterOption: FilterOptionGroup(
        imageOption: const FilterOption(needTitle: true),
        videoOption: const FilterOption(needTitle: true),
        orders: const [OrderOption(type: OrderOptionType.createDate)],
      ),
    );
    if (paths.isEmpty) return const [];
    return paths.first.getAssetListRange(start: 0, end: count);
  }

  @override
  Future<int> count() async {
    final path = await _allPath();
    if (path == null) return 0;
    return path.assetCountAsync;
  }

  @override
  Future<List<AssetEntity>> range(int start, int end) async {
    final path = await _allPath();
    if (path == null) return const [];
    return path.getAssetListRange(start: start, end: end);
  }
}

typedef SizeLookup = Future<Map<String, int>> Function(List<String> ids);

class MediaIndexService {
  MediaIndexService({
    required this.db,
    AssetMetadataSource? source,
    SizeLookup? sizeLookup,
  }) : source = source ?? PhotoManagerAssetSource(),
       sizeLookup = sizeLookup ?? MediaSizeChannel.getSizes;

  final MediaIndexDatabase db;
  final AssetMetadataSource source;
  final SizeLookup sizeLookup;

  /// Written when the platform can't resolve a size, so the row leaves the
  /// "missing size" set and the pass terminates instead of retrying forever.
  /// We deliberately do NOT fall back to `asset.file` — on iOS that exports a
  /// full copy of the original just to measure it, which ballooned app storage
  /// past a gigabyte while scrolling. A missing size simply shows no badge.
  static const int unknownSize = 0;

  /// Tell the asset source its cached handle is stale (so the next sync reads
  /// the live library). Cheap; safe to call before every change-driven sync.
  void invalidateSource() => source.invalidate();

  /// Upsert a KNOWN set of assets (e.g. fresh task outputs) without enumerating
  /// the whole library — for an immediate, cheap UI refresh after a mutation.
  Future<void> indexAssets(Iterable<AssetEntity> assets) async {
    final rows = assets.map(_toRow).toList();
    if (rows.isEmpty) return;
    await db.upsertAll(rows);
  }

  /// Index the last [count] items added, if it lacks any, so a new photo shows
  /// before the whole library is read (AUD-02). Whether it added any. Known
  /// rows are left to [syncMetadata], which must see their old date to notice
  /// an edit.
  Future<bool> syncNewest({int count = 100}) async {
    final assets = await source.newest(count);
    final known = await db.knownIds([for (final a in assets) a.id]);
    final fresh = [
      for (final a in assets)
        if (!known.contains(a.id)) a,
    ];
    await indexAssets(fresh);
    return fresh.isNotEmpty;
  }

  /// Enumerate the whole library, write new and edited assets, prune vanished
  /// rows. An edited asset's size is forgotten so the size pass reads it
  /// again. Returns the ids pruned (deleted on device since the last sync) and
  /// the ids edited (in Photos or elsewhere, IMG-52), so the caller can drop
  /// both from its in-memory caches at once.
  Future<({Set<String> removed, Set<String> edited})> syncMetadata({
    int batch = 500,
  }) async {
    final total = await source.count();
    final known = await db.modifiedDates();
    // Rows indexed before iOS was asked for file names (AUD-07).
    final untitled = await db.untitledIds();
    final seen = <String>{};
    final editedIds = <String>{};

    for (var start = 0; start < total; start += batch) {
      final end = math.min(start + batch, total);
      final assets = await source.range(start, end);
      if (assets.isEmpty) break;
      final changed = [
        for (final a in assets)
          if (known[a.id] != (a.modifiedDateSecond ?? 0) ||
              ((a.title ?? '').isNotEmpty && untitled.contains(a.id)))
            a,
      ];
      if (changed.isNotEmpty) {
        await db.upsertAll(changed.map(_toRow));
        final edited = [
          for (final a in changed)
            if (known.containsKey(a.id) &&
                known[a.id] != (a.modifiedDateSecond ?? 0))
              a.id,
        ];
        if (edited.isNotEmpty) await db.clearSizes(edited);
        editedIds.addAll(edited);
      }
      for (final a in assets) {
        seen.add(a.id);
      }
    }

    final removed = known.keys.toSet().difference(seen);
    if (removed.isNotEmpty) await db.deleteIds(removed);
    return (removed: removed, edited: editedIds);
  }

  /// Fill missing byte sizes from the platform's cheap native lookup only.
  /// Anything it can't answer is marked [unknownSize] so the pass terminates;
  /// no file is ever opened.
  Future<void> resolveSizes({int batch = 200, int maxBatches = 1000}) async {
    for (var i = 0; i < maxBatches; i++) {
      final ids = await db.idsMissingSize(limit: batch);
      if (ids.isEmpty) break;

      final native = await sizeLookup(ids);
      final resolved = <String, int>{
        for (final id in ids) id: native[id] ?? unknownSize,
      };
      await db.setSizes(resolved);
    }
  }

  /// Resolve sizes for a specific set of ids right now (native only), persist
  /// them, and return them. Called when a grid page loads so its badges appear
  /// immediately instead of waiting for the full background pass.
  Future<Map<String, int>> resolveSizesFor(List<String> ids) async {
    if (ids.isEmpty) return const {};
    final native = await sizeLookup(ids);
    if (native.isNotEmpty) await db.setSizes(native);
    return native;
  }

  MediaAssetsCompanion _toRow(AssetEntity a) => MediaAssetsCompanion.insert(
    id: a.id,
    type: a.typeInt,
    createdDate: Value(a.createDateSecond ?? 0),
    modifiedDate: Value(a.modifiedDateSecond ?? 0),
    width: Value(a.width),
    height: Value(a.height),
    durationMs: Value(a.duration * 1000),
    title: Value(a.title),
    mimeType: Value(a.mimeType),
  );
}

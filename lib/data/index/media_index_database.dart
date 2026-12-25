import 'dart:math' as math;

import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

part 'media_index_database.g.dart';

// ─────────────────────────────────────────────────────────────────────────────
// MediaIndexDatabase — the on-device index of every media asset's metadata.
//
// Why it exists: sorting/filtering a 10k+ library correctly needs knowledge of
// the *whole* library, not just the pages currently loaded. photo_manager only
// paginates; it can't "ORDER BY size across everything". So we mirror the
// lightweight metadata into SQLite once, then answer sort/filter/paginate with
// indexed SQL — instant and correct at any scale.
//
// We store metadata only (≈250 bytes/asset incl. indexes → a few MB for 10k).
// The media bytes themselves are never copied here. `sizeBytes` is nullable
// because byte size is the one field that needs a native lookup; it's filled
// in after the cheap metadata scan.
// ─────────────────────────────────────────────────────────────────────────────

class MediaAssets extends Table {
  /// platform asset id (Android MediaStore id / iOS PhotoKit localIdentifier).
  TextColumn get id => text()();

  /// AssetType.index — 0 other, 1 image, 2 video, 3 audio.
  IntColumn get type => integer()();

  /// Epoch seconds. 0 when the platform didn't report a date.
  IntColumn get createdDate => integer().withDefault(const Constant(0))();
  IntColumn get modifiedDate => integer().withDefault(const Constant(0))();

  IntColumn get width => integer().withDefault(const Constant(0))();
  IntColumn get height => integer().withDefault(const Constant(0))();

  /// Video duration in milliseconds; 0 for stills.
  IntColumn get durationMs => integer().withDefault(const Constant(0))();

  /// File size in bytes. null = not yet resolved (filled by the size pass).
  IntColumn get sizeBytes => integer().nullable()();

  TextColumn get title => text().nullable()();
  TextColumn get mimeType => text().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

/// Which column a [MediaIndexDatabase.page] query sorts by.
enum AssetSortColumn { createdDate, sizeBytes }

// ─────────────────────────────────────────────────────────────────────────────
// TrashEntries — the Surgical-Replace trash AND crash-safe journal in one table.
//
// Every surgical replacement writes a row BEFORE touching the original (state =
// pending) alongside a byte-for-byte backup file. After the original is deleted
// the row flips to committed and becomes a restorable trash item until its
// retention window lapses. On startup any leftover `pending` row means a crash
// mid-transaction → it is rolled back (original was never deleted) or promoted
// (original already gone). See [docs/features/F2-surgical-replace.md].
// ─────────────────────────────────────────────────────────────────────────────

class TrashEntries extends Table {
  /// Internal trash-entry id (timestamp + random; NOT a device asset id).
  TextColumn get id => text()();

  /// The device asset id that was (or is being) replaced.
  TextColumn get originalAssetId => text()();

  TextColumn get filename => text().withDefault(const Constant(''))();

  /// Original capture + modified dates (epoch ms). 0 = unknown.
  IntColumn get createdDateMs => integer().withDefault(const Constant(0))();
  IntColumn get modifiedDateMs => integer().withDefault(const Constant(0))();

  RealColumn get latitude => real().nullable()();
  RealColumn get longitude => real().nullable()();
  BoolColumn get isFavorite => boolean().withDefault(const Constant(false))();

  /// JSON array of user-album localIds the original belonged to (for restore).
  TextColumn get userAlbumIds => text().withDefault(const Constant('[]'))();

  /// True when the original sat in a smart album we can't re-create (screenshot
  /// / selfie / …) — for display only.
  BoolColumn get wasInSmartAlbum =>
      boolean().withDefault(const Constant(false))();

  TextColumn get mimeType => text().nullable()();

  /// AssetType.index — 1 image, 2 video.
  IntColumn get assetType => integer().withDefault(const Constant(1))();
  IntColumn get width => integer().withDefault(const Constant(0))();
  IntColumn get height => integer().withDefault(const Constant(0))();

  IntColumn get originalBytes => integer().withDefault(const Constant(0))();
  IntColumn get newBytes => integer().withDefault(const Constant(0))();

  /// Absolute path to the backed-up original bytes (app-private trash dir).
  TextColumn get backupPath => text().withDefault(const Constant(''))();

  /// The replacement asset's id; null until it's created / after rollback.
  TextColumn get newAssetId => text().nullable()();

  /// Journal state — 0 pending (original NOT yet deleted), 1 committed.
  IntColumn get state => integer().withDefault(const Constant(0))();

  /// When the original was deleted (epoch ms) — drives the retention countdown.
  IntColumn get deletedAtMs => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {id};
}

// A batch that can resume after the app stops (docs/36): what it was asked to
// do and how far it got, written after each file it finishes. The row goes
// when the batch ends or is removed from the queue.
class BatchJobs extends Table {
  /// The task's id in the queue.
  TextColumn get id => text()();

  /// Which task rebuilds it (`compress`, `strip`).
  TextColumn get kind => text()();

  /// The task's own JSON: its settings, files and progress.
  TextColumn get data => text()();

  IntColumn get createdAtMs => integer()();

  @override
  Set<Column> get primaryKey => {id};
}

@DriftDatabase(tables: [MediaAssets, TrashEntries, BatchJobs])
class MediaIndexDatabase extends _$MediaIndexDatabase {
  /// Pass an in-memory executor in tests; production opens the file lazily.
  MediaIndexDatabase([QueryExecutor? executor]) : super(executor ?? _open());

  @override
  int get schemaVersion => 3;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      // Indexes on every column we sort or filter by, so queries stay
      // O(log n) instead of scanning the whole table at 10k+ rows.
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_assets_created ON media_assets (created_date)',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_assets_size ON media_assets (size_bytes)',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_assets_type ON media_assets (type)',
      );
    },
    onUpgrade: (m, from, to) async {
      // v2 introduced the surgical trash/journal table. Existing installs
      // (the media index) just gain the new table; assets are untouched.
      if (from < 2) {
        await m.createTable(trashEntries);
      }
      if (from < 3) {
        await m.createTable(batchJobs);
      }
    },
  );

  // ── Writes ──────────────────────────────────────────────────────────────

  /// Insert-or-replace a batch of assets. Used by the scan/sync service.
  Future<void> upsertAll(Iterable<MediaAssetsCompanion> rows) async {
    await batch((b) => b.insertAllOnConflictUpdate(mediaAssets, rows.toList()));
  }

  Future<void> setSize(String id, int bytes) async {
    await (update(mediaAssets)..where((t) => t.id.equals(id))).write(
      MediaAssetsCompanion(sizeBytes: Value(bytes)),
    );
  }

  /// Batched size writes — the size pass resolves a page at a time.
  Future<void> setSizes(Map<String, int> sizes) async {
    if (sizes.isEmpty) return;
    await batch((b) {
      for (final e in sizes.entries) {
        b.update(
          mediaAssets,
          MediaAssetsCompanion(sizeBytes: Value(e.value)),
          where: (t) => t.id.equals(e.key),
        );
      }
    });
  }

  /// Forgets the sizes of [ids] (edited since they were read), so the size
  /// pass reads them again.
  Future<void> clearSizes(Iterable<String> ids) async {
    final list = ids.toList();
    await batch((b) {
      for (var i = 0; i < list.length; i += 500) {
        final chunk = list.sublist(i, math.min(i + 500, list.length));
        b.update(
          mediaAssets,
          const MediaAssetsCompanion(sizeBytes: Value(null)),
          where: (t) => t.id.isIn(chunk),
        );
      }
    });
  }

  Future<void> deleteIds(Iterable<String> ids) async {
    for (final chunk in _chunks(ids)) {
      await (delete(mediaAssets)..where((t) => t.id.isIn(chunk))).go();
    }
  }

  Future<void> clearAll() => delete(mediaAssets).go();

  // ── Reads ───────────────────────────────────────────────────────────────

  /// Every indexed id with its modification time in seconds: the sync's
  /// diff against the live library.
  Future<Map<String, int>> modifiedDates() async {
    final q = selectOnly(mediaAssets)
      ..addColumns([mediaAssets.id, mediaAssets.modifiedDate]);
    return {
      for (final r in await q.get())
        r.read(mediaAssets.id)!: r.read(mediaAssets.modifiedDate) ?? 0,
    };
  }

  /// Ids whose file name the platform did not report.
  Future<Set<String>> untitledIds() async {
    final q = selectOnly(mediaAssets)
      ..addColumns([mediaAssets.id])
      ..where(mediaAssets.title.isNull() | mediaAssets.title.equals(''));
    return {for (final r in await q.get()) r.read(mediaAssets.id)!};
  }

  /// All ids matching the filter (no paging). Powers "select all" across the
  /// whole library — ids only, so no AssetEntity or thumbnail is materialised.
  Future<List<String>> matchingIds({
    int? typeFilter,
    int? minSize,
    int? maxSize,
    List<String> formatNeedles = const [],
  }) async {
    final q = selectOnly(mediaAssets)..addColumns([mediaAssets.id]);
    final pred = _predicate(
      typeFilter: typeFilter,
      minSize: minSize,
      maxSize: maxSize,
      formatNeedles: formatNeedles,
    );
    if (pred != null) q.where(pred);
    final rows = await q.get();
    return rows.map((r) => r.read(mediaAssets.id)!).toList();
  }

  Future<int> totalCount() async {
    final c = mediaAssets.id.count();
    final q = selectOnly(mediaAssets)..addColumns([c]);
    return (await q.getSingle()).read(c) ?? 0;
  }

  /// Which of [ids] the index holds.
  Future<Set<String>> knownIds(List<String> ids) async {
    final q = selectOnly(mediaAssets)
      ..addColumns([mediaAssets.id])
      ..where(mediaAssets.id.isIn(ids));
    return {for (final r in await q.get()) r.read(mediaAssets.id)!};
  }

  /// Resolved byte sizes for the given ids (skips unknown/missing). Lets any
  /// view — including the album path that still enumerates via photo_manager —
  /// seed its size badges from the index instead of touching files.
  Future<Map<String, int>> sizesFor(List<String> ids) async {
    if (ids.isEmpty) return const {};
    final q = selectOnly(mediaAssets)
      ..addColumns([mediaAssets.id, mediaAssets.sizeBytes])
      ..where(mediaAssets.id.isIn(ids) & mediaAssets.sizeBytes.isNotNull());
    final rows = await q.get();
    final out = <String, int>{};
    for (final r in rows) {
      final s = r.read(mediaAssets.sizeBytes);
      if (s != null && s > 0) out[r.read(mediaAssets.id)!] = s;
    }
    return out;
  }

  /// The most ids one statement takes: SQLite refuses more than 32,766
  /// variables, which selecting all of a larger library passed (AUD-55).
  static const _maxIds = 30000;

  static Iterable<List<String>> _chunks(Iterable<String> ids) sync* {
    final list = ids.toList();
    for (var i = 0; i < list.length; i += _maxIds) {
      yield list.sublist(i, math.min(i + _maxIds, list.length));
    }
  }

  Future<List<MediaAsset>> _sizedRows(List<String> ids) async => [
    for (final chunk in _chunks(ids))
      ...await (select(mediaAssets)
            ..where((t) => t.id.isIn(chunk) & t.sizeBytes.isBiggerThanValue(0)))
          .get(),
  ];

  /// Size + pixel dimensions for the given ids (only rows with a known, real
  /// size). Feeds the savings estimator so it can model output from dimensions
  /// across the WHOLE selection, not just the loaded pages.
  Future<List<({int sizeBytes, int width, int height})>> factsFor(
    List<String> ids,
  ) async {
    final rows = await _sizedRows(ids);
    return [
      for (final r in rows)
        (sizeBytes: r.sizeBytes!, width: r.width, height: r.height),
    ];
  }

  /// Per-item facts the size estimator needs (id + pixels + size + format), for
  /// the whole selection, straight from the index — no file access.
  Future<
    List<
      ({
        String id,
        int width,
        int height,
        int sizeBytes,
        String? mimeType,
        String? title,
      })
    >
  >
  estimateFactsFor(List<String> ids) async {
    final rows = await _sizedRows(ids);
    return [
      for (final r in rows)
        (
          id: r.id,
          width: r.width,
          height: r.height,
          sizeBytes: r.sizeBytes!,
          mimeType: r.mimeType,
          title: r.title,
        ),
    ];
  }

  /// Ids missing a resolved byte size — the size pass works through these.
  Future<List<String>> idsMissingSize({int limit = 200}) async {
    final q = selectOnly(mediaAssets)
      ..addColumns([mediaAssets.id])
      ..where(mediaAssets.sizeBytes.isNull())
      ..limit(limit);
    final rows = await q.get();
    return rows.map((r) => r.read(mediaAssets.id)!).toList();
  }

  /// Count matching the filter (no paging) — drives the grid's total + hasMore.
  Future<int> count({
    int? typeFilter,
    int? minSize,
    int? maxSize,
    List<String> formatNeedles = const [],
  }) async {
    final c = mediaAssets.id.count();
    final q = selectOnly(mediaAssets)..addColumns([c]);
    final pred = _predicate(
      typeFilter: typeFilter,
      minSize: minSize,
      maxSize: maxSize,
      formatNeedles: formatNeedles,
    );
    if (pred != null) q.where(pred);
    return (await q.getSingle()).read(c) ?? 0;
  }

  /// One sorted, filtered, paginated page — the query that replaces the old
  /// client-side sort over loaded pages.
  Future<List<MediaAsset>> page({
    int? typeFilter,
    int? minSize,
    int? maxSize,
    List<String> formatNeedles = const [],
    AssetSortColumn sortColumn = AssetSortColumn.createdDate,
    bool descending = true,
    required int limit,
    required int offset,
  }) {
    final q = select(mediaAssets);
    final pred = _predicate(
      typeFilter: typeFilter,
      minSize: minSize,
      maxSize: maxSize,
      formatNeedles: formatNeedles,
    );
    if (pred != null) q.where((_) => pred);

    final col = sortColumn == AssetSortColumn.sizeBytes
        ? mediaAssets.sizeBytes
        : mediaAssets.createdDate;
    q.orderBy([
      (_) => OrderingTerm(
        expression: col,
        mode: descending ? OrderingMode.desc : OrderingMode.asc,
      ),
      // Stable tiebreak so paging never duplicates/skips rows on ties.
      (_) => OrderingTerm(expression: mediaAssets.id, mode: OrderingMode.asc),
    ]);
    q.limit(limit, offset: offset);
    return q.get();
  }

  /// Every matching row in order — the full "spine" for a virtualized grid.
  /// Lightweight (no AssetEntity); a few MB for 10k. childCount = its length.
  Future<List<MediaAsset>> entries({
    int? typeFilter,
    int? minSize,
    int? maxSize,
    List<String> formatNeedles = const [],
    AssetSortColumn sortColumn = AssetSortColumn.createdDate,
    bool descending = true,
  }) {
    final q = select(mediaAssets);
    final pred = _predicate(
      typeFilter: typeFilter,
      minSize: minSize,
      maxSize: maxSize,
      formatNeedles: formatNeedles,
    );
    if (pred != null) q.where((_) => pred);

    final col = sortColumn == AssetSortColumn.sizeBytes
        ? mediaAssets.sizeBytes
        : mediaAssets.createdDate;
    q.orderBy([
      (_) => OrderingTerm(
        expression: col,
        mode: descending ? OrderingMode.desc : OrderingMode.asc,
      ),
      (_) => OrderingTerm(expression: mediaAssets.id, mode: OrderingMode.asc),
    ]);
    return q.get();
  }

  Expression<bool>? _predicate({
    int? typeFilter,
    int? minSize,
    int? maxSize,
    List<String> formatNeedles = const [],
  }) {
    Expression<bool>? pred;
    void and(Expression<bool> e) => pred = pred == null ? e : pred! & e;

    if (typeFilter != null) and(mediaAssets.type.equals(typeFilter));
    if (minSize != null) {
      and(mediaAssets.sizeBytes.isBiggerOrEqualValue(minSize));
    }
    if (maxSize != null) and(mediaAssets.sizeBytes.isSmallerThanValue(maxSize));

    if (formatNeedles.isNotEmpty) {
      Expression<bool>? fmt;
      for (final n in formatNeedles) {
        final byMime = mediaAssets.mimeType.like('%$n%');
        final byExt = mediaAssets.title.like('%.$n');
        final either = byMime | byExt;
        fmt = fmt == null ? either : fmt | either;
      }
      if (fmt != null) and(fmt);
    }
    return pred;
  }
}

LazyDatabase _open() {
  return LazyDatabase(() async {
    final dir = await getApplicationDocumentsDirectory();
    final file = File(p.join(dir.path, 'media_index.sqlite'));
    return NativeDatabase.createInBackground(file);
  });
}

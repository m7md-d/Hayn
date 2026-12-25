import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show MethodCall;
import 'package:flutter/widgets.dart'
    show
        AppLifecycleState,
        ScrollController,
        VoidCallback,
        WidgetsBinding,
        WidgetsBindingObserver;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart';
import '../../../../core/isolates/task_runner.dart';
import '../../../../data/index/index_providers.dart';
import '../../../../data/index/media_index_database.dart';
import '../../../image_ops/data/native_in_place_editor.dart';
import '../../data/library_access.dart';
import '../../domain/entities/library_sort_filter.dart';
import '../../domain/entities/media_filter.dart';
import 'asset_entity_cache.dart';
import 'asset_size_cache.dart';
import 'thumbnail_cache.dart';

enum LibraryPermissionStatus { unknown, granted, limited, denied }

const _pageSize = 100;

// Sentinel for nullable copyWith field
class _Absent {
  const _Absent();
}

const _absent = _Absent();

/// Lightweight row of the library "spine" — everything the grid/detail/strip
/// need to render a cell BEFORE its heavy [AssetEntity] is materialised. In
/// index-backed mode the spine spans the WHOLE library (10k+), so the grid's
/// childCount is the real total and each cell loads its entity lazily on
/// scroll-in (see [AssetEntityCache]). A few tens of bytes each → trivial even
/// at 10k. In album/legacy mode it's derived from the loaded entities.
class LibraryEntry {
  const LibraryEntry({
    required this.id,
    required this.type,
    this.sizeBytes,
    this.durationSeconds = 0,
    this.created,
  });

  final String id;
  final AssetType type;

  /// Resolved byte size (for the badge), or null when not yet known.
  final int? sizeBytes;

  /// Video length in whole seconds; 0 for stills (drives the duration badge).
  final int durationSeconds;

  /// Capture/creation time, for the detail-view title without the entity.
  final DateTime? created;

  bool get isVideo => type == AssetType.video;

  /// Build a spine row from an already-materialised entity (legacy/album path).
  static LibraryEntry fromAsset(AssetEntity a) => LibraryEntry(
    id: a.id,
    type: a.type,
    sizeBytes: AssetSizeCache.get(a.id),
    durationSeconds: a.videoDuration.inSeconds,
    created: a.createDateTime,
  );
}

class LibraryState {
  const LibraryState({
    this.permissionStatus = LibraryPermissionStatus.unknown,
    this.filter = MediaFilter.all,
    this.sortFilter = const LibrarySortFilter(),
    this.isLoading = false,
    this.albums = const [],
    this.selectedAlbumId,
    this.assets = const [],
    this.displayAssets = const [],
    this.entries = const [],
    this.selectedIds = const {},
    this.selectionLockType,
    this.isSelecting = false,
    this.totalCount = 0,
    this.hasMore = false,
  });

  final LibraryPermissionStatus permissionStatus;
  final MediaFilter filter;
  final LibrarySortFilter sortFilter;
  final bool isLoading;
  final List<AssetPathEntity> albums;
  final String? selectedAlbumId;
  final List<AssetEntity> assets;

  /// Sorted + filtered view of [assets], precomputed when the inputs change.
  /// The grid reads this directly; raw [assets] stays untouched for pagination
  /// math. Carried by reference across selection toggles, so tapping tiles
  /// never re-runs the sort/filter.
  final List<AssetEntity> displayAssets;

  /// The ordered "spine" the grid/detail/filmstrip render from. In index-backed
  /// mode this is the WHOLE matching library (childCount = its length, cells
  /// materialise lazily); in album/legacy mode it mirrors [displayAssets].
  final List<LibraryEntry> entries;

  final Set<String> selectedIds;
  final AssetType? selectionLockType;
  final bool isSelecting;
  final int totalCount;
  final bool hasMore;

  /// The type the current selection is "locked" to — stored explicitly so
  /// switching filters or albums mid-selection never allows mixing photos and
  /// videos in the same batch.
  AssetType? get selectionType {
    if (selectedIds.isEmpty) return null;
    if (selectionLockType != null) return selectionLockType;
    for (final e in entries) {
      if (selectedIds.contains(e.id)) return e.type;
    }
    return null;
  }

  LibraryState copyWith({
    LibraryPermissionStatus? permissionStatus,
    MediaFilter? filter,
    LibrarySortFilter? sortFilter,
    bool? isLoading,
    List<AssetPathEntity>? albums,
    Object? selectedAlbumId = _absent,
    List<AssetEntity>? assets,
    List<AssetEntity>? displayAssets,
    List<LibraryEntry>? entries,
    Set<String>? selectedIds,
    Object? selectionLockType = _absent,
    bool? isSelecting,
    int? totalCount,
    bool? hasMore,
  }) {
    final nextAssets = assets ?? this.assets;
    final nextSort = sortFilter ?? this.sortFilter;
    // Recompute the derived view only when its inputs change. Selection toggles
    // pass neither `assets` nor `sortFilter`, so they carry the existing list
    // by reference — the hot path never re-sorts. An explicit `displayAssets`
    // forces a refresh (used after warming sizes, where only the cache moved).
    final nextDisplay =
        displayAssets ??
        ((assets != null || sortFilter != null)
            ? _computeDisplay(nextAssets, nextSort)
            : this.displayAssets);
    // The grid spine: index-backed loads pass `entries` explicitly (the whole
    // library); otherwise it mirrors displayAssets and is carried by reference
    // whenever displayAssets is (so selection toggles never rebuild it).
    final nextEntries =
        entries ??
        (identical(nextDisplay, this.displayAssets)
            ? this.entries
            : [for (final a in nextDisplay) LibraryEntry.fromAsset(a)]);
    final nextSelected = selectedIds ?? this.selectedIds;
    final nextLock = nextSelected.isEmpty
        ? null
        : (identical(selectionLockType, _absent)
              ? this.selectionLockType
              : selectionLockType as AssetType?);
    return LibraryState(
      permissionStatus: permissionStatus ?? this.permissionStatus,
      filter: filter ?? this.filter,
      sortFilter: nextSort,
      isLoading: isLoading ?? this.isLoading,
      albums: albums ?? this.albums,
      selectedAlbumId: identical(selectedAlbumId, _absent)
          ? this.selectedAlbumId
          : selectedAlbumId as String?,
      assets: nextAssets,
      displayAssets: nextDisplay,
      entries: nextEntries,
      selectedIds: nextSelected,
      selectionLockType: nextLock,
      isSelecting: isSelecting ?? this.isSelecting,
      totalCount: totalCount ?? this.totalCount,
      hasMore: hasMore ?? this.hasMore,
    );
  }

  /// Pure sort + filter pipeline. Reads the live [AssetSizeCache] for size
  /// ordering/filtering, so it must be re-run after sizes are warmed.
  static List<AssetEntity> _computeDisplay(
    List<AssetEntity> assets,
    LibrarySortFilter sortFilter,
  ) {
    var list = assets;

    // ── Sort
    int sizeOf(AssetEntity a) => AssetSizeCache.get(a.id) ?? 0;
    switch (sortFilter.sort) {
      case LibrarySort.newestFirst:
      case LibrarySort.oldestFirst:
        break; // already in correct order from photo_manager
      case LibrarySort.largestFirst:
        list = [...list]..sort((a, b) => sizeOf(b).compareTo(sizeOf(a)));
        break;
      case LibrarySort.smallestFirst:
        list = [...list]..sort((a, b) => sizeOf(a).compareTo(sizeOf(b)));
        break;
    }

    // ── Filter by file-size bucket
    if (sortFilter.sizeFilter != LibrarySizeFilter.any) {
      list = list.where((a) {
        final s = AssetSizeCache.get(a.id);
        if (s == null) return true; // keep until we know
        return switch (sortFilter.sizeFilter) {
          LibrarySizeFilter.small => s < 1024 * 1024,
          LibrarySizeFilter.medium => s >= 1024 * 1024 && s < 10 * 1024 * 1024,
          LibrarySizeFilter.large => s >= 10 * 1024 * 1024,
          LibrarySizeFilter.any => true,
        };
      }).toList();
    }

    // ── Filter by format (mime / extension)
    final f = sortFilter.formatFilter;
    if (f != null) {
      list = list.where((a) => _matchesFormat(a, f)).toList();
    }

    return list;
  }

  static bool _matchesFormat(AssetEntity a, String filter) {
    final mime = (a.mimeType ?? '').toLowerCase();
    if (mime.contains(filter)) return true;
    if (filter == 'mov' && mime.contains('quicktime')) return true;
    if (filter == 'jpeg' && mime.contains('jpg')) return true;
    final t = (a.title ?? '').toLowerCase();
    if (t.endsWith('.$filter')) return true;
    if (filter == 'jpeg' && t.endsWith('.jpg')) return true;
    return false;
  }
}

/// Forwards app-resume events to the library so it can re-sync. Photo deletions
/// / edits made in the Photos app while Hayn is backgrounded don't fire the
/// in-app change callback, so resuming is our reliable cue to reconcile. Only a
/// return from another app: after the system's delete prompt or Control Center,
/// which never hide Hayn, the callback has seen every change, and a full read
/// then ran under the delete's own animation (UI-72, AUD-14).
class _LifecycleObserver extends WidgetsBindingObserver {
  _LifecycleObserver(this.onReturn);
  final VoidCallback onReturn;
  bool _hidden = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden) _hidden = true;
    if (state != AppLifecycleState.resumed || !_hidden) return;
    _hidden = false;
    onReturn();
  }
}

/// What a task deleted since [prev], each with the copy in its place.
Map<String, String?> freshTaskDeletions(
  List<TaskState> prev,
  List<TaskState> next,
) {
  final before = {for (final t in prev) t.task.id: t.deletedAssets};
  return {
    for (final t in next)
      for (final MapEntry(:key, :value) in t.deletedAssets.entries)
        if (!(before[t.task.id]?.containsKey(key) ?? false)) key: value,
  };
}

/// Each saved item enters the library once, including partial batches and
/// a video saved after its export task has finished.
List<String> freshTaskOutputs(List<TaskState> prev, List<TaskState> next) {
  final counts = <String, int>{
    for (final t in prev) t.task.id: t.savedAssetIds.length,
  };
  return [
    for (final t in next) ...t.savedAssetIds.skip(counts[t.task.id] ?? 0),
  ];
}

class LibraryNotifier extends Notifier<LibraryState> {
  AssetPathEntity? _currentPath;
  bool _indexReady = false;
  // Each load of the grid takes the next number; one that ends after a newer
  // one started (another filter, sort or album) publishes nothing (RV-05).
  int _loadGen = 0;

  /// The index pass in flight (library read and list shown), if any.
  Future<void>? _listing;
  bool _sizing = false;
  bool _sizeAgain = false;
  bool _loadingMore = false;
  Timer? _changeDebounce;
  _LifecycleObserver? _lifecycle;

  /// Index-backed mode drives the whole library view (default browse AND
  /// sort/filter) once the index is populated — so byte sizes come from the
  /// index (no `asset.file`), select-all spans everything, and scrolling stays
  /// smooth. Only an album selection drops back to photo_manager paging (the
  /// index doesn't track album membership yet); the first launch before the
  /// index exists also falls back until the build completes.
  bool get _dbMode => _indexReady && state.selectedAlbumId == null;

  @override
  LibraryState build() {
    // Fold fresh task outputs (compressed/duplicated copies) into the library
    // the moment they are published — immediate + cheap (indexes just those ids),
    // so new assets appear without waiting for the debounced device-change sync.
    ref.listen<List<TaskState>>(taskRunnerProvider, (prev, next) {
      final fresh = freshTaskOutputs(prev ?? const [], next);
      final deleted = freshTaskDeletions(prev ?? const [], next);
      if (deleted.isNotEmpty) {
        unawaited(replaceAssets(deleted, fresh));
      } else if (fresh.isNotEmpty) {
        unawaited(ingestNewAssets(fresh));
      }
    });
    // Loading until [init] answers: the first frame comes before it, and must
    // not say the library is empty (AUD-30).
    return const LibraryState(isLoading: true);
  }

  bool _changeListening = false;

  Future<void> init() async {
    if (state.permissionStatus != LibraryPermissionStatus.unknown) return;
    // Register lifecycle observer unconditionally so granting photo access in
    // OS Settings and returning to Hayn automatically recovers without a kill.
    if (_lifecycle == null) {
      _lifecycle = _LifecycleObserver(_onAppResumed);
      NativeInPlaceEditor.asking.addListener(_onDeleteAnswered);
      WidgetsBinding.instance.addObserver(_lifecycle!);
      ref.onDispose(() {
        _changeDebounce?.cancel();
        NativeInPlaceEditor.asking.removeListener(_onDeleteAnswered);
        if (_changeListening) {
          PhotoManager.removeChangeCallback(_onLibraryChanged);
          PhotoManager.stopChangeNotify();
        }
        final obs = _lifecycle;
        if (obs != null) WidgetsBinding.instance.removeObserver(obs);
      });
    }
    state = state.copyWith(isLoading: true);

    final pmsState = await requestLibraryAccess();
    final status = _mapPermission(pmsState);
    state = state.copyWith(permissionStatus: status);

    if (status == LibraryPermissionStatus.denied) {
      state = state.copyWith(isLoading: false);
      return;
    }

    _indexReady = (await ref.read(mediaIndexDatabaseProvider).totalCount()) > 0;

    // Keep the index live: when the device library changes (a photo taken,
    // deleted, edited while the app is open), re-sync after a short debounce.
    if (!_changeListening) {
      PhotoManager.addChangeCallback(_onLibraryChanged);
      PhotoManager.startChangeNotify();
      _changeListening = true;
    }

    // Before the index is built, a first page read with the albums keeps the
    // grid from being blank until the background sync switches to it.
    if (_dbMode) {
      // The stored list first: reading the albums takes longer the larger the
      // library, over a grey grid (AUD-13). Then what was added since the last
      // run (AUD-03).
      await _loadIndexSpine();
      if (await _addNewest()) await _loadIndexSpine();
    }
    await _loadAlbumsAndAssets();
    unawaited(_ensureSync());
  }

  /// A change came while iOS was asking about a delete. Read once it is
  /// answered: a replaced original's copy showed beside it meanwhile (UI-72).
  bool _changedWhileAsking = false;

  void _onLibraryChanged([MethodCall? _]) {
    _changeDebounce?.cancel();
    _changedWhileAsking = false;
    _changeDebounce = Timer(const Duration(seconds: 2), () {
      if (NativeInPlaceEditor.asking.value) {
        _changedWhileAsking = true;
        return;
      }
      unawaited(syncAfterLibraryChange());
    });
  }

  void _onDeleteAnswered() {
    if (!NativeInPlaceEditor.asking.value && _changedWhileAsking) {
      _onLibraryChanged();
    }
  }

  void _onAppResumed() {
    if (state.permissionStatus == LibraryPermissionStatus.denied) {
      unawaited(requestPermissionAndRetry());
      return;
    }
    // A photo may have been deleted/edited in the Photos app while we were
    // away. Re-sync now (no debounce) and force-refresh the source handle so a
    // stale count can't hide the change. Cancel any pending change-debounce so
    // we don't run twice back-to-back.
    _changeDebounce?.cancel();
    _changedWhileAsking = false;
    unawaited(syncAfterLibraryChange());
  }

  /// Pull to refresh: re-reads the albums and the library now, as on a
  /// return to the app, and completes once the list is up to date (sizes of
  /// new photos beyond the first screens fill in after).
  Future<void> refresh() async {
    if (state.permissionStatus == LibraryPermissionStatus.denied) {
      await requestPermissionAndRetry();
      return;
    }
    _changeDebounce?.cancel();
    await syncAfterLibraryChange();
  }

  Future<void> requestPermissionAndRetry() async {
    state = state.copyWith(
      permissionStatus: LibraryPermissionStatus.unknown,
      isLoading: true,
    );
    await init();
  }

  Future<void> openSettings() async {
    await PhotoManager.openSetting();
  }

  Future<void> setFilter(MediaFilter filter) async {
    if (state.filter == filter) return;
    // Keep existing assets visible while the new set loads — prevents the
    // jarring "clear → repopulate" flicker on filter swap. The new list will
    // replace the old in one frame when ready.
    state = state.copyWith(
      filter: filter,
      isLoading: true,
      selectedAlbumId: null,
    );
    await Future.wait([
      _reload(),
      // The strip's albums are of the filter's type too (AUD-66).
      if (_dbMode) _loadAlbumsAndAssets(),
    ]);
  }

  Future<void> selectAlbum(String? albumId) async {
    if (state.selectedAlbumId == albumId) return;
    state = state.copyWith(selectedAlbumId: albumId, isLoading: true);
    await _reload();
  }

  Future<void> loadMore() async {
    // Re-entrancy guard: the scroll listener fires loadMore on every frame near
    // the end. Without this, several overlapping calls read the same offset and
    // append the SAME page repeatedly — the cause of duplicated tiles + badges.
    if (_loadingMore || state.isLoading || !state.hasMore) return;
    _loadingMore = true;
    try {
      // Index-backed mode loads the whole spine up front (hasMore == false), so
      // pagination only runs on the album/legacy photo_manager path.
      final path = _currentPath;
      if (path == null) return;
      final gen = _loadGen;
      final start = state.assets.length;
      final end = min(state.totalCount, start + _pageSize);
      final more = await path.getAssetListRange(start: start, end: end);
      // Badge sizes come from the index (every asset's size is there by id),
      // never asset.file. copyWith re-derives displayAssets from the now-seeded
      // sizes, so a client-side size sort stays correct as we page deeper.
      await _seedSizesFromIndex([for (final a in more) a.id]);
      // Another album or filter was loaded meanwhile: not its page.
      if (gen != _loadGen) return;
      state = state.copyWith(
        assets: [...state.assets, ...more],
        hasMore: end < state.totalCount,
      );
    } finally {
      _loadingMore = false;
    }
  }

  void enterSelectionMode([String? id]) {
    AssetType? lock;
    if (id != null) {
      for (final e in state.entries) {
        if (e.id == id) {
          lock = e.type;
          break;
        }
      }
    }
    state = state.copyWith(
      isSelecting: true,
      selectedIds: id != null ? {id} : <String>{},
      selectionLockType: lock,
    );
  }

  void toggleSelection(String id, AssetType type) {
    final updated = Set<String>.from(state.selectedIds);
    AssetType? nextLock = state.selectionType;
    if (updated.contains(id)) {
      updated.remove(id);
      if (updated.isEmpty) nextLock = null;
    } else {
      // Single-type lock: a selection can hold photos OR videos, not both.
      // Tapping a different type while one is locked is a no-op (the tile is
      // also shown disabled, so this is just defence-in-depth).
      final lock = state.selectionType;
      if (lock != null && lock != type) return;
      updated.add(id);
      nextLock ??= type;
    }
    state = state.copyWith(
      selectedIds: updated,
      selectionLockType: nextLock,
      // Stay in selection mode even after the user deselects every item —
      // the cancel button in the AppBar is the only way out, so an empty
      // selection during browsing doesn't accidentally exit.
      isSelecting: true,
    );
  }

  /// Replace the whole selection set (used by drag-select, which computes the
  /// dragged-over run in the screen). Always keeps selection mode on.
  void setSelection(Set<String> ids) {
    AssetType? lock = state.selectionType;
    if (ids.isEmpty) {
      lock = null;
    } else if (lock == null) {
      for (final e in state.entries) {
        if (ids.contains(e.id)) {
          lock = e.type;
          break;
        }
      }
    }
    state = state.copyWith(
      selectedIds: ids,
      selectionLockType: lock,
      isSelecting: true,
    );
  }

  Future<void> selectAll() async {
    // Selections are single-type, so select-all picks ONE type: an existing
    // lock if there is one, else the filter's type (defaulting to photos under
    // "All"). Pulled from the index as ids only — no thumbnails load, so 10k+
    // won't blow up. Inside an album (or before the index is ready) the whole
    // album is read in pages, not only the grid's loaded pages.
    final lock = state.selectionType;
    final wantType =
        lock ??
        (state.filter == MediaFilter.videos
            ? AssetType.video
            : AssetType.image);
    final typeIdx = wantType.index;
    if (_indexReady && state.selectedAlbumId == null) {
      final q = queryParamsFor(state.filter, state.sortFilter);
      final ids = await ref
          .read(mediaIndexDatabaseProvider)
          .matchingIds(
            typeFilter: typeIdx,
            minSize: q.minSize,
            maxSize: q.maxSize,
            formatNeedles: q.formatNeedles,
          );
      state = state.copyWith(
        selectedIds: ids.toSet(),
        selectionLockType: ids.isEmpty ? null : wantType,
        isSelecting: true,
      );
      return;
    }
    final path = _currentPath;
    if (path == null) return;
    final gen = _loadGen;
    // The size/format filters come from the index (as the grid's badges do);
    // without it they cannot be told, and the album's type alone decides.
    Set<String>? allowed;
    if (_indexReady && state.sortFilter.hasAnyActive) {
      final q = queryParamsFor(state.filter, state.sortFilter);
      allowed =
          (await ref
                  .read(mediaIndexDatabaseProvider)
                  .matchingIds(
                    typeFilter: typeIdx,
                    minSize: q.minSize,
                    maxSize: q.maxSize,
                    formatNeedles: q.formatNeedles,
                  ))
              .toSet();
    }
    final ids = await albumSelection(
      total: await path.assetCountAsync,
      page: (start, end) async => [
        for (final a in await path.getAssetListRange(start: start, end: end))
          (a.id, a.type),
      ],
      type: wantType,
      allowed: allowed,
    );
    // Another album or filter was opened meanwhile: not its selection.
    if (gen != _loadGen) return;
    state = state.copyWith(
      selectedIds: ids,
      selectionLockType: ids.isEmpty ? null : wantType,
      isSelecting: true,
    );
  }

  /// Every id of [type] among [total] album items read through [page]
  /// (start, end) in pages of [pageSize], kept to [allowed] when given.
  @visibleForTesting
  static Future<Set<String>> albumSelection({
    required int total,
    required Future<List<(String, AssetType)>> Function(int start, int end)
    page,
    required AssetType type,
    Set<String>? allowed,
    int pageSize = 1000,
  }) async {
    final ids = <String>{};
    for (var start = 0; start < total; start += pageSize) {
      final items = await page(start, min(total, start + pageSize));
      if (items.isEmpty) break;
      for (final (id, t) in items) {
        if (t == type && (allowed == null || allowed.contains(id))) {
          ids.add(id);
        }
      }
    }
    return ids;
  }

  void clearSelection() {
    state = state.copyWith(
      selectedIds: <String>{},
      selectionLockType: null,
      isSelecting: false,
    );
  }

  Future<void> setSortFilter(LibrarySortFilter sortFilter) async {
    state = state.copyWith(sortFilter: sortFilter, isLoading: true);
    await _reload();
  }

  Future<void> clearSortFilter() async {
    if (!state.sortFilter.hasAnyActive) return;
    await setSortFilter(LibrarySortFilter.cleared);
  }

  /// Immediately drop deleted assets from the index + view — no full enumerate.
  /// Called right after a known removal (our delete action) so the grid updates
  /// at once instead of waiting for the debounced device-change sync: the list
  /// changes before the first await, the index after it (UI-72).
  Future<void> removeAssets(Set<String> ids) async {
    if (ids.isEmpty) return;
    for (final id in ids) {
      AssetEntityCache.evict(id);
    }
    final indexed = _dbMode;
    // A load under way read the index before the delete; read again below.
    if (indexed) _loadGen++;
    state = state.copyWith(
      entries: state.entries.where((e) => !ids.contains(e.id)).toList(),
      assets: state.assets.where((a) => !ids.contains(a.id)).toList(),
      displayAssets: state.displayAssets
          .where((a) => !ids.contains(a.id))
          .toList(),
      totalCount: (state.totalCount - ids.length).clamp(0, 1 << 31).toInt(),
      selectedIds: state.selectedIds.difference(ids),
    );
    await ref.read(mediaIndexDatabaseProvider).deleteIds(ids);
    if (indexed && _dbMode) await _loadIndexSpine();
  }

  final _standIns = <String, String>{};

  /// The copy that took the deleted original [id]'s place, for a viewer open
  /// on it.
  String? standInFor(String id) => _standIns[id];

  /// iOS "replace original": [deleted] originals leave as their copies take
  /// their places, in one step (UI-72). [fresh] is what the task saved.
  Future<void> replaceAssets(
    Map<String, String?> deleted,
    List<String> fresh,
  ) async {
    for (final MapEntry(key: id, value: copy) in deleted.entries) {
      AssetEntityCache.evict(id);
      if (copy == null) continue;
      _standIns[id] = copy;
      // The same picture, until the copy's own thumbnail is read.
      final thumb = ThumbnailCache.get(id);
      if (thumb != null) ThumbnailCache.put(copy, thumb);
    }
    final copies = deleted.values.nonNulls.toSet();
    if (_dbMode) {
      _loadGen++; // as in removeAssets
      final listed = {for (final e in state.entries) e.id};
      final entries = <LibraryEntry>[
        for (final e in state.entries)
          if (!deleted.containsKey(e.id))
            e
          else if (deleted[e.id] case final copy? when !listed.contains(copy))
            LibraryEntry(id: copy, type: e.type, created: e.created),
      ];
      state = state.copyWith(
        entries: entries,
        totalCount: entries.length,
        selectedIds: state.selectedIds.difference(deleted.keys.toSet()),
      );
    } else {
      // An open album, before its slow read again below.
      final read = await Future.wait(copies.map(AssetEntity.fromId));
      _loadGen++;
      final byId = {for (final e in read.nonNulls) e.id: e};
      final listed = {for (final a in state.assets) a.id};
      final assets = [
        for (final a in state.assets)
          if (!deleted.containsKey(a.id))
            a
          else if (!listed.contains(deleted[a.id]))
            ?byId[deleted[a.id]],
      ];
      state = state.copyWith(
        assets: assets,
        totalCount: state.totalCount - state.assets.length + assets.length,
        selectedIds: state.selectedIds.difference(deleted.keys.toSet()),
      );
    }
    await ref.read(mediaIndexDatabaseProvider).deleteIds(deleted.keys);
    if (fresh.isNotEmpty) {
      await ingestNewAssets(fresh, standIns: copies);
    } else if (_dbMode) {
      await _loadIndexSpine();
    } else {
      await _loadAlbumsAndAssets(keepLoaded: true);
    }
    // On screen by now: each tile reads the copy's own over what it shows.
    copies.forEach(ThumbnailCache.evict);
  }

  /// Immediately fold freshly-created assets (task outputs) into the index +
  /// view in sort order, without a full enumerate. Indexes only [ids].
  /// [standIns] keep the thumbnail they were given.
  Future<void> ingestNewAssets(
    List<String> ids, {
    Set<String> standIns = const {},
  }) async {
    if (ids.isEmpty) return;
    final entities = <AssetEntity>[];
    for (final id in ids) {
      // An output can be an original edited in place (same id, new pixels and
      // dimensions): drop what was cached of the old one (EDIT-10).
      AssetEntityCache.evict(id);
      if (!standIns.contains(id)) ThumbnailCache.evict(id);
      final e = await AssetEntity.fromId(id);
      if (e != null) entities.add(e);
    }
    if (entities.isEmpty) return;
    final index = ref.read(mediaIndexServiceProvider);
    await index.indexAssets(entities);
    await index.resolveSizesFor(ids);
    _indexReady = true;
    if (_dbMode) {
      await _loadIndexSpine();
    } else {
      await _loadAlbumsAndAssets(keepLoaded: true);
    }
  }

  // ── Private ────────────────────────────────────────────────────

  /// The index is built, as after the first sync: the grid reads it.
  @visibleForTesting
  void markIndexReady() => _indexReady = true;

  /// Re-reads the library, and the albums with the open one's photos, which
  /// do not come from the index (AUD-15). Side by side: the whole library can
  /// take seconds.
  @visibleForTesting
  Future<void> syncAfterLibraryChange() => Future.wait([
    _ensureSync(refresh: true),
    _loadAlbumsAndAssets(keepLoaded: true),
  ]);

  /// Routes a fresh load to the index (whole-library, no asset.file) or, inside
  /// an album / before the index is built, the legacy photo_manager path.
  Future<void> _reload() async {
    if (_dbMode) {
      await _loadIndexSpine();
    } else {
      await _loadAlbumsAndAssets();
    }
  }

  /// Pulls resolved sizes for [ids] from the index into the badge cache — never
  /// asset.file. The index holds every asset's size by id regardless of album,
  /// so the legacy/album path can show badges without exporting files.
  Future<void> _seedSizesFromIndex(List<String> ids) async {
    if (ids.isEmpty) return;
    final sizes = await ref.read(mediaIndexDatabaseProvider).sizesFor(ids);
    AssetSizeCache.putAll(sizes);
  }

  /// Bring the index up to date and show it; completes once the list is
  /// current. Byte sizes then fill in the background ([_fillSizes]); the
  /// first screens' badges are read with the list. Pass [refresh] after a
  /// device-library change (or app resume) to first drop the source's cached
  /// handle so a stale count can't mask the change.
  Future<void> _ensureSync({bool refresh = false}) async {
    // New photos first: reading the whole library takes seconds (AUD-02).
    if (refresh && await _addNewest() && _dbMode) await _loadIndexSpine();
    // A pass that started before this request may have missed the change:
    // wait for it, then read again.
    while (_listing != null) {
      if (!refresh) return _listing;
      await _listing;
    }
    final listing = _list(refresh: refresh);
    _listing = listing;
    try {
      await listing;
    } finally {
      if (identical(_listing, listing)) _listing = null;
    }
    unawaited(_fillSizes());
  }

  /// Puts the newest photos in a built index. Whether there were any.
  Future<bool> _addNewest() async {
    if (!_indexReady) return false;
    try {
      return await ref.read(mediaIndexServiceProvider).syncNewest();
    } catch (_) {
      return false; // The full pass that follows finds them.
    }
  }

  Future<void> _list({required bool refresh}) async {
    try {
      final index = ref.read(mediaIndexServiceProvider);
      final db = ref.read(mediaIndexDatabaseProvider);
      if (refresh) index.invalidateSource();
      final (:removed, :edited) = await index.syncMetadata();
      // Drop deleted assets from the entity cache at once so the grid stops
      // rendering their (now-dangling) thumbnails before the spine reloads.
      for (final id in removed) {
        AssetEntityCache.evict(id);
      }
      // A photo edited outside Hayn (a crop in Photos) has new pixels and
      // dimensions: the cached entity and thumbnail are the old photo, which
      // the viewer would draw under the new one (IMG-52).
      for (final id in edited) {
        AssetEntityCache.evict(id);
        ThumbnailCache.evict(id);
      }
      _indexReady = (await db.totalCount()) > 0;
      if (_dbMode) await _loadIndexSpine();
    } catch (_) {
      // Best-effort: the photo_manager path keeps the library usable.
    }
  }

  /// Sizes for every row that lacks one, then the spine again so every badge
  /// fills (and a size-sort re-orders). A request while it runs repeats it.
  Future<void> _fillSizes() async {
    if (_sizing) {
      _sizeAgain = true;
      return;
    }
    _sizing = true;
    try {
      do {
        _sizeAgain = false;
        await ref.read(mediaIndexServiceProvider).resolveSizes();
        if (_dbMode) await _loadIndexSpine();
      } while (_sizeAgain);
    } catch (_) {
      // Best-effort, as above: a missing size shows no badge.
    } finally {
      _sizing = false;
    }
  }

  /// Load the WHOLE matching library as a lightweight spine (ids + metadata,
  /// no AssetEntities). The grid renders every row (childCount = total) and
  /// materialises each cell's entity lazily on scroll-in, so 10k+ never blocks
  /// or bloats. Eagerly resolves byte sizes for the first few screens so top
  /// badges appear at once; the background pass fills the rest.
  Future<void> _loadIndexSpine() async {
    final gen = ++_loadGen;
    final db = ref.read(mediaIndexDatabaseProvider);
    final q = queryParamsFor(state.filter, state.sortFilter);

    final rows = await db.entries(
      typeFilter: q.typeFilter,
      minSize: q.minSize,
      maxSize: q.maxSize,
      formatNeedles: q.formatNeedles,
      sortColumn: q.sortColumn,
      descending: q.descending,
    );

    // Eagerly resolve sizes for the first screenfuls that lack one, so the
    // visible badges aren't blank while the background pass works the tail.
    final firstMissing = <String>[];
    for (final r in rows) {
      if (r.sizeBytes == null) {
        firstMissing.add(r.id);
        if (firstMissing.length >= _pageSize * 3) break;
      }
    }
    final fresh = firstMissing.isEmpty
        ? const <String, int>{}
        : await ref
              .read(mediaIndexServiceProvider)
              .resolveSizesFor(firstMissing);

    int? sizeOf(MediaAsset r) {
      final s = r.sizeBytes;
      if (s != null && s > 0) return s;
      final f = fresh[r.id];
      return (f != null && f > 0) ? f : null;
    }

    final entries = <LibraryEntry>[
      for (final r in rows)
        LibraryEntry(
          id: r.id,
          type: AssetType.values[r.type],
          sizeBytes: sizeOf(r),
          durationSeconds: (r.durationMs / 1000).round(),
          created: r.createdDate > 0
              ? DateTime.fromMillisecondsSinceEpoch(r.createdDate * 1000)
              : null,
        ),
    ];
    // Mirror known sizes into the badge cache (used by the legacy badge path
    // and any cell that reads it directly).
    AssetSizeCache.putAll({
      for (final e in entries)
        if (e.sizeBytes != null) e.id: e.sizeBytes!,
    });

    if (gen != _loadGen) return; // a newer query's load publishes
    state = state.copyWith(
      // The spine is the whole library; raw entities are materialised per-cell.
      entries: entries,
      assets: const [],
      displayAssets: const [],
      totalCount: entries.length,
      hasMore: false,
      isLoading: false,
    );
  }

  /// [keepLoaded] re-reads the list already open, all of its loaded pages, so
  /// the grid and the viewer keep their place (AUD-08); otherwise the first
  /// page of a newly chosen one.
  Future<void> _loadAlbumsAndAssets({bool keepLoaded = false}) async {
    // The index's own load shows the photos: only the albums are read here.
    final albumsOnly = _dbMode;
    final gen = albumsOnly ? _loadGen : ++_loadGen;
    final filter = state.filter;
    try {
      final type = _requestType(filter);
      final filterOption = filterOptionFor(
        state.sortFilter,
        // Before Android 10 the plugin reads no capture date.
        byCaptureDate:
            Platform.isAndroid &&
            (int.tryParse(await PhotoManager.systemVersion()) ?? 0) >= 29,
      );
      final paths = await PhotoManager.getAssetPathList(
        type: type,
        hasAll: true,
        onlyAll: false,
        filterOption: filterOption,
      );

      if (albumsOnly) {
        if (_dbMode && state.filter == filter) {
          state = state.copyWith(albums: paths);
        }
        return;
      }
      if (gen != _loadGen) return; // a newer query's load publishes
      if (paths.isEmpty) {
        state = state.copyWith(
          albums: [],
          assets: [],
          totalCount: 0,
          hasMore: false,
          isLoading: false,
        );
        return;
      }

      var currentPath = paths.first;
      if (state.selectedAlbumId case final id?) {
        final open = paths.where((p) => p.id == id).firstOrNull;
        if (open == null) {
          // Gone, or with nothing of this type: the whole library, and the
          // strip says so.
          state = state.copyWith(albums: paths, selectedAlbumId: null);
          if (_dbMode) return await _loadIndexSpine();
        }
        currentPath = open ?? currentPath;
      }

      final total = await currentPath.assetCountAsync;
      // New items come first and push the loaded ones down.
      final int loaded = keepLoaded
          ? state.assets.length + max(0, total - state.totalCount)
          : 0;
      final end = min(total, max(_pageSize, loaded));
      final raw = end > 0
          ? await currentPath.getAssetListRange(start: 0, end: end)
          : <AssetEntity>[];
      // Seed badge sizes from the index before copyWith re-derives the display
      // list — so a client-side size sort here is correct, and no asset.file.
      await _seedSizesFromIndex([for (final a in raw) a.id]);

      if (gen != _loadGen) return;
      _currentPath = currentPath;
      state = state.copyWith(
        albums: paths,
        assets: raw,
        totalCount: total,
        hasMore: end < total,
        isLoading: false,
      );
    } catch (_) {
      if (!albumsOnly && gen == _loadGen) {
        state = state.copyWith(isLoading: false);
      }
    }
  }

  /// photo_manager's date on Android 10 and later, as
  /// [AssetEntity.createDateTime] has it: the capture's, else the day added.
  static const _captureDate =
      'CASE WHEN datetaken > 0 THEN datetaken ELSE date_added * 1000 END';

  /// Build photo_manager's filter from our high-level sort/filter.
  /// Date order is supported natively; size/format are handled client-side
  /// once the assets are loaded. Android's own createDate order is the day
  /// added; [byCaptureDate] lists an album as the whole library is (AUD-17).
  @visibleForTesting
  static PMFilter filterOptionFor(
    LibrarySortFilter f, {
    required bool byCaptureDate,
  }) {
    if (byCaptureDate) {
      return CustomFilter.sql(
        where: '',
        orderBy: [OrderByItem(_captureDate, f.sort == LibrarySort.oldestFirst)],
      )..needTitle = true;
    }
    final orders = <OrderOption>[
      OrderOption(
        type: OrderOptionType.createDate,
        asc: f.sort == LibrarySort.oldestFirst,
      ),
    ];
    return FilterOptionGroup(
      // The format filter reads the file name, which iOS leaves out (AUD-07).
      imageOption: const FilterOption(needTitle: true),
      videoOption: const FilterOption(needTitle: true),
      orders: orders,
    );
  }

  static LibraryPermissionStatus _mapPermission(PermissionState s) =>
      switch (s) {
        PermissionState.authorized => LibraryPermissionStatus.granted,
        PermissionState.limited => LibraryPermissionStatus.limited,
        _ => LibraryPermissionStatus.denied,
      };

  static RequestType _requestType(MediaFilter f) => switch (f) {
    MediaFilter.all => RequestType.common,
    MediaFilter.photos => RequestType.image,
    MediaFilter.videos => RequestType.video,
  };

  /// Pure mapping from the high-level filter/sort to index query params. Kept
  /// static + free of state so it can be unit-tested directly. Size-bucket
  /// boundaries mirror the client-side path in [LibraryState._computeDisplay].
  static ({
    int? typeFilter,
    int? minSize,
    int? maxSize,
    List<String> formatNeedles,
    AssetSortColumn sortColumn,
    bool descending,
  })
  queryParamsFor(MediaFilter filter, LibrarySortFilter sf) {
    final typeFilter = switch (filter) {
      MediaFilter.all => null,
      MediaFilter.photos => AssetType.image.index,
      MediaFilter.videos => AssetType.video.index,
    };

    int? minSize;
    int? maxSize;
    switch (sf.sizeFilter) {
      case LibrarySizeFilter.any:
        break;
      case LibrarySizeFilter.small:
        maxSize = 1024 * 1024;
      case LibrarySizeFilter.medium:
        minSize = 1024 * 1024;
        maxSize = 10 * 1024 * 1024;
      case LibrarySizeFilter.large:
        minSize = 10 * 1024 * 1024;
    }

    final needles = <String>[];
    final fmt = sf.formatFilter;
    if (fmt != null) {
      if (fmt == 'jpeg') {
        needles.addAll(['jpeg', 'jpg']);
      } else if (fmt == 'mov') {
        needles.addAll(['mov', 'quicktime']);
      } else {
        needles.add(fmt);
      }
    }

    final (AssetSortColumn sortColumn, bool descending) = switch (sf.sort) {
      LibrarySort.newestFirst => (AssetSortColumn.createdDate, true),
      LibrarySort.oldestFirst => (AssetSortColumn.createdDate, false),
      LibrarySort.largestFirst => (AssetSortColumn.sizeBytes, true),
      LibrarySort.smallestFirst => (AssetSortColumn.sizeBytes, false),
    };

    return (
      typeFilter: typeFilter,
      minSize: minSize,
      maxSize: maxSize,
      formatNeedles: needles,
      sortColumn: sortColumn,
      descending: descending,
    );
  }
}

final libraryProvider = NotifierProvider<LibraryNotifier, LibraryState>(
  LibraryNotifier.new,
);

/// Exposes the Library grid's scroll controller so the shell can jump it to the
/// top when the user re-taps the active Library tab. This is the reliable
/// substitute for the iOS status-bar tap, which the new scene-based iOS
/// template does not deliver to the app (flutter/flutter#182403).
final libraryScrollControllerProvider = StateProvider<ScrollController?>(
  (ref) => null,
);

/// The spine index the detail viewer is currently showing. The grid seeds it on
/// open and reads it back when the viewer pops, so exiting returns you to the
/// photo you navigated TO (after swiping through siblings), not the one you
/// entered from. Null while no viewer is open.
final detailFocusIndexProvider = StateProvider<int?>((ref) => null);

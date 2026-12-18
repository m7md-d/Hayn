import 'package:photo_manager/photo_manager.dart';

import '../../data/index/media_size_channel.dart';
import 'media_task.dart';

/// The one implementation of a resumable batch's place (docs/36): which file
/// is next, which were not found or failed, a pending pause, and the free
/// space check. Every batch task mixes it in and keeps only its own work.
mixin BatchCursor on MediaTask implements ResumableBatch {
  /// The batch's files, in order.
  List<String> get batchIds;

  /// The first file not yet finished; a run starts here.
  int batchNext = 0;
  int batchSaved = 0;
  final List<String> batchNotFound = [];
  final List<String> batchFailed = [];
  bool _pauseRequested = false;

  /// Kept free on the device besides the file in hand.
  static const int reserveBytes = 200 * 1024 * 1024;

  @override
  void Function()? onCheckpoint;

  @override
  int get itemCount => batchIds.length;

  @override
  String? get sourceAssetId => batchIds.isNotEmpty ? batchIds.first : null;

  @override
  int get notFound => batchNotFound.length;

  @override
  int get deletedBytes => 0;

  @override
  void requestPause() => _pauseRequested = true;

  /// Whether Pause was pressed; checked between files.
  bool get pauseRequested => _pauseRequested;

  /// Called as a run starts: a pause from an earlier run is spent.
  void startBatch() => _pauseRequested = false;

  /// Saves expected: the files gone before their turn do not count.
  int get expectedSaves => batchIds.length - batchNotFound.length;

  /// What is left to do: the files that failed and the ones not reached.
  List<String> get remainingIds => [
    ...batchFailed,
    ...batchIds.skip(batchNext),
  ];

  @override
  bool get canRetry => remainingIds.isNotEmpty;

  /// One more file finished: saved in the journal before the next starts.
  void advance() {
    batchNext++;
    onCheckpoint?.call();
  }

  void skipNotFound(String id) {
    batchNotFound.add(id);
    advance();
  }

  void skipFailed(String id) {
    batchFailed.add(id);
    advance();
  }

  /// A file that could not be read: gone since it was queued, or failed.
  Future<void> skipUnread(String id) async =>
      await AssetEntity.fromId(id) == null ? skipNotFound(id) : skipFailed(id);

  /// Room for [id]: a copy of it, the output and the reserve. Unknown sizes
  /// or free space count as room.
  Future<bool> hasRoomFor(String id) async {
    final free = await MediaSizeChannel.freeBytes();
    if (free == null) return true;
    final size = (await MediaSizeChannel.getSizes([id]))[id] ?? 0;
    return free >= 2 * size + reserveBytes;
  }

  /// The place, for the journal; each task adds its own settings.
  Map<String, Object?> cursorJournal() => {
    'next': batchNext,
    'saved': batchSaved,
    'outputs': outputAssetIds,
    'notFound': batchNotFound,
    'failed': batchFailed,
  };

  void restoreCursor(Map<String, Object?> data) {
    List<String> ids(String key) => (data[key]! as List).cast<String>();
    batchNext = data['next']! as int;
    batchSaved = data['saved']! as int;
    outputAssetIds.addAll(ids('outputs'));
    batchNotFound.addAll(ids('notFound'));
    batchFailed.addAll(ids('failed'));
  }
}

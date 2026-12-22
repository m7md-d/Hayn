import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/index/index_providers.dart';
import '../../data/index/media_index_database.dart';
import 'media_task.dart';
import 'task_progress.dart';

/// Where resumable batches keep their progress across app restarts
/// (docs/36). One row per batch, rewritten after each finished file.
class BatchJournal {
  BatchJournal(this._db);
  final MediaIndexDatabase _db;

  Future<void> save(
    MediaTask task,
    ResumableBatch batch,
    DateTime createdAt, {
    PauseReason? pauseReason,
  }) => _db
      .into(_db.batchJobs)
      .insertOnConflictUpdate(
        BatchJobsCompanion.insert(
          id: task.id,
          kind: batch.journalKind,
          data: jsonEncode({
            ...batch.toJournal(),
            _pauseReason: ?pauseReason?.name,
          }),
          createdAtMs: createdAt.millisecondsSinceEpoch,
        ),
      );

  static const _pauseReason = 'pauseReason';

  /// Why the batch in a row's [data] stopped; null for one the app was closed
  /// on, and in rows from before it was kept.
  static PauseReason? pauseReasonOf(Map<String, Object?> data) =>
      PauseReason.values.asNameMap()[data[_pauseReason]];

  Future<void> drop(String id) =>
      (_db.delete(_db.batchJobs)..where((t) => t.id.equals(id))).go();

  Future<List<BatchJob>> all() => (_db.select(
    _db.batchJobs,
  )..orderBy([(t) => OrderingTerm.asc(t.createdAtMs)])).get();
}

final batchJournalProvider = Provider<BatchJournal>(
  (ref) => BatchJournal(ref.watch(mediaIndexDatabaseProvider)),
);

/// Rebuilds a batch from its journal row: the task's id, and its
/// [ResumableBatch.toJournal] data.
typedef BatchRestorer =
    MediaTask Function(String id, Map<String, Object?> data, Ref ref);

/// Restorers by [ResumableBatch.journalKind]. Empty here; the app supplies
/// them (main.dart), so core does not depend on the features.
final batchRestorersProvider = Provider<Map<String, BatchRestorer>>(
  (ref) => const {},
);

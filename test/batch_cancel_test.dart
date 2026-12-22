import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/isolates/batch_journal.dart';
import 'package:hayn/core/isolates/media_task.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/data/index/media_index_database.dart';

// Pause, Cancel and Resume pressed on top of each other (REV-21), and why a
// batch stopped kept across a relaunch (docs/36).

class _Batch extends MediaTask implements ResumableBatch {
  _Batch({this.stopFirst});

  /// The first run pauses at once for this; null runs until released.
  PauseReason? stopFirst;
  int runs = 0;
  int cleanups = 0;
  int pauses = 0;

  /// Holds [cleanup], as the iOS delete prompt does.
  Completer<void>? cleanupGate;
  final _release = Completer<void>();
  bool _cancelled = false;
  void Function()? checkpoint;

  @override
  final String id = 'batch';
  @override
  TaskType get type => TaskType.compress;
  @override
  int get itemCount => 3;
  @override
  String get journalKind => 'fake';
  @override
  Map<String, Object?> toJournal() => {'runs': runs};
  @override
  void requestPause() => pauses++;
  @override
  set onCheckpoint(void Function()? value) => checkpoint = value;
  @override
  int get notFound => 0;
  @override
  int get deletedBytes => 0;

  @override
  Stream<TaskEvent> run() async* {
    runs++;
    if (stopFirst case final reason?) {
      stopFirst = null;
      yield TaskPaused(reason);
      return;
    }
    await _release.future;
    if (!_cancelled) yield const TaskSucceeded();
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    if (!_release.isCompleted) _release.complete();
  }

  @override
  Future<void> cleanup() async {
    cleanups++;
    await cleanupGate?.future;
  }
}

void main() {
  late MediaIndexDatabase db;
  setUp(() => db = MediaIndexDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  ProviderContainer container() {
    final c = ProviderContainer(
      overrides: [
        batchJournalProvider.overrideWithValue(BatchJournal(db)),
        batchRestorersProvider.overrideWithValue({
          'fake': (id, data, ref) => _Batch(),
        }),
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 20));

  TaskState only(ProviderContainer c) => c.read(taskRunnerProvider).single;

  test('Resume waits while a paused batch is being cancelled', () async {
    final c = container();
    final runner = c.read(taskRunnerProvider.notifier);
    final task = _Batch(stopFirst: PauseReason.user);
    await runner.enqueue(task);
    await settle();
    expect(only(c).status, TaskStatus.paused);

    task.cleanupGate = Completer();
    final cancelling = runner.cancel(task.id);
    await settle();
    runner.resume(task.id);
    await settle();
    task.cleanupGate!.complete();
    await cancelling;
    expect(task.runs, 1);
    expect(only(c).status, TaskStatus.cancelled);
    expect(await BatchJournal(db).all(), isEmpty);
  });

  test('a second Cancel on a paused batch joins the first', () async {
    final c = container();
    final runner = c.read(taskRunnerProvider.notifier);
    final task = _Batch(stopFirst: PauseReason.user);
    await runner.enqueue(task);
    await settle();
    task.cleanupGate = Completer();
    final both = [runner.cancel(task.id), runner.cancel(task.id)];
    await settle();
    task.cleanupGate!.complete();
    await Future.wait(both);
    expect(task.cleanups, 1);
    expect(only(c).status, TaskStatus.cancelled);
  });

  test('Cancel and Pause reach a batch as soon as it is queued', () async {
    final c = container();
    final runner = c.read(taskRunnerProvider.notifier);
    final task = _Batch();
    final queued = runner.enqueue(task); // its journal row is not written yet
    runner.pauseAll();
    expect(task.pauses, 1);
    await runner.cancel(task.id);
    await queued;
    expect(only(c).status, TaskStatus.cancelled);
    expect(await BatchJournal(db).all(), isEmpty);
  });

  test('a checkpoint just before a cancel leaves no row behind', () async {
    final c = container();
    final runner = c.read(taskRunnerProvider.notifier);
    final task = _Batch();
    await runner.enqueue(task);
    task.checkpoint!();
    await runner.cancel(task.id);
    await settle();
    expect(await BatchJournal(db).all(), isEmpty);
  });

  test('why it stopped is kept across a relaunch, until Resume', () async {
    final runner = container().read(taskRunnerProvider.notifier);
    await runner.enqueue(_Batch(stopFirst: PauseReason.noSpace));
    await settle();

    final again = container();
    await again.read(taskRunnerProvider.notifier).restoreJournal();
    expect(only(again).status, TaskStatus.paused);
    expect(only(again).pauseReason, PauseReason.noSpace);

    again.read(taskRunnerProvider.notifier).resume('batch');
    await settle();
    expect(only(again).pauseReason, isNull);
    final third = container();
    await third.read(taskRunnerProvider.notifier).restoreJournal();
    expect(only(third).pauseReason, isNull);
  });

  test('a row from before the reason was kept comes back paused', () async {
    await db
        .into(db.batchJobs)
        .insert(
          BatchJobsCompanion.insert(
            id: 'batch',
            kind: 'fake',
            data: '{"runs":1}',
            createdAtMs: 1,
          ),
        );
    final c = container();
    await c.read(taskRunnerProvider.notifier).restoreJournal();
    expect(only(c).status, TaskStatus.paused);
    expect(only(c).pauseReason, isNull);
  });
}

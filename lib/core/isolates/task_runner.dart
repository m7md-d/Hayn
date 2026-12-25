import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../diagnostics/media_diagnostics.dart';
import '../../data/index/media_index_database.dart' show BatchJob;
import 'batch_journal.dart';
import 'media_task.dart';
import 'task_progress.dart';

enum TaskStatus { pending, running, paused, completed, cancelled, failed }

class TaskState {
  const TaskState({
    required this.task,
    required this.status,
    required this.enqueuedAt,
    this.progress,
    this.error,
    this.startedAt,
    this.endedAt,
    this.savedAssetIds = const [],
    this.deletedAssets = const {},
    this.pauseReason,
  });

  final MediaTask task;

  /// Why a paused batch stopped; null for one the app was closed on.
  final PauseReason? pauseReason;
  final TaskStatus status;
  final TaskProgress? progress;
  final Object? error;

  /// Snapshot used to publish new gallery items, including saves after review.
  final List<String> savedAssetIds;

  /// Snapshot of [MediaTask.deletedAssets].
  final Map<String, String?> deletedAssets;

  /// When the task entered the queue — drives the relative-time label.
  final DateTime enqueuedAt;

  /// When it started running / finished — their delta is the elapsed time.
  final DateTime? startedAt;
  final DateTime? endedAt;

  /// Wall-clock duration of the run, once it has both endpoints.
  Duration? get elapsed => (startedAt != null && endedAt != null)
      ? endedAt!.difference(startedAt!)
      : null;

  TaskState copyWith({
    TaskStatus? status,
    TaskProgress? progress,
    Object? error,
    DateTime? startedAt,
    DateTime? endedAt,
    List<String>? savedAssetIds,
    Map<String, String?>? deletedAssets,
    PauseReason? pauseReason,
    bool clearPause = false,
  }) {
    return TaskState(
      pauseReason: clearPause ? null : (pauseReason ?? this.pauseReason),
      task: task,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      error: error ?? this.error,
      enqueuedAt: enqueuedAt,
      startedAt: startedAt ?? this.startedAt,
      endedAt: endedAt ?? this.endedAt,
      savedAssetIds: savedAssetIds ?? this.savedAssetIds,
      deletedAssets: deletedAssets ?? this.deletedAssets,
    );
  }
}

class _ActiveTask {
  _ActiveTask(this.task);
  final MediaTask task;
  final subscription = Completer<StreamSubscription<TaskEvent>?>();
  Completer<void>? finishing;
}

class TaskRunner extends Notifier<List<TaskState>> {
  final _active = <String, _ActiveTask>{};
  final _retained = <String, RetainedTaskResult>{};
  bool _disposed = false;

  @override
  List<TaskState> build() {
    ref.onDispose(() {
      _disposed = true;
      for (final run in _active.values.toList()) {
        unawaited(_finish(run, TaskStatus.cancelled));
      }
      for (final id in _retained.keys.toList()) {
        _discardResult(id);
      }
    });
    return [];
  }

  Future<void> enqueue(MediaTask task) async {
    if (_disposed) throw StateError('Task runner is disposed');
    if (state.any((s) => s.task.id == task.id)) {
      throw ArgumentError('Task ID already exists');
    }
    ref.read(tasksAcknowledgedProvider.notifier).state = false;
    final now = DateTime.now();
    state = [
      ...state,
      TaskState(
        task: task,
        status: TaskStatus.running,
        enqueuedAt: now,
        startedAt: now,
      ),
    ];
    Future<void>? saved;
    if (_batch(task) case final batch?) {
      _journal(task, batch, now);
      saved = _save(task, batch, now);
    }
    // Before waiting for the row: a cancel or a pause meanwhile must find it.
    _start(task);
    await saved;
  }

  /// [task] as a batch to pause and come back to: more than one file. One
  /// file is a task of its own, without Pause (docs/36, UI-68).
  static ResumableBatch? _batch(MediaTask task) =>
      task is ResumableBatch && task.itemCount > 1
      ? task as ResumableBatch
      : null;

  /// Keeps [batch]'s journal row current after each file it finishes.
  void _journal(MediaTask task, ResumableBatch batch, DateTime createdAt) {
    batch.onCheckpoint = () => unawaited(_save(task, batch, createdAt));
  }

  Future<void> _save(
    MediaTask task,
    ResumableBatch batch,
    DateTime createdAt, {
    PauseReason? pauseReason,
  }) async {
    try {
      await ref
          .read(batchJournalProvider)
          .save(task, batch, createdAt, pauseReason: pauseReason);
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.taskRunner,
        MediaOperation.task,
        MediaDiagnosticCode.exception,
      );
    }
  }

  Future<void> _drop(String id) async {
    try {
      await ref.read(batchJournalProvider).drop(id);
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.taskRunner,
        MediaOperation.task,
        MediaDiagnosticCode.exception,
      );
    }
  }

  /// Batches the app was closed on come back paused (docs/36). Run once at
  /// launch; a row no restorer can rebuild is dropped.
  Future<void> restoreJournal() async {
    final restorers = ref.read(batchRestorersProvider);
    final List<BatchJob> rows;
    try {
      rows = await ref.read(batchJournalProvider).all();
    } catch (_) {
      return;
    }
    for (final row in rows) {
      if (_disposed) return;
      if (state.any((s) => s.task.id == row.id)) continue;
      final restore = restorers[row.kind];
      MediaTask? task;
      PauseReason? pauseReason;
      try {
        final data = (jsonDecode(row.data) as Map).cast<String, Object?>();
        pauseReason = BatchJournal.pauseReasonOf(data);
        task = restore?.call(row.id, data, ref);
      } catch (_) {
        task = null;
      }
      if (task == null || task is! ResumableBatch) {
        await _drop(row.id);
        continue;
      }
      final createdAt = DateTime.fromMillisecondsSinceEpoch(row.createdAtMs);
      _journal(task, task as ResumableBatch, createdAt);
      state = [
        ...state,
        TaskState(
          task: task,
          status: TaskStatus.paused,
          enqueuedAt: createdAt,
          pauseReason: pauseReason,
        ),
      ];
    }
  }

  /// Stop a batch after the file in hand (docs/36).
  void pause(String taskId) {
    if (_active[taskId]?.task case final task?) _batch(task)?.requestPause();
  }

  /// Leaving the app pauses every running batch (docs/36).
  void pauseAll() {
    for (final run in _active.values) {
      _batch(run.task)?.requestPause();
    }
  }

  /// Go on with a paused batch from its next file. The batch checks the free
  /// space itself, and pauses again at once when there is not enough.
  void resume(String taskId) {
    final s = state.where((t) => t.task.id == taskId).firstOrNull;
    if (s == null || s.status != TaskStatus.paused || _disposed) return;
    if (_active.containsKey(taskId)) return; // being cancelled
    _updateTask(
      taskId,
      (t) => t.copyWith(
        status: TaskStatus.running,
        startedAt: t.startedAt ?? DateTime.now(),
        clearPause: true,
      ),
    );
    // The row no longer says why it had stopped.
    if (_batch(s.task) case final batch?) {
      unawaited(_save(s.task, batch, s.enqueuedAt));
    }
    _start(s.task);
  }

  /// Start the same work again in a new task (the Retry button, docs/36).
  Future<void> retry(String taskId) async {
    final s = state.where((t) => t.task.id == taskId).firstOrNull;
    if (s == null ||
        (s.status != TaskStatus.failed && s.status != TaskStatus.cancelled)) {
      return;
    }
    final again = s.task.retryTask();
    if (again == null) return;
    remove(taskId);
    await enqueue(again);
  }

  void _start(MediaTask task) {
    final run = _ActiveTask(task);
    _active[task.id] = run;
    try {
      final sub = task.run().listen(
        (event) {
          if (run.finishing != null) return;
          switch (event) {
            case TaskProgress():
              _updateTask(task.id, (s) => s.copyWith(progress: event));
            case TaskSucceeded():
              unawaited(_finish(run, TaskStatus.completed));
            case TaskFailed(:final error):
              unawaited(_finish(run, TaskStatus.failed, error: error));
            case TaskCancelled():
              unawaited(_finish(run, TaskStatus.cancelled));
            case TaskPaused(:final reason):
              unawaited(_pause(run, reason));
          }
        },
        onError: (Object error, StackTrace stack) {
          unawaited(_finish(run, TaskStatus.failed, error: error));
        },
        onDone: () {
          if (run.finishing != null) return;
          MediaDiagnostics.record(
            MediaBackend.taskRunner,
            MediaOperation.task,
            MediaDiagnosticCode.missingResult,
          );
          unawaited(
            _finish(
              run,
              TaskStatus.failed,
              error: StateError('Task closed without a terminal result'),
            ),
          );
        },
      );
      run.subscription.complete(sub);
    } catch (error) {
      run.subscription.complete(null);
      unawaited(_finish(run, TaskStatus.failed, error: error));
    }
  }

  /// The batch stopped after a finished file: keep it, without cancelling it,
  /// so [resume] can run it again.
  Future<void> _pause(_ActiveTask run, PauseReason reason) async {
    if (run.finishing != null) return;
    final done = Completer<void>();
    run.finishing = done;
    try {
      await (await run.subscription.future)?.cancel();
    } catch (_) {}
    _active.remove(run.task.id);
    _updateTask(
      run.task.id,
      (s) => s.copyWith(
        status: TaskStatus.paused,
        pauseReason: reason,
        savedAssetIds: List.unmodifiable(run.task.outputAssetIds),
        deletedAssets: Map.unmodifiable(run.task.deletedAssets),
      ),
    );
    done.complete();
    if (_disposed) return;
    // Why it stopped outlives the app (docs/36).
    final s = state.where((t) => t.task.id == run.task.id).firstOrNull;
    if (_batch(run.task) case final batch? when s != null) {
      await _save(run.task, batch, s.enqueuedAt, pauseReason: reason);
    }
  }

  /// Reserve the first terminal outcome before awaiting anything. In particular,
  /// cancel the producer BEFORE waiting for async* subscription cancellation.
  Future<void> _finish(_ActiveTask run, TaskStatus status, {Object? error}) {
    if (run.finishing case final existing?) return existing.future;
    final done = Completer<void>();
    run.finishing = done;
    unawaited(_stopAndClean(run, status, error).then((_) => done.complete()));
    return done.future;
  }

  Future<void> _stopAndClean(
    _ActiveTask run,
    TaskStatus status,
    Object? error,
  ) async {
    if (status == TaskStatus.failed) {
      MediaDiagnostics.record(
        MediaBackend.taskRunner,
        MediaOperation.task,
        MediaDiagnosticCode.exception,
      );
    }
    if (status != TaskStatus.completed) {
      try {
        await run.task.cancel();
      } catch (cancelError) {
        MediaDiagnostics.record(
          MediaBackend.taskRunner,
          MediaOperation.cancel,
          MediaDiagnosticCode.exception,
        );
        error ??= cancelError;
        status = TaskStatus.failed;
      }
    }
    try {
      await (await run.subscription.future)?.cancel();
    } catch (streamError) {
      MediaDiagnostics.record(
        MediaBackend.taskRunner,
        MediaOperation.cancel,
        MediaDiagnosticCode.exception,
      );
      error ??= streamError;
      status = TaskStatus.failed;
    }
    // The producer ran to its next yield: if that replaced an original, the
    // work is done and a late cancel must not report it undone (EDIT-05).
    if (status == TaskStatus.cancelled && run.task.irreversibleDone) {
      status = TaskStatus.completed;
    }
    try {
      await run.task.cleanup();
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.taskRunner,
        MediaOperation.cleanup,
        MediaDiagnosticCode.exception,
      );
    }
    _active.remove(run.task.id);
    if (run.task is ResumableBatch) await _drop(run.task.id);
    if (run.task case final RetainedTaskResult result
        when result.hasRetainedResult) {
      _retained[run.task.id] = result;
      if (_disposed || status != TaskStatus.completed) {
        _discardResult(run.task.id);
      }
    }
    _updateTask(
      run.task.id,
      (s) => s.copyWith(
        status: status,
        error: error,
        endedAt: DateTime.now(),
        clearPause: true,
        savedAssetIds: List.unmodifiable(run.task.outputAssetIds),
        deletedAssets: Map.unmodifiable(run.task.deletedAssets),
      ),
    );
  }

  Future<void> cancel(String taskId) async {
    if (_active[taskId] case final run?) {
      await _finish(run, TaskStatus.cancelled);
      // Nothing more to do, unless a pause was already stopping it: then it is
      // paused by now, and that is what to cancel.
      return cancel(taskId);
    }
    if (_disposed) return;
    // A paused batch: let it settle what it holds (on iOS, deleting the
    // originals whose copies took their place), then end it. Active while it
    // does, so a second Cancel joins this one and Resume waits.
    final s = state.where((t) => t.task.id == taskId).firstOrNull;
    if (s == null || s.status != TaskStatus.paused) return;
    final run = _active[taskId] = _ActiveTask(s.task)
      ..subscription.complete(null);
    await _finish(run, TaskStatus.cancelled);
  }

  /// Remove one finished task from the queue. No-op while it's still running.
  void remove(String taskId) {
    final s = state.where((t) => t.task.id == taskId).firstOrNull;
    if (s == null ||
        s.status == TaskStatus.running ||
        s.status == TaskStatus.pending ||
        s.status == TaskStatus.paused) {
      return;
    }
    state = [
      for (final t in state)
        if (t.task.id != taskId) t,
    ];
    _discardResult(taskId);
  }

  /// Clear every finished task (completed / failed / cancelled), leaving only
  /// the ones still running or pending. Backs the "Clear finished" action.
  void clearFinished() {
    state = [
      for (final t in state)
        if (t.status == TaskStatus.running ||
            t.status == TaskStatus.pending ||
            t.status == TaskStatus.paused)
          t,
    ];
    for (final id in _retained.keys.toList()) {
      _discardResult(id);
    }
  }

  /// A completed result was saved to the gallery during review.
  void publishSavedResult(String id) => _updateTask(
    id,
    (s) => s.copyWith(savedAssetIds: List.unmodifiable(s.task.outputAssetIds)),
  );

  void _discardResult(String id) {
    final result = _retained.remove(id);
    if (result == null) return;
    unawaited(() async {
      try {
        await result.discardResult();
      } catch (_) {
        MediaDiagnostics.record(
          MediaBackend.taskRunner,
          MediaOperation.cleanup,
          MediaDiagnosticCode.exception,
        );
      }
    }());
  }

  void _updateTask(String id, TaskState Function(TaskState) update) {
    if (_disposed) return;
    state = [
      for (final s in state)
        if (s.task.id == id) update(s) else s,
    ];
  }
}

final taskRunnerProvider = NotifierProvider<TaskRunner, List<TaskState>>(
  TaskRunner.new,
);

/// Whether the user has SEEN the current "all done" state. The Tasks app-bar
/// button shows its green completion dot only while this is false; opening the
/// Tasks screen sets it true (the notification is dismissed), and enqueuing new
/// work resets it to false. Starts true so a fresh, empty queue shows nothing.
final tasksAcknowledgedProvider = StateProvider<bool>((ref) => true);

import 'task_progress.dart';

enum TaskType {
  compress,
  convert,
  stripMetadata,
  trim,
  smartCut,
  crop,
  stripAudio,
  extractFrames,
  gifify,
  animatedWebp,
  animatedAvif,
  surgicalReplace,
  audioSeparate,
  dummy,
  upscale,
}

abstract class MediaTask {
  MediaTask();

  String get id;
  TaskType get type;

  /// The first input asset id — drives the thumbnail shown for this task in the
  /// queue so the user recognises WHICH photo it is, not just an opaque id.
  /// Null when the task has no single representative source.
  String? get sourceAssetId => null;

  /// How many items this task processes (subtitle: "N images").
  int get itemCount => 1;

  /// Asset ids this task PRODUCED, appended as each output is saved to the
  /// gallery. Drives the "View" action (open the result). Mutable so a running
  /// task fills it in; read by the UI once completed.
  final List<String> outputAssetIds = <String>[];

  /// Gallery items this task deleted, each with the copy that took its place
  /// (null: none did). The library drops them at once (UI-72).
  final Map<String, String?> deletedAssets = <String, String?>{};

  /// Set once the task has done work that cannot be undone (an original
  /// replaced in place, EDIT-05). A cancel that arrives after it still lets
  /// the producer finish and reports the task completed, not cancelled.
  bool irreversibleDone = false;

  /// Emits progress followed by one terminal event. Closing is not success.
  /// Throwing also fails the task. The runner owns cancellation and cleanup.
  Stream<TaskEvent> run();

  /// A fresh task that does the same work again from the start, for the
  /// queue's Retry button (docs/36). Null when it cannot be redone, such as a
  /// task whose staged input is gone. Called on press, not on every build.
  MediaTask? retryTask() => null;

  /// Whether [retryTask] can give a task; drives the Retry button.
  bool get canRetry => false;

  Future<void> cancel();

  /// Release temporary resources after the producer stops. Called once by the
  /// runner on every exit; failures are recorded without hiding the result.
  Future<void> cleanup();
}

/// A batch that stops after the file it is on and goes on later from the next
/// one, also after the app was closed (docs/36). Its [MediaTask.run] starts
/// from the first file not yet finished, so the runner resumes it by running
/// it again; [toJournal] is saved after every finished file.
abstract interface class ResumableBatch {
  /// Which restorer rebuilds it from the journal.
  String get journalKind;

  /// Settings, files and progress, enough to rebuild and go on.
  Map<String, Object?> toJournal();

  /// Stop after the file in hand: the run then emits [TaskPaused].
  void requestPause();

  /// Called by the batch after each finished file; the runner saves it.
  set onCheckpoint(void Function()? checkpoint);

  /// Files that were gone when their turn came.
  int get notFound;

  /// Bytes of originals this batch has had deleted so far (iOS).
  int get deletedBytes;
}

/// A successful task can hold a temporary result while it is in the queue.
abstract interface class RetainedTaskResult {
  bool get hasRetainedResult;
  Future<void> discardResult();
}

/// Some requested items failed. Already saved outputs remain accessible.
class IncompleteBatch implements Exception {
  const IncompleteBatch({required this.saved, required this.total});
  final int saved;
  final int total;

  @override
  String toString() => 'Incomplete batch: $saved/$total saved';
}

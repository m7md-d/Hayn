sealed class TaskEvent {
  const TaskEvent();
}

/// Emit only after all requested work has succeeded, including gallery saves.
final class TaskSucceeded extends TaskEvent {
  const TaskSucceeded();
}

final class TaskFailed extends TaskEvent {
  const TaskFailed(this.error);
  final Object error;
}

final class TaskCancelled extends TaskEvent {
  const TaskCancelled();
}

/// Why a batch stopped where it was (docs/36).
enum PauseReason {
  /// The user paused it, or left the app.
  user,

  /// Storage ran out before the next file.
  noSpace,
}

/// A [ResumableBatch] stopped after its last finished file; resuming runs it
/// again from the next one. Not terminal.
final class TaskPaused extends TaskEvent {
  const TaskPaused([this.reason = PauseReason.user]);
  final PauseReason reason;
}

final class TaskProgress extends TaskEvent {
  const TaskProgress({
    required this.progress,
    required this.phase,
    this.estimatedRemaining,
    this.mediaPosition,
  });

  /// 0.0 to 1.0
  final double progress;

  /// Human-readable phase description (localised by caller)
  final String phase;

  final Duration? estimatedRemaining;

  /// Current position on the source timeline when the encoder reports it.
  final Duration? mediaPosition;

  int get percent => (progress * 100).clamp(0, 100).round();

  TaskProgress copyWith({
    double? progress,
    String? phase,
    Duration? estimatedRemaining,
    Duration? mediaPosition,
  }) {
    return TaskProgress(
      progress: progress ?? this.progress,
      phase: phase ?? this.phase,
      estimatedRemaining: estimatedRemaining ?? this.estimatedRemaining,
      mediaPosition: mediaPosition ?? this.mediaPosition,
    );
  }
}

import '../../../app/l10n/app_localizations.dart';
import '../../../core/isolates/heavy_work.dart';
import '../../../core/isolates/task_runner.dart';
import '../data/photo_animation_task.dart';

extension PhotoTaskFailureText on TaskState {
  String? photoFailureMessage(AppLocalizations l) {
    final animation = task;
    if (status != TaskStatus.failed || animation is! PhotoAnimationTask) {
      return null;
    }
    final format = animation.plan.format.name.toUpperCase();
    return switch (error) {
      InsufficientMemory() => l.photoMemoryFailed,
      PhotoExportFailure(stage: PhotoExportStage.source, :final frame) =>
        l.photoInputFailed(frame ?? 1),
      PhotoExportFailure(stage: PhotoExportStage.verify) => l.photoVerifyFailed,
      PhotoExportFailure(stage: PhotoExportStage.save) => l.photoSaveFailed,
      _ => l.photoEncodeFailed(format),
    };
  }
}

import '../../../app/l10n/app_localizations.dart';
import '../../../core/isolates/heavy_work.dart';
import '../../../core/isolates/task_runner.dart';
import '../../image_ops/data/image_upscale_task.dart';
import '../data/photo_animation_task.dart';
import '../data/export_still_frame_task.dart';

extension PhotoTaskFailureText on TaskState {
  String? photoFailureMessage(AppLocalizations l) {
    if (task is ImageUpscaleTask && status == TaskStatus.failed) {
      return switch (error) {
        InsufficientMemory() => l.photoMemoryFailed,
        ImageUpscaleFailure.read => l.upscaleReadFailed,
        ImageUpscaleFailure.unsupported => l.upscaleUnsupported,
        ImageUpscaleFailure.animated => l.upscaleAnimated,
        ImageUpscaleFailure.hdr => l.upscaleHdr,
        ImageUpscaleFailure.tooLarge => l.upscaleTooLarge,
        ImageUpscaleFailure.encode => l.upscaleEncodeFailed,
        ImageUpscaleFailure.save => l.upscaleSaveFailed,
        _ => l.upscaleEngineFailed,
      };
    }
    if (task is ExportStillFrameTask && error is InsufficientMemory) {
      return l.photoMemoryFailed;
    }
    if (error case final StillFrameFailure failure
        when status == TaskStatus.failed) {
      return switch (failure) {
        StillFrameFailure.source => l.stillFrameReadFailed,
        StillFrameFailure.hdr => l.stillHdrUnsupported,
        StillFrameFailure.encode => l.stillFrameEncodeFailed,
        StillFrameFailure.save => l.stillFrameSaveFailed,
      };
    }
    final animation = task;
    if (status != TaskStatus.failed || animation is! PhotoAnimationTask) {
      return null;
    }
    final format = animation.format.name.toUpperCase();
    return switch (error) {
      InsufficientMemory() => l.photoMemoryFailed,
      // HDR handling awaits the user's decision (docs/14 ANIM-06).
      PhotoExportFailure(stage: PhotoExportStage.hdr) => l.actionFailed,
      PhotoExportFailure(stage: PhotoExportStage.source)
          when animation.fromVideo =>
        l.videoSourceReadFailed,
      PhotoExportFailure(stage: PhotoExportStage.source, :final frame) =>
        l.photoInputFailed(frame ?? 1),
      PhotoExportFailure(stage: PhotoExportStage.verify) => l.photoVerifyFailed,
      PhotoExportFailure(stage: PhotoExportStage.save) => l.photoSaveFailed,
      _ => l.photoEncodeFailed(format),
    };
  }
}

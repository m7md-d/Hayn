import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_runner.dart';
import '../../animated/data/photo_animation_task.dart';
import '../data/video_compress_task.dart';
import '../data/video_edit_task.dart';
import '../data/video_failure.dart';
import '../data/video_task.dart';

extension VideoFailureText on VideoFailure {
  String message(AppLocalizations l) => switch (this) {
    VideoFailure.missing => l.videoSourceMissing,
    VideoFailure.access => l.videoSourceAccess,
    VideoFailure.downloadRequired => l.videoSourceCloud,
    VideoFailure.downloadFailed => l.videoSourceDownloadFailed,
    VideoFailure.photosUnavailable => l.videoSourcePhotosUnavailable,
    VideoFailure.composition => l.videoSourceComposition,
    VideoFailure.fileRead => l.videoSourceReadFailed,
    VideoFailure.changed => l.videoSourceChanged,
    VideoFailure.unsupportedFile => l.videoSourceUnsupported,
    VideoFailure.engineUnavailable => l.videoEditorEngineUnavailable,
    VideoFailure.preview => l.videoPreviewFailed,
    VideoFailure.noEncoder => l.videoCompressionNoEncoder,
    VideoFailure.compressionSettings => l.videoCompressionSettingsFailed,
    VideoFailure.upscaleLimit => l.videoUpscaleLimit,
    VideoFailure.editFailed => l.videoTrimOrCropFailed,
    VideoFailure.encodingFailed => l.videoEncodingFailed,
    VideoFailure.outputUnreadable => l.videoOutputUnreadable,
    VideoFailure.saveFailed => l.videoLibrarySaveFailed,
  };
}

extension VideoTaskFailureText on TaskState {
  String? videoFailureMessage(AppLocalizations l) {
    final error = this.error;
    if (status != TaskStatus.failed || error == null) return null;
    if ((error, task) case (
      final VideoOutputMismatch mismatch,
      VideoTask(:final targetMedia?, :final outputMedia?),
    )) {
      return [
        if (mismatch.dimensions)
          l.videoOutputDimensionsMismatch(
            '\u2066${videoDimensions(targetMedia)}\u2069',
            '\u2066${videoDimensions(outputMedia)}\u2069',
          ),
        if (mismatch.duration)
          l.videoOutputDurationMismatch(
            videoDuration(l, targetMedia.durationUs),
            videoDuration(l, outputMedia.durationUs),
          ),
        if (mismatch.codec)
          l.videoOutputCodecMismatch(targetMedia.codec, outputMedia.codec),
        l.videoOutputNotSaved,
      ].join(' ');
    }
    final fallback = switch (task) {
      VideoEditTask() => VideoFailure.editFailed,
      VideoCompressTask() => VideoFailure.encodingFailed,
      _ => null,
    };
    if (fallback == null) return null;
    final failure = VideoFailure.from(error, fallback);
    final message =
        failure == VideoFailure.encodingFailed &&
            task is VideoCompressTask &&
            (task as VideoCompressTask).isUpscale
        ? l.videoUpscaleFailed
        : failure.message(l);
    if (error is PlatformException && error.code == 'export') {
      final match = RegExp(
        r'^export:([A-Za-z0-9_.]+(?::[A-Za-z0-9_.-]+)?)$',
      ).firstMatch(error.message ?? '');
      if (match != null) {
        return '$message ${l.videoEncoderErrorCode(match[1]!)}';
      }
    }
    return message;
  }
}

extension MediaTaskItemCount on MediaTask {
  String itemCountLabel(AppLocalizations l) =>
      this is VideoTask ||
          (this is PhotoAnimationTask && (this as PhotoAnimationTask).fromVideo)
      ? l.taskVideoItemsCount(itemCount)
      : l.taskItemsCount(itemCount);
}

String videoDimensions(VideoTaskMedia m) => '${m.width} × ${m.height}';

String videoDuration(AppLocalizations l, int us) => l.taskVideoSeconds(
  NumberFormat('0.###', l.localeName).format(us / 1000000),
);

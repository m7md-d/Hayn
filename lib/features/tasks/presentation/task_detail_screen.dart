import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../core/isolates/task_runner.dart';
import '../../../core/isolates/media_task.dart';
import '../../../shared/widgets/widgets.dart';
import '../../image_ops/data/image_compress_task.dart';
import '../../image_ops/data/metadata.dart' show StripUnsupportedFormat;
import '../../library/presentation/widgets/id_thumbnail.dart';
import '../../video_ops/data/video_compress_task.dart';
import '../../video_ops/data/video_task.dart';
import '../../video_ops/presentation/video_failure_text.dart';
import '../../video_ops/presentation/widgets/video_preparation_panel.dart';
import '../../video_ops/presentation/widgets/video_review_panel.dart';
import '../../animated/presentation/photo_failure_text.dart';
import '../../animated/data/photo_animation_task.dart';
import 'tasks_screen.dart'
    show
        batchNotes,
        taskTitleFor,
        taskIconFor,
        taskPhaseLabel,
        openTaskOutput,
        taskRelativeTime,
        taskElapsedLabel,
        TaskOpenResult;

// ─────────────────────────────────────────────────────────────────────────────
// TaskDetailScreen — live progress, phase tail log, and the actions of the
// task's card in the queue (Pause / Resume / Cancel / Retry / View output).
//
// When the task disappears from the runner (e.g. cleared), we route back to
// the tasks list automatically.
// ─────────────────────────────────────────────────────────────────────────────

class TaskDetailScreen extends ConsumerStatefulWidget {
  const TaskDetailScreen({required this.taskId, super.key});
  final String taskId;

  @override
  ConsumerState<TaskDetailScreen> createState() => _TaskDetailScreenState();
}

class _TaskDetailScreenState extends ConsumerState<TaskDetailScreen> {
  bool _reviewZoomed = false;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final theme = Theme.of(context);

    final tasks = ref.watch(taskRunnerProvider);
    final task = tasks.where((t) => t.task.id == widget.taskId).firstOrNull;

    if (task == null) {
      // Task gone — show a transient placeholder and pop on next frame.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted && Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
      });
      return HaynScaffold(
        appBar: HaynDetailAppBar(title: l.tasksTitle),
        body: HaynEmptyState(
          icon: Icons.check_circle_outline_rounded,
          title: l.tasksEmptyTitle,
          message: l.tasksEmptyMessage,
        ),
      );
    }

    final progress = task.progress;
    final preparingReview = switch (task.task) {
      final VideoCompressTask t
          when t.reviewBeforeSave && task.status == TaskStatus.running =>
        t,
      _ => null,
    };
    final review = switch (task.task) {
      final VideoCompressTask t
          when t.review != null && task.status == TaskStatus.completed =>
        t,
      _ => null,
    };
    final (statusLabel, statusKind) = switch (task.status) {
      TaskStatus.pending => (l.taskStatusPending, HaynStatusKind.pending),
      TaskStatus.running => (l.taskStatusRunning, HaynStatusKind.running),
      TaskStatus.paused => (l.taskStatusPaused, HaynStatusKind.pending),
      TaskStatus.completed => (
        review != null && review.outputAssetIds.isEmpty
            ? l.videoReviewReady
            : l.taskStatusCompleted,
        HaynStatusKind.completed,
      ),
      TaskStatus.cancelled => (l.taskStatusCancelled, HaynStatusKind.cancelled),
      TaskStatus.failed => (l.taskStatusFailed, HaynStatusKind.failed),
    };

    final srcId = task.task.sourceAssetId;

    return HaynScaffold(
      appBar: HaynDetailAppBar(title: taskTitleFor(task.task, l)),
      body: ListView(
        physics: _reviewZoomed ? const NeverScrollableScrollPhysics() : null,
        padding: const EdgeInsets.all(AppSpacing.md),
        children: [
          if (preparingReview != null) ...[
            VideoPreparationPanel(
              key: ValueKey(preparingReview.id),
              task: preparingReview,
              state: task,
            ),
            const SizedBox(height: AppSpacing.md),
          ],
          if (review != null) ...[
            VideoReviewPanel(
              key: ValueKey(review.id),
              task: review,
              onReviewQueued: (next) {
                setState(() => _reviewZoomed = false);
                context.pushReplacement('/task/${next.id}');
              },
              onZoomStateChanged: (zoomed) {
                if (mounted) setState(() => _reviewZoomed = zoomed);
              },
            ),
            const SizedBox(height: AppSpacing.md),
          ],
          // ── Header card ────────────────────────────────────────────────
          Container(
            padding: const EdgeInsets.all(AppSpacing.md),
            decoration: BoxDecoration(
              color: hc.surface,
              borderRadius: BorderRadius.circular(AppRadius.lg),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    if (srcId != null)
                      ClipRRect(
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        child: SizedBox(
                          width: 48,
                          height: 48,
                          child: IdThumbnail(
                            id: srcId,
                            placeholderColor: hc.surfaceSunken,
                          ),
                        ),
                      )
                    else
                      Container(
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          color: hc.accentSoft,
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          taskIconFor(task.task.type),
                          color: hc.accent,
                          size: 22,
                        ),
                      ),
                    const SizedBox(width: AppSpacing.s3),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            taskTitleFor(task.task, l),
                            style: theme.textTheme.titleLarge,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            task.task.itemCountLabel(l),
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: hc.text2,
                            ),
                          ),
                        ],
                      ),
                    ),
                    HaynStatusBadge(kind: statusKind, label: statusLabel),
                  ],
                ),
                for (final note in batchNotes(task, l)) ...[
                  const SizedBox(height: AppSpacing.s2),
                  Text(
                    note,
                    style: theme.textTheme.bodySmall?.copyWith(color: hc.text2),
                  ),
                ],
                if (progress != null &&
                    task.status == TaskStatus.running &&
                    preparingReview == null) ...[
                  const SizedBox(height: AppSpacing.md),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    child: LinearProgressIndicator(
                      value: progress.progress,
                      minHeight: 6,
                      backgroundColor: hc.surfaceSunken,
                      color: hc.accent,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.s2),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        taskPhaseLabel(progress.phase, l),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: hc.text2,
                        ),
                      ),
                      Text(
                        '${progress.percent}%',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: hc.accent,
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                  if (progress.estimatedRemaining != null) ...[
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Icon(Icons.schedule_rounded, size: 12, color: hc.text3),
                        const SizedBox(width: 4),
                        Text(
                          '~${_formatDuration(progress.estimatedRemaining!)} ${l.taskRemaining}',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: hc.text3,
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ],
            ),
          ),

          const SizedBox(height: AppSpacing.md),

          // ── Error details ─────────────────────────────────────────────
          if (task.error != null) ...[
            Container(
              padding: const EdgeInsets.all(AppSpacing.md),
              decoration: BoxDecoration(
                color: hc.dangerSoft,
                borderRadius: BorderRadius.circular(AppRadius.lg),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.error_outline_rounded,
                    color: hc.dangerColor,
                    size: 18,
                  ),
                  const SizedBox(width: AppSpacing.s2),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l.taskStatusFailed,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: hc.dangerColor,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          task.photoFailureMessage(l) ??
                              task.videoFailureMessage(l) ??
                              (task.error is StripUnsupportedFormat
                                  ? l.stripHeicUnsupported
                                  : task.error is IncompleteBatch
                                  ? l.taskIncompleteBatch(
                                      (task.error! as IncompleteBatch).saved,
                                      (task.error! as IncompleteBatch).total,
                                    )
                                  : l.actionFailed),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: hc.dangerColor,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.md),

          // ── Details ────────────────────────────────────────────────────
          _DetailsCard(rows: _detailRows(task, l)),

          if (task.task case final VideoTask video) ..._videoDetails(video, l),

          const SizedBox(height: AppSpacing.md),

          // ── Action ─────────────────────────────────────────────────────
          if (task.status == TaskStatus.running &&
              task.task is ResumableBatch &&
              task.task.itemCount > 1) ...[
            HaynSecondaryButton(
              label: l.taskPauseButton,
              icon: Icons.pause_rounded,
              onPressed: () {
                HapticFeedback.lightImpact();
                ref.read(taskRunnerProvider.notifier).pause(task.task.id);
              },
            ),
            const SizedBox(height: AppSpacing.s2),
          ],
          if (task.status == TaskStatus.paused) ...[
            HaynPrimaryButton(
              label: l.taskResumeButton,
              icon: Icons.play_arrow_rounded,
              onPressed: () {
                HapticFeedback.lightImpact();
                ref.read(taskRunnerProvider.notifier).resume(task.task.id);
              },
            ),
            const SizedBox(height: AppSpacing.s2),
          ],
          if ((task.status == TaskStatus.failed ||
                  task.status == TaskStatus.cancelled) &&
              task.task.canRetry) ...[
            HaynPrimaryButton(
              label: l.taskRetryButton,
              icon: Icons.refresh_rounded,
              onPressed: () {
                HapticFeedback.lightImpact();
                ref.read(taskRunnerProvider.notifier).retry(task.task.id);
              },
            ),
            const SizedBox(height: AppSpacing.s2),
          ],
          if (task.status == TaskStatus.running ||
              task.status == TaskStatus.paused)
            HaynDestructiveButton(
              label: l.taskCancelButton,
              icon: Icons.close_rounded,
              onPressed: () {
                HapticFeedback.mediumImpact();
                ref.read(taskRunnerProvider.notifier).cancel(task.task.id);
              },
            )
          else if (task.status != TaskStatus.pending &&
              task.task.outputAssetIds.isNotEmpty)
            HaynPrimaryButton(
              label: l.taskViewOutputButton,
              icon: Icons.open_in_new_rounded,
              onPressed: () async {
                HapticFeedback.lightImpact();
                if (task.task is PhotoAnimationTask) {
                  context.push(
                    '/asset/${Uri.encodeComponent(task.task.outputAssetIds.first)}',
                  );
                  return;
                }
                final r = await openTaskOutput(task.task);
                if (!context.mounted) return;
                if (r == TaskOpenResult.deleted) {
                  HaynSnack.info(context, l.taskOutputDeleted);
                } else if (r == TaskOpenResult.none) {
                  HaynSnack.info(context, l.taskOpenError);
                }
              },
            )
          else
            HaynSecondaryButton(
              label: l.taskRemove,
              icon: Icons.delete_outline_rounded,
              onPressed: () {
                HapticFeedback.lightImpact();
                ref.read(taskRunnerProvider.notifier).remove(task.task.id);
              },
            ),
        ],
      ),
    );
  }

  List<Widget> _videoDetails(VideoTask task, AppLocalizations l) {
    final source = task.sourceMedia;
    final target = task.targetMedia;
    final output = task.outputMedia;
    final requestedCodec = task is VideoCompressTask
        ? task.requestedCodec
        : null;
    return [
      if (source != null) ...[
        const SizedBox(height: AppSpacing.md),
        _DetailsCard(title: l.taskVideoSource, rows: _videoRows(source, l)),
      ],
      if (target != null || requestedCodec != null) ...[
        const SizedBox(height: AppSpacing.md),
        _DetailsCard(
          title: l.taskVideoTarget,
          rows: target != null
              ? _videoRows(target, l, estimated: true)
              : [(label: l.videoEditorCodec, value: requestedCodec!)],
        ),
      ],
      if (output != null) ...[
        const SizedBox(height: AppSpacing.md),
        _DetailsCard(
          title: l.taskVideoOutput,
          rows: [
            ..._videoRows(output, l),
            if (source?.bytes case final original? when original > 0)
              if (output.bytes case final bytes?)
                (
                  label: l.taskVideoSizeChange,
                  value: NumberFormat(
                    '+0.0%;-0.0%',
                    l.localeName,
                  ).format((bytes - original) / original),
                ),
          ],
        ),
      ],
    ];
  }

  List<({String label, String value})> _videoRows(
    VideoTaskMedia m,
    AppLocalizations l, {
    bool estimated = false,
  }) {
    final number = NumberFormat('#,##0.##', l.localeName);
    return [
      if (m.container.isNotEmpty)
        (label: l.taskVideoFormat, value: m.container),
      (label: l.videoEditorCodec, value: m.codec),
      (label: l.videoResolution, value: videoDimensions(m)),
      (label: l.taskVideoDuration, value: videoDuration(l, m.durationUs)),
      if (m.fps case final fps?)
        (label: l.videoFrameRate, value: l.taskVideoFps(number.format(fps))),
      if (m.bitrate case final bitrate?)
        (
          label: l.videoBitrate,
          value: l.taskVideoKbps(number.format(bitrate / 1000)),
        ),
      if (m.bytes case final bytes?)
        (
          label: estimated ? l.taskVideoEstimatedSize : l.taskVideoFileSize,
          value: _formatBytes(bytes, number),
        ),
    ];
  }

  // Left-to-right isolate keeps number before unit in RTL (UI-54).
  String _formatBytes(int bytes, NumberFormat number) =>
      '\u2066${_formatBytesRaw(bytes, number)}\u2069';

  String _formatBytesRaw(int bytes, NumberFormat number) {
    if (bytes < 1024) return '${number.format(bytes)} B';
    if (bytes < 1024 * 1024) return '${number.format(bytes / 1024)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${number.format(bytes / (1024 * 1024))} MB';
    }
    return '${number.format(bytes / (1024 * 1024 * 1024))} GB';
  }

  String _formatDuration(Duration d) {
    final m = d.inMinutes;
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  /// Label/value rows for the details card: when it ran, how long it took, and
  /// task-specific parameters (compression format/quality).
  List<({String label, String value})> _detailRows(
    TaskState task,
    AppLocalizations l,
  ) {
    final rows = <({String label, String value})>[
      (label: l.taskQueuedLabel, value: taskRelativeTime(task.enqueuedAt, l)),
    ];
    final elapsed = task.elapsed;
    if (elapsed != null) {
      rows.add((label: l.taskTimeTaken, value: taskElapsedLabel(elapsed, l)));
    }
    final t = task.task;
    if (t is ImageCompressTask) {
      rows.add((label: l.compressFormat, value: t.format.techName));
      rows.add((label: l.compressQuality, value: '${t.quality}'));
    }
    return rows;
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// _DetailsCard — a compact label/value list (queued time, elapsed, params).
// ─────────────────────────────────────────────────────────────────────────────
class _DetailsCard extends StatelessWidget {
  const _DetailsCard({required this.rows, this.title});
  final List<({String label, String value})> rows;
  final String? title;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.s2,
      ),
      decoration: BoxDecoration(
        color: hc.surface,
        borderRadius: BorderRadius.circular(AppRadius.lg),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title case final text?)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.s2),
              child: Text(text, style: theme.textTheme.titleMedium),
            ),
          for (final r in rows)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.s2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(r.label, style: theme.textTheme.bodyMedium),
                  ),
                  const SizedBox(width: AppSpacing.s2),
                  Flexible(
                    child: Text(
                      r.value,
                      textAlign: TextAlign.end,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: hc.text2,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

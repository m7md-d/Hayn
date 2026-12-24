import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../app/theme/motion.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
import '../../../core/isolates/task_runner.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/presentation/widgets/id_thumbnail.dart';
import '../../video_ops/data/video_batch.dart';
import '../../video_ops/data/video_compress_task.dart';
import '../../video_ops/presentation/video_failure_text.dart';
import '../../animated/presentation/photo_failure_text.dart';
import '../../animated/data/photo_animation_task.dart';
import '../../audio/data/native_music_remover.dart';

// ─────────────────────────────────────────────────────────────────────────────
// TasksScreen — queue view. Filter pill + list of task cards. Each card shows
// progress, status, and the appropriate action (cancel / retry / view).
//
// The history action is available when there are finished tasks.
// ─────────────────────────────────────────────────────────────────────────────

enum _TasksFilter { all, running, done, failed }

final _tasksFilterProvider = StateProvider<_TasksFilter>(
  (ref) => _TasksFilter.all,
);

/// A finished video the user can still save, which clearing deletes.
bool _unsaved(TaskState t) =>
    t.status == TaskStatus.completed &&
    t.savedAssetIds.isEmpty &&
    switch (t.task) {
      VideoCompressTask(sample: null, :final review?) =>
        review.mismatch == null,
      _ => false,
    };

class TasksScreen extends ConsumerWidget {
  const TasksScreen({super.key});

  Future<void> _clear(BuildContext context, WidgetRef ref) async {
    HapticFeedback.lightImpact();
    if (ref.read(taskRunnerProvider).any(_unsaved)) {
      final l = AppLocalizations.of(context);
      final clear = await showHaynDestructiveConfirm(
        context: context,
        title: l.tasksClearCompleted,
        message: l.discardChangesMessage,
        confirmLabel: l.tasksClearAll,
        cancelLabel: l.commonCancel,
      );
      if (!clear || !context.mounted) return;
    }
    ref.read(taskRunnerProvider.notifier).clearFinished();
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final theme = Theme.of(context);
    final tasks = ref.watch(taskRunnerProvider);
    final filter = ref.watch(_tasksFilterProvider);

    final filtered = _applyFilter(tasks, filter);
    final hasFinished = tasks.any(
      (t) =>
          t.status == TaskStatus.completed ||
          t.status == TaskStatus.failed ||
          t.status == TaskStatus.cancelled,
    );

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      body: CustomScrollView(
        primary: false,
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        slivers: [
          SliverAppBar(
            pinned: true,
            centerTitle: false,
            titleSpacing: AppSpacing.md,
            backgroundColor: theme.scaffoldBackgroundColor,
            surfaceTintColor: Colors.transparent,
            shadowColor: hc.border,
            scrolledUnderElevation: 0.5,
            automaticallyImplyLeading: false,
            title: Text(l.tasksTitle),
            actions: [
              if (hasFinished)
                TextButton(
                  onPressed: () => _clear(context, ref),
                  child: Text(l.tasksClearCompleted),
                ),
              IconButton(
                tooltip: l.audioPickFile,
                icon: const Icon(Icons.audio_file_outlined),
                onPressed: () async {
                  final picked = await NativeMusicRemover.pickAudioFile();
                  if (context.mounted && picked != null) {
                    context.push('/audio-separate-file', extra: picked);
                  }
                },
              ),
            ],
            systemOverlayStyle: theme.brightness == Brightness.dark
                ? SystemUiOverlayStyle.light
                : SystemUiOverlayStyle.dark,
          ),

          // Filter pill (only useful when tasks exist)
          if (tasks.isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(
                  AppSpacing.md,
                  0,
                  AppSpacing.md,
                  AppSpacing.s3,
                ),
                child: HaynSegmentedPill<_TasksFilter>(
                  value: filter,
                  onChanged: (f) =>
                      ref.read(_tasksFilterProvider.notifier).state = f,
                  items: [
                    HaynSegmentItem(
                      value: _TasksFilter.all,
                      label: l.tasksFilterAll,
                    ),
                    HaynSegmentItem(
                      value: _TasksFilter.running,
                      label: l.tasksFilterRunning,
                    ),
                    HaynSegmentItem(
                      value: _TasksFilter.done,
                      label: l.tasksFilterDone,
                    ),
                    HaynSegmentItem(
                      value: _TasksFilter.failed,
                      label: l.tasksFilterFailed,
                    ),
                  ],
                ),
              ),
            ),

          if (filtered.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: HaynEmptyState(
                icon: Icons.check_circle_outline_rounded,
                title: l.tasksEmptyTitle,
                message: l.tasksEmptyMessage,
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: AppSpacing.md,
              ),
              sliver: SliverList.separated(
                itemCount: filtered.length,
                separatorBuilder: (_, __) =>
                    const SizedBox(height: AppSpacing.s3),
                itemBuilder: (ctx, i) => HaynStagger(
                  index: i,
                  child: _TaskCard(taskState: filtered[i], ref: ref),
                ),
              ),
            ),

          const SliverPadding(padding: EdgeInsets.only(bottom: 96)),
        ],
      ),
    );
  }

  List<TaskState> _applyFilter(List<TaskState> tasks, _TasksFilter f) =>
      switch (f) {
        _TasksFilter.all => tasks,
        _TasksFilter.running =>
          tasks
              .where(
                (t) =>
                    t.status == TaskStatus.running ||
                    t.status == TaskStatus.pending ||
                    t.status == TaskStatus.paused,
              )
              .toList(),
        _TasksFilter.done =>
          tasks.where((t) => t.status == TaskStatus.completed).toList(),
        _TasksFilter.failed =>
          tasks
              .where(
                (t) =>
                    t.status == TaskStatus.failed ||
                    t.status == TaskStatus.cancelled,
              )
              .toList(),
      };
}

/// Above this much deleted by a batch, a stop for space reminds the user of
/// Recently Deleted, which still holds it (docs/36).
const int _recentlyDeletedHintBytes = 500 * 1024 * 1024;

/// What a batch has to say besides its status (docs/36): why it stopped,
/// Recently Deleted on iOS, and the files it could not find.
List<String> batchNotes(TaskState s, AppLocalizations l) {
  final batch = s.task;
  if (batch is! ResumableBatch) return const [];
  final b = batch as ResumableBatch;
  return [
    if (s.status == TaskStatus.paused &&
        s.pauseReason == PauseReason.noSpace) ...[
      l.taskPausedNoSpace,
      if (Platform.isIOS && b.deletedBytes >= _recentlyDeletedHintBytes)
        l.taskEmptyRecentlyDeleted,
    ],
    if (b.notFound > 0) l.taskNotFound(b.notFound),
  ];
}

// Maps a task type to its localised, human-readable title — so the queue
// reads "Compress · 3 images", not an opaque "compress-1a2b3c" id.
String taskTitleFor(MediaTask task, AppLocalizations l) {
  // Animations name their source; recompressing one is a plain compress.
  if (task is PhotoAnimationTask && task.type != TaskType.compress) {
    return task.fromVideo ? l.toolAnimateFromVideo : l.toolAnimateFromPhotos;
  }
  // Several videos, each with its own choices: the batch screen's name.
  if (task is VideoBatchTask) return l.videoBatchTitle;
  if (task is VideoCompressTask) {
    if (task.sample != null) return l.videoReviewSample;
    if (task.isUpscale) return l.toolUpscaleVideo;
  }
  return switch (task.type) {
    TaskType.compress || TaskType.convert => l.toolCompress,
    TaskType.crop => l.toolCrop,
    TaskType.upscale => l.toolUpscale,
    TaskType.stripMetadata => l.toolStripMetadata,
    TaskType.stripAudio => l.toolRemoveAudio,
    TaskType.audioSeparate => l.toolSeparateMusic,
    TaskType.extractFrames => l.stillExtract,
    _ => l.tasksTitle,
  };
}

/// The phase a task reports, in the user's language (UI-46). Tasks write
/// short internal names; a batch writes "done/total".
String taskPhaseLabel(String phase, AppLocalizations l) {
  final items = RegExp(r'^(\d+)/(\d+)$').firstMatch(phase);
  if (items != null) {
    return l.taskPhaseItems(int.parse(items[1]!), int.parse(items[2]!));
  }
  return switch (phase) {
    'prepare' => l.taskPhasePrepare,
    'verify' => l.taskPhaseVerify,
    'save' => l.taskPhaseSave,
    'done' => l.taskPhaseDone,
    // `process`, `encode`, `mux`: the work itself.
    _ => l.taskPhaseProcess,
  };
}

IconData taskIconFor(TaskType t) => switch (t) {
  TaskType.compress || TaskType.convert => Icons.compress_rounded,
  TaskType.crop => Icons.crop_rounded,
  TaskType.upscale => Icons.high_quality_outlined,
  TaskType.stripMetadata => Icons.cleaning_services_rounded,
  TaskType.stripAudio => Icons.volume_off_rounded,
  TaskType.audioSeparate => Icons.music_off_rounded,
  TaskType.extractFrames => Icons.burst_mode_rounded,
  _ => Icons.auto_fix_high_rounded,
};

enum TaskOpenResult { opened, deleted, none }

/// Opens the task's first output in the DEVICE gallery (not the app). On
/// Android we hand the asset's content URI to the system viewer; on iOS we open
/// the Photos app (it can't deep-link a single asset, but the result is dated
/// "now" so it sits at the top of Recents). Reports `deleted` if the output is
/// no longer on the device, so the caller can say so.
Future<TaskOpenResult> openTaskOutput(MediaTask task) async {
  final out = task.outputAssetIds;
  if (out.isEmpty) return TaskOpenResult.none;
  final asset = await AssetEntity.fromId(out.first);
  if (asset == null) return TaskOpenResult.deleted;
  try {
    if (Platform.isAndroid) {
      final url = await asset.getMediaUrl();
      if (url != null) {
        await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
        return TaskOpenResult.opened;
      }
    }
    // iOS (and the Android fallback): open the system Photos app.
    final ok = await launchUrl(
      Uri.parse('photos-redirect://'),
      mode: LaunchMode.externalApplication,
    );
    return ok ? TaskOpenResult.opened : TaskOpenResult.none;
  } catch (_) {
    return TaskOpenResult.none;
  }
}

/// A compact relative time ("just now", "5 min ago", "2 hr ago", "3 days ago").
String taskRelativeTime(DateTime when, AppLocalizations l) {
  final d = DateTime.now().difference(when);
  if (d.inMinutes < 1) return l.timeJustNow;
  if (d.inMinutes < 60) return l.timeMinutesAgo(d.inMinutes);
  if (d.inHours < 24) return l.timeHoursAgo(d.inHours);
  return l.timeDaysAgo(d.inDays);
}

/// "2.4s" / "1m 04s" — wall-clock run time.
String taskElapsedLabel(Duration d) {
  if (d.inSeconds < 60) {
    return '${(d.inMilliseconds / 1000).toStringAsFixed(1)}s';
  }
  final m = d.inMinutes;
  final s = (d.inSeconds % 60).toString().padLeft(2, '0');
  return '${m}m ${s}s';
}

class _TaskCard extends StatelessWidget {
  const _TaskCard({required this.taskState, required this.ref});
  final TaskState taskState;
  final WidgetRef ref;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);
    final l = AppLocalizations.of(context);
    final progress = taskState.progress;
    final status = taskState.status;
    final progressStyle = theme.textTheme.labelSmall?.copyWith(
      color: hc.text2,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final task = taskState.task;

    final (statusLabel, statusKind) = switch (status) {
      TaskStatus.pending => (l.taskStatusPending, HaynStatusKind.pending),
      TaskStatus.running => (l.taskStatusRunning, HaynStatusKind.running),
      TaskStatus.paused => (l.taskStatusPaused, HaynStatusKind.pending),
      TaskStatus.completed => (
        task is VideoCompressTask &&
                task.review != null &&
                task.outputAssetIds.isEmpty
            ? l.videoReviewReady
            : l.taskStatusCompleted,
        HaynStatusKind.completed,
      ),
      TaskStatus.cancelled => (l.taskStatusCancelled, HaynStatusKind.cancelled),
      TaskStatus.failed => (l.taskStatusFailed, HaynStatusKind.failed),
    };

    return InkWell(
      borderRadius: BorderRadius.circular(AppRadius.lg),
      onTap: () {
        HapticFeedback.selectionClick();
        context.push('/task/${taskState.task.id}');
      },
      child: Container(
        padding: const EdgeInsets.all(AppSpacing.md),
        decoration: BoxDecoration(
          color: hc.surface,
          borderRadius: BorderRadius.circular(AppRadius.lg),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                // Thumbnail of the source photo so the task is recognisable.
                _TaskThumb(task: task),
                const SizedBox(width: AppSpacing.s3),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        taskTitleFor(task, l),
                        style: theme.textTheme.bodyLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${task.itemCountLabel(l)} · '
                        '${taskRelativeTime(taskState.enqueuedAt, l)}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: hc.text2,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: AppSpacing.s2),
                HaynStatusBadge(kind: statusKind, label: statusLabel),
              ],
            ),
            if ((taskState.photoFailureMessage(l) ??
                    taskState.videoFailureMessage(l))
                case final message?) ...[
              const SizedBox(height: AppSpacing.s2),
              Text(
                message,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: hc.dangerColor,
                ),
              ),
            ],
            for (final note in batchNotes(taskState, l)) ...[
              const SizedBox(height: AppSpacing.s2),
              Text(
                note,
                style: theme.textTheme.bodySmall?.copyWith(color: hc.text2),
              ),
            ],
            if (progress != null && status == TaskStatus.running) ...[
              const SizedBox(height: AppSpacing.s3),
              ClipRRect(
                borderRadius: BorderRadius.circular(AppRadius.sm),
                child: LinearProgressIndicator(
                  value: progress.progress,
                  minHeight: 4,
                  backgroundColor: hc.surfaceSunken,
                  color: hc.accent,
                ),
              ),
              const SizedBox(height: AppSpacing.s1),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                spacing: AppSpacing.s2,
                children: [
                  Text(
                    l.taskProgressLabel(
                      taskPhaseLabel(progress.phase, l),
                      progress.percent,
                    ),
                    style: progressStyle,
                  ),
                  if (progress.estimatedRemaining case final remaining?)
                    Text(
                      l.audioRemainingSeconds(
                        (remaining.inMilliseconds / 1000).ceil(),
                      ),
                      style: progressStyle,
                    ),
                ],
              ),
            ],
            if (_hasAction(status)) ...[
              const SizedBox(height: AppSpacing.s2),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: _actionsFor(context, status, l),
              ),
            ],
          ],
        ),
      ),
    );
  }

  bool _hasAction(TaskStatus s) => s != TaskStatus.pending;

  List<Widget> _actionsFor(
    BuildContext context,
    TaskStatus status,
    AppLocalizations l,
  ) {
    final hc = context.hc;
    final notifier = ref.read(taskRunnerProvider.notifier);
    final task = taskState.task;

    switch (status) {
      case TaskStatus.paused:
        return [
          TextButton.icon(
            onPressed: () {
              HapticFeedback.lightImpact();
              notifier.cancel(task.id);
            },
            icon: Icon(Icons.close_rounded, size: 16, color: hc.dangerColor),
            label: Text(
              l.taskCancelButton,
              style: TextStyle(color: hc.dangerColor),
            ),
          ),
          const SizedBox(width: AppSpacing.s2),
          TextButton.icon(
            onPressed: () {
              HapticFeedback.lightImpact();
              notifier.resume(task.id);
            },
            icon: const Icon(Icons.play_arrow_rounded, size: 16),
            label: Text(l.taskResumeButton),
          ),
        ];
      case TaskStatus.running:
        return [
          if (task is ResumableBatch && task.itemCount > 1) ...[
            TextButton.icon(
              onPressed: () {
                HapticFeedback.lightImpact();
                notifier.pause(task.id);
              },
              icon: const Icon(Icons.pause_rounded, size: 16),
              label: Text(l.taskPauseButton),
            ),
            const SizedBox(width: AppSpacing.s2),
          ],
          TextButton.icon(
            onPressed: () {
              HapticFeedback.lightImpact();
              notifier.cancel(task.id);
            },
            icon: Icon(Icons.close_rounded, size: 16, color: hc.dangerColor),
            label: Text(
              l.taskCancelButton,
              style: TextStyle(color: hc.dangerColor),
            ),
          ),
        ];
      case TaskStatus.completed:
      case TaskStatus.failed:
      case TaskStatus.cancelled:
        return [
          TextButton.icon(
            onPressed: () {
              HapticFeedback.lightImpact();
              notifier.remove(task.id);
            },
            icon: Icon(Icons.delete_outline_rounded, size: 16, color: hc.text2),
            label: Text(l.taskRemove, style: TextStyle(color: hc.text2)),
          ),
          const SizedBox(width: AppSpacing.s2),
          if (status != TaskStatus.completed && task.canRetry)
            TextButton.icon(
              onPressed: () {
                HapticFeedback.lightImpact();
                notifier.retry(task.id);
              },
              icon: const Icon(Icons.refresh_rounded, size: 16),
              label: Text(l.taskRetryButton),
            ),
          if (task is VideoCompressTask &&
              task.review != null &&
              task.outputAssetIds.isEmpty)
            TextButton.icon(
              onPressed: () => context.push('/task/${task.id}'),
              icon: const Icon(Icons.compare_rounded, size: 16),
              label: Text(l.videoReviewAction),
            ),
          if (task.outputAssetIds.isNotEmpty)
            TextButton.icon(
              onPressed: () async {
                HapticFeedback.lightImpact();
                if (task is PhotoAnimationTask) {
                  context.push(
                    '/asset/${Uri.encodeComponent(task.outputAssetIds.first)}',
                  );
                  return;
                }
                final r = await openTaskOutput(task);
                if (!context.mounted) return;
                if (r == TaskOpenResult.deleted) {
                  HaynSnack.info(context, l.taskOutputDeleted);
                } else if (r == TaskOpenResult.none) {
                  HaynSnack.info(context, l.taskOpenError);
                }
              },
              icon: const Icon(Icons.open_in_new_rounded, size: 16),
              label: Text(l.taskViewOutputButton),
            ),
        ];
      default:
        return const [SizedBox.shrink()];
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// _TaskThumb — 44×44 rounded thumbnail of the task's source photo, falling back
// to a type icon when the task has no representative asset.
// ─────────────────────────────────────────────────────────────────────────────
class _TaskThumb extends StatelessWidget {
  const _TaskThumb({required this.task});
  final MediaTask task;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final id = task.sourceAssetId;
    if (id == null) {
      return Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: hc.accentSoft,
          borderRadius: BorderRadius.circular(AppRadius.sm),
        ),
        alignment: Alignment.center,
        child: Icon(taskIconFor(task.type), color: hc.accent, size: 20),
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(AppRadius.sm),
      child: SizedBox(
        width: 44,
        height: 44,
        child: IdThumbnail(id: id, placeholderColor: hc.surfaceSunken),
      ),
    );
  }
}

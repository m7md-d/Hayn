import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../../../app/l10n/app_localizations.dart';
import '../../../../app/theme/app_theme_extension.dart';
import '../../../../app/theme/design_tokens.dart';
import '../../../../core/diagnostics/media_diagnostics.dart';
import '../../../../core/isolates/task_runner.dart';
import '../../../library/presentation/widgets/id_thumbnail.dart';
import '../../../library/presentation/widgets/video_playback.dart';
import '../../data/video_compress_task.dart';

/// Shows the source at the position reported by the encoder during export.
class VideoPreparationPanel extends StatefulWidget {
  const VideoPreparationPanel({
    required this.task,
    required this.state,
    super.key,
  });

  final VideoCompressTask task;
  final TaskState state;

  @override
  State<VideoPreparationPanel> createState() => _VideoPreparationPanelState();
}

class _VideoPreparationPanelState extends State<VideoPreparationPanel> {
  late final Timer _clock;

  @override
  void initState() {
    super.initState();
    _clock = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _clock.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final state = widget.state;
    final task = widget.task;
    final file = task.reviewSource;
    final progress = state.progress;
    final remaining = progress?.estimatedRemaining;
    final elapsed = DateTime.now().difference(
      state.startedAt ?? state.enqueuedAt,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, bounds) => SizedBox(
            height: (bounds.maxWidth * .75).clamp(0.0, 320.0),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(AppRadius.lg),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  IdThumbnail(
                    id: task.assetId,
                    fit: BoxFit.contain,
                    placeholderColor: context.hc.surfaceSunken,
                  ),
                  if (file != null)
                    _ProgressFrame(
                      key: ValueKey(file.path),
                      file: file,
                      position: progress?.mediaPosition ?? Duration.zero,
                    ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        Row(
          children: [
            Expanded(child: Text(l.videoReviewPreparing)),
            Text('${progress?.percent ?? 0}%'),
          ],
        ),
        const SizedBox(height: AppSpacing.s2),
        LinearProgressIndicator(value: progress?.progress),
        const SizedBox(height: AppSpacing.s3),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: _time(l.videoReviewElapsed, _formatTime(elapsed))),
            Expanded(
              child: _time(
                l.videoReviewRemaining,
                remaining == null
                    ? l.videoReviewEstimating
                    : _formatTime(remaining),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _time(String label, String value) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(label, style: Theme.of(context).textTheme.bodySmall),
      Text(value, style: Theme.of(context).textTheme.titleMedium),
    ],
  );

  static String _formatTime(Duration time) {
    final seconds = time.isNegative ? 0 : time.inSeconds;
    return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
  }
}

class _ProgressFrame extends StatefulWidget {
  const _ProgressFrame({required this.file, required this.position, super.key});

  final File file;
  final Duration position;

  @override
  State<_ProgressFrame> createState() => _ProgressFrameState();
}

class _ProgressFrameState extends State<_ProgressFrame> {
  VideoPlayback? _player;
  Duration? _shown;
  bool _seeking = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  @override
  void didUpdateWidget(covariant _ProgressFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.position != widget.position) unawaited(_seek());
  }

  Future<void> _open() async {
    try {
      final player = await VideoPlayback.open(widget.file);
      if (!mounted) {
        await _close(player);
        return;
      }
      _player = player;
      await _seek();
    } catch (_) {
      _recordError();
    }
  }

  Future<void> _seek() async {
    final player = _player;
    if (player == null || _seeking || _failed) return;
    _seeking = true;
    try {
      while (mounted && widget.position != _shown) {
        final position = widget.position;
        if (position > Duration.zero || _shown != null) {
          await player.seekTo(position);
        }
        if (!mounted) return;
        setState(() => _shown = position);
      }
    } catch (_) {
      if (mounted) setState(() => _failed = true);
      _recordError();
    } finally {
      _seeking = false;
    }
  }

  Future<void> _close(VideoPlayback player) async {
    try {
      await player.close();
    } catch (_) {
      _recordError();
    }
  }

  void _recordError() => MediaDiagnostics.record(
    MediaBackend.gallery,
    MediaOperation.display,
    MediaDiagnosticCode.unavailable,
  );

  @override
  void dispose() {
    if (_player case final player?) unawaited(_close(player));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final player = _player;
    if (player == null || _shown == null || _failed) {
      return const SizedBox.shrink();
    }
    return ColoredBox(
      color: Colors.black,
      child: Center(
        child: AspectRatio(
          aspectRatio: player.value.aspectRatio,
          child: player.surface(),
        ),
      ),
    );
  }
}

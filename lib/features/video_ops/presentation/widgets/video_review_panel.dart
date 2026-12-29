import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../app/l10n/app_localizations.dart';
import '../../../../app/theme/design_tokens.dart';
import '../../../../core/diagnostics/media_diagnostics.dart';
import '../../../../core/isolates/task_runner.dart';
import '../../../../shared/file_size.dart';
import '../../../../shared/widgets/widgets.dart';
import '../../../library/presentation/widgets/video_playback.dart';
import '../../data/video_compress_task.dart';
import '../../data/video_failure.dart';
import '../../data/video_source.dart';
import '../../data/video_task.dart';
import '../video_failure_text.dart';
import 'video_sample_picker.dart';

Future<void> enqueueVideoReview(
  TaskRunner runner,
  VideoCompressTask task,
) async {
  final input = task.stagedInput;
  if (input != null) VideoSource.retain(input);
  try {
    await runner.enqueue(task);
  } catch (_) {
    await VideoSource.release(input);
    rethrow;
  }
}

/// A rendered file to compare, with saving available after verification.
class VideoReviewPanel extends ConsumerStatefulWidget {
  const VideoReviewPanel({
    required this.task,
    required this.onReviewQueued,
    this.onZoomStateChanged,
    super.key,
  });

  final VideoCompressTask task;
  final ValueChanged<VideoCompressTask> onReviewQueued;
  final ValueChanged<bool>? onZoomStateChanged;

  @override
  ConsumerState<VideoReviewPanel> createState() => _VideoReviewPanelState();
}

class _VideoReviewPanelState extends ConsumerState<VideoReviewPanel> {
  bool _saving = false;

  Future<void> _repeat({bool chooseRange = false}) async {
    if (_saving) return;
    final runner = ref.read(taskRunnerProvider.notifier);
    final task = widget.task;
    final files = task.review;
    if (files == null) return;
    setState(() => _saving = true);
    try {
      final duration = Duration(microseconds: task.sourceMedia!.durationUs);
      final sample = chooseRange
          ? await pickVideoSample(
              context,
              path: files.original.path,
              duration: duration,
              bounds: task.selection.timeRange(duration),
              initial: task.sample,
            )
          : null;
      if (!mounted || (chooseRange && sample == null)) return;
      final next = task.repeatReview(sample: sample);
      await enqueueVideoReview(runner, next);
      if (mounted) widget.onReviewQueued(next);
    } catch (_) {
      if (mounted) {
        HaynSnack.error(
          context,
          AppLocalizations.of(context).videoEditQueueFailed,
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _save() async {
    final runner = ref.read(taskRunnerProvider.notifier);
    final task = widget.task;
    setState(() => _saving = true);
    try {
      await task.saveReview();
      runner.publishSavedResult(task.id);
    } catch (error) {
      if (mounted) {
        final failure = VideoFailure.from(error, VideoFailure.saveFailed);
        HaynSnack.error(context, failure.message(AppLocalizations.of(context)));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final task = widget.task;
    final files = task.review;
    if (files == null) return const SizedBox.shrink();
    final mismatch = files.mismatch;
    final saved = task.outputAssetIds.isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        VideoComparisonPlayer(
          files: files,
          onZoomStateChanged: widget.onZoomStateChanged,
        ),
        if (task.sample case final sample?)
          Text(
            '${l.videoReviewSample} · '
            '${videoDuration(l, sample.start.inMicroseconds)} – '
            '${videoDuration(l, sample.end.inMicroseconds)}',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        const SizedBox(height: AppSpacing.s2),
        Row(
          textDirection: TextDirection.ltr,
          children: [
            Expanded(child: _media(l.compressOriginalLabel, task.sourceMedia)),
            Expanded(child: _media(l.videoReviewResult, task.outputMedia)),
          ],
        ),
        const SizedBox(height: AppSpacing.md),
        if (mismatch != null) ...[
          Text(
            mismatch.message(l, task.targetMedia!, task.outputMedia!),
            style: Theme.of(context).textTheme.bodyMedium,
          ),
          if (task.sample == null)
            Text(
              l.videoReviewMismatchSave,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          const SizedBox(height: AppSpacing.s2),
        ],
        if (task.sample != null) ...[
          HaynPrimaryButton(
            label: l.videoReviewFull,
            icon: Icons.movie_outlined,
            onPressed: _saving ? null : _repeat,
            size: HaynButtonSize.large,
          ),
          TextButton(
            onPressed: _saving ? null : () => _repeat(chooseRange: true),
            child: Text(l.videoReviewChangeRange),
          ),
        ] else if (saved)
          Center(child: Text(l.audioSavedToLibrary))
        else if (mismatch != null)
          HaynSecondaryButton(
            label: l.videoReviewRetry,
            icon: Icons.refresh_rounded,
            onPressed: _saving ? null : _repeat,
          )
        else
          HaynPrimaryButton(
            label: l.cropSaveModeCopy,
            icon: Icons.save_alt_rounded,
            onPressed: _saving ? null : _save,
            size: HaynButtonSize.large,
          ),
      ],
    );
  }

  Widget _media(String label, VideoTaskMedia? media) => Column(
    children: [
      Text(label, style: Theme.of(context).textTheme.labelMedium),
      if (media != null)
        Text(
          [
            videoDimensions(media),
            if (media.bytes case final bytes?) formatFileSize(bytes),
          ].join(' · '),
          style: Theme.of(context).textTheme.bodySmall,
          textAlign: TextAlign.center,
          textDirection: TextDirection.ltr,
        ),
    ],
  );
}

@visibleForTesting
class VideoComparisonPlayer extends StatefulWidget {
  const VideoComparisonPlayer({required this.files, this.onZoomStateChanged});

  final VideoReviewFiles files;
  final ValueChanged<bool>? onZoomStateChanged;

  @override
  State<VideoComparisonPlayer> createState() => _VideoComparisonPlayerState();
}

const _syncInterval = Duration(milliseconds: 200);
const _syncDeadband = Duration(milliseconds: 15);
const _syncSeek = Duration(milliseconds: 250);
// An offset is closed in about this long at the steering rate it sets.
const _syncHorizon = Duration(milliseconds: 500);
const _syncMaxNudge = 0.15;

class _VideoComparisonPlayerState extends State<VideoComparisonPlayer>
    with WidgetsBindingObserver {
  VideoPlayback? _before;
  VideoPlayback? _after;
  bool _failed = false;
  bool _working = false;
  bool _visible = true;
  bool _foreground = true;
  double? _dragMillis;
  Future<void>? _dragPause;
  bool _resumeAfterDrag = false;
  Timer? _syncTimer;
  bool _aligning = false;
  double _beforeSpeed = 1;

  bool get _canPlay => _visible && _foreground;

  /// The original's player and the output's, on either platform.
  @visibleForTesting
  List<VideoPlayback> get players => [?_before, ?_after];

  @override
  void initState() {
    super.initState();
    final state = WidgetsBinding.instance.lifecycleState;
    _foreground = state == null || state == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    unawaited(_open());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = ModalRoute.isCurrentOf(context) ?? true;
    if (!_visible) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_visible) _pauseWhenHidden();
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground) _pauseWhenHidden();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _syncTimer?.cancel();
    for (final player in [_before, _after].nonNulls) {
      player.removeListener(_onPlayback);
      unawaited(_close(player));
    }
    super.dispose();
  }

  Future<void> _close(VideoPlayback player) async {
    try {
      await player.close();
    } catch (_) {
      _recordPlaybackError();
    }
  }

  void _recordPlaybackError() => MediaDiagnostics.record(
    MediaBackend.gallery,
    MediaOperation.display,
    MediaDiagnosticCode.unavailable,
  );

  Future<void> _open() async {
    VideoPlayback? before;
    VideoPlayback? after;
    try {
      // One after the other: only the original mixes its audio, see
      // [VideoPlayback.open].
      before = await VideoPlayback.open(
        widget.files.original,
        together: true,
        mixAudio: true,
      );
      if (!mounted) return;
      after = await VideoPlayback.open(widget.files.output, together: true);
      if (!mounted) return;
      await before.setVolume(0);
      if (widget.files.start > Duration.zero) {
        await before.seekTo(widget.files.start);
      }
      if (!mounted) return;
      setState(() {
        _before = before!..addListener(_onPlayback);
        _after = after!..addListener(_onPlayback);
      });
      _syncTimer = Timer.periodic(_syncInterval, (_) => unawaited(_align()));
      before = after = null;
    } catch (_) {
      _recordPlaybackError();
      if (mounted) setState(() => _failed = true);
    } finally {
      await Future.wait([
        for (final p in [before, after].nonNulls) _close(p),
      ]);
    }
  }

  Future<void> _pause() async {
    final before = _before;
    final after = _after;
    if (before == null || after == null) return;
    await Future.wait([before.pause(), after.pause()]);
    await _setBeforeSpeed(1);
    // Each player stops on its own tick; put the original on the output's
    // exact frame so a paused comparison never shows two moments.
    final position = await after.currentPosition();
    if (!mounted || widget.files.start + position >= before.value.duration) {
      return;
    }
    await _seekBoth(position);
  }

  Future<void> _play() async {
    final before = _before!;
    final after = _after!;
    await _setBeforeSpeed(1);
    await VideoPlayback.playTogether([
      if (widget.files.start + after.value.position < before.value.duration)
        before,
      after,
    ]);
  }

  // The original is muted, so it follows the output: a rate change on it is
  // invisible, while a seek during playback stalls its decoder and opens a
  // new offset.
  Future<void> _setBeforeSpeed(double speed) async {
    if (speed == _beforeSpeed) return;
    _beforeSpeed = speed;
    await _before?.setSpeed(speed);
  }

  /// Samples both players back to back and steers the original towards the
  /// output. Offsets under [_syncDeadband] are left alone so sampling jitter
  /// does not wobble the rate; offsets over [_syncSeek] are too far to steer.
  Future<void> _align() async {
    final before = _before;
    final after = _after;
    if (before == null || after == null || _aligning || _working) return;
    if (!mounted || _failed || !_canPlay || _dragMillis != null) return;
    if (!after.value.isPlaying || !before.value.isPlaying) return;
    _aligning = true;
    try {
      final positions = await Future.wait([
        before.currentPosition(),
        after.currentPosition(),
      ]);
      if (!mounted || _working || _dragMillis != null) return;
      if (!_after!.value.isPlaying) return;
      final expected = widget.files.start + positions[1];
      if (expected >= before.value.duration) return;
      final ahead = positions[0] - expected;
      if (ahead.abs() > _syncSeek) {
        await _command(() async {
          await _setBeforeSpeed(1);
          await before.seekTo(
            widget.files.start + await after.currentPosition(),
          );
          if (mounted &&
              _canPlay &&
              after.value.isPlaying &&
              !before.value.isPlaying) {
            await before.play();
          }
        });
        return;
      }
      if (!before.canSteer) return;
      final speed = ahead.abs() <= _syncDeadband
          ? 1.0
          : (1 - ahead.inMicroseconds / _syncHorizon.inMicroseconds).clamp(
              1 - _syncMaxNudge,
              1 + _syncMaxNudge,
            );
      await _setBeforeSpeed(speed);
    } catch (_) {
      _recordPlaybackError();
    } finally {
      _aligning = false;
    }
  }

  Future<void> _seekBoth(Duration position) async {
    await Future.wait([
      _before!.seekTo(widget.files.start + position),
      _after!.seekTo(position),
    ]);
  }

  void _pauseWhenHidden() {
    _resumeAfterDrag = false;
    if (_before?.value.isPlaying == true || _after?.value.isPlaying == true) {
      unawaited(_pause().catchError((Object _) => _recordPlaybackError()));
    }
  }

  Future<void> _command(Future<void> Function() action) async {
    if (_working || _failed) return;
    setState(() => _working = true);
    try {
      await action();
    } catch (_) {
      _recordPlaybackError();
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) {
        setState(() => _working = false);
        if (!_canPlay) _pauseWhenHidden();
      }
    }
  }

  void _onPlayback() {
    if (!mounted || _failed) return;
    final before = _before!;
    final after = _after!;
    if (before.value.hasError || after.value.hasError) {
      _recordPlaybackError();
      setState(() => _failed = true);
      _pauseWhenHidden();
      return;
    }
    if (!_canPlay || _working || _dragMillis != null) return;
    if (!after.value.isPlaying && before.value.isPlaying) {
      unawaited(_command(_pause));
    }
  }

  void _toggle() {
    if (_dragMillis != null) return;
    final value = _after!.value;
    unawaited(
      _command(() async {
        if (value.isPlaying) {
          await _pause();
          return;
        }
        final position = await _after!.currentPosition();
        if (!mounted) return;
        await _seekBoth(position >= value.duration ? Duration.zero : position);
        if (mounted && _canPlay) await _play();
      }),
    );
  }

  void _startDrag(double millis) {
    setState(() => _dragMillis = millis);
    _resumeAfterDrag = _after!.value.isPlaying;
    _dragPause = _pause().catchError((Object _) => _recordPlaybackError());
  }

  void _endDrag(double millis) {
    unawaited(
      _command(() async {
        await _dragPause;
        if (!mounted) return;
        await _seekBoth(Duration(milliseconds: millis.round()));
        if (!mounted) return;
        setState(() => _dragMillis = null);
        if (_resumeAfterDrag &&
            _canPlay &&
            millis < _after!.value.duration.inMilliseconds) {
          await _play();
        }
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final before = _before;
    final after = _after;
    final unavailable = _failed || before == null || after == null;

    return Column(
      children: [
        LayoutBuilder(
          builder: (context, bounds) => SizedBox(
            height: (bounds.maxWidth * 0.75).clamp(0.0, 320.0),
            width: double.infinity,
            child: unavailable
                ? Center(
                    child: _failed
                        ? Text(
                            l.videoPlaybackDecodeFailed,
                            textAlign: TextAlign.center,
                          )
                        : const CircularProgressIndicator(),
                  )
                : HaynComparisonViewer(
                    before: _surface(
                      before,
                      after.value.aspectRatio,
                      widget.files.crop,
                    ),
                    after: _surface(after, after.value.aspectRatio, null),
                    beforeLabel: l.compressOriginalLabel,
                    afterLabel: l.videoReviewResult,
                    onZoomStateChanged: widget.onZoomStateChanged,
                  ),
          ),
        ),
        if (!unavailable)
          ListenableBuilder(
            listenable: after,
            builder: (context, _) => _controls(
              context,
              after.value.duration,
              after.value.position,
              after.value.isPlaying,
            ),
          ),
      ],
    );
  }

  Widget _controls(
    BuildContext context,
    Duration duration,
    Duration position,
    bool playing,
  ) {
    final l = AppLocalizations.of(context);
    final total = duration.inMilliseconds.toDouble();
    final millis = (_dragMillis ?? position.inMilliseconds.toDouble()).clamp(
      0.0,
      total,
    );
    return Row(
      children: [
        IconButton(
          tooltip: playing ? l.photoPause : l.photoPlay,
          onPressed: _working ? null : _toggle,
          icon: Icon(playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
        ),
        Expanded(
          child: MergeSemantics(
            child: Semantics(
              label: l.videoReviewSeek,
              child: Slider(
                value: millis,
                max: total,
                onChangeStart: _working ? null : _startDrag,
                onChanged: _working
                    ? null
                    : (value) => setState(() => _dragMillis = value),
                onChangeEnd: _working ? null : _endDrag,
                semanticFormatterCallback: (value) => _time(value.round()),
              ),
            ),
          ),
        ),
        Text(
          '${_time(millis.round())} / ${_time(total.round())}',
          textDirection: TextDirection.ltr,
          style: Theme.of(context).textTheme.labelSmall,
        ),
      ],
    );
  }

  static String _time(int ms) {
    final s = ms ~/ 1000;
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}.${ms ~/ 100 % 10}';
  }

  static Widget _surface(VideoPlayback player, double aspect, Rect? crop) =>
      LayoutBuilder(
        builder: (context, bounds) {
          final fit = applyBoxFit(
            BoxFit.contain,
            Size(aspect, 1),
            bounds.biggest,
          );
          final visible = fit.destination;
          final window = crop ?? const Rect.fromLTWH(0, 0, 1, 1);
          final width = visible.width / window.width;
          final height = visible.height / window.height;
          return Center(
            child: SizedBox.fromSize(
              size: visible,
              child: Stack(
                children: [
                  Positioned(
                    left: -window.left * width,
                    top: -window.top * height,
                    width: width,
                    height: height,
                    child: player.surface(),
                  ),
                ],
              ),
            ),
          );
        },
      );
}

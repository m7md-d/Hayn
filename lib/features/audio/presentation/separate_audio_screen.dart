import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../core/isolates/task_progress.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/presentation/providers/asset_entity_cache.dart';
import '../../library/presentation/widgets/asset_video_player.dart';
import '../../video_ops/data/ffmpeg_runner.dart';
import '../data/music_removal_task.dart';
import '../data/native_music_remover.dart';
import 'smooth_progress.dart';

// ─────────────────────────────────────────────────────────────────────────────
// SeparateAudioScreen — on-device music removal for a gallery video (`assetId`)
// or a standalone audio file (`audioFile`). Shows real video preview for videos
// and drives progress via keyframe-interpolated 60/120fps motion (docs/29).
// ─────────────────────────────────────────────────────────────────────────────

class SeparateAudioScreen extends ConsumerStatefulWidget {
  const SeparateAudioScreen({
    this.assetId,
    this.audioFile,
    super.key,
  }) : assert(assetId != null || audioFile != null);

  final String? assetId;
  final PickedAudioFile? audioFile;

  @override
  ConsumerState<SeparateAudioScreen> createState() =>
      _SeparateAudioScreenState();
}

class _SeparateAudioScreenState extends ConsumerState<SeparateAudioScreen>
    with SingleTickerProviderStateMixin {
  AssetEntity? _asset;
  int? _clipSec;
  double _strength = 100; // Default Auto = full music removal (1.0x mask)
  bool _isAuto = true;

  bool _running = false;
  double _displayProgress = 0.0;
  Duration? _remaining;
  MusicRemovalTask? _activeTask;

  late final KeyframeProgressInterpolator _interpolator;
  late final Ticker _ticker;
  Duration _lastElapsed = Duration.zero;
  Completer<void>? _settleCompleter;

  bool get _isVideo => widget.assetId != null;

  @override
  void initState() {
    super.initState();
    _interpolator = KeyframeProgressInterpolator();
    _ticker = createTicker(_onTick);

    if (_isVideo) {
      final id = widget.assetId!;
      _asset = AssetEntityCache.get(id);
      if (_asset != null) {
        _clipSec = _asset!.videoDuration.inSeconds;
      } else {
        AssetEntityCache.load(id).then((a) {
          if (mounted && a != null) {
            setState(() {
              _asset = a;
              _clipSec = a.videoDuration.inSeconds;
            });
          }
        });
      }
    } else if (widget.audioFile != null) {
      FfmpegRunner.durationMs(widget.audioFile!.path).then((ms) {
        if (mounted && ms != null) {
          setState(() => _clipSec = (ms / 1000).ceil());
        }
      });
    }
  }

  void _onTick(Duration elapsed) {
    _lastElapsed = elapsed;
    final next = _interpolator.tick(elapsed);
    if ((next - _displayProgress).abs() >= 0.0005 || _interpolator.isSettledAtDone) {
      if (mounted) {
        setState(() => _displayProgress = next);
      }
    }
    if (_interpolator.isSettledAtDone) {
      _ticker.stop();
      final c = _settleCompleter;
      _settleCompleter = null;
      if (c != null && !c.isCompleted) c.complete();
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    unawaited(_activeTask?.cancel());
    super.dispose();
  }

  String get _etaLabel {
    if (_running && _remaining != null) {
      final s = _remaining!.inSeconds;
      final m = s ~/ 60;
      final rem = (s % 60).toString().padLeft(2, '0');
      return '~$m:$rem';
    }
    final clipSec = _clipSec ?? 60;
    final estSec = (clipSec * 0.25).ceil().clamp(1, 36000);
    final m = estSec ~/ 60;
    final s = (estSec % 60).toString().padLeft(2, '0');
    return '~$m:$s';
  }

  Future<void> _start() async {
    if (_running) return;
    HapticFeedback.lightImpact();

    final input = _isVideo
        ? MusicRemovalInput.video(assetId: widget.assetId!)
        : MusicRemovalInput.audioFile(
            audioFilePath: widget.audioFile!.path,
            displayName: widget.audioFile!.name,
          );

    final task = MusicRemovalTask(
      input: input,
      strength: _strength / 100.0,
      saveToGallery: false,
      keepResultFiles: true,
    );

    final estSeconds = ((_clipSec ?? 30) * 0.25).clamp(2.0, 600.0);
    _interpolator.reset(estimatedDurationSeconds: estSeconds);
    _lastElapsed = Duration.zero;
    if (!_ticker.isActive) _ticker.start();

    setState(() {
      _running = true;
      _displayProgress = 0.0;
      _remaining = null;
      _activeTask = task;
    });

    try {
      await for (final event in task.run()) {
        if (!mounted) return;
        if (event is TaskProgress) {
          _interpolator.pushKeyframe(event.progress, _lastElapsed);
          if (event.estimatedRemaining != _remaining) {
            setState(() => _remaining = event.estimatedRemaining);
          }
        }
      }
      final result = task.completedResult;
      if (!mounted) return;
      if (result != null) {
        // Glide smoothly to 100% before opening the result screen.
        _settleCompleter = Completer<void>();
        _interpolator.markCompleted(_lastElapsed);
        await _settleCompleter!.future.timeout(
          const Duration(milliseconds: 350),
          onTimeout: () {},
        );
        _ticker.stop();
        if (!mounted) return;
        setState(() {
          _running = false;
          _activeTask = null;
        });
        await context.push('/audio-result', extra: result);
      } else {
        _ticker.stop();
        await task.cleanup();
        if (mounted) {
          setState(() {
            _running = false;
            _activeTask = null;
          });
        }
      }
    } catch (_) {
      _ticker.stop();
      await task.cleanup();
      if (!mounted) return;
      setState(() {
        _running = false;
        _activeTask = null;
      });
      final l = AppLocalizations.of(context);
      HaynSnack.error(context, l.audioFailed);
    }
  }

  Future<void> _cancel() async {
    HapticFeedback.lightImpact();
    _ticker.stop();
    await _activeTask?.cancel();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final theme = Theme.of(context);

    if (_isVideo && _asset == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    final asset = _asset;

    return HaynScaffold(
      appBar: HaynDetailAppBar(title: l.toolSeparateMusic),
      body: Column(
        children: [
          // ── Real video preview (or audio card for standalone audio) ────
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.md,
                AppSpacing.s2,
                AppSpacing.md,
                AppSpacing.s2,
              ),
              child: _isVideo && asset != null
                  ? ClipRRect(
                      borderRadius: BorderRadius.circular(AppRadius.lg),
                      child: Container(
                        color: Colors.black,
                        alignment: Alignment.center,
                        child: AssetVideoPlayer(asset: asset),
                      ),
                    )
                  : Center(
                      child: Container(
                        padding: const EdgeInsets.all(AppSpacing.md),
                        decoration: BoxDecoration(
                          color: hc.surface,
                          borderRadius: BorderRadius.circular(AppRadius.lg),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  Icons.audiotrack_rounded,
                                  size: 20,
                                  color: hc.accent,
                                ),
                                const SizedBox(width: AppSpacing.s2),
                                Expanded(
                                  child: Text(
                                    widget.audioFile?.name ?? '',
                                    style: theme.textTheme.bodyLarge?.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: AppSpacing.md),
                            HaynWaveform(
                              seed: widget.audioFile!.path.hashCode,
                              barCount: 56,
                              height: 84,
                              cursorFraction: _running ? _displayProgress : 0.0,
                            ),
                          ],
                        ),
                      ),
                    ),
            ),
          ),

          // ── Controls footer ────────────────────────────────────────────
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.md,
                AppSpacing.s2,
                AppSpacing.md,
                AppSpacing.md,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Strength slider w/ Auto badge
                  IgnorePointer(
                    ignoring: _running,
                    child: Opacity(
                      opacity: _running ? 0.55 : 1.0,
                      child: Container(
                        padding: const EdgeInsets.all(AppSpacing.md),
                        decoration: BoxDecoration(
                          color: hc.surface,
                          borderRadius: BorderRadius.circular(AppRadius.lg),
                        ),
                        child: HaynValueSlider(
                          label: l.audioStrengthLabel,
                          valueLabel: _isAuto
                              ? l.audioAutoBadge
                              : '${_strength.round()}%',
                          value: _strength,
                          min: 10,
                          max: 100,
                          divisions: 18,
                          onChanged: (v) => setState(() {
                            _strength = v;
                            _isAuto = v >= 99.5;
                          }),
                          helper: _strength < 45
                              ? l.audioStrengthLight
                              : _strength < 85
                                  ? l.audioStrengthBalanced
                                  : l.audioStrengthAggressive,
                          trailing: !_isAuto
                              ? TextButton(
                                  onPressed: () => setState(() {
                                    _strength = 100;
                                    _isAuto = true;
                                  }),
                                  style: TextButton.styleFrom(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: AppSpacing.s2,
                                    ),
                                    minimumSize: const Size(0, 28),
                                  ),
                                  child: Text(
                                    l.audioResetToAuto,
                                    style: const TextStyle(fontSize: 11),
                                  ),
                                )
                              : null,
                        ),
                      ),
                    ),
                  ),

                  const SizedBox(height: AppSpacing.s3),

                  // Smooth keyframe-interpolated progress / ETA card
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.md,
                      vertical: AppSpacing.s3,
                    ),
                    decoration: BoxDecoration(
                      color: hc.surface2,
                      borderRadius: BorderRadius.circular(AppRadius.lg),
                      border: Border.all(color: hc.border),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.schedule_rounded,
                              size: 18,
                              color: hc.text2,
                            ),
                            const SizedBox(width: AppSpacing.s2),
                            Expanded(
                              child: Text(
                                _running
                                    ? l.audioProcessing
                                    : l.audioEstimatedTime,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  color: hc.text2,
                                ),
                              ),
                            ),
                            Text(
                              _running
                                  ? '${(_displayProgress * 100).round()}%'
                                  : _etaLabel,
                              style: theme.textTheme.titleMedium?.copyWith(
                                color: theme.colorScheme.onSurface,
                                fontWeight: FontWeight.w600,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ],
                        ),
                        if (_running) ...[
                          const SizedBox(height: AppSpacing.s2),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            child: LinearProgressIndicator(
                              value: _displayProgress.clamp(0.0, 1.0),
                              minHeight: 6,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),

                  const SizedBox(height: AppSpacing.s3),

                  if (_running)
                    HaynSecondaryButton(
                      label: l.commonCancel,
                      icon: Icons.close_rounded,
                      onPressed: _cancel,
                    )
                  else
                    HaynPrimaryButton(
                      label: l.audioStartSeparation,
                      icon: Icons.graphic_eq_rounded,
                      onPressed: _start,
                      size: HaynButtonSize.large,
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

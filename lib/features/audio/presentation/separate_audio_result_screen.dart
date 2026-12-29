import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:video_player/video_player.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../../image_ops/data/gallery_saver.dart';
import '../../library/data/native_share.dart';
import '../../library/presentation/widgets/video_playback.dart';
import '../data/music_removal_task.dart';
import '../data/native_music_remover.dart';

// ─────────────────────────────────────────────────────────────────────────────
// SeparateAudioResultScreen — A/B comparison with real video preview for videos
// (using Hayn's VideoPlayback for iOS HDR/aperture + Android textureView, with
// instant timestamp-synced switching between Original and Without music) and
// real audio playback for standalone audio files.
// ─────────────────────────────────────────────────────────────────────────────

class SeparateAudioResultScreen extends ConsumerStatefulWidget {
  const SeparateAudioResultScreen({required this.result, super.key});

  final MusicRemovalResult result;

  @override
  ConsumerState<SeparateAudioResultScreen> createState() =>
      _SeparateAudioResultScreenState();
}

class _SeparateAudioResultScreenState
    extends ConsumerState<SeparateAudioResultScreen> {
  // Video mode uses Hayn's VideoPlayback (supports iOS HDR/aperture).
  VideoPlayback? _origVideo;
  VideoPlayback? _cleanVideo;

  // Standalone audio mode uses VideoPlayerController directly.
  VideoPlayerController? _origAudio;
  VideoPlayerController? _cleanAudio;

  // true = "Without music" (clean), false = "Original"
  bool _showClean = true;
  bool _playing = false;
  double _positionFrac = 0.0;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _saving = false;

  // Taken out of here, so leaving loses nothing.
  // shortcut: iOS does not say a share was cancelled, ask for the sheet's own
  // answer if results get lost that way.
  bool _shared = false;
  bool _switching = false;
  bool _previewFailed = false;

  bool get _ready {
    if (widget.result.isVideo) {
      final v = _showClean ? _cleanVideo : _origVideo;
      return v != null && v.value.isInitialized;
    }
    final a = _showClean ? _cleanAudio : _origAudio;
    return a != null && a.value.isInitialized;
  }

  @override
  void initState() {
    super.initState();
    unawaited(_initPlayers());
  }

  Future<void> _initPlayers() async {
    if (widget.result.isVideo) {
      await _initVideoPlayers();
    } else {
      await _initAudioPlayers();
    }
  }

  Future<void> _initVideoPlayers() async {
    VideoPlayback? orig;
    VideoPlayback? clean;
    try {
      orig = await VideoPlayback.open(File(widget.result.originalPath));
      clean = await VideoPlayback.open(File(widget.result.outputPath));
      if (!mounted) {
        await orig.close();
        await clean.close();
        return;
      }
      _origVideo = orig;
      _cleanVideo = clean;
      orig.addListener(_onOrigTick);
      clean.addListener(_onCleanTick);
      setState(() {
        _duration = clean!.value.duration;
      });
    } catch (_) {
      await orig?.close();
      await clean?.close();
      if (mounted) {
        setState(() => _previewFailed = true);
      }
    }
  }

  Future<void> _initAudioPlayers() async {
    final orig = VideoPlayerController.file(File(widget.result.originalPath));
    final clean = VideoPlayerController.file(
      File(widget.result.cleanAudioPath),
    );
    _origAudio = orig;
    _cleanAudio = clean;
    orig.addListener(_onOrigTick);
    clean.addListener(_onCleanTick);
    try {
      await Future.wait([orig.initialize(), clean.initialize()]);
      if (mounted) {
        setState(() {
          _duration = clean.value.duration;
        });
      }
    } catch (_) {
      // Leave Save/Share/Discard usable if OS cannot preview an uncommon file.
      if (mounted) {
        setState(() => _previewFailed = true);
      }
    }
  }

  void _onOrigTick() => _syncFromActive(isClean: false);
  void _onCleanTick() => _syncFromActive(isClean: true);

  void _syncFromActive({required bool isClean}) {
    if (_switching || isClean != _showClean || !mounted) return;
    final VideoPlayerValue? v = widget.result.isVideo
        ? (isClean ? _cleanVideo?.value : _origVideo?.value)
        : (isClean ? _cleanAudio?.value : _origAudio?.value);
    if (v == null || !v.isInitialized) return;

    final dur = v.duration;
    final pos = v.position;
    final frac = dur.inMilliseconds > 0
        ? (pos.inMilliseconds / dur.inMilliseconds).clamp(0.0, 1.0)
        : 0.0;
    setState(() {
      _position = pos;
      _duration = dur;
      _positionFrac = frac;
      _playing = v.isPlaying;
    });
  }

  @override
  void dispose() {
    final origVideo = _origVideo;
    final cleanVideo = _cleanVideo;
    final origAudio = _origAudio;
    final cleanAudio = _cleanAudio;
    origVideo?.removeListener(_onOrigTick);
    cleanVideo?.removeListener(_onCleanTick);
    origAudio?.removeListener(_onOrigTick);
    cleanAudio?.removeListener(_onCleanTick);
    unawaited(
      _closePlayersAndCleanup(
        origVideo: origVideo,
        cleanVideo: cleanVideo,
        origAudio: origAudio,
        cleanAudio: cleanAudio,
      ),
    );
    super.dispose();
  }

  Future<void> _closePlayersAndCleanup({
    VideoPlayback? origVideo,
    VideoPlayback? cleanVideo,
    VideoPlayerController? origAudio,
    VideoPlayerController? cleanAudio,
  }) async {
    final closes = <Future<void>>[
      if (origVideo != null) origVideo.close().catchError((Object _) {}),
      if (cleanVideo != null) cleanVideo.close().catchError((Object _) {}),
      if (origAudio != null) origAudio.dispose().catchError((Object _) {}),
      if (cleanAudio != null) cleanAudio.dispose().catchError((Object _) {}),
    ];
    if (closes.isNotEmpty) {
      await Future.wait(closes);
    }
    await _cleanupTempFiles();
  }

  Future<void> _cleanupTempFiles() async {
    final paths = <String>{
      widget.result.cleanAudioPath,
      if (widget.result.outputPath != widget.result.originalPath)
        widget.result.outputPath,
    };
    for (final path in paths) {
      final f = File(path);
      if (await f.exists()) {
        try {
          await f.delete();
        } catch (_) {}
      }
    }
  }

  Future<void> _switchMode(bool clean) async {
    if (_showClean == clean || _switching) return;
    HapticFeedback.selectionClick();
    _switching = true;
    try {
      if (widget.result.isVideo) {
        final prev = _showClean ? _cleanVideo : _origVideo;
        final next = clean ? _cleanVideo : _origVideo;
        final wasPlaying = prev?.value.isPlaying ?? false;
        final pos = prev?.value.position ?? Duration.zero;
        if (prev != null && prev.value.isPlaying) await prev.pause();
        if (next != null && next.value.isInitialized) {
          await next.seekTo(pos);
          if (wasPlaying) await next.play();
        }
        if (mounted) {
          setState(() {
            _showClean = clean;
            _playing = wasPlaying;
          });
        }
      } else {
        final prev = _showClean ? _cleanAudio : _origAudio;
        final next = clean ? _cleanAudio : _origAudio;
        final wasPlaying = prev?.value.isPlaying ?? false;
        final pos = prev?.value.position ?? Duration.zero;
        if (prev != null && prev.value.isPlaying) await prev.pause();
        if (next != null && next.value.isInitialized) {
          await next.seekTo(pos);
          if (wasPlaying) await next.play();
        }
        if (mounted) {
          setState(() {
            _showClean = clean;
            _playing = wasPlaying;
          });
        }
      }
    } finally {
      _switching = false;
    }
  }

  Future<void> _togglePlay() async {
    HapticFeedback.lightImpact();
    if (widget.result.isVideo) {
      final c = _showClean ? _cleanVideo : _origVideo;
      if (c == null || !c.value.isInitialized) return;
      if (c.value.isPlaying) {
        await c.pause();
      } else {
        if (c.value.duration > Duration.zero &&
            c.value.position >= c.value.duration) {
          await c.seekTo(Duration.zero);
        }
        await c.play();
      }
    } else {
      final c = _showClean ? _cleanAudio : _origAudio;
      if (c == null || !c.value.isInitialized) return;
      if (c.value.isPlaying) {
        await c.pause();
      } else {
        if (c.value.duration > Duration.zero &&
            c.value.position >= c.value.duration) {
          await c.seekTo(Duration.zero);
        }
        await c.play();
      }
    }
  }

  Future<void> _seekToFraction(double frac) async {
    final clamped = frac.clamp(0.0, 1.0);
    if (widget.result.isVideo) {
      final c = _showClean ? _cleanVideo : _origVideo;
      if (c == null || !c.value.isInitialized) return;
      final target = Duration(
        milliseconds: (c.value.duration.inMilliseconds * clamped).round(),
      );
      await c.seekTo(target);
    } else {
      final c = _showClean ? _cleanAudio : _origAudio;
      if (c == null || !c.value.isInitialized) return;
      final target = Duration(
        milliseconds: (c.value.duration.inMilliseconds * clamped).round(),
      );
      await c.seekTo(target);
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    HapticFeedback.lightImpact();
    setState(() => _saving = true);
    final l = AppLocalizations.of(context);
    final baseName = p.basenameWithoutExtension(widget.result.displayName);
    try {
      if (widget.result.isVideo) {
        final saved = await GallerySaver.saveVideo(
          File(widget.result.outputPath),
          filename:
              '${baseName}_no_music${p.extension(widget.result.outputPath)}',
          creationDate: widget.result.takenAt,
          latitude: widget.result.latitude,
          longitude: widget.result.longitude,
        );
        if (!mounted) return;
        if (saved == null) {
          HaynSnack.error(context, l.audioFailed);
        } else {
          HaynSnack.success(context, l.audioSavedToLibrary);
          Navigator.of(context).pop();
        }
      } else {
        if (Platform.isAndroid) {
          final ok = await NativeMusicRemover.saveAudioFile(
            path: widget.result.outputPath,
            filename: '${baseName}_no_music.m4a',
          );
          if (!mounted) return;
          if (ok) {
            HaynSnack.success(context, l.audioSavedToLibrary);
            Navigator.of(context).pop();
          } else {
            HaynSnack.error(context, l.audioFailed);
          }
        } else {
          await _share();
        }
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _share() async {
    HapticFeedback.lightImpact();
    final shared = await NativeShare.shareFiles([widget.result.outputPath]);
    if (!mounted) return;
    if (shared) {
      setState(() => _shared = true);
    } else {
      HaynSnack.info(context, AppLocalizations.of(context).actionFailed);
    }
  }

  /// Leaving deletes the result: asked first when it was not saved (AUD-50).
  Future<void> _confirmLeave() async {
    final l = AppLocalizations.of(context);
    final leave = await showHaynDestructiveConfirm(
      context: context,
      title: l.discardChanges,
      message: l.discardChangesMessage,
      confirmLabel: l.discardChanges,
      cancelLabel: l.commonCancel,
    );
    if (leave && mounted) Navigator.of(context).pop();
  }

  String _fmt(Duration d) {
    final totalSec = d.inSeconds;
    final m = totalSec ~/ 60;
    final s = (totalSec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);
    final l = AppLocalizations.of(context);
    final activeVideo = _showClean ? _cleanVideo : _origVideo;

    return PopScope(
      canPop: _shared,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) unawaited(_confirmLeave());
      },
      child: HaynScaffold(
        appBar: HaynDetailAppBar(
          title: l.audioCompareResult,
          actions: [
            if (Platform.isIOS)
              IconButton(
                icon: const Icon(Icons.ios_share_rounded),
                tooltip: l.audioShareResult,
                onPressed: _share,
              ),
          ],
        ),
        body: Column(
          children: [
            // ── Real video preview (or audio waveform card) ────────────────
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.md,
                  AppSpacing.s2,
                  AppSpacing.md,
                  AppSpacing.s2,
                ),
                child: widget.result.isVideo
                    ? ClipRRect(
                        borderRadius: BorderRadius.circular(AppRadius.lg),
                        child: Container(
                          color: Colors.black,
                          alignment: Alignment.center,
                          child: _ready && activeVideo != null
                              ? Semantics(
                                  label: _playing
                                      ? l.playbackPause
                                      : l.playbackPlay,
                                  button: true,
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: _togglePlay,
                                    child: Stack(
                                      alignment: Alignment.center,
                                      children: [
                                        AspectRatio(
                                          aspectRatio:
                                              activeVideo.value.aspectRatio > 0
                                              ? activeVideo.value.aspectRatio
                                              : 16 / 9,
                                          child: KeyedSubtree(
                                            key: ValueKey(_showClean),
                                            child: IgnorePointer(
                                              child: activeVideo.surface(),
                                            ),
                                          ),
                                        ),
                                        AnimatedOpacity(
                                          opacity: _playing ? 0.0 : 1.0,
                                          duration: AppDuration.micro,
                                          child: Container(
                                            width: 60,
                                            height: 60,
                                            decoration: BoxDecoration(
                                              color: Colors.black.withValues(
                                                alpha: 0.55,
                                              ),
                                              shape: BoxShape.circle,
                                            ),
                                            child: const Icon(
                                              Icons.play_arrow_rounded,
                                              color: Colors.white,
                                              size: 36,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                )
                              : _previewFailed
                              ? Padding(
                                  padding: const EdgeInsets.all(AppSpacing.md),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(
                                        Icons.error_outline_rounded,
                                        color: Colors.white70,
                                        size: 32,
                                      ),
                                      const SizedBox(height: AppSpacing.s2),
                                      Text(
                                        l.videoPlaybackDecodeFailed,
                                        textAlign: TextAlign.center,
                                        style: theme.textTheme.bodyMedium
                                            ?.copyWith(color: Colors.white70),
                                      ),
                                    ],
                                  ),
                                )
                              : const CircularProgressIndicator(
                                  color: Colors.white,
                                ),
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
                                  Container(
                                    width: 40,
                                    height: 40,
                                    decoration: BoxDecoration(
                                      color: hc.accentSoft,
                                      borderRadius: BorderRadius.circular(
                                        AppRadius.md,
                                      ),
                                    ),
                                    alignment: Alignment.center,
                                    child: Icon(
                                      _showClean
                                          ? Icons.graphic_eq_rounded
                                          : Icons.audiotrack_rounded,
                                      color: hc.accent,
                                      size: 20,
                                    ),
                                  ),
                                  const SizedBox(width: AppSpacing.s3),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          _showClean
                                              ? l.audioVocalsOnly
                                              : l.audioOriginalLabel,
                                          style: theme.textTheme.bodyLarge
                                              ?.copyWith(
                                                fontWeight: FontWeight.w600,
                                              ),
                                        ),
                                        Text(
                                          _showClean
                                              ? l.audioVocalsOnlyDesc
                                              : l.audioOriginalDesc,
                                          style: theme.textTheme.bodySmall
                                              ?.copyWith(color: hc.text2),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: AppSpacing.md),
                              HaynWaveform(
                                seed:
                                    widget.result.originalPath.hashCode +
                                    (_showClean ? 1 : 0),
                                barCount: 56,
                                height: 76,
                                cursorFraction: _positionFrac,
                              ),
                              if (_previewFailed) ...[
                                const SizedBox(height: AppSpacing.s3),
                                Text(
                                  l.videoPlaybackDecodeFailed,
                                  textAlign: TextAlign.center,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: hc.text2,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
              ),
            ),

            // ── Scrubber + A/B toggle + Save actions ──────────────────────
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
                    // Playback bar. Time runs left to right in every language,
                    // as in the viewer's bar (UI-56).
                    Directionality(
                      textDirection: TextDirection.ltr,
                      child: Row(
                        children: [
                          IconButton(
                            tooltip: _playing
                                ? l.playbackPause
                                : l.playbackPlay,
                            icon: Icon(
                              _playing
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                            ),
                            onPressed: _previewFailed ? null : _togglePlay,
                          ),
                          Text(
                            _fmt(_position),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: hc.text2,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                          Expanded(
                            child: MergeSemantics(
                              child: Semantics(
                                label: l.playbackPosition,
                                child: Slider(
                                  value: _positionFrac.clamp(0.0, 1.0),
                                  onChanged: _previewFailed
                                      ? null
                                      : _seekToFraction,
                                  semanticFormatterCallback: (v) =>
                                      _fmt(_duration * v),
                                ),
                              ),
                            ),
                          ),
                          Text(
                            _fmt(_duration),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: hc.text2,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),

                    const SizedBox(height: AppSpacing.s2),

                    // Instant synced A/B toggle (Original vs Without music)
                    HaynSegmentedPill<bool>(
                      value: _showClean,
                      onChanged: _switchMode,
                      items: [
                        HaynSegmentItem(
                          value: false,
                          label: l.audioOriginalLabel,
                        ),
                        HaynSegmentItem(value: true, label: l.audioVocalsOnly),
                      ],
                    ),

                    const SizedBox(height: AppSpacing.md),

                    HaynPrimaryButton(
                      label: widget.result.isVideo || Platform.isAndroid
                          ? l.commonSave
                          : l.audioShareResult,
                      icon: widget.result.isVideo || Platform.isAndroid
                          ? Icons.check_rounded
                          : Icons.ios_share_rounded,
                      onPressed: _saving ? null : _save,
                      size: HaynButtonSize.large,
                    ),

                    const SizedBox(height: AppSpacing.s2),

                    HaynSecondaryButton(
                      label: l.audioDiscardRedo,
                      icon: Icons.refresh_rounded,
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

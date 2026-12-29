import 'dart:async';
import 'dart:io';
import 'dart:math' show max, min;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:photo_manager/photo_manager.dart';
import '../../../../app/app_orientation.dart';
import '../../../../app/l10n/app_localizations.dart';
import '../../../../app/theme/app_theme_extension.dart';
import '../../../../app/theme/design_tokens.dart';
import '../../../../core/diagnostics/media_diagnostics.dart';
import 'video_playback.dart';

// ─────────────────────────────────────────────────────────────────────────────
// AssetVideoPlayer — in-app playback for a single video AssetEntity.
//
// Layout: video filled to the available width with its aspect ratio. With
// [onTap] the host owns taps outside the centre button (the viewer shows or
// hides its controls) and the button plays and pauses; without it a tap
// anywhere plays and pauses. A mute button sits in the corner unless the host
// owns the sound state ([muted], the viewer's app bar). The timeline sits at
// the bottom, or wherever the host puts it ([controls]).
//
// Controller is created lazily once the underlying File resolves from
// photo_manager. Releases on dispose.
// ─────────────────────────────────────────────────────────────────────────────

class AssetVideoPlayer extends StatefulWidget {
  const AssetVideoPlayer({
    required this.asset,
    this.muted,
    this.onMutedChanged,
    this.path,
    this.crop,
    this.start = Duration.zero,
    this.end,
    this.previewPosition,
    this.allowFullscreen = false,
    this.onTap,
    this.controlsVisible = true,
    this.controls,
    this.inlineTimeline = true,
    this.poster,
    this.canvas,
    super.key,
  });
  final AssetEntity asset;
  final String? path;
  final Rect? crop;
  final Duration start;
  final Duration? end;
  final Duration? previewPosition;
  final bool allowFullscreen;

  /// Taps outside the play button; null makes any tap play and pause.
  final VoidCallback? onTap;

  /// With [onTap]: whether the host shows its controls, and so this
  /// player's play button.
  final bool controlsVisible;

  /// Where a host that draws the timeline itself receives this player's
  /// controls; the player then draws none, except in fullscreen.
  final VideoControlsSlot? controls;

  /// False where the host places the timeline (the viewer): a page that is
  /// not the host's current one draws none either, except in fullscreen.
  final bool inlineTimeline;

  /// Sound state set by a host that shows its own mute control; null keeps
  /// the player's corner button.
  final bool? muted;
  final ValueChanged<bool>? onMutedChanged;

  /// Shown in the video's frame while the player opens, and beneath the
  /// surface until its first frame covers it, so the viewer never flashes
  /// black or a spinner where the library tile just landed.
  final Widget? poster;

  /// Draws the video itself, given its surface: the crop canvas. The player
  /// then keeps its play button and timeline in a row underneath.
  final Widget Function(Widget surface)? canvas;

  @override
  State<AssetVideoPlayer> createState() => _AssetVideoPlayerState();
}

class _AssetVideoPlayerState extends State<AssetVideoPlayer> {
  VideoPlayback? _ctrl;
  bool _initialising = true;
  bool _ready = false;
  bool _fileReadFailed = false;
  bool _stopping = false;
  bool _fullscreen = false;
  final _surfaceKey = GlobalKey();
  final _fullscreenMute = ValueNotifier<bool>(false);
  final _fullscreenChrome = ValueNotifier<bool>(true);

  /// The play button fades out after a short while untouched during
  /// playback, as players do.
  static const _idleAfter = Duration(milliseconds: 2500);
  Timer? _idle;
  bool _buttonIdle = false;

  void _wake() {
    _idle?.cancel();
    if (_buttonIdle && mounted) setState(() => _buttonIdle = false);
    _idle = Timer(_idleAfter, () {
      if (mounted && _ctrl?.value.isPlaying == true) {
        setState(() => _buttonIdle = true);
      }
    });
  }

  late bool _muted = widget.muted ?? false;

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // A screen or sheet opened over this one stops playback. Fullscreen is
    // also a route over it, but it shows this same controller.
    final c = _ctrl;
    if (ModalRoute.of(context)?.isCurrent == false &&
        !_fullscreen &&
        c != null &&
        c.value.isPlaying) {
      c.pause();
    }
  }

  @override
  void didUpdateWidget(AssetVideoPlayer old) {
    super.didUpdateWidget(old);
    final muted = widget.muted;
    if (muted != null && muted != _muted) {
      _muted = muted;
      _ctrl?.setVolume(muted ? 0 : 1);
    }
    final c = _ctrl;
    if (c != null &&
        widget.previewPosition != null &&
        old.previewPosition != widget.previewPosition) {
      _seekPreview(c, widget.previewPosition!);
    } else if (c != null && old.start != widget.start) {
      c.seekTo(widget.start);
    }
    if (widget.controlsVisible && !old.controlsVisible) _wake();
    if (old.controls != widget.controls) {
      _unpublish(old.controls);
      _publish();
    } else if (old.allowFullscreen != widget.allowFullscreen ||
        old.start != widget.start ||
        old.end != widget.end) {
      _publish();
    }
  }

  void _publish() {
    final slot = widget.controls;
    final c = _ctrl;
    if (slot == null || c == null || !_ready) return;
    final mine = VideoControls._(
      owner: this,
      playback: c,
      start: widget.start,
      end: () => _end(c),
      seek: _seekFraction,
      fullscreen: widget.allowFullscreen ? () => _showFullscreen(c) : null,
    );
    // The host rebuilds on the change; never during this build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.controls == slot) slot.value = mine;
    });
  }

  void _unpublish(VideoControlsSlot? slot) {
    if (slot == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (slot.value?._owner == this) slot.value = null;
    });
  }

  Future<void> _seekPreview(VideoPlayback controller, Duration at) async {
    if (controller.value.isPlaying) await controller.pause();
    if (mounted && widget.previewPosition == at) await controller.seekTo(at);
  }

  Future<void> _init() async {
    VideoPlayback? ctrl;
    var openedFile = false;
    try {
      final path = widget.path;
      final file = path == null ? await widget.asset.file : File(path);
      if (file == null || !await file.exists()) {
        throw const FileSystemException('Video file unavailable');
      }
      if (!mounted) return;
      openedFile = true;
      ctrl = await VideoPlayback.open(file);
      await ctrl.setVolume(_muted ? 0 : 1);
      final initialTime = widget.previewPosition ?? widget.start;
      if (initialTime > Duration.zero) await ctrl.seekTo(initialTime);
      ctrl.addListener(_onTick);
      if (!mounted) {
        await ctrl.close();
        return;
      }
      setState(() {
        _ctrl = ctrl;
        _ready = true;
        _initialising = false;
      });
      _publish();
    } catch (error) {
      await ctrl?.close();
      final readFailed = !openedFile || error is FileSystemException;
      MediaDiagnostics.record(
        MediaBackend.gallery,
        MediaOperation.display,
        readFailed
            ? MediaDiagnosticCode.videoFileRead
            : MediaDiagnosticCode.unavailable,
      );
      if (mounted) {
        setState(() {
          _fileReadFailed = readFailed;
          _initialising = false;
        });
      }
    }
  }

  void _onTick() {
    final c = _ctrl;
    if (c != null &&
        widget.end != null &&
        c.value.isPlaying &&
        c.value.position >= _end(c) &&
        !_stopping) {
      _stopping = true;
      c.pause().whenComplete(() => _stopping = false);
    }
    if (mounted) setState(() {}); // refresh progress bar
  }

  Duration _end(VideoPlayback c) {
    final end = widget.end;
    return end != null && end < c.value.duration ? end : c.value.duration;
  }

  Future<void> _togglePlay() async {
    final c = _ctrl;
    if (c == null) return;
    HapticFeedback.lightImpact();
    if (c.value.isPlaying) {
      c.pause();
    } else {
      // Restart from start if we're at the end.
      if (c.value.position >= _end(c) || c.value.position < widget.start) {
        await c.seekTo(widget.start);
      }
      if (mounted) await c.play();
    }
    _wake();
  }

  void _toggleMute() {
    final c = _ctrl;
    if (c == null) return;
    HapticFeedback.selectionClick();
    setState(() {
      _muted = !_muted;
      c.setVolume(_muted ? 0 : 1);
    });
    _fullscreenMute.value = _muted;
    widget.onMutedChanged?.call(_muted);
  }

  Future<void> _showFullscreen(VideoPlayback controller) async {
    if (_fullscreen) return;
    final navigator = Navigator.of(context, rootNavigator: true);
    _fullscreenMute.value = _muted;
    _fullscreenChrome.value = true;
    setState(() => _fullscreen = true);
    try {
      final closed = navigator.push<void>(
        PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (context, _, __) => Scaffold(
            backgroundColor: Colors.black,
            body: SizedBox.expand(
              child: SafeArea(
                child: ListenableBuilder(
                  listenable: Listenable.merge([
                    _fullscreenMute,
                    _fullscreenChrome,
                    controller,
                  ]),
                  builder: (context, _) => _player(
                    context,
                    controller,
                    fullscreen: true,
                    muted: _fullscreenMute.value,
                    chrome: _fullscreenChrome.value,
                    onTapOutside: () {
                      _fullscreenChrome.value = !_fullscreenChrome.value;
                      if (_fullscreenChrome.value) _wake();
                    },
                    onFullscreen: navigator.pop,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await setFullscreenVideoOrientation(
        landscape: controller.value.aspectRatio > 1,
      );
      await closed;
    } finally {
      await lockAppToPortrait();
      if (mounted) setState(() => _fullscreen = false);
    }
  }

  void _seekFraction(double f) {
    final c = _ctrl;
    if (c == null) return;
    final d = _end(c) - widget.start;
    c.seekTo(
      widget.start +
          Duration(microseconds: (d.inMicroseconds * f.clamp(0, 1)).round()),
    );
  }

  @override
  void dispose() {
    final c = _ctrl;
    if (c != null) {
      c.removeListener(_onTick);
      c.close();
    }
    _idle?.cancel();
    _unpublish(widget.controls);
    _fullscreenMute.dispose();
    _fullscreenChrome.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_fullscreen) return const SizedBox.expand();
    final poster = widget.poster;
    if (_initialising) {
      return poster ?? const _PlayerLoading();
    }
    final c = _ctrl;
    if (!_ready || c == null || c.value.hasError) {
      final l = AppLocalizations.of(context);
      return _PlayerError(
        message: _fileReadFailed
            ? l.videoPlaybackReadFailed
            : l.videoPlaybackDecodeFailed,
      );
    }

    if (widget.canvas case final canvas?) {
      final l = AppLocalizations.of(context);
      final playing = c.value.isPlaying;
      return Column(
        children: [
          Expanded(
            child: canvas(IgnorePointer(key: _surfaceKey, child: c.surface())),
          ),
          Row(
            textDirection: TextDirection.ltr,
            children: [
              IconButton(
                tooltip: playing ? l.playbackPause : l.playbackPlay,
                onPressed: _togglePlay,
                color: Colors.white,
                icon: Icon(
                  playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                ),
              ),
              Expanded(
                child: VideoPlaybackBar(
                  playback: c,
                  start: widget.start,
                  end: _end(c),
                  onSeek: _seekFraction,
                ),
              ),
            ],
          ),
        ],
      );
    }

    final player = _player(
      context,
      c,
      fullscreen: false,
      muted: _muted,
      chrome: widget.onTap == null || widget.controlsVisible,
      onTapOutside: widget.onTap,
      onFullscreen: widget.allowFullscreen ? () => _showFullscreen(c) : null,
    );
    if (poster == null) return player;
    return Stack(
      alignment: Alignment.center,
      children: [
        Positioned.fill(child: IgnorePointer(child: poster)),
        player,
      ],
    );
  }

  Widget _player(
    BuildContext context,
    VideoPlayback c, {
    required bool fullscreen,
    required bool muted,
    required bool chrome,
    VoidCallback? onTapOutside,
    VoidCallback? onFullscreen,
  }) {
    final playing = c.value.isPlaying;
    // Without a host for outside taps, the button shows only while paused
    // and the whole frame plays and pauses.
    final showButton = onTapOutside == null
        ? !playing
        : chrome && !(playing && _buttonIdle);
    final ownTimeline =
        fullscreen || (widget.inlineTimeline && widget.controls == null);
    Widget fade(bool visible, Widget child) => IgnorePointer(
      ignoring: !visible,
      child: AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: AppDuration.fast,
        child: child,
      ),
    );
    final l = AppLocalizations.of(context);
    return Semantics(
      // Without a host, the whole frame is the pause button while it plays.
      label: onTapOutside == null && playing ? l.playbackPause : null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTapOutside ?? _togglePlay,
        child: Stack(
          alignment: Alignment.center,
          children: [
            // As wide as its place, not as a portrait video: the timeline
            // spans the preview.
            const SizedBox(width: double.infinity),
            // Video frame (centred and scaled to fit).
            _VideoFrame(
              controller: c,
              crop: widget.crop ?? const Rect.fromLTRB(0, 0, 1, 1),
              surfaceKey: _surfaceKey,
            ),

            fade(
              showButton,
              Semantics(
                label: playing ? l.playbackPause : l.playbackPlay,
                button: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _togglePlay,
                  child: _PlayOverlay(playing: playing),
                ),
              ),
            ),

            // Mute toggle in top-end corner, when the host has none.
            if (widget.muted == null || fullscreen)
              PositionedDirectional(
                top: 16,
                end: 16,
                child: SafeArea(
                  child: fade(
                    chrome,
                    _MuteButton(muted: muted, onTap: _toggleMute),
                  ),
                ),
              ),

            if (ownTimeline)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: fade(
                  chrome,
                  VideoPlaybackBar(
                    playback: c,
                    start: widget.start,
                    end: _end(c),
                    onSeek: _seekFraction,
                    onFullscreen: onFullscreen,
                    fullscreen: fullscreen,
                    padding: const EdgeInsets.only(bottom: 16),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// What a host needs to draw a player's timeline itself.
class VideoControls {
  VideoControls._({
    required this._owner,
    required this.playback,
    required this.start,
    required this.end,
    required this.seek,
    this.fullscreen,
  });

  final Object _owner;
  final VideoPlayback playback;
  final Duration start;
  final Duration Function() end;
  final ValueChanged<double> seek;
  final VoidCallback? fullscreen;
}

/// The host's end of [AssetVideoPlayer.controls]. A player may clear it
/// after the host is gone; that is ignored.
class VideoControlsSlot extends ValueNotifier<VideoControls?> {
  VideoControlsSlot() : super(null);
  bool _disposed = false;

  @override
  set value(VideoControls? next) {
    if (!_disposed) super.value = next;
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class _VideoFrame extends StatelessWidget {
  const _VideoFrame({
    required this.controller,
    required this.crop,
    required this.surfaceKey,
  });

  final VideoPlayback controller;
  final Rect crop;
  final GlobalKey surfaceKey;

  @override
  Widget build(BuildContext context) => AspectRatio(
    aspectRatio: controller.value.aspectRatio * crop.width / crop.height,
    child: LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth / crop.width;
        final height = constraints.maxHeight / crop.height;
        return ClipRect(
          child: Stack(
            children: [
              Positioned(
                left: -crop.left * width,
                top: -crop.top * height,
                width: width,
                height: height,
                child: IgnorePointer(
                  key: surfaceKey,
                  child: controller.surface(),
                ),
              ),
            ],
          ),
        );
      },
    ),
  );
}

class _PlayerLoading extends StatelessWidget {
  const _PlayerLoading();
  @override
  Widget build(BuildContext context) => const SizedBox(
    width: 80,
    height: 80,
    child: CircularProgressIndicator(strokeWidth: 2.4, color: Colors.white),
  );
}

class _PlayerError extends StatelessWidget {
  const _PlayerError({required this.message});
  final String message;
  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(AppRadius.md),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.error_outline_rounded, color: hc.dangerColor),
          const SizedBox(width: AppSpacing.s2),
          Flexible(
            child: Text(message, style: const TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }
}

class _PlayOverlay extends StatelessWidget {
  const _PlayOverlay({required this.playing});
  final bool playing;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 80,
      height: 80,
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.5),
        shape: BoxShape.circle,
      ),
      alignment: Alignment.center,
      child: Icon(
        playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
        color: Colors.white,
        size: 44,
      ),
    );
  }
}

class _MuteButton extends StatelessWidget {
  const _MuteButton({required this.muted, required this.onTap});
  final bool muted;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return Semantics(
      label: muted ? l.videoUnmute : l.videoMute,
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.5),
            shape: BoxShape.circle,
          ),
          alignment: Alignment.center,
          child: Icon(
            muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
            color: Colors.white,
            size: 22,
          ),
        ),
      ),
    );
  }
}

/// Elapsed time, the seek bar, total time and the fullscreen button.
/// Always left to right, as video timelines are in every language.
class VideoPlaybackBar extends StatelessWidget {
  const VideoPlaybackBar({
    required this.playback,
    required this.start,
    required this.end,
    required this.onSeek,
    this.onFullscreen,
    this.fullscreen = false,
    this.padding = EdgeInsets.zero,
    super.key,
  });
  final VideoPlayback playback;
  final Duration start;
  final Duration end;
  final ValueChanged<double> onSeek;
  final VoidCallback? onFullscreen;

  /// Shows the exit icon instead of the enter one.
  final bool fullscreen;
  final EdgeInsetsGeometry padding;

  static const _time = TextStyle(
    color: Colors.white,
    fontSize: 11,
    fontFeatures: [FontFeature.tabularFigures()],
    shadows: [Shadow(blurRadius: 4, color: Colors.black54)],
  );

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return ListenableBuilder(
      listenable: playback,
      builder: (context, _) {
        final length = end - start;
        final elapsed = playback.value.position - start;
        final fraction = length <= Duration.zero
            ? 0.0
            : elapsed.inMicroseconds / length.inMicroseconds;
        return Directionality(
          textDirection: TextDirection.ltr,
          child: Padding(
            padding: padding,
            child: Row(
              children: [
                const SizedBox(width: 16),
                Text(
                  _format(
                    elapsed.isNegative
                        ? Duration.zero
                        : (elapsed > length ? length : elapsed),
                  ),
                  style: _time,
                ),
                Expanded(
                  child: _SeekBar(
                    fraction: fraction.clamp(0.0, 1.0),
                    onSeek: onSeek,
                    length: length,
                  ),
                ),
                Text(
                  _format(length.isNegative ? Duration.zero : length),
                  style: _time,
                ),
                if (onFullscreen != null)
                  IconButton(
                    tooltip: fullscreen
                        ? l.videoExitFullscreen
                        : l.videoFullscreen,
                    onPressed: onFullscreen,
                    color: Colors.white,
                    iconSize: 22,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 44,
                      height: 44,
                    ),
                    icon: Icon(
                      fullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
                    ),
                  )
                else
                  const SizedBox(width: 16),
              ],
            ),
          ),
        );
      },
    );
  }

  static String _format(Duration d) {
    final m = d.inMinutes;
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }
}

/// A thin bar with a tall touch area; taps and drags seek within it.
class _SeekBar extends StatelessWidget {
  const _SeekBar({
    required this.fraction,
    required this.onSeek,
    required this.length,
  });
  final double fraction;
  final Duration length;
  final ValueChanged<double> onSeek;

  @override
  Widget build(BuildContext context) {
    void seek(Offset local) {
      final box = context.findRenderObject() as RenderBox?;
      if (box == null || box.size.width <= 0) return;
      onSeek(local.dx / box.size.width);
    }

    // A screen reader's swipe up or down moves a tenth, as on a slider.
    final up = min(1.0, fraction + .1), down = max(0.0, fraction - .1);
    String at(double f) => VideoPlaybackBar._format(
      length <= Duration.zero ? Duration.zero : length * f,
    );
    return Semantics(
      slider: true,
      label: AppLocalizations.of(context).playbackPosition,
      value: at(fraction),
      increasedValue: at(up),
      decreasedValue: at(down),
      onIncrease: () => onSeek(up),
      onDecrease: () => onSeek(down),
      child: GestureDetector(
        excludeFromSemantics: true,
        behavior: HitTestBehavior.opaque,
        onTapDown: (d) => seek(d.localPosition),
        onHorizontalDragUpdate: (d) => seek(d.localPosition),
        child: SizedBox(
          height: 44,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Stack(
              alignment: Alignment.centerLeft,
              children: [
                Container(
                  height: 3,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.3),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                FractionallySizedBox(
                  widthFactor: fraction,
                  child: Container(
                    height: 3,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

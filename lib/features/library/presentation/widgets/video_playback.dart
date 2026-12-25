import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:video_player/video_player.dart';

abstract class VideoPlayback extends ValueNotifier<VideoPlayerValue> {
  VideoPlayback(super.value);

  /// Replaces the platform player in widget tests.
  @visibleForTesting
  static Future<VideoPlayback> Function(File file)? debugOpen;

  /// [together] asks for a player that [playTogether] can start on a shared
  /// clock; on iOS that is the native player even for a centered aperture.
  ///
  /// [mixAudio] is for a muted player beside another one. On Android a player
  /// otherwise takes the audio focus as it starts, and the system pauses
  /// whichever held it, muted or not (UI-39). The plugin keeps this choice in
  /// one shared place and reads it when a player is created, so await one
  /// `open` before the next when their values differ.
  static Future<VideoPlayback> open(
    File file, {
    bool together = false,
    bool mixAudio = false,
  }) async {
    final override = debugOpen;
    if (override != null) return override(file);
    if (Platform.isIOS) {
      final aperture = await _AperturePlayback.open(file, always: together);
      if (aperture != null) return aperture;
    }
    final controller = VideoPlayerController.file(
      file,
      viewType: Platform.isIOS
          ? VideoViewType.platformView
          : VideoViewType.textureView,
      videoPlayerOptions: Platform.isIOS
          ? null
          : VideoPlayerOptions(mixWithOthers: mixAudio),
    );
    try {
      await controller.initialize();
      await controller.setLooping(false);
      return _PluginPlayback(controller);
    } catch (_) {
      // Do not await dispose() unconditionally: if createWithOptions throws,
      // VideoPlayerController's internal completer never completes (deadlock).
      unawaited(controller.dispose().catchError((Object _) {}));
      rethrow;
    }
  }

  /// Starts [players] at the same instant when the platform allows it;
  /// otherwise starts them back to back and leaves the rest to [setSpeed].
  static Future<void> playTogether(List<VideoPlayback> players) async {
    if (players.length > 1 && players.every((p) => p is _AperturePlayback)) {
      await _AperturePlayback.playTogether(players.cast());
      return;
    }
    await Future.wait([for (final p in players) p.play()]);
  }

  /// Reads the position from the player now, not the last polled sample.
  Future<Duration> currentPosition() async => value.position;

  /// Whether [setSpeed] can close a small offset while playing. AVPlayer
  /// falls about 60 ms behind at every rate change, and there [playTogether]
  /// already keeps the players on one clock (UI-71).
  bool get canSteer => true;

  /// Changes the rate of a running player without pausing or seeking.
  Future<void> setSpeed(double speed) async {}

  Duration? _seekTarget;

  /// Shows [position] at once and holds it until [seek] is done: AVPlayer
  /// takes 280–340 ms to land on a frame of a 4K video, and a bar that waits
  /// for it answers a tap that late (AUD-52). The newest seek decides.
  @protected
  Future<void> holdWhile(
    Duration position,
    Future<void> Function() seek,
  ) async {
    final target = position > value.duration ? value.duration : position;
    _seekTarget = target;
    show(value);
    try {
      await seek();
    } finally {
      if (identical(_seekTarget, target)) _seekTarget = null;
    }
  }

  /// The player's own [now], under the position a running seek holds.
  @protected
  void show(VideoPlayerValue now) =>
      value = _seekTarget == null ? now : now.copyWith(position: _seekTarget);

  Widget surface();
  Future<void> play();
  Future<void> pause();
  Future<void> seekTo(Duration position);
  Future<void> setVolume(double volume);
  Future<void> close();
}

class _PluginPlayback extends VideoPlayback {
  _PluginPlayback(this.controller) : super(controller.value) {
    controller.addListener(_update);
  }
  final VideoPlayerController controller;
  bool _closed = false;

  void _update() => show(controller.value);

  @override
  Widget surface() => VideoPlayer(controller);
  @override
  Future<void> play() => controller.play();
  @override
  Future<void> pause() => controller.pause();
  @override
  Future<void> seekTo(Duration position) async {
    if (_closed) return;
    // The plugin seeks in whole milliseconds, rounded down. AVPlayer shows
    // the frame at that time, the one before when a frame starts within the
    // millisecond; ExoPlayer shows the first frame from it on.
    final at = Platform.isIOS
        ? Duration(milliseconds: (position.inMicroseconds + 999) ~/ 1000)
        : position;
    await holdWhile(position, () => controller.seekTo(at));
  }

  @override
  Future<void> setVolume(double volume) => controller.setVolume(volume);
  @override
  Future<Duration> currentPosition() async =>
      await controller.position ?? controller.value.position;
  @override
  Future<void> setSpeed(double speed) => controller.setPlaybackSpeed(speed);
  @override
  Future<void> close() async {
    _closed = true;
    controller.removeListener(_update);
    dispose();
    await controller.dispose();
  }
}

class _AperturePlayback extends VideoPlayback {
  _AperturePlayback(this.id, super.value) {
    _startPolling();
  }

  static const _viewType = 'hayn/video_aperture';
  static const _channel = MethodChannel(_viewType);
  final String id;
  Timer? _timer;
  bool _closed = false;
  bool _reading = false;

  static Future<_AperturePlayback?> open(
    File file, {
    bool always = false,
  }) async {
    final data = await _channel.invokeMapMethod<String, Object?>('prepare', {
      'path': file.path,
      'always': always,
    });
    if (data == null) return null;
    return _AperturePlayback(
      data['id']! as String,
      VideoPlayerValue(
        duration: Duration(microseconds: data['durationUs']! as int),
        size: Size(
          (data['width']! as num).toDouble(),
          (data['height']! as num).toDouble(),
        ),
        isInitialized: true,
      ),
    );
  }

  @override
  Widget surface() => UiKitView(
    viewType: _viewType,
    creationParams: id,
    creationParamsCodec: const StandardMessageCodec(),
  );

  void _startPolling() {
    _timer ??= Timer.periodic(
      const Duration(milliseconds: 200),
      (_) => unawaited(_readState()),
    );
  }

  void _stopPolling() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _readState() async {
    if (_closed || _reading) return;
    _reading = true;
    try {
      final state = await _channel.invokeMapMethod<String, Object?>('state', {
        'id': id,
      });
      if (_closed || state == null) return;
      if (state['failed'] == true) {
        value = value.copyWith(errorDescription: 'video-playback');
        _stopPolling();
        return;
      }
      final playing = state['playing'] == true;
      final position = Duration(microseconds: state['us']! as int);
      show(value.copyWith(position: position, isPlaying: playing));
      if (!playing && state['ready'] == true) _stopPolling();
    } on PlatformException {
      if (!_closed) {
        value = value.copyWith(errorDescription: 'video-playback');
        _stopPolling();
      }
    } finally {
      _reading = false;
    }
  }

  Future<void> _send(String method, [Map<String, Object?>? args]) =>
      _channel.invokeMethod<void>(method, {'id': id, ...?args});

  @override
  Future<void> play() async {
    await _send('play');
    if (_closed) return;
    value = value.copyWith(isPlaying: true);
    _startPolling();
  }

  static Future<void> playTogether(List<_AperturePlayback> players) async {
    await _channel.invokeMethod<void>('playTogether', {
      'ids': [for (final p in players) p.id],
    });
    for (final p in players) {
      if (p._closed) continue;
      p.value = p.value.copyWith(isPlaying: true);
      p._startPolling();
    }
  }

  @override
  Future<Duration> currentPosition() async {
    final state = await _channel.invokeMapMethod<String, Object?>('state', {
      'id': id,
    });
    final us = state?['us'];
    return us is int ? Duration(microseconds: us) : value.position;
  }

  @override
  bool get canSteer => false;

  @override
  Future<void> pause() async {
    await _send('pause');
    if (_closed) return;
    value = value.copyWith(isPlaying: false);
    await _readState();
  }

  @override
  Future<void> seekTo(Duration position) async {
    if (_closed) return;
    await holdWhile(
      position,
      // A frame's time rounded to a microsecond can come before the frame.
      () => _send('seek', {
        'us': position == Duration.zero ? 0 : position.inMicroseconds + 1,
      }),
    );
    await _readState();
  }

  @override
  Future<void> setVolume(double volume) => _send('volume', {'volume': volume});

  @override
  Future<void> close() async {
    _closed = true;
    _stopPolling();
    dispose();
    await _send('dispose');
  }
}

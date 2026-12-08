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

  static Future<VideoPlayback> open(File file) async {
    final override = debugOpen;
    if (override != null) return override(file);
    if (Platform.isIOS) {
      final aperture = await _AperturePlayback.open(file);
      if (aperture != null) return aperture;
    }
    final controller = VideoPlayerController.file(
      file,
      viewType: Platform.isIOS
          ? VideoViewType.platformView
          : VideoViewType.textureView,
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

  void _update() => value = controller.value;

  @override
  Widget surface() => VideoPlayer(controller);
  @override
  Future<void> play() => controller.play();
  @override
  Future<void> pause() => controller.pause();
  @override
  Future<void> seekTo(Duration position) => controller.seekTo(position);
  @override
  Future<void> setVolume(double volume) => controller.setVolume(volume);
  @override
  Future<void> close() async {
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

  static Future<_AperturePlayback?> open(File file) async {
    final data = await _channel.invokeMapMethod<String, Object?>('prepare', {
      'path': file.path,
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
      value = value.copyWith(position: position, isPlaying: playing);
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

  @override
  Future<void> pause() async {
    await _send('pause');
    if (_closed) return;
    value = value.copyWith(isPlaying: false);
    await _readState();
  }

  @override
  Future<void> seekTo(Duration position) async {
    await _send('seek', {'us': position.inMicroseconds});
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

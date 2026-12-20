import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:photo_manager/photo_manager.dart';

import '../../image_ops/data/current_asset_bytes.dart';
import '../../video_ops/data/ffmpeg_runner.dart';
import '../../video_ops/data/frame_times.dart';
import '../../video_ops/data/video_source.dart';
import 'image_sequence.dart';

class StillFrameSource {
  StillFrameSource._({
    this.video,
    this._times = const [],
    this.bytes,
    this._decodeEdge,
    ui.Codec? codec,
  }) : _imageFrameCount = codec?.frameCount,
       _codec = codec;

  final File? video;
  List<int> _times;
  List<int> get times => _times;
  final Uint8List? bytes;
  final int? _decodeEdge;
  final int? _imageFrameCount;
  ui.Codec? _codec;
  int _next = 0;
  FfmpegRun? _reading;
  FfmpegRun? _indexing;
  bool _disposed = false;
  Future<void>? _closing;

  /// Index and reads under way: the video stays until each ends (REV-05).
  final _busy = <Future<void>>{};

  int get count => _imageFrameCount ?? times.length;

  static Future<StillFrameSource> open(
    AssetEntity asset, {
    int? previewEdge,
    int? videoRevision,
    bool deferVideoIndex = false,
    List<int>? videoTimestampsUs,
  }) async {
    if (asset.type == AssetType.video) {
      final video = await VideoSource.current(asset, revision: videoRevision);
      try {
        final source = StillFrameSource._(
          video: video,
          times: videoTimestampsUs ?? const [],
        );
        if (!deferVideoIndex && source.times.isEmpty) await source.indexVideo();
        return source;
      } catch (_) {
        await VideoSource.release(video);
        rethrow;
      }
    }
    final bytes = await CurrentAssetBytes.read(asset);
    if (bytes == null || !isAnimationContainer(bytes)) {
      throw const FormatException('Missing animation');
    }
    await requireSdrSequence(bytes);
    final codec = await openImageSequence(bytes, maxEdge: previewEdge);
    if (codec.frameCount < 2) {
      codec.dispose();
      throw const FormatException('Image does not contain a sequence');
    }
    return StillFrameSource._(
      bytes: bytes,
      codec: codec,
      decodeEdge: previewEdge,
    );
  }

  Future<void> indexVideo() => _using(_indexVideo);

  Future<void> _indexVideo() async {
    final file = video;
    if (file == null || _disposed) return;
    // From the sample tables; FFprobe decodes every frame where they do not
    // settle it, cancelled with the screen (T1).
    final List<int> times;
    try {
      final fromTables = await VideoFrameTimes.fromTables(file.path);
      // Closed while the tables were read: no FFprobe session to start.
      if (fromTables == null && _disposed) return;
      times =
          fromTables ??
          await FfmpegRunner.stillFrameTimes(
            file.path,
            onStarted: (run) {
              _indexing = run;
              if (_disposed) unawaited(run.cancel());
            },
          );
    } finally {
      _indexing = null;
    }
    if (times.isEmpty) throw const FormatException('Missing video timestamps');
    if (!_disposed) _times = times;
  }

  /// Return PNG for one displayed frame. Calls are serialized by the owner.
  Future<Uint8List> read(int index, {int? previewEdge}) =>
      _using(() => _read(index, previewEdge));

  Future<Uint8List> _read(int index, int? previewEdge) async {
    if (_disposed || index < 0 || index >= count) {
      throw RangeError.range(index, 0, count - 1, 'index');
    }
    final file = video;
    if (file != null) return _videoFrame(file, index, previewEdge);
    if (index < _next) {
      final old = _codec!;
      _codec = null;
      old.dispose();
      _codec = await openImageSequence(bytes!, maxEdge: _decodeEdge);
      _next = 0;
    }
    while (_next <= index) {
      final frame = await _codec!.getNextFrame();
      try {
        if (_next++ != index) continue;
        final bytes = await frame.image.toByteData(
          format: ui.ImageByteFormat.png,
        );
        if (bytes != null) {
          return bytes.buffer.asUint8List(
            bytes.offsetInBytes,
            bytes.lengthInBytes,
          );
        }
      } finally {
        frame.image.dispose();
      }
    }
    throw const FormatException('Missing frame pixels');
  }

  Future<Uint8List> _videoFrame(File file, int index, int? previewEdge) async {
    try {
      return await FfmpegRunner.videoStill(
        file.path,
        timestampUs: math.max(0, times[index] - 1),
        maxEdge: previewEdge,
        onStarted: (run) async {
          _reading = run;
          if (_disposed) await run.cancel();
        },
      );
    } finally {
      _reading = null;
    }
  }

  Future<void> cancel() async {
    _disposed = true;
    await Future.wait([?_reading?.cancel(), ?_indexing?.cancel()]);
  }

  /// Runs [work] while the video and codec are kept: [close] waits for it.
  Future<T> _using<T>(Future<T> Function() work) {
    final result = work();
    final settled = result.then<void>((_) {}, onError: (_) {});
    _busy.add(settled);
    unawaited(settled.whenComplete(() => _busy.remove(settled)));
    return result;
  }

  /// Stops what runs, waits for it, then lets the video go; once, however
  /// often it is called (the task closes in run and in cleanup).
  Future<void> close() => _closing ??= () async {
    await cancel();
    await Future.wait([..._busy]);
    _codec?.dispose();
    _codec = null;
    await VideoSource.release(video);
  }();
}

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../image_ops/data/current_asset_bytes.dart';
import '../../video_ops/data/ffmpeg_runner.dart';
import '../../video_ops/data/video_source.dart';
import 'image_sequence.dart';

class StillFrameSource {
  StillFrameSource._({
    this.video,
    this.times = const [],
    this.bytes,
    ui.Codec? codec,
  }) : _codec = codec;

  final File? video;
  final List<int> times;
  final Uint8List? bytes;
  ui.Codec? _codec;
  int _next = 0;
  FfmpegRun? _reading;
  bool _disposed = false;

  int get count => _codec?.frameCount ?? times.length;

  static Future<StillFrameSource> open(
    AssetEntity asset, {
    int? previewEdge,
    int? videoTimestampUs,
    int? videoRevision,
  }) async {
    if (asset.type == AssetType.video) {
      final video = await VideoSource.current(asset, revision: videoRevision);
      try {
        final times = videoTimestampUs == null
            ? await FfmpegRunner.stillFrameTimes(video.path)
            : [videoTimestampUs];
        if (times.isEmpty)
          throw const FormatException('Missing video timestamps');
        return StillFrameSource._(video: video, times: times);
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
    return StillFrameSource._(bytes: bytes, codec: codec);
  }

  /// Return PNG for one displayed frame. Calls are serialized by the owner.
  Future<Uint8List> read(int index, {int? previewEdge}) async {
    if (_disposed || index < 0 || index >= count) {
      throw RangeError.range(index, 0, count - 1, 'index');
    }
    final file = video;
    if (file != null) return _videoFrame(file, index, previewEdge);
    if (index < _next) {
      final old = _codec!;
      _codec = null;
      old.dispose();
      _codec = await openImageSequence(bytes!, maxEdge: previewEdge);
      _next = 0;
    }
    while (_next <= index) {
      final frame = await _codec!.getNextFrame();
      try {
        if (_next++ != index) continue;
        final bytes = await frame.image.toByteData(
          format: ui.ImageByteFormat.png,
        );
        if (bytes != null)
          return bytes.buffer.asUint8List(
            bytes.offsetInBytes,
            bytes.lengthInBytes,
          );
      } finally {
        frame.image.dispose();
      }
    }
    throw const FormatException('Missing frame pixels');
  }

  Future<Uint8List> _videoFrame(File file, int index, int? previewEdge) async {
    final dir = await (await getTemporaryDirectory()).createTemp(
      'still-frame-',
    );
    final output = File('${dir.path}/frame.png');
    try {
      final seconds = math.max(0, times[index] - 1) / 1000000;
      final run = _reading = await FfmpegRunner.run([
        '-ss',
        seconds.toStringAsFixed(6),
        '-i',
        file.path,
        '-map',
        '0:V:0',
        if (previewEdge != null) ...[
          '-vf',
          "scale='min(iw,$previewEdge)':'min(ih,$previewEdge)':force_original_aspect_ratio=decrease",
        ],
        '-frames:v',
        '1',
        output.path,
      ]);
      if (_disposed) await run.cancel();
      if (!await run.success)
        throw const FormatException('Could not decode video frame');
      return await output.readAsBytes();
    } finally {
      _reading = null;
      await dir.delete(recursive: true);
    }
  }

  Future<void> cancel() async {
    _disposed = true;
    await _reading?.cancel();
  }

  Future<void> close() async {
    await cancel();
    _codec?.dispose();
    await VideoSource.release(video);
  }
}

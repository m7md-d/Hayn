import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../core/darklib/darklib.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
import '../../../src/rust/api/video.dart' as rust;
import '../../image_ops/data/gallery_saver.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Video compression (docs/19 «واجهة الضغط», docs/27 §5). DarkVid plans the
// numbers (size, frame rate, bit rate, HDR); the platform's hardware encoder
// runs them (Media3 Transformer on Android, AVAssetWriter on iOS, channel
// `hayn/video`). The result is a new video, read back before it is saved.
// ─────────────────────────────────────────────────────────────────────────────

/// The platform encoder channel.
abstract final class VideoEncoderChannel {
  static const channel = MethodChannel('hayn/video');
  static rust.VideoEncoders? _cached;

  /// Hardware encoders on this device (cached: they do not change).
  static Future<rust.VideoEncoders> encoders() async {
    final hit = _cached;
    if (hit != null) return hit;
    final m = await channel.invokeMapMethod<String, bool>('encoders') ?? {};
    return _cached = rust.VideoEncoders(
      hevc: m['hevc'] ?? false,
      avc: m['avc'] ?? false,
      hevc10Bit: m['hevc10bit'] ?? false,
    );
  }
}

class VideoCompressTask extends MediaTask {
  VideoCompressTask({required this.assetId, required this.request})
    : id = 'vcomp-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';

  final String assetId;
  final rust.VideoCompressRequest request;

  @override
  final String id;

  @override
  TaskType get type => TaskType.compress;

  @override
  String? get sourceAssetId => assetId;

  bool _cancelled = false;
  String? _outPath;

  /// What the encoder reported, for diagnostics and tests.
  Map<String, Object?>? encoderReport;
  rust.VideoCompressPlan? plan;

  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: 0, phase: 'prepare');
    if (!await DarkLibCore.ensureReady()) {
      throw StateError('DarkLib unavailable');
    }
    final entity = await AssetEntity.fromId(assetId);
    final input = await entity?.file;
    if (_cancelled) return;
    if (entity == null || input == null) {
      throw StateError('Video input unavailable');
    }
    final encoders = await VideoEncoderChannel.encoders();
    final plan = this.plan = await rust.videoCompressPlan(
      path: input.path,
      encoders: encoders,
      request: request,
    );
    final source = await rust.videoFacts(path: input.path);

    // Android's Transformer writes MP4; iOS keeps a MOV a MOV.
    final ext =
        Platform.isIOS && p.extension(input.path).toLowerCase() == '.mov'
        ? '.mov'
        : '.mp4';
    final dir = await getTemporaryDirectory();
    final out = p.join(
      dir.path,
      'vcomp_${DateTime.now().microsecondsSinceEpoch}$ext',
    );
    _outPath = out;
    final scaled = plan.width != source.width || plan.height != source.height;
    final reducedFps = (plan.fps - source.fps).abs() > 0.5;

    Map<String, Object?>? report;
    Object? failure;
    var done = false;
    Future<void> encode() async {
      try {
        report = await VideoEncoderChannel.channel
            .invokeMapMethod<String, Object?>('compress', {
              'id': id,
              'input': input.path,
              'output': out,
              'hevc': request.codec == rust.VideoCodec.hevc,
              'bitrate': plan.videoBitrate.toInt(),
              // Android scales by the short side; iOS takes the size.
              'shortSide': scaled
                  ? (plan.width < plan.height ? plan.width : plan.height)
                  : 0,
              'width': plan.width,
              'height': plan.height,
              'fps': reducedFps ? plan.fps.round() : 0,
              'keepHdr': plan.hdr,
              // 0 copies the audio; otherwise AAC at this rate.
              'audioBitrate': plan.copyAudio ? 0 : plan.audioBitrate.toInt(),
            });
      } catch (e) {
        failure = e;
      } finally {
        done = true;
      }
    }

    unawaited(encode());
    while (!done) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      if (done) break;
      final p = await VideoEncoderChannel.channel.invokeMethod<double>(
        'progress',
        {'id': id},
      );
      if (p != null && p >= 0) {
        yield TaskProgress(progress: 0.02 + 0.88 * p, phase: 'process');
      }
    }
    if (_cancelled) return;
    if (report == null) throw StateError('Video compression failed: $failure');
    encoderReport = report;

    // Read it back: it must open at the planned size and last as long.
    final check = await rust.videoFacts(path: out);
    if ((check.width - plan.width).abs() > 2 ||
        (check.height - plan.height).abs() > 2) {
      throw StateError(
        'Compressed video has the wrong size: '
        '${check.width}x${check.height}, planned ${plan.width}x${plan.height}',
      );
    }
    final slack = 2 * (source.frameUs > 0 ? source.frameUs : 40000) + 50000;
    if ((check.durationUs - source.durationUs).abs() > slack) {
      throw StateError('Compressed video has the wrong duration');
    }

    yield const TaskProgress(progress: 0.92, phase: 'save');
    final at = await entity.latlngAsync();
    final title = await entity.titleAsync;
    final name = p.basenameWithoutExtension(title.isNotEmpty ? title : 'video');
    final saved = await GallerySaver.saveVideo(
      File(out),
      filename: '${name}_compressed$ext',
      creationDate: entity.createDateTime,
      latitude: at?.latitude,
      longitude: at?.longitude,
    );
    if (saved != null) outputAssetIds.add(saved.id);
    if (_cancelled) return;
    if (saved == null) throw StateError('Video result could not be saved');
    yield const TaskProgress(progress: 1, phase: 'done');
    yield const TaskSucceeded();
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    await VideoEncoderChannel.channel.invokeMethod<void>('cancel', {'id': id});
  }

  @override
  Future<void> cleanup() async {
    final path = _outPath;
    if (path == null) return;
    final f = File(path);
    if (await f.exists()) await f.delete();
  }
}

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Uint64List;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../core/darklib/darklib.dart';
import '../../../core/isolates/media_task.dart' show TaskType;
import '../../../core/isolates/task_progress.dart';
import '../../../src/rust/api/video.dart' as rust;
import '../../image_ops/data/gallery_saver.dart';
import 'video_failure.dart';
import 'video_selection.dart';
import 'video_source.dart';
import 'video_task.dart';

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

class VideoCompressTask extends VideoTask {
  VideoCompressTask({
    required this.assetId,
    required rust.VideoCompressRequest request,
    this.selection = const VideoSelection(),
    this.sourceRevision,
    this.stagedInput,
  }) : _request = request,
       isUpscale = false,
       saveOriginal = false;

  VideoCompressTask.crop({
    required this.assetId,
    required this.selection,
    this.saveOriginal = false,
    this.sourceRevision,
    this.stagedInput,
  }) : _request = null,
       isUpscale = false;

  VideoCompressTask.upscale({
    required this.assetId,
    this.selection = const VideoSelection(),
    this.sourceRevision,
    this.stagedInput,
  }) : _request = null,
       isUpscale = true,
       saveOriginal = false;

  final String assetId;
  final bool isUpscale;
  final rust.VideoCompressRequest? _request;
  final VideoSelection selection;
  final bool saveOriginal;
  final int? sourceRevision;
  final File? stagedInput;

  static String _codecName(rust.VideoCodec codec) =>
      codec == rust.VideoCodec.hevc ? 'HEVC' : 'H.264';

  String? get requestedCodec =>
      _request == null ? null : _codecName(_request.codec);

  @override
  final String id =
      'vcomp-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';

  @override
  TaskType get type => isUpscale
      ? TaskType.upscale
      : _request == null
      ? TaskType.crop
      : TaskType.compress;

  @override
  String? get sourceAssetId => assetId;

  bool _cancelled = false;
  String? _outPath;
  File? _leasedInput;

  /// What the encoder reported, for diagnostics and tests.
  Map<String, Object?>? encoderReport;
  rust.VideoCompressPlan? plan;

  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: 0, phase: 'prepare');
    if (!await DarkLibCore.ensureReady()) {
      throw VideoFailure.engineUnavailable;
    }
    final entity = await AssetEntity.fromId(assetId);
    if (entity == null) throw VideoFailure.missing;
    final revision =
        sourceRevision ??
        (saveOriginal ? await VideoSource.revision(entity) : null);
    if (saveOriginal &&
        (revision == null || !await VideoSource.canSave(entity))) {
      throw VideoFailure.saveFailed;
    }
    final input =
        stagedInput ??
        (_leasedInput = await VideoSource.current(entity, revision: revision));
    if (stagedInput != null) {
      await VideoSource.verifyRevision(entity, revision);
    }
    if (_cancelled) return;
    final source = await rust.videoFacts(path: input.path);
    sourceMedia = VideoTaskMedia.fromFile(input, source, await input.length());
    final encoders = await VideoEncoderChannel.encoders();
    if (!encoders.avc && !encoders.hevc) throw VideoFailure.noEncoder;
    final region = selection.compressionRegion(source);
    final crop = selection.cropPixels(source);
    final request = _request;
    final rust.VideoCompressPlan plan;
    final rust.VideoCodec codec;
    final bool needsTimeRange;
    try {
      if (isUpscale) {
        final width = region?.width ?? source.width;
        final height = region?.height ?? source.height;
        if (!canUpscaleVideo(width, height)) throw VideoFailure.upscaleLimit;
        final sourceAvc = source.codec == 'avc1' || source.codec == 'avc3';
        codec = encoders.avc && (sourceAvc || !encoders.hevc)
            ? rust.VideoCodec.avc
            : rust.VideoCodec.hevc;
        plan = _upscalePlan(
          source,
          width,
          height,
          region?.endUs ?? source.durationUs,
          region?.startUs ?? 0,
          codec,
        );
        needsTimeRange = true;
      } else if (request == null) {
        if (crop == null || region == null) {
          throw VideoFailure.compressionSettings;
        }
        final spatial = await rust.videoCropEncodePlan(
          path: input.path,
          encoders: encoders,
          region: region,
        );
        plan = spatial.settings;
        codec = spatial.codec;
        needsTimeRange = selection.trim != null || spatial.needsDurationLimit;
      } else {
        plan = await rust.videoCompressPlan(
          path: input.path,
          encoders: encoders,
          request: request,
          region: region,
        );
        needsTimeRange = true;
        codec = request.codec;
      }
      this.plan = plan;
    } catch (error) {
      throw VideoFailure.from(error, VideoFailure.compressionSettings);
    }

    // Android's Transformer writes MP4; iOS keeps a MOV a MOV.
    final ext =
        Platform.isIOS &&
            (saveOriginal || p.extension(input.path).toLowerCase() == '.mov')
        ? '.mov'
        : '.mp4';
    final durationUs = region == null
        ? source.durationUs
        : region.endUs - region.startUs;
    targetMedia = VideoTaskMedia(
      container: ext.substring(1).toUpperCase(),
      codec: _codecName(codec),
      width: plan.width,
      height: plan.height,
      durationUs: durationUs,
      fps: plan.fps,
      bitrate: plan.videoBitrate.toInt(),
      bytes: plan.estimatedBytes.toInt(),
    );
    final dir = await getTemporaryDirectory();
    final out = p.join(
      dir.path,
      'vcomp_${DateTime.now().microsecondsSinceEpoch}$ext',
    );
    _outPath = out;
    final scaled =
        plan.width != (region?.width ?? source.width) ||
        plan.height != (region?.height ?? source.height);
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
              'hevc': codec == rust.VideoCodec.hevc,
              'bitrate': plan.videoBitrate.toInt(),
              // Android scales by the short side; iOS takes the size.
              'shortSide': scaled && !isUpscale
                  ? (plan.width < plan.height ? plan.width : plan.height)
                  : 0,
              if (isUpscale) 'upscale': true,
              'width': plan.width,
              'height': plan.height,
              'fps': reducedFps ? plan.fps.round() : 0,
              'keepHdr': plan.hdr,
              // 0 copies the audio; otherwise AAC at this rate.
              'audioBitrate': plan.copyAudio ? 0 : plan.audioBitrate.toInt(),
              // Keep the encoder on the same presentation timeline as the
              // plan, even when the container overstates a track's end.
              if (needsTimeRange) 'startUs': region?.startUs ?? 0,
              if (needsTimeRange) 'endUs': region?.endUs ?? durationUs,
              if (crop != null)
                'crop': [
                  crop.left / source.width,
                  crop.top / source.height,
                  crop.right / source.width,
                  crop.bottom / source.height,
                ],
            });
      } catch (e) {
        failure = e;
      } finally {
        done = true;
      }
    }

    if (_cancelled) return;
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
    if (report == null) {
      if (failure is PlatformException) throw failure!;
      throw VideoFailure.from(
        failure ?? VideoFailure.encodingFailed,
        VideoFailure.encodingFailed,
      );
    }
    encoderReport = report;

    // An explicit cut has its own presentation endpoint. Allow only
    // container clock rounding for that endpoint.
    final slack = 2 * (source.frameUs > 0 ? source.frameUs : 40000) + 50000;
    await verifyVideoOutput(
      File(out),
      durationToleranceUs: selection.trim == null && !isUpscale ? slack : 2000,
      dimensionTolerance: crop != null || isUpscale ? 0 : 2,
    );

    yield const TaskProgress(progress: 0.92, phase: 'save');
    if (_cancelled) return;
    if (saveOriginal) {
      await VideoSource.saveEdit(
        entity,
        File(out),
        revision: revision!,
        adjustment: {
          'crop': [
            crop!.left.toInt(),
            crop.top.toInt(),
            crop.width.toInt(),
            crop.height.toInt(),
          ],
          if (selection.trim != null) 'trimUs': [region!.startUs, region.endUs],
        },
      );
      irreversibleDone = true;
      outputAssetIds.add(assetId);
      yield const TaskSucceeded();
      return;
    }
    final at = await entity.latlngAsync();
    final title = await entity.titleAsync;
    final name = p.basenameWithoutExtension(title.isNotEmpty ? title : 'video');
    if (_cancelled) return;
    final suffix = isUpscale
        ? '2x'
        : request == null
        ? 'crop'
        : 'compressed';
    final saved = await GallerySaver.saveVideo(
      File(out),
      filename: '${name}_$suffix$ext',
      creationDate: entity.createDateTime,
      latitude: at?.latitude,
      longitude: at?.longitude,
    );
    if (saved != null) {
      irreversibleDone = true;
      outputAssetIds.add(saved.id);
    }
    if (_cancelled) return;
    if (saved == null) throw VideoFailure.saveFailed;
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
    try {
      if (_outPath case final path?) {
        final file = File(path);
        if (await file.exists()) await file.delete();
      }
    } finally {
      await VideoSource.release(stagedInput ?? _leasedInput);
    }
  }
}

// Bound 2× exports to 4K-class encoders and memory. Evaluate the selected
// display rectangle after cropping; portrait and landscape use the same limits.
bool canUpscaleVideo(int width, int height) =>
    width > 0 &&
    height > 0 &&
    width <= 1920 &&
    height <= 1920 &&
    width * height <= 1920 * 1080;

rust.VideoCompressPlan _upscalePlan(
  rust.VideoFacts source,
  int width,
  int height,
  int endUs,
  int startUs,
  rust.VideoCodec codec,
) {
  final outputWidth = width * 2;
  final outputHeight = height * 2;
  // Same high-quality bitrate density as the video editor's encoder plan.
  final density = codec == rust.VideoCodec.hevc ? 0.09 : 0.135;
  final bitrate = BigInt.from(
    (outputWidth * outputHeight * source.fps * density).round().clamp(
      100000,
      80000000,
    ),
  );
  return rust.VideoCompressPlan(
    width: outputWidth,
    height: outputHeight,
    fps: source.fps,
    videoBitrate: bitrate,
    audioBitrate: source.audioBitrate,
    copyAudio: true,
    hdr: false,
    presets: Uint64List(0),
    minBitrate: bitrate,
    maxBitrate: bitrate,
    estimatedBytes:
        (bitrate + source.audioBitrate) *
        BigInt.from(endUs - startUs) *
        BigInt.from(101) ~/
        BigInt.from(800000000),
  );
}

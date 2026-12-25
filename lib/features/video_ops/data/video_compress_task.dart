import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/media_task.dart'
    show RetainedTaskResult, TaskType;
import '../../../core/isolates/task_progress.dart';
import '../../../src/rust/api/video.dart' as rust;
import '../../image_ops/data/gallery_saver.dart';
import 'ffmpeg_runner.dart';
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

typedef VideoReviewFiles = ({
  File original,
  File output,
  Duration start,
  Rect? crop,
  VideoOutputMismatch? mismatch,
});

/// A fragmented source re-wrapped as an ordinary movie for the encoder,
/// shared by the previews and exports of one editor session (V3, user
/// decision 2026-12-20). Made the first time an encode needs it; a failed or
/// cancelled attempt is forgotten, so the next makes it again. Deleted once
/// its editor has closed and no encode reads it.
class NormalizedSource {
  /// Held by its editor until [release].
  NormalizedSource();

  Future<String>? _made;
  Directory? _dir;
  var _users = 1;

  void retain() => _users++;

  Future<void> release() async {
    if (--_users > 0) return;
    final dir = _dir;
    _made = null;
    _dir = null;
    if (dir != null) await _delete(dir);
  }

  static Future<void> _delete(Directory dir) async {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } on FileSystemException {
      MediaDiagnostics.record(
        MediaBackend.ffmpeg,
        MediaOperation.cleanup,
        MediaDiagnosticCode.exception,
      );
    }
  }

  /// The re-wrapped file, which [make] writes into the directory it is given
  /// and checks, the first time.
  Future<String> path(Future<String> Function(Directory dir) make) async {
    while (true) {
      final joined = _made != null;
      final made = _made ??= _make(make);
      try {
        return await made;
      } catch (_) {
        if (identical(_made, made)) _made = null;
        // Another encode's attempt may have ended by its own cancel.
        if (!joined) rethrow;
      }
    }
  }

  /// In a directory of its own: FFmpeg does not write over what an attempt
  /// before it left (VID-60).
  Future<String> _make(Future<String> Function(Directory dir) make) async {
    final dir = _dir = await (await getTemporaryDirectory()).createTemp(
      'hayn-video-normalize-',
    );
    try {
      return await make(dir);
    } catch (_) {
      _dir = null;
      await _delete(dir);
      rethrow;
    }
  }
}

class VideoCompressTask extends VideoTask implements RetainedTaskResult {
  VideoCompressTask({
    required this.assetId,
    required rust.VideoCompressRequest this.request,
    this.selection = const VideoSelection(),
    this.sourceRevision,
    this.stagedInput,
    this.reviewBeforeSave = false,
    this.sample,
    this.normalized,
  }) : isUpscale = false,
       photoModel = false,
       saveOriginal = false;

  VideoCompressTask.crop({
    required this.assetId,
    required this.selection,
    this.saveOriginal = false,
    this.sourceRevision,
    this.stagedInput,
    this.normalized,
  }) : request = null,
       isUpscale = false,
       photoModel = false,
       reviewBeforeSave = false,
       sample = null;

  VideoCompressTask.upscale({
    required this.assetId,
    this.request,
    this.photoModel = false,
    this.selection = const VideoSelection(),
    this.sourceRevision,
    this.stagedInput,
    this.reviewBeforeSave = false,
    this.sample,
    this.normalized,
  }) : isUpscale = true,
       saveOriginal = false;

  final String assetId;
  final bool isUpscale;

  /// Upscaled by the photos' model instead of the video's (VID-59).
  final bool photoModel;
  final rust.VideoCompressRequest? request;
  final VideoSelection selection;
  final bool saveOriginal;
  final int? sourceRevision;
  final File? stagedInput;
  final bool reviewBeforeSave;
  final VideoTrim? sample;

  /// The editor's re-wrapped copy of a fragmented [stagedInput] (V3).
  final NormalizedSource? normalized;

  static String _codecName(rust.VideoCodec codec) =>
      codec == rust.VideoCodec.hevc ? 'HEVC' : 'H.264';

  String? get requestedCodec {
    final compression = request;
    return compression == null ? null : _codecName(compression.codec);
  }

  @override
  final String id =
      'vcomp-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';

  @override
  TaskType get type => isUpscale
      ? TaskType.upscale
      : request == null
      // A trim the editor cannot make without re-encoding comes here with
      // no crop (VID-50).
      ? (selection.crop == null ? TaskType.trim : TaskType.crop)
      : TaskType.compress;

  @override
  String? get sourceAssetId => assetId;

  bool _cancelled = false;
  FfmpegRun? _preparation;
  String? _outPath;
  File? _leasedInput;
  VideoReviewFiles? _review;
  Future<void>? _savingReview;

  VideoReviewFiles? get review => _review;
  File? get reviewSource => stagedInput ?? _leasedInput;

  VideoCompressTask repeatReview({VideoTrim? sample}) {
    final files = _review;
    if (files == null) throw StateError('No review');
    return isUpscale
        ? VideoCompressTask.upscale(
            assetId: assetId,
            request: request,
            photoModel: photoModel,
            selection: selection,
            sourceRevision: sourceRevision,
            stagedInput: files.original,
            reviewBeforeSave: true,
            sample: sample,
            normalized: normalized,
          )
        : VideoCompressTask(
            assetId: assetId,
            request: request!,
            selection: selection,
            sourceRevision: sourceRevision,
            stagedInput: files.original,
            reviewBeforeSave: true,
            sample: sample,
            normalized: normalized,
          );
  }

  @override
  bool get hasRetainedResult => _review != null;

  /// What the encoder reported, for diagnostics and tests.
  Map<String, Object?>? encoderReport;
  rust.VideoCompressPlan? plan;

  @override
  bool get canRetry => true;

  @override
  // Without the staged copy (released when done) it reads the video again.
  VideoTask retryTask() => isUpscale
      ? VideoCompressTask.upscale(
          assetId: assetId,
          request: request,
          photoModel: photoModel,
          selection: selection,
          sourceRevision: sourceRevision,
          reviewBeforeSave: reviewBeforeSave,
          sample: sample,
        )
      : request == null
      ? VideoCompressTask.crop(
          assetId: assetId,
          selection: selection,
          saveOriginal: saveOriginal,
          sourceRevision: sourceRevision,
        )
      : VideoCompressTask(
          assetId: assetId,
          request: request!,
          selection: selection,
          sourceRevision: sourceRevision,
          reviewBeforeSave: reviewBeforeSave,
          sample: sample,
        );

  @override
  Stream<TaskEvent> run() async* {
    final sample = this.sample;
    yield TaskProgress(
      progress: 0,
      phase: 'prepare',
      mediaPosition: sample?.start ?? selection.trim?.start ?? Duration.zero,
    );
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
    final range = selection.timeRange(
      Duration(microseconds: source.durationUs),
    );
    if (sample != null &&
        (!reviewBeforeSave ||
            sample.start < range.start ||
            sample.end > range.end ||
            sample.start >= sample.end)) {
      throw VideoFailure.compressionSettings;
    }
    final outputRange = sample ?? range;
    sourceMedia = VideoTaskMedia.fromFile(input, source, await input.length());
    final encoders = await VideoEncoderChannel.encoders();
    if (!encoders.avc && !encoders.hevc) throw VideoFailure.noEncoder;
    final region = selection.compressionRegion(source);
    final crop = selection.cropPixels(source);
    final inputWidth = region?.width ?? source.width;
    final inputHeight = region?.height ?? source.height;
    final request = this.request;
    final rust.VideoCompressPlan plan;
    final rust.VideoCodec codec;
    final bool needsTimeRange;
    try {
      if (isUpscale || request != null) {
        if (isUpscale && !canUpscaleVideo(inputWidth, inputHeight)) {
          throw VideoFailure.upscaleLimit;
        }
        final rust.VideoCompressRequest settings;
        if (request != null) {
          settings = request;
        } else {
          final sourceAvc = source.codec == 'avc1' || source.codec == 'avc3';
          settings = rust.VideoCompressRequest(
            codec: encoders.avc && (sourceAvc || !encoders.hevc)
                ? rust.VideoCodec.avc
                : rust.VideoCodec.hevc,
            shortSide: 0,
            fps: 0,
            videoBitrate: BigInt.zero,
            quality: rust.VideoQuality.high,
            audioBitrate: BigInt.zero,
          );
        }
        codec = settings.codec;
        plan = await rust.videoCompressPlan(
          path: input.path,
          encoders: encoders,
          request: settings,
          region: region,
          upscale: isUpscale,
        );
        needsTimeRange = true;
      } else {
        if (region == null) throw VideoFailure.compressionSettings;
        final spatial = await rust.videoCropEncodePlan(
          path: input.path,
          encoders: encoders,
          region: region,
        );
        plan = spatial.settings;
        codec = spatial.codec;
        needsTimeRange = selection.trim != null || spatial.needsDurationLimit;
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
    final durationUs = (outputRange.end - outputRange.start).inMicroseconds;
    final plannedDurationUs = (range.end - range.start).inMicroseconds;
    targetMedia = VideoTaskMedia(
      container: ext.substring(1).toUpperCase(),
      codec: _codecName(codec),
      width: plan.width,
      height: plan.height,
      durationUs: durationUs,
      fps: plan.fps,
      bitrate: plan.videoBitrate.toInt(),
      bytes: sample == null
          ? plan.estimatedBytes.toInt()
          : (plan.estimatedBytes *
                    BigInt.from(durationUs) ~/
                    BigInt.from(plannedDurationUs))
                .toInt(),
    );
    final dir = await getTemporaryDirectory();
    final out = p.join(
      dir.path,
      'vcomp_${DateTime.now().microsecondsSinceEpoch}$ext',
    );
    _outPath = out;
    final scaled = plan.width != inputWidth || plan.height != inputHeight;
    final reducedFps = (plan.fps - source.fps).abs() > 0.5;

    Map<String, Object?>? report;
    Object? failure;
    var done = false;
    var encoding = false;
    Future<void> encode() async {
      Directory? normalization;
      final shared = stagedInput == null ? null : normalized;
      var holding = false;
      try {
        var encoderInput = input.path;
        // Android's timing index needs ordinary sample tables. AVFoundation
        // also needs them to preserve the full timeline of fragmented audio.
        if (source.fragmented &&
            (Platform.isAndroid || (Platform.isIOS && source.hasAudio))) {
          Future<String> make(Directory into) async {
            final out = p.join(
              into.path,
              Platform.isIOS ? 'source.mov' : 'source.mp4',
            );
            final remux = await FfmpegRunner.run([
              '-nostdin',
              '-xerror',
              '-copyts',
              '-i',
              input.path,
              '-map',
              '0',
              '-c',
              'copy',
              '-avoid_negative_ts',
              'disabled',
              '-movie_timescale',
              '1000000',
              '-movflags',
              '+write_colr',
              ...FfmpegRunner.videoBoxes,
              out,
            ]);
            _preparation = remux;
            if (_cancelled) await remux.cancel();
            final succeeded = await remux.success;
            _preparation = null;
            // A cancelled copy is not kept for the next encode either.
            if (_cancelled) throw const _Cancelled();
            if (!succeeded) throw VideoFailure.encodingFailed;
            final normalized = await rust.videoFacts(path: out);
            int transfer(int value) => value == 2 ? 0 : value;
            if ((normalized.durationUs - source.durationUs).abs() > 1 ||
                normalized.width != source.width ||
                normalized.height != source.height ||
                normalized.rotation != source.rotation ||
                normalized.tracks != source.tracks ||
                normalized.codec != source.codec ||
                normalized.tenBit != source.tenBit ||
                // FFmpeg writes no Dolby Vision to a MOV. Over HLG it changes
                // no pixel AVFoundation reads (AUD-61).
                (normalized.dolbyVision != source.dolbyVision &&
                    !(Platform.isIOS && source.transfer == 18)) ||
                transfer(normalized.transfer) != transfer(source.transfer)) {
              MediaDiagnostics.record(
                MediaBackend.ffmpeg,
                MediaOperation.probe,
                MediaDiagnosticCode.verificationFailed,
              );
              throw VideoFailure.outputUnreadable;
            }
            return out;
          }

          if (shared != null) {
            shared.retain();
            holding = true;
            encoderInput = await shared.path(make);
          } else {
            normalization = await dir.createTemp('hayn-video-normalize-');
            encoderInput = await make(normalization);
          }
        }
        if (_cancelled) return;
        encoding = true;
        report = await VideoEncoderChannel.channel
            .invokeMapMethod<String, Object?>('compress', {
              'id': id,
              'input': encoderInput,
              'output': out,
              'hevc': codec == rust.VideoCodec.hevc,
              'bitrate': plan.videoBitrate.toInt(),
              // Android scales by the short side; iOS takes the size.
              'shortSide': scaled && !isUpscale
                  ? (plan.width < plan.height ? plan.width : plan.height)
                  : 0,
              if (isUpscale) 'upscaleInput': [inputWidth, inputHeight],
              if (photoModel) 'photoModel': true,
              'width': plan.width,
              'height': plan.height,
              'fps': reducedFps ? plan.fps.round() : 0,
              'keepHdr': plan.hdr,
              // 0 copies the audio; otherwise AAC at this rate.
              'audioBitrate': plan.copyAudio ? 0 : plan.audioBitrate.toInt(),
              // Keep the encoder on the same presentation timeline as the
              // plan, even when the container overstates a track's end.
              if (needsTimeRange) 'startUs': outputRange.start.inMicroseconds,
              if (needsTimeRange) 'endUs': outputRange.end.inMicroseconds,
              if (crop != null)
                'crop': [
                  crop.left / source.width,
                  crop.top / source.height,
                  crop.right / source.width,
                  crop.bottom / source.height,
                ],
            });
      } on _Cancelled {
        // Cancelled while re-wrapping: no failure to report.
      } catch (e) {
        failure = e;
      } finally {
        _preparation = null;
        if (holding) await shared!.release();
        try {
          await normalization?.delete(recursive: true);
        } on FileSystemException {
          MediaDiagnostics.record(
            MediaBackend.ffmpeg,
            MediaOperation.cleanup,
            MediaDiagnosticCode.exception,
          );
        }
        done = true;
      }
    }

    if (_cancelled) return;
    final encodingClock = Stopwatch()..start();
    var fraction = 0.0;
    unawaited(encode());
    while (!done) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      if (done) break;
      if (!encoding) continue;
      final p = await VideoEncoderChannel.channel.invokeMethod<double>(
        'progress',
        {'id': id},
      );
      if (p != null && p.isFinite && p >= 0) {
        fraction = p.clamp(fraction, 1.0);
        final elapsed = encodingClock.elapsed;
        yield TaskProgress(
          progress: 0.02 + 0.88 * fraction,
          phase: 'process',
          mediaPosition:
              outputRange.start +
              Duration(microseconds: (durationUs * fraction).round()),
          estimatedRemaining: fraction > 0 && elapsed.inMilliseconds >= 500
              ? Duration(
                  milliseconds:
                      (elapsed.inMilliseconds * (1 - fraction) / fraction)
                          .round(),
                )
              : null,
        );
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
    if (encoderResizedTarget(targetMedia!, report!) case final resized?) {
      targetMedia = resized;
      MediaDiagnostics.record(
        MediaBackend.videoEncoder,
        MediaOperation.encode,
        MediaDiagnosticCode.encoderResized,
      );
    }
    if (reviewBeforeSave) {
      yield TaskProgress(
        progress: 0.92,
        phase: 'verify',
        mediaPosition: outputRange.end,
      );
      if (_cancelled) return;
    }

    // An explicit cut has its own presentation endpoint. Allow only
    // container clock rounding for that endpoint.
    final slack = 2 * (source.frameUs > 0 ? source.frameUs : 40000) + 50000;
    final output = File(out);
    VideoOutputMismatch? mismatch;
    try {
      await verifyVideoOutput(
        output,
        durationToleranceUs:
            sample == null &&
                selection.trim == null &&
                !isUpscale &&
                !source.fragmented
            ? slack
            : 2000,
        dimensionTolerance: crop != null || isUpscale ? 0 : 2,
      );
    } on VideoOutputMismatch catch (error) {
      if (!reviewBeforeSave) rethrow;
      mismatch = error;
      MediaDiagnostics.record(
        MediaBackend.darklib,
        MediaOperation.probe,
        MediaDiagnosticCode.preservationRejected,
      );
    }
    if (_cancelled) return;
    if (reviewBeforeSave) {
      _review = (
        original: input,
        output: output,
        start: outputRange.start,
        crop: crop == null
            ? null
            : Rect.fromLTWH(
                crop.left / source.width,
                crop.top / source.height,
                crop.width / source.width,
                crop.height / source.height,
              ),
        mismatch: mismatch,
      );
      yield const TaskSucceeded();
      return;
    }

    yield const TaskProgress(progress: 0.92, phase: 'save');
    if (_cancelled) return;
    if (saveOriginal) {
      await VideoSource.saveEdit(
        entity,
        output,
        revision: revision!,
        adjustment: {
          if (crop != null)
            'crop': [
              crop.left.toInt(),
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
    await _saveCopy(entity, output);
    if (_cancelled) return;
    yield const TaskProgress(progress: 1, phase: 'done');
    yield const TaskSucceeded();
  }

  Future<void> saveReview() async {
    if (sample != null) throw VideoFailure.saveFailed;
    final files = _review;
    if (files == null) throw VideoFailure.outputUnreadable;
    if (files.mismatch case final mismatch?) throw mismatch;
    if (outputAssetIds.isNotEmpty) return;
    final saving = _savingReview ??= () async {
      final entity = await AssetEntity.fromId(assetId);
      if (entity == null) throw VideoFailure.missing;
      await _saveCopy(entity, files.output);
    }();
    try {
      await saving;
    } finally {
      if (identical(_savingReview, saving)) _savingReview = null;
    }
  }

  Future<void> _saveCopy(AssetEntity entity, File output) async {
    final at = await entity.latlngAsync();
    final title = await entity.titleAsync;
    final name = p.basenameWithoutExtension(title.isNotEmpty ? title : 'video');
    if (_cancelled) return;
    final suffix = isUpscale
        ? '2x'
        : request == null
        ? (selection.crop == null ? 'trim' : 'crop')
        : 'compressed';
    final saved = await GallerySaver.saveVideo(
      output,
      filename: '${name}_$suffix${p.extension(output.path)}',
      creationDate: entity.createDateTime,
      latitude: at?.latitude,
      longitude: at?.longitude,
    );
    if (saved != null) {
      irreversibleDone = true;
      outputAssetIds.add(saved.id);
    }
    if (saved == null && !_cancelled) throw VideoFailure.saveFailed;
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    await _preparation?.cancel();
    await VideoEncoderChannel.channel.invokeMethod<void>('cancel', {'id': id});
  }

  @override
  Future<void> cleanup() async {
    if (hasRetainedResult && !_cancelled) return;
    await discardResult();
  }

  @override
  Future<void> discardResult() async {
    _review = null;
    try {
      await _savingReview;
    } finally {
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
}

// Bound 2× exports to 4K-class encoders and memory. Evaluate the selected
// display rectangle after cropping; portrait and landscape use the same limits.
bool canUpscaleVideo(int width, int height) =>
    width > 0 &&
    height > 0 &&
    width <= 1920 &&
    height <= 1920 &&
    width * height <= 1920 * 1080;

/// The encode was cancelled while it re-wrapped its source (V3).
class _Cancelled implements Exception {
  const _Cancelled();
}

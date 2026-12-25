import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../core/isolates/heavy_work.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
import '../../../core/storage/app_temp_cleanup.dart';
import '../../image_ops/data/gallery_saver.dart';
import '../../video_ops/data/ffmpeg_runner.dart';
import 'native_music_remover.dart';

// ─────────────────────────────────────────────────────────────────────────────
// MusicRemovalTask — removes music from either a gallery video (`assetId`) or
// a standalone audio file (`audioFilePath`), preserving human dialogue, SFX,
// and ambient sound (docs/29).
//
// Video pipeline:
//   1. Native streaming engine decodes mono 44.1 kHz PCM chunk-by-chunk, runs
//      TIGER-DnR on NPU/GPU/CPU, and writes clean AAC (.m4a) once.
//      (If the container isn't natively decodable, e.g. MKV/Opus on iOS, falls
//      back to FFmpeg mono WAV extraction before native inference.)
//   2. FFmpeg remuxes the original video stream verbatim (`-c:v copy -c:a copy`)
//      with the clean audio track — zero video re-encode, HDR/rotation intact.
//   3. Saves to gallery (when `saveToGallery == true`), or the screen takes the
//      output files for A/B preview in `SeparateAudioResultScreen`
//      ([MusicRemovalTask.handOver]); until then the task owns them.
//
// Audio pipeline:
//   1. Native streaming engine produces clean mono 44.1 kHz AAC (.m4a).
//   2. Ready for A/B preview and system share/export.
// ─────────────────────────────────────────────────────────────────────────────

/// Input target for music removal: either a gallery video or an audio file.
class MusicRemovalInput {
  const MusicRemovalInput.video({required String this.assetId})
    : audioFilePath = null,
      displayName = null;

  const MusicRemovalInput.audioFile({
    required String this.audioFilePath,
    this.displayName,
  }) : assetId = null;

  final String? assetId;
  final String? audioFilePath;
  final String? displayName;

  bool get isVideo => assetId != null;
}

/// Completed output passed to `SeparateAudioResultScreen` for A/B preview.
class MusicRemovalResult {
  const MusicRemovalResult({
    required this.isVideo,
    required this.originalPath,
    required this.cleanAudioPath,
    required this.outputPath,
    required this.displayName,
    required this.strength,
    required this.elapsedMs,
    required this.accelerator,
    this.assetId,
    this.savedAssetId,
    this.timingsMs = const {},
    this.takenAt,
    this.latitude,
    this.longitude,
  });

  final bool isVideo;
  final String originalPath;
  final String cleanAudioPath;
  final String outputPath;
  final String displayName;
  final double strength;
  final int elapsedMs;
  final String accelerator;
  final String? assetId;
  final String? savedAssetId;
  final Map<String, int> timingsMs;

  /// The source video's date and place, for the copy (AUD-37).
  final DateTime? takenAt;
  final double? latitude;
  final double? longitude;
}

/// The video has no sound, so there is no music to remove (AUD-39): a video
/// batch goes on without this step.
class NoSoundToEdit implements Exception {
  const NoSoundToEdit();
}

class MusicRemovalTask extends MediaTask {
  MusicRemovalTask({
    required this.input,
    this.strength = 1.0,
    this.saveToGallery = true,
    this.forCompression = false,
  }) : id =
           'rmmusic-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';

  final MusicRemovalInput input;
  final double strength;
  final bool saveToGallery;

  /// The video goes on to a compression, which reads MP4 and keeps no
  /// subtitles: MP4 whatever the source, without them.
  final bool forCompression;

  @override
  final String id;

  @override
  TaskType get type => TaskType.audioSeparate;

  @override
  String? get sourceAssetId => input.assetId;

  /// Populated once the task completes successfully. Its files stay the
  /// task's, deleted by [cleanup], until [handOver].
  MusicRemovalResult? completedResult;

  /// Gives the finished files to the consumer that opens them (N4): [cleanup]
  /// keeps them from now on. Until this, a failure, a cancel or a screen
  /// closed before delivery leaves none behind.
  MusicRemovalResult? handOver() {
    final result = completedResult;
    if (result != null) {
      _tempPaths.removeWhere(
        (path) => path == result.cleanAudioPath || path == result.outputPath,
      );
    }
    return result;
  }

  // Bounded peak memory estimate (~80 MiB regardless of track duration).
  static const int _memoryEstimateBytes = 80 * 1024 * 1024;

  /// The native engine runs one removal at a time. The others wait for it
  /// here, not holding [HeavyWork]'s places from the photo work (AUD-41).
  static final _engineTurn = HeavyWork(
    memory: () async => null,
    maxConcurrent: 1,
  );

  final HeavyWorkTicket _ticket = HeavyWorkTicket();
  FfmpegRun? _ffmpegRun;

  /// The FFmpeg session in flight, set before it starts (N1): [cleanup]
  /// waits on it even while the session is still being launched.
  Future<bool>? _session;

  /// Android's engine: PCM from MediaCodec's first presentation time, which
  /// FFmpeg encodes and offsets. iOS's writes the M4A from zero itself.
  @visibleForTesting
  static bool androidEngine = Platform.isAndroid;
  Future<MusicRemovalNativeResult>? _worker;
  bool _cancelled = false;
  bool _decodedFromTimelinePcm = false;
  final List<String> _tempPaths = <String>[];

  @override
  bool get canRetry => input.isVideo; // a picked audio file may be a temp copy

  @override
  MediaTask? retryTask() => input.isVideo
      ? MusicRemovalTask(
          input: input,
          strength: strength,
          saveToGallery: saveToGallery,
          forCompression: forCompression,
        )
      : null;

  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: 0.0, phase: 'prepare');

    final String sourcePath;
    final String sourceName;
    DateTime? takenAt;
    LatLng? place;
    if (input.isVideo) {
      final entity = await AssetEntity.fromId(input.assetId!);
      final file = await entity?.file;
      if (_cancelled) return;
      if (entity == null || file == null || !await file.exists()) {
        throw StateError('Video input unavailable');
      }
      sourcePath = file.path;
      takenAt = entity.createDateTime;
      place = await entity.latlngAsync();
      final title = await entity.titleAsync;
      sourceName = title.isNotEmpty ? title : p.basename(file.path);
    } else {
      final path = input.audioFilePath;
      if (path == null || !await File(path).exists()) {
        throw StateError('Audio input unavailable');
      }
      sourcePath = path;
      sourceName = input.displayName?.isNotEmpty == true
          ? input.displayName!
          : p.basename(path);
    }

    final tmpDir = await getTemporaryDirectory();
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final cleanAudioPath = p.join(tmpDir.path, 'hayn_clean_audio_$stamp.m4a');
    final nativeAudioPath = androidEngine
        ? p.join(tmpDir.path, 'hayn_clean_audio_$stamp.wav')
        : cleanAudioPath;
    // Every file is the task's from the start (N4).
    _tempPaths.add(cleanAudioPath);
    if (nativeAudioPath != cleanAudioPath) _tempPaths.add(nativeAudioPath);

    final timeline = input.isVideo
        ? await FfmpegRunner.audioTimeline(sourcePath)
        : null;
    if (_cancelled) return;
    if (timeline?.hasAudio == false) throw const NoSoundToEdit();

    // Run native streaming NPU/GPU/CPU inference inside the HeavyWork gate.
    final controller = StreamController<TaskEvent>();
    late MusicRemovalNativeResult nativeResult;

    Future<MusicRemovalNativeResult> remove() => HeavyWork.instance.run(
      estimateBytes: _memoryEstimateBytes,
      ticket: _ticket.child(),
      body: () async {
        final clock = Stopwatch()..start();
        ({double progress, Duration elapsed})? firstChunk;
        Duration? eta;
        var priorProgress = 0.0;
        var polling = false;
        final poller = Timer.periodic(const Duration(milliseconds: 120), (
          _,
        ) async {
          if (polling || _cancelled || controller.isClosed) return;
          polling = true;
          final double rawP;
          try {
            rawP = await NativeMusicRemover.progress(id);
          } finally {
            polling = false;
          }
          if (_cancelled || controller.isClosed) return;
          final scaled = input.isVideo
              ? 0.05 + rawP * 0.80
              : 0.05 + rawP * 0.90;
          if (rawP > priorProgress && rawP < 0.95) {
            final elapsed = clock.elapsed;
            final baseline = firstChunk ??= (progress: rawP, elapsed: elapsed);
            if (rawP > baseline.progress) {
              final measuredMs = (elapsed - baseline.elapsed).inMilliseconds;
              eta =
                  elapsed +
                  Duration(
                    milliseconds:
                        (measuredMs * (1 - rawP) / (rawP - baseline.progress))
                            .round(),
                  );
            }
          }
          priorProgress = rawP;
          final remaining = eta == null ? null : eta! - clock.elapsed;
          controller.add(
            TaskProgress(
              progress: scaled,
              phase: 'process',
              estimatedRemaining:
                  remaining != null && remaining > Duration.zero && rawP < 0.95
                  ? remaining
                  : null,
            ),
          );
        });

        try {
          return await _processWithContainerFallback(
            sourcePath: sourcePath,
            outputAudioPath: nativeAudioPath,
            tmpDir: tmpDir.path,
            stamp: stamp,
          );
        } finally {
          poller.cancel();
        }
      },
    );
    final worker = _worker = _engineTurn.run(
      estimateBytes: 0,
      ticket: _ticket,
      body: remove,
    );

    // Bridge polled progress events onto the MediaTask stream while worker runs.
    Object? workerError;
    StackTrace? workerStack;
    final done = worker.then(
      (res) {
        nativeResult = res;
        if (!controller.isClosed) controller.close();
      },
      onError: (Object err, StackTrace st) {
        workerError = err;
        workerStack = st;
        if (!controller.isClosed) controller.close();
      },
    );

    await for (final event in controller.stream) {
      if (_cancelled) break;
      yield event;
    }
    await done;

    if (_cancelled ||
        workerError is MusicRemovalCancelled ||
        workerError is HeavyWorkWithdrawn) {
      return;
    }
    if (workerError != null) {
      Error.throwWithStackTrace(workerError!, workerStack!);
    }

    final nativeAudioFile = File(nativeAudioPath);
    if (!await nativeAudioFile.exists() ||
        await nativeAudioFile.length() == 0) {
      throw StateError('Cleaned audio output is missing or empty');
    }

    String finalOutputPath = cleanAudioPath;
    String? savedAssetId;
    final muxedPath = input.isVideo
        ? p.join(
            tmpDir.path,
            'hayn_nomusic_$stamp${muxedExtension(sourcePath, forCompression: forCompression)}',
          )
        : null;
    if (muxedPath != null) _tempPaths.add(muxedPath);

    try {
      if (input.isVideo) {
        yield const TaskProgress(progress: 0.88, phase: 'mux');
      }
      final commands = finishCommands(
        pcmPath: nativeAudioPath == cleanAudioPath ? null : nativeAudioPath,
        cleanAudioPath: cleanAudioPath,
        sourcePath: input.isVideo ? sourcePath : null,
        muxedPath: muxedPath,
        movieDurationMs: timeline?.durationMs,
        // MediaCodec returns PCM at the audio track's first presentation
        // time. The encoder accumulates samples from zero, so put that track
        // back at its original position. AVAssetReader and the PCM fallback
        // include the leading silence in their sample stream.
        audioOffsetUs: androidEngine && !_decodedFromTimelinePcm
            ? timeline?.audioStartUs ?? 0
            : 0,
        subtitles: !forCompression,
        takenAt: takenAt,
      );
      for (final args in commands) {
        final ok = await _ffmpeg(args);
        if (_cancelled) return;
        final written = File(args.last);
        if (!ok || !await written.exists() || await written.length() == 0) {
          throw StateError('FFmpeg did not write ${p.basename(args.last)}');
        }
      }

      if (muxedPath != null) {
        finalOutputPath = muxedPath;
        if (saveToGallery) {
          yield const TaskProgress(progress: 0.94, phase: 'save');
          final saved = await GallerySaver.saveVideo(
            File(muxedPath),
            filename:
                '${p.basenameWithoutExtension(sourceName)}_no_music'
                '${p.extension(muxedPath)}',
            creationDate: takenAt,
            latitude: place?.latitude,
            longitude: place?.longitude,
          );
          if (saved != null) {
            irreversibleDone = true;
            savedAssetId = saved.id;
            outputAssetIds.add(saved.id);
          }
          if (_cancelled) return;
          if (saved == null) {
            throw StateError('Cleaned video could not be saved to gallery');
          }
        }
      }
    } finally {
      if (nativeAudioPath != cleanAudioPath) {
        await AppTempCleanup.deleteFileIfExists(nativeAudioPath);
      }
    }

    completedResult = MusicRemovalResult(
      isVideo: input.isVideo,
      originalPath: sourcePath,
      cleanAudioPath: cleanAudioPath,
      outputPath: finalOutputPath,
      displayName: sourceName,
      strength: strength,
      elapsedMs: nativeResult.elapsedMs,
      accelerator: nativeResult.accelerator,
      assetId: input.assetId,
      savedAssetId: savedAssetId,
      timingsMs: nativeResult.timingsMs,
      takenAt: takenAt,
      latitude: place?.latitude,
      longitude: place?.longitude,
    );

    yield const TaskProgress(progress: 1.0, phase: 'done');
    yield const TaskSucceeded();
  }

  /// An MKV stays an MKV (user decision 2026-12-23): MP4 takes none of the
  /// subtitles an MKV may hold (SRT, ASS, PGS). Anything else is an MP4.
  static String muxedExtension(
    String sourcePath, {
    bool forCompression = false,
  }) => !forCompression && p.extension(sourcePath).toLowerCase() == '.mkv'
      ? '.mkv'
      : '.mp4';

  /// The FFmpeg sessions after the native engine, in order (N1). Android's
  /// engine writes PCM ([pcmPath]): one AAC encode makes the clean M4A, with
  /// the priming FFmpeg's encoder records (VID-21). A video then takes those
  /// packets as they are, as on iOS, whose engine writes the M4A itself: the
  /// track used to be encoded once into the video and again into the M4A.
  /// [audioOffsetUs] puts the audio back where the source's starts; the audio,
  /// never the video, is bounded by [movieDurationMs].
  @visibleForTesting
  static List<List<String>> finishCommands({
    required String? pcmPath,
    required String cleanAudioPath,
    String? sourcePath,
    String? muxedPath,
    int? movieDurationMs,
    int audioOffsetUs = 0,
    bool subtitles = true,
    DateTime? takenAt,
  }) => [
    if (pcmPath != null)
      [
        '-y',
        '-i',
        pcmPath,
        '-c:a',
        'aac',
        '-b:a',
        '192k',
        '-movflags',
        '+faststart',
        cleanAudioPath,
      ],
    if (sourcePath != null && muxedPath != null)
      [
        '-y',
        '-i',
        sourcePath,
        if (movieDurationMs != null && movieDurationMs > 0) ...[
          '-t',
          (movieDurationMs / 1000).toStringAsFixed(3),
        ],
        if (audioOffsetUs > 0) ...[
          '-itsoffset',
          (audioOffsetUs / Duration.microsecondsPerSecond).toStringAsFixed(6),
        ],
        '-i',
        cleanAudioPath,
        '-map',
        '0:v',
        '-map',
        '1:a',
        if (subtitles) ...['-map', '0:s?', '-c:s', 'copy'],
        // The fonts an MKV carries for its ASS subtitles.
        if (p.extension(muxedPath) == '.mkv') ...[
          '-map',
          '0:t?',
          '-c:t',
          'copy',
        ],
        '-c:v',
        'copy',
        '-c:a',
        'copy',
        '-movflags',
        '+faststart',
        ...FfmpegRunner.videoBoxes,
        ...FfmpegRunner.takenAt(takenAt),
        muxedPath,
      ],
  ];

  /// Runs one FFmpeg session the task owns until it ends (N1): a cancel
  /// reaches it, even one that came while it was starting, and none starts
  /// after a cancel. False when it failed or was cancelled.
  Future<bool> _ffmpeg(List<String> args) => _session = _runSession(args);

  Future<bool> _runSession(List<String> args) async {
    if (_cancelled) return false;
    final run = _ffmpegRun = await FfmpegRunner.run(args);
    if (_cancelled) await run.cancel();
    final ok = await run.success;
    return ok && !_cancelled;
  }

  /// Tries direct native streaming first. When the platform's demuxer or
  /// decoder refuses the source (e.g. MKV/Opus/OGG on iOS), decodes it to
  /// mono 44.1 kHz WAV with FFmpeg and runs the engine once more. A failure
  /// of the model, the memory or the destination is not retried (N3).
  Future<MusicRemovalNativeResult> _processWithContainerFallback({
    required String sourcePath,
    required String outputAudioPath,
    required String tmpDir,
    required int stamp,
  }) async {
    try {
      return await NativeMusicRemover.process(
        id: id,
        inputPath: sourcePath,
        outputAudioPath: outputAudioPath,
        strength: strength,
      );
    } on MusicRemovalFailure catch (failure) {
      if (!failure.sourceRejected) rethrow;
      if (_cancelled) throw const MusicRemovalCancelled();
      // Fallback: decode audio track with FFmpeg to standard WAV readable by
      // both AVAssetReader and MediaExtractor, then run native AI inference.
      final fallbackWav = p.join(tmpDir, 'hayn_fallback_pcm_$stamp.wav');
      _tempPaths.add(fallbackWav);
      try {
        final extracted = await _ffmpeg([
          '-y',
          '-i',
          sourcePath,
          '-vn',
          '-ac',
          '1',
          '-af',
          'aresample=44100:async=1:first_pts=0',
          '-acodec',
          'pcm_s16le',
          fallbackWav,
        ]);
        if (_cancelled) throw const MusicRemovalCancelled();
        if (!extracted || !await File(fallbackWav).exists()) {
          rethrow; // the engine's own reason, not FFmpeg's
        }
        _decodedFromTimelinePcm = true;
        return await NativeMusicRemover.process(
          id: id,
          inputPath: fallbackWav,
          outputAudioPath: outputAudioPath,
          strength: strength,
        );
      } finally {
        await AppTempCleanup.deleteFileIfExists(fallbackWav);
      }
    }
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    _ticket.withdraw();
    await NativeMusicRemover.cancel(id);
    await _ffmpegRun?.cancel();
  }

  @override
  Future<void> cleanup() async {
    // After a cancel the engine or FFmpeg may still be writing: the files go
    // once they are closed (N4). Their errors were the run's to report.
    await _worker?.then<void>((_) {}, onError: (Object _) {});
    await _session?.then<void>((_) {}, onError: (Object _) {});
    for (final path in _tempPaths) {
      final f = File(path);
      if (await f.exists()) {
        try {
          await f.delete();
        } catch (_) {}
      }
    }
    _tempPaths.clear();
  }
}

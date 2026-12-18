import 'dart:async';
import 'dart:io';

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
//   3. Saves to gallery (when `saveToGallery == true`) or keeps the output file
//      for A/B preview in `SeparateAudioResultScreen`.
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
}

class MusicRemovalTask extends MediaTask {
  MusicRemovalTask({
    required this.input,
    this.strength = 1.0,
    this.saveToGallery = true,
    this.keepResultFiles = false,
  }) : id =
           'rmmusic-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';

  final MusicRemovalInput input;
  final double strength;
  final bool saveToGallery;
  final bool keepResultFiles;

  @override
  final String id;

  @override
  TaskType get type => TaskType.audioSeparate;

  @override
  String? get sourceAssetId => input.assetId;

  /// Populated once the task completes successfully.
  MusicRemovalResult? completedResult;

  // Bounded peak memory estimate (~80 MiB regardless of track duration).
  static const int _memoryEstimateBytes = 80 * 1024 * 1024;

  final HeavyWorkTicket _ticket = HeavyWorkTicket();
  FfmpegRun? _ffmpegRun;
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
          keepResultFiles: keepResultFiles,
        )
      : null;

  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: 0.0, phase: 'prepare');

    final String sourcePath;
    final String sourceName;
    if (input.isVideo) {
      final entity = await AssetEntity.fromId(input.assetId!);
      final file = await entity?.file;
      if (_cancelled) return;
      if (entity == null || file == null || !await file.exists()) {
        throw StateError('Video input unavailable');
      }
      sourcePath = file.path;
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
    final nativeAudioPath = Platform.isAndroid
        ? p.join(tmpDir.path, 'hayn_clean_audio_$stamp.wav')
        : cleanAudioPath;
    if (!keepResultFiles) _tempPaths.add(cleanAudioPath);
    if (nativeAudioPath != cleanAudioPath) _tempPaths.add(nativeAudioPath);

    final timeline = input.isVideo
        ? await FfmpegRunner.audioTimeline(sourcePath)
        : null;
    if (_cancelled) return;

    // Run native streaming NPU/GPU/CPU inference inside the HeavyWork gate.
    final controller = StreamController<TaskEvent>();
    late MusicRemovalNativeResult nativeResult;

    final worker = HeavyWork.instance.run<MusicRemovalNativeResult>(
      estimateBytes: _memoryEstimateBytes,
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
      ticket: _ticket,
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

    try {
      if (input.isVideo) {
        yield const TaskProgress(progress: 0.88, phase: 'mux');
        final muxedPath = p.join(tmpDir.path, 'hayn_nomusic_$stamp.mp4');
        if (!keepResultFiles) _tempPaths.add(muxedPath);

        // MediaCodec returns PCM at the audio track's first presentation time.
        // The encoder accumulates samples from zero, so put that track back at
        // its original position. AVAssetReader and the PCM fallback include the
        // leading silence in their sample stream.
        final audioOffsetUs = Platform.isAndroid && !_decodedFromTimelinePcm
            ? timeline!.audioStartUs
            : 0;
        final movieDurationMs = timeline!.durationMs;

        // Lossless video stream copy + clean AAC audio (stream-copied on iOS,
        // single-encoded with MP4 priming edit-list on Android from PCM WAV).
        _ffmpegRun = await FfmpegRunner.run([
          '-y',
          '-i',
          sourcePath,
          // Bound only the replacement audio. The original video remains intact
          // even when there are no audio packets near its end.
          if (movieDurationMs != null && movieDurationMs > 0) ...[
            '-t',
            (movieDurationMs / 1000).toStringAsFixed(3),
          ],
          if (audioOffsetUs > 0) ...[
            '-itsoffset',
            (audioOffsetUs / Duration.microsecondsPerSecond).toStringAsFixed(6),
          ],
          '-i',
          nativeAudioPath,
          '-map',
          '0:v',
          '-map',
          '1:a',
          '-map',
          '0:s?',
          '-c:v',
          'copy',
          if (nativeAudioPath != cleanAudioPath) ...[
            '-c:a',
            'aac',
            '-b:a',
            '192k',
          ] else ...[
            '-c:a',
            'copy',
          ],
          '-c:s',
          'copy',
          '-movflags',
          '+faststart',
          muxedPath,
        ]);
        if (_cancelled) {
          await _ffmpegRun?.cancel();
          return;
        }
        final ok = await _ffmpegRun!.success;
        if (_cancelled) return;
        final muxedFile = File(muxedPath);
        if (!ok || !await muxedFile.exists() || await muxedFile.length() == 0) {
          throw StateError('Video remux with cleaned audio failed');
        }
        finalOutputPath = muxedPath;

        if ((keepResultFiles || !saveToGallery) &&
            nativeAudioPath != cleanAudioPath) {
          // Expose encoded .m4a (with proper priming atom) when caller inspects it.
          final encRun = await FfmpegRunner.run([
            '-y',
            '-i',
            nativeAudioPath,
            '-c:a',
            'aac',
            '-b:a',
            '192k',
            '-movflags',
            '+faststart',
            cleanAudioPath,
          ]);
          if (!await encRun.success) {
            await nativeAudioFile.copy(cleanAudioPath);
          }
        }

        if (saveToGallery) {
          yield const TaskProgress(progress: 0.94, phase: 'save');
          final saved = await GallerySaver.saveVideo(
            muxedFile,
            filename: '${p.basenameWithoutExtension(sourceName)}_no_music.mp4',
            creationDate: DateTime.now(),
          );
          if (_cancelled) return;
          if (saved == null) {
            throw StateError('Cleaned video could not be saved to gallery');
          }
          savedAssetId = saved.id;
          outputAssetIds.add(saved.id);
        }
      } else if (nativeAudioPath != cleanAudioPath) {
        // Standalone audio on Android: single AAC encode with MP4 edit-list metadata.
        _ffmpegRun = await FfmpegRunner.run([
          '-y',
          '-i',
          nativeAudioPath,
          '-c:a',
          'aac',
          '-b:a',
          '192k',
          '-movflags',
          '+faststart',
          cleanAudioPath,
        ]);
        if (_cancelled) {
          await _ffmpegRun?.cancel();
          return;
        }
        final ok = await _ffmpegRun!.success;
        if (!ok || !await File(cleanAudioPath).exists()) {
          throw StateError('Cleaned audio encode failed');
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
    );

    yield const TaskProgress(progress: 1.0, phase: 'done');
    yield const TaskSucceeded();
  }

  /// Tries direct native streaming first; if the OS decoder rejects an exotic
  /// container (e.g. MKV/Opus/OGG on iOS), decodes to mono 44.1 kHz WAV via
  /// FFmpeg and retries native inference.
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
    } on MusicRemovalCancelled {
      rethrow;
    } catch (firstErr) {
      if (_cancelled) throw const MusicRemovalCancelled();
      // Fallback: decode audio track with FFmpeg to standard WAV readable by
      // both AVAssetReader and MediaExtractor, then run native AI inference.
      final fallbackWav = p.join(tmpDir, 'hayn_fallback_pcm_$stamp.wav');
      _tempPaths.add(fallbackWav);
      try {
        _ffmpegRun = await FfmpegRunner.run([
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
        if (_cancelled) {
          await _ffmpegRun?.cancel();
          throw const MusicRemovalCancelled();
        }
        final ok = await _ffmpegRun!.success;
        if (!ok || !await File(fallbackWav).exists()) {
          rethrow;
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

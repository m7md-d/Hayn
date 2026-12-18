import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
import '../../../src/rust/api/video.dart' as rust;
import '../../audio/data/music_removal_task.dart';
import 'remove_audio_task.dart';
import 'video_compress_task.dart';
import 'video_source.dart';
import 'video_task.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Processing several videos at once (VID-33). Each video carries its own
// choices from the batch screen: compress or not, and keep its sound, remove
// the music, or remove the sound. One task runs per video; a video with both a
// sound edit and compression runs them as one task, the sound first, so only
// the final video reaches the library and it keeps the source's date and
// place (VideoCompressTask saves it).
// ─────────────────────────────────────────────────────────────────────────────

enum VideoSoundEdit { keep, removeMusic, remove }

/// One video's choices. [compress] is null when it is not compressed.
typedef VideoBatchChoice = ({
  String assetId,
  rust.VideoCompressRequest? compress,
  VideoSoundEdit sound,
});

/// The tasks that carry out [choices], one per video that has any work.
List<MediaTask> videoBatchTasks(Iterable<VideoBatchChoice> choices) => [
  for (final (:assetId, :compress, :sound) in choices)
    if (compress != null && sound != VideoSoundEdit.keep)
      VideoJobTask(assetId: assetId, compress: compress, sound: sound)
    else if (compress != null)
      VideoCompressTask(assetId: assetId, request: compress)
    else if (sound == VideoSoundEdit.remove)
      RemoveAudioTask(assetId: assetId)
    else if (sound == VideoSoundEdit.removeMusic)
      MusicRemovalTask(input: MusicRemovalInput.video(assetId: assetId)),
];

/// A sound edit, then compression of its result, as one task.
class VideoJobTask extends VideoTask {
  VideoJobTask({
    required this.assetId,
    required this.compress,
    required this.sound,
  }) : assert(sound != VideoSoundEdit.keep, 'nothing to do before compressing'),
       id = 'vjob-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';

  final String assetId;
  final rust.VideoCompressRequest compress;
  final VideoSoundEdit sound;

  @override
  final String id;

  @override
  TaskType get type => TaskType.compress;

  @override
  String? get sourceAssetId => assetId;

  /// The share of the progress bar the sound edit takes.
  static const _soundShare = 0.4;

  MediaTask? _current;
  RemoveAudioTask? _mute;
  MusicRemovalTask? _music;
  VideoCompressTask? _compress;
  bool _cancelled = false;


  @override
  bool get canRetry => true;

  @override
  MediaTask retryTask() =>
      VideoJobTask(assetId: assetId, compress: compress, sound: sound);

  @override
  Stream<TaskEvent> run() async* {
    final MediaTask soundTask;
    if (sound == VideoSoundEdit.remove) {
      soundTask = _mute = RemoveAudioTask(
        assetId: assetId,
        saveToGallery: false,
      );
    } else {
      soundTask = _music = MusicRemovalTask(
        input: MusicRemovalInput.video(assetId: assetId),
        saveToGallery: false,
      );
    }
    var succeeded = false;
    await for (final event in _step(soundTask, 0, _soundShare)) {
      if (event is TaskSucceeded) {
        succeeded = true;
      } else {
        yield event;
        if (event is TaskFailed || event is TaskCancelled) return;
      }
    }
    if (_cancelled || !succeeded) return;
    final staged = _mute?.outputFile ?? _musicOutput();
    if (staged == null || !await staged.exists()) {
      throw StateError('Sound edit produced no video');
    }
    final compressTask = _compress = VideoCompressTask(
      assetId: assetId,
      request: compress,
      stagedInput: staged,
    );
    await for (final event in _step(compressTask, _soundShare, 1)) {
      // The compression's facts are this task's: the details screen shows them.
      sourceMedia = compressTask.sourceMedia;
      targetMedia = compressTask.targetMedia;
      outputMedia = compressTask.outputMedia;
      yield event;
      if (event is TaskFailed || event is TaskCancelled) return;
    }
    outputAssetIds.addAll(compressTask.outputAssetIds);
    irreversibleDone = compressTask.irreversibleDone;
  }

  File? _musicOutput() {
    final path = _music?.completedResult?.outputPath;
    return path == null ? null : File(path);
  }

  /// [task]'s events with its progress mapped onto [from]..[to].
  Stream<TaskEvent> _step(MediaTask task, double from, double to) async* {
    _current = task;
    await for (final event in task.run()) {
      if (event is TaskProgress) {
        yield TaskProgress(
          progress: from + (to - from) * event.progress,
          phase: event.phase,
          estimatedRemaining: event.estimatedRemaining,
          mediaPosition: event.mediaPosition,
        );
      } else {
        yield event;
      }
    }
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    await _current?.cancel();
  }

  @override
  Future<void> cleanup() async {
    // The compressed copy is saved by now (or abandoned); the intermediate
    // video goes with the sound task.
    await _compress?.cleanup();
    await _mute?.cleanup();
    await _music?.cleanup();
  }
}

/// How long the chosen work should take on this phone, from the speeds
/// measured on iPhone 13 Pro and Galaxy S25 Edge (docs/27 §6, docs/29). A
/// rough guide shown with «≈»; slower phones take longer.
@immutable
class VideoBatchWork {
  const VideoBatchWork({
    this.encodedPixels = 0,
    this.musicSeconds = 0,
    this.musicVideos = 0,
    this.mutedVideos = 0,
  });

  /// Width × height × frames of every video to compress.
  final double encodedPixels;

  /// Seconds of video whose music is removed, and how many such videos.
  final double musicSeconds;
  final int musicVideos;

  final int mutedVideos;

  // The hardware encoders ran about 140 million output pixels a second on
  // both phones (HEVC 1080p at 2.2–2.4× real time, 4K at 0.68×).
  static const _pixelsPerSecond = 140e6;

  Duration estimate(TargetPlatform platform) {
    final ios = platform == TargetPlatform.iOS;
    // Music removal: 0.38× real time on the iPhone's ANE, 0.65× on the
    // S25's GPU, after loading the model once (12.4 s, 3 s cold).
    final musicRate = ios ? 0.38 : 0.65;
    final musicLoad = musicVideos > 0 ? (ios ? 12.4 : 3.0) : 0.0;
    final seconds =
        encodedPixels / _pixelsPerSecond +
        musicSeconds * musicRate +
        musicLoad +
        mutedVideos * 1.0;
    return Duration(milliseconds: (seconds * 1000).round());
  }
}

/// One compression outcome: the expected size, and whether the source is
/// already at or under the quality's bit rate (DarkVid never asks for more
/// than the source spent), so compressing would not make it smaller.
typedef VideoBatchOutcome = ({int bytes, bool alreadyCompressed});

/// What the batch screen shows for one video, read by DarkVid from the file.
typedef VideoBatchEstimate = ({
  int width,
  int height,
  Duration duration,
  double fps,
  int bytes,

  /// Per codec this phone can encode: high, medium, low.
  Map<rust.VideoCodec, List<VideoBatchOutcome>> outcomes,
});

const videoBatchQualities = [
  rust.VideoQuality.high,
  rust.VideoQuality.medium,
  rust.VideoQuality.low,
];

rust.VideoCompressRequest videoBatchRequest(
  rust.VideoCodec codec,
  rust.VideoQuality quality,
) => rust.VideoCompressRequest(
  codec: codec,
  shortSide: 0,
  fps: 0,
  videoBitrate: BigInt.zero,
  quality: quality,
  audioBitrate: BigInt.zero,
);

abstract interface class VideoBatchEstimator {
  /// Null when the video cannot be read here (not on the phone, unreadable).
  Future<VideoBatchEstimate?> estimate(String assetId);
}

/// Reads the displayed video without downloading it and plans every codec
/// and quality with DarkVid, the same plans the tasks run.
class DarkVidBatchEstimator implements VideoBatchEstimator {
  const DarkVidBatchEstimator();

  @override
  Future<VideoBatchEstimate?> estimate(String assetId) async {
    File? file;
    try {
      if (!await DarkLibCore.ensureReady()) return null;
      final entity = await AssetEntity.fromId(assetId);
      if (entity == null) return null;
      final encoders = await VideoEncoderChannel.encoders();
      file = await VideoSource.current(entity);
      final facts = await rust.videoFacts(path: file.path);
      final source = facts.videoBitrate;
      final outcomes = <rust.VideoCodec, List<VideoBatchOutcome>>{};
      for (final codec in [
        if (encoders.hevc) rust.VideoCodec.hevc,
        if (encoders.avc) rust.VideoCodec.avc,
      ]) {
        outcomes[codec] = [
          for (final quality in videoBatchQualities)
            await rust
                .videoCompressPlan(
                  path: file.path,
                  encoders: encoders,
                  request: videoBatchRequest(codec, quality),
                )
                .then(
                  (plan) => (
                    bytes: plan.estimatedBytes.toInt(),
                    alreadyCompressed:
                        source > BigInt.zero && plan.videoBitrate >= source,
                  ),
                ),
        ];
      }
      return (
        width: facts.width,
        height: facts.height,
        duration: Duration(microseconds: facts.durationUs),
        fps: facts.fps,
        bytes: await file.length(),
        outcomes: outcomes,
      );
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.darklib,
        MediaOperation.probe,
        MediaDiagnosticCode.exception,
      );
      return null;
    } finally {
      await VideoSource.release(file);
    }
  }
}

final videoBatchEstimatorProvider = Provider<VideoBatchEstimator>(
  (_) => const DarkVidBatchEstimator(),
);

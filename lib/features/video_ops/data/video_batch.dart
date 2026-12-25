import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/batch_cursor.dart';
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
// the music, or remove the sound. The videos run one after another in one
// batch task, which pauses and resumes between videos like the photo batches
// (docs/36); each video's own task runs whole. A video with both a sound edit
// and compression runs them as one task, the sound first, so only the final
// video reaches the library and it keeps the source's date and place
// (VideoCompressTask saves it).
// ─────────────────────────────────────────────────────────────────────────────

enum VideoSoundEdit { keep, removeMusic, remove }

/// One video's choices. [compress] is null when it is not compressed.
typedef VideoBatchChoice = ({
  String assetId,
  rust.VideoCompressRequest? compress,
  VideoSoundEdit sound,
});

/// The task for one video's choices; null when it has no work.
MediaTask? videoChoiceTask(VideoBatchChoice choice) {
  final (:assetId, :compress, :sound) = choice;
  if (compress != null && sound != VideoSoundEdit.keep) {
    return VideoJobTask(assetId: assetId, compress: compress, sound: sound);
  }
  if (compress != null) {
    return VideoCompressTask(assetId: assetId, request: compress);
  }
  return switch (sound) {
    VideoSoundEdit.remove => RemoveAudioTask(assetId: assetId),
    VideoSoundEdit.removeMusic => MusicRemovalTask(
      input: MusicRemovalInput.video(assetId: assetId),
    ),
    VideoSoundEdit.keep => null,
  };
}

/// What the batch screen enqueues: one video's own task, or a batch for
/// several (only a batch has Pause, docs/36). Null when nothing has work.
MediaTask? videoBatchTask(Iterable<VideoBatchChoice> choices) {
  final working = [
    for (final c in choices)
      if (c.compress != null || c.sound != VideoSoundEdit.keep) c,
  ];
  if (working.isEmpty) return null;
  if (working.length == 1) return videoChoiceTask(working.single);
  return VideoBatchTask(choices: working);
}

/// Several videos, one after another, resumable between videos (docs/36).
class VideoBatchTask extends MediaTask with BatchCursor {
  VideoBatchTask({
    required this.choices,
    String? id,
    MediaTask? Function(VideoBatchChoice)? taskFor,
  }) : _taskFor = taskFor ?? videoChoiceTask,
       id =
           id ??
           'vbatch-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';

  /// Rebuilds a batch from its journal, to go on from its next video.
  factory VideoBatchTask.fromJournal(
    String id,
    Map<String, Object?> data, {
    MediaTask? Function(VideoBatchChoice)? taskFor,
  }) => VideoBatchTask(
    id: id,
    taskFor: taskFor,
    choices: [
      for (final c in (data['choices']! as List).cast<Map<String, Object?>>())
        _choiceFrom(c),
    ],
  )..restoreCursor(data);

  final List<VideoBatchChoice> choices;
  final MediaTask? Function(VideoBatchChoice) _taskFor;

  @override
  final String id;

  @override
  TaskType get type => TaskType.compress;

  @override
  late final List<String> batchIds = [for (final c in choices) c.assetId];

  @override
  String get journalKind => 'videoBatch';

  MediaTask? _current;
  bool _cancelled = false;

  @override
  Map<String, Object?> toJournal() => {
    'choices': [for (final c in choices) _choiceTo(c)],
    ...cursorJournal(),
  };

  @override
  MediaTask? retryTask() {
    if (!canRetry) return null;
    final left = remainingIds.toSet();
    return videoBatchTask(choices.where((c) => left.contains(c.assetId)));
  }

  @override
  Stream<TaskEvent> run() async* {
    final total = choices.length;
    startBatch();
    while (batchNext < total) {
      if (_cancelled) return;
      final choice = choices[batchNext];
      // Each video runs whole; Pause and a full device stop between videos.
      if (pauseRequested) {
        yield const TaskPaused();
        return;
      }
      if (!await hasRoomFor(choice.assetId)) {
        yield const TaskPaused(PauseReason.noSpace);
        return;
      }
      yield TaskProgress(
        progress: batchNext / total,
        phase: '$batchNext/$total',
      );
      if (await AssetEntity.fromId(choice.assetId) == null) {
        skipNotFound(choice.assetId);
        continue;
      }
      final task = _taskFor(choice);
      if (task == null) {
        batchSaved++; // nothing asked of this video
        advance();
        continue;
      }
      _current = task;
      var succeeded = false;
      try {
        await for (final event in task.run()) {
          switch (event) {
            case TaskProgress(:final progress):
              yield TaskProgress(
                progress: (batchNext + progress) / total,
                phase: '${batchNext + 1}/$total',
              );
            case TaskSucceeded():
              succeeded = true;
            case TaskCancelled():
              if (_cancelled) {
                yield event;
                return;
              }
            case TaskFailed() || TaskPaused():
              break;
          }
        }
      } on NoSoundToEdit {
        succeeded = true; // no music in it: nothing to do
      } catch (_) {
        MediaDiagnostics.record(
          MediaBackend.taskRunner,
          MediaOperation.task,
          MediaDiagnosticCode.exception,
        );
      } finally {
        _current = null;
        await task.cleanup();
        // Here, as a cancel ends the run in this block: a video it caught
        // being saved is done, and Retry must not save it again (AUD-40).
        if (succeeded || task.outputAssetIds.isNotEmpty) {
          succeeded = true;
          batchSaved++;
          outputAssetIds.addAll(task.outputAssetIds);
          advance();
        }
      }
      if (!succeeded) {
        // A video that stopped because the batch was cancelled is not failed.
        if (_cancelled) return;
        // Leaving the app pauses the batch, and iOS then stops the encoder:
        // that video is not failed, Resume runs it again (AUD-40, docs/36).
        if (pauseRequested) {
          yield const TaskPaused();
          return;
        }
        await skipUnread(choice.assetId);
      }
    }
    if (_cancelled) return;
    final expected = expectedSaves;
    yield TaskProgress(progress: 1, phase: '$batchSaved/$total');
    if (batchSaved != expected) {
      MediaDiagnostics.record(
        MediaBackend.taskRunner,
        MediaOperation.task,
        MediaDiagnosticCode.incompleteBatch,
      );
      if (batchSaved == 0) throw StateError('No video was processed');
      throw IncompleteBatch(saved: batchSaved, total: expected);
    }
    yield const TaskSucceeded();
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    await _current?.cancel();
  }

  @override
  Future<void> cleanup() async {} // each video's task is cleaned as it ends

  static Map<String, Object?> _choiceTo(VideoBatchChoice c) => {
    'assetId': c.assetId,
    'sound': c.sound.name,
    if (c.compress case final r?)
      'compress': {
        'codec': r.codec.name,
        'shortSide': r.shortSide,
        'fps': r.fps,
        'videoBitrate': r.videoBitrate.toString(),
        'quality': r.quality.name,
        'audioBitrate': r.audioBitrate.toString(),
      },
  };

  static VideoBatchChoice _choiceFrom(Map<String, Object?> c) {
    final r = c['compress'] as Map<String, Object?>?;
    return (
      assetId: c['assetId']! as String,
      sound: VideoSoundEdit.values.byName(c['sound']! as String),
      compress: r == null
          ? null
          : rust.VideoCompressRequest(
              codec: rust.VideoCodec.values.byName(r['codec']! as String),
              shortSide: r['shortSide']! as int,
              fps: r['fps']! as int,
              videoBitrate: BigInt.parse(r['videoBitrate']! as String),
              quality: rust.VideoQuality.values.byName(r['quality']! as String),
              audioBitrate: BigInt.parse(r['audioBitrate']! as String),
            ),
    );
  }
}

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
        forCompression: true,
      );
    }
    var succeeded = false;
    var silent = false;
    try {
      await for (final event in _step(soundTask, 0, _soundShare)) {
        if (event is TaskSucceeded) {
          succeeded = true;
        } else {
          yield event;
          if (event is TaskFailed || event is TaskCancelled) return;
        }
      }
    } on NoSoundToEdit {
      silent = true; // the video is compressed as it is
    }
    if (_cancelled || (!succeeded && !silent)) return;
    final staged = silent ? null : _mute?.outputFile ?? _musicOutput();
    if (!silent && (staged == null || !await staged.exists())) {
      throw StateError('Sound edit produced no video');
    }
    final compressTask = _compress = VideoCompressTask(
      assetId: assetId,
      request: compress,
      stagedInput: staged,
    );
    try {
      await for (final event in _step(compressTask, _soundShare, 1)) {
        // The compression's facts are this task's: the details screen shows
        // them.
        sourceMedia = compressTask.sourceMedia;
        targetMedia = compressTask.targetMedia;
        outputMedia = compressTask.outputMedia;
        yield event;
        if (event is TaskFailed || event is TaskCancelled) return;
      }
    } finally {
      // Also when a cancel came during the save, which had gone through.
      outputAssetIds.addAll(compressTask.outputAssetIds);
      irreversibleDone = compressTask.irreversibleDone;
    }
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

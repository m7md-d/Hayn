import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
import '../../audio/data/music_removal_task.dart';
import '../../image_ops/data/gallery_saver.dart';
import 'ffmpeg_runner.dart';

// ─────────────────────────────────────────────────────────────────────────────
// RemoveAudioTask — strip the audio track from a video, 100% LOSSLESS.
//
// `-map 0:v -map 0:s? -c copy -an` copies the video (and any subtitle) streams
// VERBATIM and simply omits audio — no decode, no re-encode, so the picture is
// bit-identical and there's no codec/patent concern (CLAUDE.md §2/§6). The
// original is never touched; the muted copy is saved as a NEW gallery asset.
// Runs through the shared TaskRunner so it shows in the Tasks badge with
// progress + cancellation.
// ─────────────────────────────────────────────────────────────────────────────

class RemoveAudioTask extends MediaTask {
  RemoveAudioTask({required this.assetId, this.saveToGallery = true})
    : id = 'rmaudio-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';

  final String assetId;

  /// False keeps the muted file for the next step of a video's job
  /// ([outputFile]) instead of saving it; [cleanup] deletes it.
  final bool saveToGallery;

  /// The muted copy once the task has succeeded.
  File? get outputFile => _outPath == null ? null : File(_outPath!);

  @override
  final String id;

  @override
  TaskType get type => TaskType.stripAudio;

  @override
  String? get sourceAssetId => assetId;

  FfmpegRun? _run;
  bool _cancelled = false;
  String? _outPath;

  @override
  bool get canRetry => true;

  @override
  MediaTask retryTask() =>
      RemoveAudioTask(assetId: assetId, saveToGallery: saveToGallery);

  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: 0, phase: 'prepare');

    final entity = await AssetEntity.fromId(assetId);
    final input = await entity?.file;
    if (_cancelled) return;
    if (entity == null || input == null) {
      throw StateError('Video input or output unavailable');
    }

    // Output beside the app's temp dir. An MKV stays an MKV, as when its music
    // is removed (VID-56): MP4 takes none of its subtitles.
    final ext = MusicRemovalTask.muxedExtension(
      input.path,
      forCompression: !saveToGallery,
    );
    final dir = await getTemporaryDirectory();
    final out = p.join(
      dir.path,
      'noaudio_${DateTime.now().microsecondsSinceEpoch}$ext',
    );
    _outPath = out;

    final totalMs = await FfmpegRunner.durationMs(input.path);
    if (_cancelled) return;

    // -y overwrite, -map 0:v (+ optional subtitles), -c copy, -an drop audio,
    // +faststart so the moov atom is at the front (streams/plays immediately).
    // No per-frame progress: a stream copy is near-instant, so a coarse
    // prepare→process→save bar is plenty (and avoids coupling the event stream
    // to FFmpeg's statistics callback for no real UX gain).
    _run = await FfmpegRunner.run([
      '-y',
      '-i',
      input.path,
      '-map',
      '0:v',
      // Compression reads an MP4 and keeps no subtitles.
      if (saveToGallery) ...['-map', '0:s?'],
      if (ext == '.mkv') ...['-map', '0:t?'], // their fonts
      '-c',
      'copy',
      '-an',
      '-movflags',
      '+faststart',
      ...FfmpegRunner.videoBoxes,
      ...FfmpegRunner.takenAt(entity.createDateTime),
      out,
    ]);
    if (_cancelled) {
      await _run?.cancel();
      return;
    }
    yield TaskProgress(
      progress: 0.5,
      phase: 'process',
      estimatedRemaining: totalMs == null
          ? null
          : Duration(milliseconds: totalMs ~/ 4),
    );

    final ok = await _run!.success;
    if (_cancelled) return;
    final file = File(out);
    if (!ok || !await file.exists() || await file.length() == 0) {
      throw StateError('Video input or output unavailable');
    }

    if (!saveToGallery) {
      yield const TaskProgress(progress: 1, phase: 'done');
      yield const TaskSucceeded();
      return;
    }
    yield const TaskProgress(progress: 0.9, phase: 'save');
    final at = await entity.latlngAsync();
    if (_cancelled) return;
    final saved = await GallerySaver.saveVideo(
      file,
      filename:
          '${p.basenameWithoutExtension(await _sourceName(entity))}_muted$ext',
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

  Future<String> _sourceName(AssetEntity e) async =>
      (await e.titleAsync).isNotEmpty ? await e.titleAsync : 'video';

  @override
  Future<void> cancel() async {
    _cancelled = true;
    await _run?.cancel();
  }

  @override
  Future<void> cleanup() async {
    final path = _outPath;
    if (path == null) return;
    final f = File(path);
    if (await f.exists()) await f.delete();
  }
}

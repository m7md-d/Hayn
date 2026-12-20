import 'dart:async';
import 'dart:io';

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
// VideoEditTask trims a video by copying its samples and writing an edit list.
// The result is verified before creating a copy or attaching a reversible
// edit to the original Photos item.
// ─────────────────────────────────────────────────────────────────────────────

class VideoEditTask extends VideoTask {
  VideoEditTask({
    required this.assetId,
    required this.trim,
    this.saveOriginal = false,
    this.sourceRevision,
    this.stagedInput,
  }) : id = 'vedit-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';

  final String assetId;

  /// Shown interval to keep, end exclusive.
  final VideoTrim trim;
  final bool saveOriginal;
  final int? sourceRevision;
  final File? stagedInput;

  @override
  final String id;

  @override
  TaskType get type => TaskType.trim;

  @override
  String? get sourceAssetId => assetId;

  bool _cancelled = false;
  bool _registered = false;
  String? _outPath;
  File? _leasedInput;

  /// The DarkVid call, until it returned: the writer is done with the output
  /// and the reader with the source only then (C1).
  Future<void>? _edit;

  /// What DarkVid reported, for diagnostics and tests.
  rust.VideoEditResult? result;

  @override
  bool get canRetry => true;

  @override
  // Without the staged copy (released when done) it reads the video again.
  VideoTask retryTask() => VideoEditTask(
    assetId: assetId,
    trim: trim,
    saveOriginal: saveOriginal,
    sourceRevision: sourceRevision,
  );

  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: 0, phase: 'prepare');
    if (!await DarkLibCore.ensureReady()) {
      throw VideoFailure.engineUnavailable;
    }
    final entity = await AssetEntity.fromId(assetId);
    if (_cancelled) return;
    if (entity == null) throw VideoFailure.missing;
    final revision = sourceRevision ?? await VideoSource.revision(entity);
    if (saveOriginal &&
        (revision == null || !await VideoSource.canSave(entity))) {
      throw VideoFailure.saveFailed;
    }
    final input =
        stagedInput ??
        (_leasedInput = await VideoSource.current(entity, revision: revision));
    if (stagedInput != null) await VideoSource.verifyRevision(entity, revision);
    if (_cancelled) return;
    final facts = await rust.videoFacts(path: input.path);
    sourceMedia = VideoTaskMedia.fromFile(input, facts, await input.length());
    final ext = saveOriginal || p.extension(input.path).toLowerCase() == '.mov'
        ? '.mov'
        : '.mp4';
    targetMedia = VideoTaskMedia(
      container: ext.substring(1).toUpperCase(),
      codec: sourceMedia!.codec,
      width: facts.width,
      height: facts.height,
      durationUs: (trim.end - trim.start).inMicroseconds,
    );
    final dir = await getTemporaryDirectory();
    final out = p.join(
      dir.path,
      'vedit_${DateTime.now().microsecondsSinceEpoch}$ext',
    );
    _outPath = out;

    // A cancel during the preparation stops here. From the registration on,
    // a cancel reaches the job even while the call is still on its way (C1).
    if (_cancelled) return;
    rust.videoEditRegister(job: id);
    _registered = true;

    // The edit runs on the FRB pool; its progress is polled by job id.
    rust.VideoEditResult? result;
    Object? failure;
    var done = false;
    Future<void> edit() async {
      try {
        result = await rust.videoEdit(
          job: id,
          input: input.path,
          output: out,
          startUs: trim.start.inMicroseconds,
          endUs: trim.end.inMicroseconds,
        );
      } catch (e) {
        failure = e;
      } finally {
        done = true;
      }
    }

    _edit = edit();
    while (!done) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      if (done) break;
      yield TaskProgress(
        progress: 0.05 + 0.8 * rust.videoEditProgress(job: id),
        phase: 'process',
      );
    }
    if (_cancelled) return;
    final r = this.result = result;
    if (r == null) {
      throw VideoFailure.from(
        failure ?? VideoFailure.editFailed,
        VideoFailure.editFailed,
      );
    }

    // Read the result back: it must open, show the size asked for, and last
    // the interval asked for (to the frame).
    targetMedia = VideoTaskMedia(
      container: targetMedia!.container,
      codec: sourceMedia!.codec,
      width: r.width,
      height: r.height,
      durationUs: r.endUs - r.startUs,
    );
    await verifyVideoOutput(
      File(out),
      durationToleranceUs: facts.frameUs > 0 ? facts.frameUs : 40000,
    );

    yield const TaskProgress(progress: 0.9, phase: 'save');
    if (_cancelled) return;
    if (saveOriginal) {
      await VideoSource.saveEdit(
        entity,
        File(out),
        revision: revision!,
        adjustment: {
          'trimUs': [r.startUs, r.endUs],
        },
      );
      irreversibleDone = true;
      outputAssetIds.add(assetId);
      yield const TaskSucceeded();
      return;
    }
    final at = await entity.latlngAsync();
    final name = p.basenameWithoutExtension(
      (await entity.titleAsync).isNotEmpty ? await entity.titleAsync : 'video',
    );
    if (_cancelled) return;
    final saved = await GallerySaver.saveVideo(
      File(out),
      filename: '${name}_trim$ext',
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
    if (_registered) rust.videoEditCancel(job: id);
  }

  @override
  Future<void> cleanup() async {
    // A cancelled stream ends at a yield while DarkVid may still be copying.
    await _edit;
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

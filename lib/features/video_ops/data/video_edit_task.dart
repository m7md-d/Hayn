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
// VideoEditTask: trims and/or crops a video without re-encoding
// (DarkLib engine::video, docs/27-VIDEO-RESEARCH.md §4). Samples are copied
// byte for byte; the trim is exact to the frame through the edit list, and
// the crop is written as the platform's players read it: the clean aperture
// on iOS, the parameter-set window on Android (user decision 2026-12-02).
// The original is never touched; the result is saved as a new video with the
// source's date and place, and checked by reading it back before saving.
// ─────────────────────────────────────────────────────────────────────────────

class VideoEditTask extends MediaTask {
  VideoEditTask({required this.assetId, this.trim, this.cropFraction})
    : assert(trim != null || cropFraction != null),
      id = 'vedit-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';

  final String assetId;

  /// Shown interval to keep, end exclusive.
  final ({Duration start, Duration end})? trim;

  /// Crop as fractions of the picture as shown (rotation applied).
  final Rect? cropFraction;

  @override
  final String id;

  @override
  TaskType get type => trim == null ? TaskType.crop : TaskType.trim;

  @override
  String? get sourceAssetId => assetId;

  bool _cancelled = false;
  String? _outPath;

  /// What DarkVid reported (size, crop, cover), for diagnostics and tests.
  rust.VideoEditResult? result;

  /// How this platform's players read a lossless crop.
  static rust.VideoCropMethod get cropMethod => Platform.isIOS
      ? rust.VideoCropMethod.cleanAperture
      : rust.VideoCropMethod.parameterSets;

  /// The crop rectangle in displayed pixels for `facts`.
  static rust.VideoCrop cropFor(Rect f, rust.VideoFacts facts) {
    int px(double v, int size) => (v * size).round().clamp(0, size);
    final x = px(f.left, facts.width);
    final y = px(f.top, facts.height);
    return rust.VideoCrop(
      x: x,
      y: y,
      w: px(f.right, facts.width) - x,
      h: px(f.bottom, facts.height) - y,
      method: cropMethod,
    );
  }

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
    final facts = await rust.videoFacts(path: input.path);
    final crop = cropFraction == null ? null : cropFor(cropFraction!, facts);
    final cover = crop == null
        ? null
        : await _coverFor(
            input.path,
            facts,
            crop,
            trim?.start ?? Duration.zero,
          );

    final ext = p.extension(input.path).toLowerCase() == '.mov'
        ? '.mov'
        : '.mp4';
    final dir = await getTemporaryDirectory();
    final out = p.join(
      dir.path,
      'vedit_${DateTime.now().microsecondsSinceEpoch}$ext',
    );
    _outPath = out;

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
          startUs: trim?.start.inMicroseconds ?? 0,
          endUs: trim?.end.inMicroseconds ?? 0,
          crop: crop,
          cover: cover,
        );
      } catch (e) {
        failure = e;
      } finally {
        done = true;
      }
    }

    unawaited(edit());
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
    if (r == null) throw StateError('Video edit failed: $failure');

    // Read the result back: it must open, show the size asked for, and last
    // the interval asked for (to the frame).
    final check = await rust.videoFacts(path: out);
    if (check.width != r.width || check.height != r.height) {
      throw StateError('Video edit result has the wrong size');
    }
    if (trim != null) {
      final want = r.endUs - r.startUs;
      final slack = facts.frameUs > 0 ? facts.frameUs : 40000;
      if ((check.durationUs - want).abs() > slack) {
        throw StateError('Video edit result has the wrong duration');
      }
    }

    yield const TaskProgress(progress: 0.9, phase: 'save');
    final at = await entity.latlngAsync();
    final name = p.basenameWithoutExtension(
      (await entity.titleAsync).isNotEmpty ? await entity.titleAsync : 'video',
    );
    final saved = await GallerySaver.saveVideo(
      File(out),
      filename: '${name}_${trim != null ? 'trim' : 'crop'}$ext',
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

  /// Samsung's image resizer crashes making a thumbnail of any cropped
  /// stream larger than 4K (VID-02), and Samsung Gallery takes an embedded
  /// cover instead when there is one; so on Android such a crop carries a
  /// cover made from the uncropped source. Null elsewhere, or when the frame
  /// cannot be read (the crop still goes ahead, without a cover).
  static Future<Uint8List?> _coverFor(
    String path,
    rust.VideoFacts facts,
    rust.VideoCrop crop,
    Duration at,
  ) async {
    if (!Platform.isAndroid ||
        crop.method != rust.VideoCropMethod.parameterSets) {
      return null;
    }
    if ((facts.width > facts.height ? facts.width : facts.height) <= 4096) {
      return null;
    }
    try {
      return await const MethodChannel(
        'hayn/video',
      ).invokeMethod<Uint8List>('coverFrame', {
        'path': path,
        'timeUs': 0,
        'x': crop.x,
        'y': crop.y,
        'w': crop.w,
        'h': crop.h,
        'shownW': facts.width,
        'shownH': facts.height,
        'edge': 960,
      });
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    rust.videoEditCancel(job: id);
  }

  @override
  Future<void> cleanup() async {
    final path = _outPath;
    if (path == null) return;
    final f = File(path);
    if (await f.exists()) await f.delete();
  }
}

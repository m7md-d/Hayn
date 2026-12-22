import 'dart:io';

import 'package:path/path.dart' as p;

import '../../../core/isolates/media_task.dart';
import '../../../src/rust/api/video.dart' as rust;
import 'video_failure.dart';

String videoCodecName(String codec) => switch (codec) {
  'avc1' || 'avc3' => 'H.264',
  'hvc1' || 'hev1' || 'dvhe' || 'dvh1' => 'HEVC',
  'av01' => 'AV1',
  'vp09' => 'VP9',
  _ => codec,
};

class VideoTaskMedia {
  const VideoTaskMedia({
    required this.container,
    required this.codec,
    required this.width,
    required this.height,
    required this.durationUs,
    this.fps,
    this.bitrate,
    this.bytes,
  });

  factory VideoTaskMedia.fromFile(
    File file,
    rust.VideoFacts facts,
    int bytes,
  ) => VideoTaskMedia(
    container: p.extension(file.path).replaceFirst('.', '').toUpperCase(),
    codec: videoCodecName(facts.codec),
    width: facts.width,
    height: facts.height,
    durationUs: facts.durationUs,
    fps: facts.fps > 0 ? facts.fps : null,
    bitrate: facts.videoBitrate > BigInt.zero
        ? facts.videoBitrate.toInt()
        : null,
    bytes: bytes,
  );

  final String container;
  final String codec;
  final int width;
  final int height;
  final int durationUs;
  final double? fps;
  final int? bitrate;
  final int? bytes;
}

class VideoOutputMismatch implements Exception {
  const VideoOutputMismatch({
    required this.dimensions,
    required this.duration,
    required this.codec,
  });

  final bool dimensions;
  final bool duration;
  final bool codec;
}

/// [planned] at the size the encoder reported, when it took no picture as
/// small (`encoderResized`): Media3's fallback scales up to the smallest
/// size the hardware takes. Kept only when larger on both sides and of the
/// planned shape, so a crop or scale the encoder dropped is still caught
/// (VID-51, user decision 2026-12-22). Null when the report says otherwise.
VideoTaskMedia? encoderResizedTarget(
  VideoTaskMedia planned,
  Map<String, Object?> report,
) {
  var (w, h) = (report['width'], report['height']);
  if (report['encoderResized'] != true || w is! int || h is! int) return null;
  // The report may give the stored size of a rotated picture.
  if ((w > h) != (planned.width > planned.height)) (w, h) = (h, w);
  final shape = (w * planned.height - h * planned.width).abs();
  if (w < planned.width ||
      h < planned.height ||
      shape > 2 * (planned.width + planned.height)) {
    return null;
  }
  return VideoTaskMedia(
    container: planned.container,
    codec: planned.codec,
    width: w,
    height: h,
    durationUs: planned.durationUs,
    fps: planned.fps,
    bitrate: planned.bitrate,
    bytes: planned.bytes,
  );
}

abstract class VideoTask extends MediaTask {
  VideoTaskMedia? sourceMedia;
  VideoTaskMedia? targetMedia;
  VideoTaskMedia? outputMedia;

  Future<void> verifyVideoOutput(
    File file, {
    required int durationToleranceUs,
    int dimensionTolerance = 0,
  }) async {
    final expected = targetMedia!;
    final VideoTaskMedia measured;
    try {
      final facts = await rust.videoFacts(path: file.path);
      measured = VideoTaskMedia.fromFile(file, facts, await file.length());
    } catch (_) {
      throw VideoFailure.outputUnreadable;
    }
    outputMedia = measured;
    final dimensions =
        (measured.width - expected.width).abs() > dimensionTolerance ||
        (measured.height - expected.height).abs() > dimensionTolerance;
    final duration =
        (measured.durationUs - expected.durationUs).abs() > durationToleranceUs;
    final codec = measured.codec != expected.codec;
    if (dimensions || duration || codec) {
      throw VideoOutputMismatch(
        dimensions: dimensions,
        duration: duration,
        codec: codec,
      );
    }
  }
}

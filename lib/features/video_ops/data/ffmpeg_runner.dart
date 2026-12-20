import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new_min/ffmpeg_kit.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:ffmpeg_kit_flutter_new_min/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min/ffprobe_session.dart';
import 'package:ffmpeg_kit_flutter_new_min/return_code.dart';
import 'package:ffmpeg_kit_flutter_new_min/statistics.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/diagnostics/media_diagnostics.dart';

// ─────────────────────────────────────────────────────────────────────────────
// FfmpegRunner — the single seam between the app and the FFmpeg engine
// (ffmpeg_kit_flutter_new_min, LGPL — CLAUDE.md §6). Every video/audio task
// drives FFmpeg through here so cancellation, progress and "did it actually
// succeed" are handled in ONE place, and the package import lives behind this
// façade (swapping the engine later touches only this file).
//
// Commands are built with explicit argument LISTS (`executeWithArgumentsAsync`),
// never an interpolated string — a filename with a space or quote can't break
// or inject into the command line that way.
// ─────────────────────────────────────────────────────────────────────────────

/// A running FFmpeg session that can be awaited for success and cancelled.
class FfmpegRun {
  FfmpegRun._(this._sessionId, this._done);

  @visibleForTesting
  FfmpegRun.forTest(int sessionId, Future<bool> done) : this._(sessionId, done);

  final int? _sessionId;
  final Future<bool> _done;

  /// The one cancel worker of this session, shared by every caller (C3).
  Future<void>? _cancelling;

  /// Completes true when FFmpeg returned success (exit 0), false on error OR
  /// cancellation — the caller treats both as "no output produced".
  Future<bool> get success => _done;

  /// Ask FFmpeg to stop this session; [success] then completes false.
  Future<void> cancel() {
    final id = _sessionId;
    if (id == null) return Future.value();
    return _cancelling ??= _cancel(id);
  }

  Future<void> _cancel(int id) async {
    // One listener on the session for the whole loop: a Future.any per round
    // added one each time, held until the session ended (C3).
    var finished = false;
    unawaited(_done.whenComplete(() => finished = true));
    try {
      // On Android the session is queued when the start call returns, and a
      // cancel that comes before the engine has picked it up is lost: the
      // run then goes to the end (RUN-03). Asking again until it completes
      // costs nothing on a running session.
      while (!finished) {
        await FFmpegKit.cancel(id);
        if (finished) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    } finally {
      // Even a rejected cancel request must not trigger cleanup while the
      // native session can still be writing to its output files.
      await _done;
    }
  }
}

abstract final class FfmpegRunner {
  /// Run FFmpeg with [args]. [onProgress] receives the processed media time in
  /// milliseconds (pair it with the clip duration for a 0–1 bar). The returned
  /// [FfmpegRun] exposes success + cancellation. Never throws — a failed launch
  /// resolves to `success == false`.
  static Future<FfmpegRun> run(
    List<String> args, {
    void Function(int timeMs)? onProgress,
  }) async {
    try {
      final completer = Completer<bool>();
      final session = await FFmpegKit.executeWithArgumentsAsync(
        args,
        (session) async {
          var succeeded = false;
          try {
            succeeded = ReturnCode.isSuccess(await session.getReturnCode());
          } catch (_) {
            MediaDiagnostics.record(
              MediaBackend.ffmpeg,
              MediaOperation.task,
              MediaDiagnosticCode.exception,
            );
          } finally {
            if (!completer.isCompleted) completer.complete(succeeded);
          }
        },
        null,
        onProgress == null ? null : (Statistics s) => onProgress(s.getTime()),
      );
      return FfmpegRun._(session.getSessionId(), completer.future);
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.ffmpeg,
        MediaOperation.task,
        MediaDiagnosticCode.exception,
      );
      return FfmpegRun._(null, Future<bool>.value(false));
    }
  }

  /// AVIF demuxers can expose the cover image and auxiliary alpha in
  /// addition to the timed tracks. Only timed tracks belong in a sequence.
  static Future<List<int>> animationTracks(String path, int count) async {
    final info = (await FFprobeKit.getMediaInformation(
      path,
    )).getMediaInformation();
    return [
      for (final stream in info?.getStreams() ?? [])
        if (stream.getCodec() == 'av1' &&
            int.tryParse('${stream.getProperty('nb_frames')}') == count)
          stream.getIndex()!,
    ];
  }

  static Future<({int width, int height, List<int> delays})?> animationTiming(
    String path,
    int count,
  ) async {
    final tracks = await animationTracks(path, count);
    if (tracks.isEmpty) return null;
    final session = await FFprobeKit.executeWithArguments([
      '-v',
      'error',
      '-select_streams',
      '${tracks.first}',
      '-show_entries',
      'stream=width,height:packet=pts_time,duration_time',
      '-of',
      'json',
      path,
    ]);
    if (!ReturnCode.isSuccess(await session.getReturnCode())) return null;
    final json = jsonDecode(await session.getOutput() ?? '{}') as Map;
    final streams = json['streams'] as List?;
    if (streams == null || streams.length != 1) return null;
    final packets = (json['packets'] as List?) ?? [];
    final delays = <int>[];
    var elapsed = 0;
    for (final packet in packets) {
      final start = double.tryParse('${packet['pts_time']}');
      final duration = double.tryParse('${packet['duration_time']}');
      if (start == null ||
          duration == null ||
          (start * 1000).round() != elapsed) {
        return null;
      }
      final ms = (duration * 1000).round();
      delays.add(ms);
      elapsed += ms;
    }
    return (
      width: streams.single['width'] as int,
      height: streams.single['height'] as int,
      delays: delays,
    );
  }

  /// Presentation timestamps from decoded frames. In particular this does
  /// not infer a frame number from average FPS on variable-rate video.
  ///
  /// Decodes every frame: the fallback where the sample tables do not settle
  /// the times (`VideoFrameTimes`, T1). [onStarted] gets the session, to be
  /// cancelled when its screen goes; the JSON is read off this isolate.
  static Future<List<int>> stillFrameTimes(
    String path, {
    bool allowHdr = false,
    void Function(FfmpegRun run)? onStarted,
  }) async {
    final completion = Completer<FFprobeSession>();
    final started = await FFprobeKit.executeWithArgumentsAsync([
      '-v',
      'error',
      '-select_streams',
      'V:0',
      '-show_frames',
      '-show_entries',
      'frame=best_effort_timestamp_time,color_transfer'
          ':format=start_time:stream=color_transfer',
      '-of',
      'json',
      path,
    ], completion.complete);
    onStarted?.call(
      FfmpegRun._(
        started.getSessionId(),
        completion.future.then((s) async {
          try {
            return ReturnCode.isSuccess(await s.getReturnCode());
          } catch (_) {
            return false;
          }
        }),
      ),
    );
    final session = await completion.future;
    if (!ReturnCode.isSuccess(await session.getReturnCode())) {
      throw const FormatException('Video frame timeline unavailable');
    }
    final output = await session.getOutput() ?? '{}';
    return Isolate.run(() => _frameTimes(output, allowHdr: allowHdr));
  }

  static List<int> _frameTimes(String output, {required bool allowHdr}) {
    final json = jsonDecode(output) as Map;
    final streams = json['streams'] as List?;
    // The decoded frame carries what the stream signals; the stream entry
    // can hold only the container's "unspecified" (FFmpegKit 8.1.2, VID-45).
    final frames = json['frames'] as List?;
    final hdr = [
      frames?.firstOrNull?['color_transfer'],
      streams?.firstOrNull?['color_transfer'],
    ].any((t) => t == 'smpte2084' || t == 'arib-std-b67');
    if (!allowHdr && hdr) {
      throw UnsupportedError('HDR still frame requires tone mapping');
    }
    final start = double.tryParse('${json['format']?['start_time']}') ?? 0;
    final times = <int>[];
    for (final frame in (json['frames'] as List? ?? [])) {
      final time = double.tryParse('${frame['best_effort_timestamp_time']}');
      if (time == null || !time.isFinite) continue;
      final us = ((time - start) * 1000000).round();
      if (us >= 0 && (times.isEmpty || us > times.last)) times.add(us);
    }
    return times;
  }

  static Future<Uint8List> videoStill(
    String path, {
    required int timestampUs,
    int? maxEdge,
    Future<void> Function(FfmpegRun)? onStarted,
  }) async {
    final dir = await (await getTemporaryDirectory()).createTemp(
      'still-frame-',
    );
    final output = File('${dir.path}/frame.png');
    try {
      final session = await run([
        '-ss',
        (timestampUs / Duration.microsecondsPerSecond).toStringAsFixed(6),
        '-i',
        path,
        '-map',
        '0:V:0',
        if (maxEdge != null) ...[
          '-vf',
          "scale='min(iw,$maxEdge)':'min(ih,$maxEdge)':force_original_aspect_ratio=decrease",
        ],
        '-frames:v',
        '1',
        output.path,
      ]);
      await onStarted?.call(session);
      if (!await session.success || !await output.exists()) {
        throw const FormatException('Could not decode video frame');
      }
      return await output.readAsBytes();
    } finally {
      await dir.delete(recursive: true);
    }
  }

  /// The clip's duration in milliseconds via ffprobe, or null if unknown
  /// (the progress bar then falls back to indeterminate).
  static Future<int?> durationMs(String path) async =>
      (await audioTimeline(path)).durationMs;

  /// The first audio stream's position relative to the movie's presentation
  /// origin. Some decoders return PCM starting at that stream's first sample.
  static Future<({int? durationMs, int audioStartUs})> audioTimeline(
    String path,
  ) async {
    try {
      final session = await FFprobeKit.getMediaInformation(path);
      final info = session.getMediaInformation();
      double? time(Object? input) {
        final value = double.tryParse('$input');
        return value != null && value.isFinite ? value : null;
      }

      final duration = time(info?.getDuration());
      final origin = time(info?.getStartTime()) ?? 0;
      final audio = info
          ?.getStreams()
          .where((stream) => stream.getType() == 'audio')
          .firstOrNull;
      final start = time(audio?.getProperty('start_time'));
      return (
        durationMs: duration == null ? null : (duration * 1000).round(),
        audioStartUs: start == null || start <= origin
            ? 0
            : ((start - origin) * Duration.microsecondsPerSecond).round(),
      );
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.ffmpeg,
        MediaOperation.probe,
        MediaDiagnosticCode.exception,
      );
      return (durationMs: null, audioStartUs: 0);
    }
  }
}

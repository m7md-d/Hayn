import 'dart:async';
import 'dart:convert';

import 'package:ffmpeg_kit_flutter_new_min/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min/return_code.dart';
import 'package:ffmpeg_kit_flutter_new_min/statistics.dart';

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

  final int? _sessionId;
  final Future<bool> _done;

  /// Completes true when FFmpeg returned success (exit 0), false on error OR
  /// cancellation — the caller treats both as "no output produced".
  Future<bool> get success => _done;

  /// Ask FFmpeg to stop this session; [success] then completes false.
  Future<void> cancel() async {
    final id = _sessionId;
    if (id != null) {
      try {
        await FFmpegKit.cancel(id);
      } finally {
        // Even a rejected cancel request must not trigger cleanup while the
        // native session can still be writing to its output files.
        await _done;
      }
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
          (start * 1000).round() != elapsed)
        return null;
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
  static Future<List<int>> stillFrameTimes(String path) async {
    final session = await FFprobeKit.executeWithArguments([
      '-v',
      'error',
      '-select_streams',
      'V:0',
      '-show_frames',
      '-show_entries',
      'frame=best_effort_timestamp_time:format=start_time:stream=color_transfer',
      '-of',
      'json',
      path,
    ]);
    if (!ReturnCode.isSuccess(await session.getReturnCode())) {
      throw const FormatException('Video frame timeline unavailable');
    }
    final json = jsonDecode(await session.getOutput() ?? '{}') as Map;
    final streams = json['streams'] as List?;
    final transfer = streams?.firstOrNull?['color_transfer'];
    if (transfer == 'smpte2084' || transfer == 'arib-std-b67') {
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

  /// The clip's duration in milliseconds via ffprobe, or null if unknown
  /// (the progress bar then falls back to indeterminate).
  static Future<int?> durationMs(String path) async {
    try {
      final session = await FFprobeKit.getMediaInformation(path);
      final info = session.getMediaInformation();
      final secs = double.tryParse(info?.getDuration() ?? '');
      return secs == null ? null : (secs * 1000).round();
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.ffmpeg,
        MediaOperation.probe,
        MediaDiagnosticCode.exception,
      );
      return null;
    }
  }
}

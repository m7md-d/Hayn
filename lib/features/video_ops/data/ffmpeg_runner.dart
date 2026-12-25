import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new_min/ffmpeg_kit.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:ffmpeg_kit_flutter_new_min/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min/ffprobe_session.dart';
import 'package:ffmpeg_kit_flutter_new_min/return_code.dart';
import 'package:ffmpeg_kit_flutter_new_min/statistics.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/diagnostics/media_diagnostics.dart';
import 'video_colours.dart';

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
    // On Android the session is queued when the start call returns, and a
    // cancel that comes before the engine has picked it up is lost: the run
    // then goes to the end (RUN-03). Asking again every 50 ms until it
    // completes costs nothing on a running session. A timer asks, so the
    // return follows the session's end at once rather than the rest of a
    // sleep, with one listener on the session (C3).
    Object? rejected;
    StackTrace? trace;
    var asking = false;
    late final Timer timer;
    Future<void> ask() async {
      if (asking || rejected != null) return; // the last request first
      asking = true;
      try {
        await FFmpegKit.cancel(id);
      } catch (e, st) {
        (rejected, trace) = (e, st);
        timer.cancel();
      } finally {
        asking = false;
      }
    }

    timer = Timer.periodic(const Duration(milliseconds: 50), (_) => ask());
    unawaited(ask());
    try {
      // Even a rejected cancel request must not trigger cleanup while the
      // native session can still be writing to its output files.
      await _done;
    } finally {
      timer.cancel();
    }
    if (rejected case final error?) Error.throwWithStackTrace(error, trace!);
  }
}

abstract final class FfmpegRunner {
  /// Output options for a copy of a video taken at [at]: FFmpeg drops the
  /// date, and Android's gallery reads it from the file alone (AUD-37). The
  /// place goes along by itself.
  static List<String> takenAt(DateTime? at) => at == null
      ? const []
      : ['-metadata', 'creation_time=${at.toUtc().toIso8601String()}'];

  /// Has FFmpeg write a copied video's Dolby Vision configuration and 360°
  /// projection to an MP4: it leaves both out otherwise (AUD-61).
  static const videoBoxes = ['-strict', 'unofficial'];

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

  /// Presentation timestamps of the first video stream, in microseconds
  /// from its start. In particular this does not infer a frame number from
  /// average FPS on variable-rate video.
  ///
  /// The fallback where the sample tables do not settle the times
  /// (`VideoFrameTimes`, T1). Read from the container's packets, not by
  /// decoding (VID-47): milliseconds for a long video, so a closed screen
  /// leaves nothing running (FFprobe ignores a cancel). Only where packets
  /// carry no presentation time (AVI with B-frames) are the frames decoded.
  /// Without [allowHdr] the first frame alone is decoded, for the transfer
  /// the stream signals (VID-45). [onStarted] gets each session.
  static Future<List<int>> stillFrameTimes(
    String path, {
    bool allowHdr = false,
    void Function(FfmpegRun run)? onStarted,
  }) async {
    if (!allowHdr) {
      final first = await _probe(path, [
        '-read_intervals',
        '%+#1',
        '-show_frames',
        '-show_entries',
        'frame=color_transfer:stream=color_transfer',
      ], onStarted);
      if (await Isolate.run(() => _hdr(first))) {
        throw UnsupportedError('HDR still frame requires tone mapping');
      }
    }
    final packets = await _probe(path, [
      '-show_packets',
      '-show_entries',
      'packet=pts_time,flags:format=start_time',
    ], onStarted);
    final times = await Isolate.run(() => _packetTimes(packets));
    if (times != null) return times;
    MediaDiagnostics.record(
      MediaBackend.ffmpeg,
      MediaOperation.probe,
      MediaDiagnosticCode.unsupportedSource,
    );
    final frames = await _probe(path, [
      '-show_frames',
      '-show_entries',
      'frame=best_effort_timestamp_time:format=start_time',
    ], onStarted);
    return Isolate.run(() => _decodedTimes(frames));
  }

  /// One FFprobe run on the first video stream, as JSON text. On Android
  /// `getOutput` waits for the logs to arrive, about 500 ms a session on
  /// the Galaxy; FFprobe's `-o` would skip that, but FFmpegKit 8.1.2 keeps
  /// the first session's file name and refuses every later one (VID-47).
  static Future<String> _probe(
    String path,
    List<String> args,
    void Function(FfmpegRun run)? onStarted,
  ) async {
    final completion = Completer<FFprobeSession>();
    final started = await FFprobeKit.executeWithArgumentsAsync([
      '-v',
      'error',
      '-select_streams',
      'V:0',
      ...args,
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
    return await session.getOutput() ?? '{}';
  }

  /// Whether the video is larger than SD and names no colour matrix.
  static Future<bool> unsaidHd(
    String path, {
    void Function(FfmpegRun run)? onStarted,
  }) async {
    final output = await _probe(path, [
      '-show_entries',
      'stream=width,height,color_space',
    ], onStarted);
    final stream = ((jsonDecode(output) as Map)['streams'] as List).first;
    final (w, h) = (stream['width'] as int, stream['height'] as int);
    return (stream['color_space'] ?? 'unknown') == 'unknown' &&
        (math.max(w, h) > 720 || math.min(w, h) > 576);
  }

  /// PQ or HLG: the decoded frame carries what the stream signals; the
  /// stream entry can hold only the container's "unspecified" (FFmpegKit
  /// 8.1.2, VID-45).
  static bool _hdr(String output) {
    final json = jsonDecode(output) as Map;
    return [
      (json['frames'] as List?)?.firstOrNull?['color_transfer'],
      (json['streams'] as List?)?.firstOrNull?['color_transfer'],
    ].any((t) => t == 'smpte2084' || t == 'arib-std-b67');
  }

  /// Each shown packet's time, sorted; packets an edit list drops are
  /// flagged D. Null when one has no presentation time.
  static List<int>? _packetTimes(String output) {
    final json = jsonDecode(output) as Map;
    final start = double.tryParse('${json['format']?['start_time']}') ?? 0;
    final times = <int>{};
    for (final packet in (json['packets'] as List? ?? [])) {
      if ('${packet['flags']}'.contains('D')) continue;
      final time = double.tryParse('${packet['pts_time']}');
      if (time == null || !time.isFinite) return null;
      final us = ((time - start) * 1000000).round();
      if (us >= 0) times.add(us);
    }
    return times.toList()..sort();
  }

  /// The decoder's times, in output order, kept while they increase.
  static List<int> _decodedTimes(String output) {
    final json = jsonDecode(output) as Map;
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

  /// [keyframe]: the keyframe at or before [timestampUs], the only frame
  /// decoded, rather than every frame from it to that time (T2).
  static Future<Uint8List> videoStill(
    String path, {
    required int timestampUs,
    int? maxEdge,
    bool keyframe = false,
    Future<void> Function(FfmpegRun)? onStarted,
  }) async {
    final dir = await (await getTemporaryDirectory()).createTemp(
      'still-frame-',
    );
    final output = File('${dir.path}/frame.png');
    try {
      final filters = [
        // A strip's picture does not wait for FFprobe.
        ...await VideoColours.filters(
          path,
          probe: !keyframe,
          onStarted: onStarted,
        ),
        if (maxEdge != null)
          "scale='min(iw,$maxEdge)':'min(ih,$maxEdge)'"
              ':force_original_aspect_ratio=decrease',
      ];
      final session = await run([
        // The keyframe at or before the time. Its timestamp is before -ss;
        // without -copyts the image muxer drops it and the next keyframe
        // comes out instead.
        if (keyframe) ...[
          '-copyts',
          '-noaccurate_seek',
          '-skip_frame',
          'nokey',
        ],
        '-ss',
        (timestampUs / Duration.microsecondsPerSecond).toStringAsFixed(6),
        '-i',
        path,
        '-map',
        '0:V:0',
        if (filters.isNotEmpty) ...['-vf', filters.join(',')],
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
  /// A file that cannot be read counts as having audio.
  static Future<({int? durationMs, int audioStartUs, bool hasAudio})>
  audioTimeline(String path) async {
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
        hasAudio: info == null || audio != null,
      );
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.ffmpeg,
        MediaOperation.probe,
        MediaDiagnosticCode.exception,
      );
      return (durationMs: null, audioStartUs: 0, hasAudio: true);
    }
  }
}

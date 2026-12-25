import 'dart:io';

import '../../../core/darklib/darklib.dart';
import '../../../src/rust/api/video.dart' as rust;
import 'ffmpeg_runner.dart';

/// The filter that tells FFmpeg a video is BT.709 where its stream does not
/// say so (AUD-63). FFmpeg then reads BT.601, and the greens and reds of what
/// it makes are off from the video as it plays.
abstract final class VideoColours {
  static ({String key, bool? unsaid})? _last;

  /// First in the filters of an FFmpeg run that reads [path], as is, or
  /// empty. Without [probe] a file DarkVid cannot settle (MKV, VP9) gives
  /// none, instead of a wait for FFprobe.
  static Future<List<String>> filters(
    String path, {
    bool probe = true,
    void Function(FfmpegRun run)? onStarted,
  }) async {
    // Once for the frames read one by one from the same file.
    final stat = File(path).statSync();
    final key = '$path ${stat.size} ${stat.modified}';
    var unsaid = _last?.key == key ? _last!.unsaid : await _fromStream(path);
    if (unsaid == null && probe) {
      try {
        unsaid = await FfmpegRunner.unsaidHd(path, onStarted: onStarted);
      } catch (_) {
        // The run itself reports a file FFmpeg cannot read.
      }
    }
    _last = (key: key, unsaid: unsaid);
    return [if (unsaid ?? false) 'setparams=colorspace=bt709'];
  }

  static Future<bool?> _fromStream(String path) async {
    try {
      if (!await DarkLibCore.ensureReady()) return null;
      return await rust.videoUnsaidBt709(path: path);
    } catch (_) {
      return null; // not a file DarkVid reads
    }
  }
}

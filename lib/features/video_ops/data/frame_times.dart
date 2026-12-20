import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../src/rust/api/video.dart' as rust;

/// When each video frame is shown, from the file's sample tables (T1): the
/// times ffprobe gave by decoding every frame (`FfmpegRunner.stillFrameTimes`,
/// best_effort_timestamp_time less start_time, in microseconds), without the
/// decode, the JSON or the FFprobe session. DarkVid answers only where the
/// tables settle them (one video track, the editor's edit lists, nothing
/// delayed, the first frame at 0); tool/video_research/check_frame_times.py
/// compares it with ffprobe on CFR, VFR, B-frames, edit lists and phone
/// recordings.
abstract final class VideoFrameTimes {
  /// The times, or null where the caller must ask FFprobe: the tables do
  /// not settle them, or DarkLib cannot read the file (recorded). Without
  /// [allowHdr] a PQ, HLG or Dolby Vision video is refused, as still frames
  /// would need tone mapping; and where DarkVid cannot tell the transfer
  /// (no `colr` value and no SPS it reads), FFprobe, which reads it from the
  /// stream, decides (REV-03).
  static Future<List<int>?> fromTables(
    String path, {
    bool allowHdr = false,
  }) async {
    try {
      if (!await DarkLibCore.ensureReady()) return _fallback();
      // The raw 64-bit list: FRB's wrapper reads each element as a BigInt.
      final times = (await rust.videoFrameTimes(path: path))?.inner;
      if (times == null || times.isEmpty) return _fallback();
      if (!allowHdr) {
        final facts = await rust.videoFacts(path: path);
        if (facts.transfer == 16 || facts.transfer == 18 || facts.dolbyVision) {
          throw UnsupportedError('HDR still frame requires tone mapping');
        }
        if (facts.transfer == 0) return _fallback();
      }
      return times;
    } on UnsupportedError {
      rethrow;
    } catch (_) {
      return _fallback();
    }
  }

  static List<int>? _fallback() {
    MediaDiagnostics.record(
      MediaBackend.darklib,
      MediaOperation.probe,
      MediaDiagnosticCode.unsupportedSource,
    );
    return null;
  }
}

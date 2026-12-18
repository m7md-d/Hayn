import 'package:flutter/services.dart';

/// Capabilities reported by the on-device music removal engine.
class MusicRemovalCapabilities {
  const MusicRemovalCapabilities({
    required this.available,
    required this.model,
    required this.accelerator,
    required this.sampleRate,
    required this.chunkSamples,
    required this.hopSamples,
  });

  final bool available;
  final String model;
  final String accelerator;
  final int sampleRate;
  final int chunkSamples;
  final int hopSamples;

  static const unavailable = MusicRemovalCapabilities(
    available: false,
    model: '',
    accelerator: '',
    sampleRate: 44100,
    chunkSamples: 130560,
    hopSamples: 65536,
  );
}

/// Metrics returned after one native music removal pass finishes.
class MusicRemovalNativeResult {
  const MusicRemovalNativeResult({
    required this.outputPath,
    required this.sampleRate,
    required this.samples,
    required this.chunks,
    required this.elapsedMs,
    required this.accelerator,
    this.timingsMs = const {},
  });

  final String outputPath;
  final int sampleRate;
  final int samples;
  final int chunks;
  final int elapsedMs;
  final String accelerator;
  final Map<String, int> timingsMs;

  double get durationSeconds => sampleRate > 0 ? samples / sampleRate : 0;
  double get realtimeFactor =>
      durationSeconds > 0 ? (elapsedMs / 1000.0) / durationSeconds : 0;
}

/// Audio file chosen via the native platform document picker.
class PickedAudioFile {
  const PickedAudioFile({required this.path, required this.name});

  final String path;
  final String name;
}

/// Typed cancellation exception raised when the native engine honours cancel().
class MusicRemovalCancelled implements Exception {
  const MusicRemovalCancelled();

  @override
  String toString() => 'Music removal cancelled';
}

/// A native failure with the platform's code and reason (N3). `source`: the
/// demuxer or decoder refused the input, which FFmpeg's PCM may still serve.
/// Any other code (`process`: the model, memory or destination) is final.
class MusicRemovalFailure implements Exception {
  const MusicRemovalFailure(this.code, this.message);

  final String code;
  final String? message;

  bool get sourceRejected => code == 'source';

  @override
  String toString() => 'Music removal failed ($code): ${message ?? ''}';
}

/// Platform bridge to `MusicRemoverNative` (iOS CoreML ANE) and
/// `MusicRemover` (Android LiteRT NPU/GPU/CPU).
class NativeMusicRemover {
  NativeMusicRemover._();

  static const MethodChannel _channel = MethodChannel('hayn/music_removal');

  static Future<MusicRemovalCapabilities> capabilities() async {
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'capabilities',
      );
      if (raw == null) return MusicRemovalCapabilities.unavailable;
      return MusicRemovalCapabilities(
        available: raw['available'] == true,
        model: (raw['model'] as String?) ?? '',
        accelerator: (raw['accelerator'] as String?) ?? '',
        sampleRate: (raw['sampleRate'] as num?)?.toInt() ?? 44100,
        chunkSamples: (raw['chunkSamples'] as num?)?.toInt() ?? 130560,
        hopSamples: (raw['hopSamples'] as num?)?.toInt() ?? 65536,
      );
    } on MissingPluginException {
      return MusicRemovalCapabilities.unavailable;
    } on PlatformException {
      return MusicRemovalCapabilities.unavailable;
    }
  }

  /// Streams `inputPath` (video or audio), removes music while preserving speech
  /// and SFX, and writes clean mono 44.1 kHz AAC (.m4a) to `outputAudioPath`.
  static Future<MusicRemovalNativeResult> process({
    required String id,
    required String inputPath,
    required String outputAudioPath,
    double strength = 1.0,
  }) async {
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('process', {
        'id': id,
        'inputPath': inputPath,
        'outputAudioPath': outputAudioPath,
        'strength': strength.clamp(0.0, 1.0),
      });
      if (raw == null) {
        throw StateError('Music removal returned no output');
      }
      final timings = raw['timingsMs'] as Map? ?? const {};
      return MusicRemovalNativeResult(
        outputPath: (raw['outputPath'] as String?) ?? outputAudioPath,
        sampleRate: (raw['sampleRate'] as num?)?.toInt() ?? 44100,
        samples: (raw['samples'] as num?)?.toInt() ?? 0,
        chunks: (raw['chunks'] as num?)?.toInt() ?? 0,
        elapsedMs: (raw['elapsedMs'] as num?)?.toInt() ?? 0,
        accelerator: (raw['accelerator'] as String?) ?? '',
        timingsMs: {
          for (final MapEntry(key: key, value: value) in timings.entries)
            if (key is String && value is int) key: value,
        },
      );
    } on PlatformException catch (e) {
      if (e.code == 'cancelled') {
        throw const MusicRemovalCancelled();
      }
      throw MusicRemovalFailure(e.code, e.message);
    }
  }

  static Future<double> progress(String id) async {
    try {
      final v = await _channel.invokeMethod<num>('progress', {'id': id});
      return (v?.toDouble() ?? 0.0).clamp(0.0, 1.0);
    } catch (_) {
      return 0.0;
    }
  }

  static Future<void> cancel(String id) async {
    try {
      await _channel.invokeMethod<void>('cancel', {'id': id});
    } catch (_) {
      // Best-effort cancellation on shutdown or missing channel.
    }
  }

  /// Opens the native Files / Documents picker filtered to audio files.
  static Future<PickedAudioFile?> pickAudioFile() async {
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'pickAudioFile',
      );
      if (raw == null) return null;
      final path = raw['path'] as String?;
      final name = raw['name'] as String?;
      if (path == null || path.isEmpty) return null;
      return PickedAudioFile(path: path, name: name ?? 'audio');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Saves a standalone audio file to the OS audio library (Android MediaStore).
  static Future<bool> saveAudioFile({
    required String path,
    required String filename,
  }) async {
    try {
      final ok = await _channel.invokeMethod<bool>('saveAudioFile', {
        'path': path,
        'filename': filename,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }
}

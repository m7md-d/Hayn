import 'dart:io';

import 'package:flutter/services.dart';

import '../../../core/async/concurrency_limiter.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../src/rust/api/upscale.dart';
import 'image_upscale_task.dart';

/// Fallin Soft ×2 over DarkLib's tiles (docs/28): DarkLib decodes and cuts
/// the image and joins the result; each tile runs on the phone's accelerator
/// (Core ML on iOS, LiteRT on Android) through `hayn/upscale`.
/// Progress is the share of tiles done; cancelling stops before the next.
class ImageUpscaler {
  ImageUpscaler({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('hayn/upscale');

  final MethodChannel _channel;
  // Android holds one model session, including the fallback decision, per image.
  static final _androidJobs = ConcurrencyLimiter(1, lifo: false);
  bool _cancelled = false;

  void cancel() => _cancelled = true;

  /// The enlarged PNG, or null when cancelled. [normalized] is the
  /// platform's upright sRGB rendition when the plan asks for one. With
  /// [output], for a large plan, the PNG is written there instead and the
  /// bytes are empty (IMG-75); the caller deletes the file, also after a
  /// failure.
  Future<Uint8List?> run({
    required Uint8List source,
    Uint8List? normalized,
    File? output,
    void Function(int done, int total)? onProgress,
  }) {
    Future<Uint8List?> runJob() => _run(source, normalized, output, onProgress);
    return Platform.isAndroid ? _androidJobs.run(runJob) : runJob();
  }

  Future<Uint8List?> _run(
    Uint8List source,
    Uint8List? normalized,
    File? output,
    void Function(int done, int total)? onProgress,
  ) async {
    if (_cancelled) return null;
    final ImageUpscaleJob job;
    try {
      job = await openImageUpscale(
        source: source,
        normalized: normalized,
        output: output?.path,
      );
    } on String catch (code) {
      throw ImageUpscaleFailure.fromNative(code);
    }
    try {
      final total = job.tileCount();
      // A fully transparent image leaves the model nothing to do.
      if (total > 0) onProgress?.call(0, total);
      for (var index = 0; index < total; index++) {
        if (_cancelled) return null;
        final tile = await job.tile(index: index);
        final Uint8List? enlarged;
        try {
          enlarged = await _channel.invokeMethod<Uint8List>('run', tile);
        } on Exception {
          // PlatformException from the engine, or MissingPluginException
          // where no engine is registered.
          MediaDiagnostics.record(
            MediaBackend.upscaleModel,
            MediaOperation.upscale,
            MediaDiagnosticCode.exception,
          );
          throw ImageUpscaleFailure.engine;
        }
        if (enlarged == null) throw ImageUpscaleFailure.engine;
        await job.put(index: index, enlarged: enlarged);
        onProgress?.call(index + 1, total);
      }
      if (_cancelled) return null;
      return await job.finish();
    } on String catch (code) {
      throw ImageUpscaleFailure.fromNative(code);
    } finally {
      job.dispose();
      await _release();
    }
  }

  /// Frees the model on the accelerator; it is loaded again for the next
  /// image.
  Future<void> _release() async {
    try {
      await _channel.invokeMethod<void>('release');
    } on Exception {
      MediaDiagnostics.record(
        MediaBackend.upscaleModel,
        MediaOperation.cleanup,
        MediaDiagnosticCode.exception,
      );
    }
  }
}

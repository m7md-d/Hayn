import 'package:flutter/services.dart';

import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../src/rust/api/upscale.dart';
import 'image_upscale_task.dart';

/// Fallin Soft ×2 over DarkLib's tiles (docs/28): DarkLib decodes and cuts
/// the image and joins the result; each tile runs on the phone's accelerator
/// (Core ML on iOS, the LiteRT GPU on Android) through `hayn/upscale`.
/// Progress is the share of tiles done; cancelling stops before the next.
class ImageUpscaler {
  ImageUpscaler({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('hayn/upscale');

  final MethodChannel _channel;
  bool _cancelled = false;

  void cancel() => _cancelled = true;

  /// The enlarged PNG, or null when cancelled. [normalized] is the
  /// platform's upright sRGB rendition when the plan asks for one.
  Future<Uint8List?> run({
    required Uint8List source,
    Uint8List? normalized,
    void Function(int done, int total)? onProgress,
  }) async {
    final ImageUpscaleJob job;
    try {
      job = await openImageUpscale(source: source, normalized: normalized);
    } on String catch (code) {
      throw ImageUpscaleFailure.fromNative(code);
    }
    try {
      final total = job.tileCount();
      onProgress?.call(0, total);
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

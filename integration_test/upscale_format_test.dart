import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/image_ops/data/image_upscale_task.dart';
import 'package:hayn/features/image_ops/data/image_upscaler.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/src/rust/engine/inspect.dart' show Presence;
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';

// UI-44 on the device: an opaque photo, upscaled, is saved in the format
// Auto picks (HEIC where the phone writes it, not WebP), and HEIF chosen by
// hand works. A transparent one keeps its alpha. Everything stays in memory.

Uint8List _jpeg() {
  final image = img.Image(width: 96, height: 128);
  for (final p in image) {
    p.setRgb(40 + p.x, 30 + p.y, 140);
  }
  return Uint8List.fromList(img.encodeJpg(image, quality: 92));
}

Uint8List _png({required bool alpha}) {
  final image = img.Image(width: 96, height: 128, numChannels: 4);
  for (final p in image) {
    p.setRgba(40 + p.x, 30 + p.y, 140, alpha && p.x < 20 ? 0 : 255);
  }
  return Uint8List.fromList(img.encodePng(image));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(DarkLibCore.ensureReady);

  Future<Uint8List> upscale(Uint8List source) async =>
      (await ImageUpscaler().run(source: source))!;

  /// The upscale saved as [format]: what came out and what it holds.
  Future<(DefaultFormat, Facts?)> save(
    Uint8List source,
    Uint8List upscaled,
    DefaultFormat format,
  ) async {
    final out = await ImageUpscaleTask.encodeUpscaled(
      upscaledPng: upscaled,
      originalSource: source,
      platformDecode: false,
      format: format,
      quality: 85,
      keepMetadata: false,
      keepOriginalTime: false,
      bitDepth: 8,
      caps: FormatCapabilities.detect(),
      allowFormatFallback: format == DefaultFormat.auto,
    );
    return (out.format, await DarkLibCore.inspect(out.bytes));
  }

  testWidgets('an opaque upscale saves as Auto picks, and as HEIF', (_) async {
    final caps = FormatCapabilities.detect();
    final auto = DefaultFormat.resolveAuto(caps);
    for (final source in [_jpeg(), _png(alpha: false)]) {
      final up = await upscale(source);
      final (format, facts) = await save(source, up, DefaultFormat.auto);
      debugPrint(
        'UI44 auto: $auto -> $format ${facts?.width}x${facts?.height}',
      );
      expect(format, auto, reason: 'Auto fell back');
      expect((facts?.width, facts?.height), (192, 256));
      if (caps.supportsHeic || caps.supportsHeif) {
        final (heic, _) = await save(source, up, DefaultFormat.heic);
        debugPrint('UI44 heif: $heic');
        expect(heic, DefaultFormat.heic);
      }
    }
  });

  testWidgets('a transparent upscale keeps its alpha', (_) async {
    final source = _png(alpha: true);
    final up = await upscale(source);
    final facts = await DarkLibCore.inspect(up);
    expect(facts?.alpha, Presence.present);
    final (format, out) = await save(source, up, DefaultFormat.auto);
    debugPrint('UI44 transparent: $format, alpha ${out?.alpha}');
    expect(out?.alpha, Presence.present, reason: '$format lost the alpha');
  });
}

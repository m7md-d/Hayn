import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';

// REV-11 (mirror of IMG-68): converting a 10-bit HEIC with metadata to an
// 8-bit HEIC on iOS with `keepMetadata: true, keepOriginalTime: false`
// (ImageIO metadata copy, not DarkLib canonical carry) must remove
// `kCGImagePropertyDepth` (10) so ImageIO writes 8 bits instead of 10.
//
// Verified GREEN on iOS 27.2 simulator (ImageIO wrote 8 bits); kept as a
// defensive regression guard for older iOS versions.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'REV-11: 10-bit HEIC to 8-bit HEIC with ImageIO metadata writes 8 bits',
    (tester) async {
      if (!Platform.isIOS) return;
      expect(await DarkLibCore.ensureReady(), isTrue);

      final image = img.Image(width: 32, height: 24);
      for (final p in image) {
        p.setRgb(80, 120, 160);
      }
      final jpg = Uint8List.fromList(img.encodeJpg(image, quality: 95));
      final jpgFacts = await SourceInspector.inspect(jpg);
      final heic10 = await ImageEncoder.encode(
        source: jpg,
        target: DefaultFormat.heic,
        quality: 85,
        keepMetadata: false,
        bitDepth: 10,
        facts: jpgFacts,
      );

      // Confirm source is genuinely 10-bit HEIC.
      final tenFacts = await SourceInspector.inspect(heic10.bytes);
      expect(tenFacts.bitDepth, 10);

      // Force ImageIO metadata copy (`keepMetadata: true`, `keepOriginalTime: false`)
      // with explicit 8-bit target (`force8Bit`).
      final heic8 = await ImageEncoder.encode(
        source: heic10.bytes,
        target: DefaultFormat.heic,
        quality: 85,
        keepMetadata: true,
        keepOriginalTime: false,
        bitDepth: 8,
        facts: tenFacts,
      );
      final outFacts = await SourceInspector.inspect(heic8.bytes);
      expect(outFacts.bitDepth, 8);
    },
  );
}

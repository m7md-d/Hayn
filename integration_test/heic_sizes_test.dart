import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:integration_test/integration_test.dart';

// The real sizes of the size bench's images as HEIC from this Android phone's
// own encoder (T-41): `heic_android` in tool/size_bench/truth.csv. Nothing is
// saved on the phone. The bench's images are served by the computer:
//   mkdir -p <dir>/corpus && ln -s <bench>/{src,decoded,manifest.csv} <dir>/corpus
//   HAYN_TEST_TARGET=integration_test/heic_sizes_test.dart \
//   HAYN_EXTRA_FIXTURES=<dir>/corpus tool/test_android_device.sh <serial>
// The rows are the log's lines that begin with SIZE.

const _base = String.fromEnvironment('HAYN_FIXTURES');

/// Those of `size_bench truth`.
const _qualities = [1, 5, 10, 20, 30, 40, 50, 57, 61, 65, 73, 80, 90, 95, 100];

Future<Uint8List> _fixture(String name) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(Uri.parse('$_base/corpus/$name'));
    final response = await request.close();
    expect(response.statusCode, HttpStatus.ok, reason: name);
    return await consolidateHttpClientResponseBytes(response);
  } finally {
    client.close();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('HEIC sizes of the bench images', (tester) async {
    await tester.runAsync(() async {
      final rows = String.fromCharCodes(await _fixture('manifest.csv'));
      var failed = 0;
      for (final row in rows.trim().split('\n').skip(1)) {
        final [id, _, _, _, _, format, ...] = row.split(',');
        // As the bench reads them: a HEIC by its pixels.
        final source = await _fixture(
          format == 'heic' ? 'decoded/$id.png' : 'src/$id.$format',
        );
        final facts = await SourceInspector.inspect(source);
        for (final quality in _qualities) {
          try {
            final image = await ImageEncoder.encode(
              source: source,
              target: DefaultFormat.heic,
              quality: quality,
              facts: facts,
              keepMetadata: true,
            );
            // ignore: avoid_print
            print('SIZE $id,heic_android,$quality,${image.bytes.length}');
          } catch (e) {
            failed++;
            // ignore: avoid_print
            print('NOSIZE $id,$quality,$e');
          }
        }
      }
      expect(failed, 0);
    });
  }, timeout: const Timeout(Duration(hours: 2)));
}

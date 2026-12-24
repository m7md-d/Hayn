// What a still AVIF needs from the phone, per pixel, through the app's own
// encoder: the numbers behind ImageEncoder.memoryEstimate. Prints AVIFMEM.
//
// Inputs mem-<size>.jpg, .heic and .png come from HAYN_FIXTURES (Android,
// adb reverse) or the app's Documents/avif-memory (iOS).
//   ORG_GRADLE_PROJECT_haynUpscaleQa=true builds Android's as a package of its
//   own; run with flutter drive --profile --keep-app-running.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/image_probe.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('AVIF fits in what is reserved for it', (tester) async {
    await tester.runAsync(() async {
      expect(await DarkLibCore.ensureReady(), isTrue);
      final over = <String>[];
      for (final size in ['12', '48']) {
        final jpeg = await _input('mem-$size.jpg');
        final sources = {
          'jpeg': jpeg,
          'heic': await _input('mem-$size.heic'),
          'png': await _input('mem-$size.png'),
        };
        sources['avif10'] = (await DarkLibCore.transcode(
          jpeg,
          format: DarkLibFormat.avif,
          quality: 80,
          bitDepth: 10,
        ))!.bytes;
        for (final MapEntry(key: name, value: source) in sources.entries) {
          final facts = await SourceInspector.inspect(source);
          final pixels = facts.width! * facts.height!;
          for (final depth in [8, 10]) {
            var peak = 0;
            final clock = Stopwatch();
            for (var run = 0; run < 2; run++) {
              await Future<void>.delayed(const Duration(seconds: 1));
              _release();
              final base = _held();
              final sampler = Timer.periodic(
                const Duration(milliseconds: 4),
                (_) => peak = math.max(peak, _held() - base),
              );
              clock
                ..reset()
                ..start();
              final out = await ImageEncoder.encode(
                source: source,
                target: DefaultFormat.avif,
                quality: 80,
                facts: facts,
                keepMetadata: true,
                bitDepth: depth,
              );
              clock.stop();
              sampler.cancel();
              expect(out.format, DefaultFormat.avif);
            }
            final estimate = ImageEncoder.memoryEstimate(
              facts,
              DefaultFormat.avif,
              source.length,
              bitDepth: depth,
              source: ImageProbe.sniff(source),
            );
            final line = {
              'mp': size,
              'source': name,
              'depth': depth,
              'ms': clock.elapsedMilliseconds,
              'peakMB': peak >> 20,
              'estimateMB': estimate >> 20,
              'perPixel': ((peak - 2 * source.length) / pixels).toStringAsFixed(
                1,
              ),
            };
            debugPrint('AVIFMEM ${jsonEncode(line)}');
            if (peak > estimate) over.add('$line');
          }
        }
      }
      expect(over, isEmpty);
    });
  }, timeout: const Timeout(Duration(minutes: 15)));
}

Future<Uint8List> _input(String name) async {
  const server = String.fromEnvironment('HAYN_FIXTURES');
  if (server.isEmpty) {
    final home = await getApplicationDocumentsDirectory();
    return File('${home.path}/avif-memory/$name').readAsBytes();
  }
  final client = HttpClient();
  final request = await client.getUrl(Uri.parse('$server/$name'));
  final bytes = await consolidateHttpClientResponseBytes(await request.close());
  client.close();
  return bytes;
}

/// Bytes the process holds. iOS: `phys_footprint`, which the system kills by
/// and which freed memory leaves at once; resident size keeps it.
int _held() {
  if (!Platform.isIOS) return ProcessInfo.currentRss;
  final info = _calloc(1, 464);
  try {
    expect(_rusage(pid, 6, info), 0);
    return info.cast<Uint64>()[72 ~/ 8];
  } finally {
    _free(info);
  }
}

/// Gives the allocator's freed memory back, or the next run fills it unseen.
void _release() {
  if (Platform.isIOS) {
    _system.lookupFunction<
      Size Function(Pointer<Void>, Size),
      int Function(Pointer<Void>, int)
    >('malloc_zone_pressure_relief')(nullptr, 0);
  } else {
    const purgeAll = -104; // M_PURGE_ALL, Android 14
    _system
        .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
          'mallopt',
        )(purgeAll, 0);
  }
}

final _system = DynamicLibrary.process();
final _calloc = _system
    .lookupFunction<
      Pointer<Uint8> Function(Size, Size),
      Pointer<Uint8> Function(int, int)
    >('calloc');
final _free = _system
    .lookupFunction<
      Void Function(Pointer<Uint8>),
      void Function(Pointer<Uint8>)
    >('free');
final _rusage = _system
    .lookupFunction<
      Int32 Function(Int32, Int32, Pointer<Uint8>),
      int Function(int, int, Pointer<Uint8>)
    >('proc_pid_rusage');

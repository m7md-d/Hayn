// What AVIF costs on an iPhone: time, size, memory, energy and heat.
// Energy is the kernel's own count for the process (as
// tool/avif_bench/energy.c), which holds on a charger too; the work of the
// hardware codecs is not in it. Prints lines of JSON after AVIFPHONE.
//
// Inputs, in the app's Documents:
//   preservation-fixtures/photo-12mp.jpg   put there by tool/test_ios_device.sh
//   avif-phone/<clip>.rgba                 20 raw 720x1280 frames in one file;
//                                          clips that are missing are skipped,
//                                          and they are deleted once timed
// Run: tool/test_ios_device.sh integration_test/avif_phone_test.dart
// AVIF_THREADS and AVIF_BATCH (0 for none) are dart-defines of flutter drive.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/settings/providers/avif_pace.dart';
import 'package:hayn/src/rust/api/avif_sequence.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

const _frames = 20;
const _threads = int.fromEnvironment('AVIF_THREADS', defaultValue: 6);
const _batch = int.fromEnvironment('AVIF_BATCH', defaultValue: 100);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('AVIF on this phone', (tester) async {
    await tester.runAsync(() async {
      expect(await DarkLibCore.ensureReady(), isTrue);
      final home = await getApplicationDocumentsDirectory();
      final container = ProviderContainer();
      final pace = await container.read(avifPaceProvider.future);
      container.dispose();
      _report({'what': 'pace in the settings', 'value': pace!});

      final photo = await File(
        '${home.path}/preservation-fixtures/photo-12mp.jpg',
      ).readAsBytes();

      for (final (name, format, depth, quality) in [
        ('avif10', DarkLibFormat.avif, 10, 80),
        ('avif8', DarkLibFormat.avif, 8, 80),
        ('jpeg', DarkLibFormat.jpeg, 0, 80),
      ]) {
        for (var run = 0; run < 5; run++) {
          await _measure('photo $name', () async {
            final out = await DarkLibCore.transcode(
              photo,
              format: format,
              quality: quality,
              bitDepth: depth,
            );
            return out!.bytes.length;
          });
        }
      }

      final temp = await getTemporaryDirectory();
      for (final clip in ['real', 'real2', 'screen']) {
        final all = File('${home.path}/avif-phone/$clip.rgba');
        if (!all.existsSync()) continue;
        final dir = await temp.createTemp('clip-');
        try {
          final source = await all.open();
          final frames = <String>[];
          for (var f = 0; f < _frames; f++) {
            frames.add('${dir.path}/$f.rgba');
            await File(
              frames.last,
            ).writeAsBytes(await source.read(720 * 1280 * 4));
          }
          await source.close();
          for (final speed in [10, 9, 8, 10, 9, 8]) {
            await _measure('$clip speed $speed', () async {
              // As the app at quality 75.
              await encodeAvifSequence(
                frames: frames,
                width: 720,
                height: 1280,
                delaysMs: List.filled(_frames, 100),
                speed: speed,
                threads: _threads,
                minQuantizer: 0,
                maxQuantizer: 16,
                colorIvf: '${dir.path}/c.ivf',
                alphaIvf: '${dir.path}/a.ivf',
              ).drain<void>();
              return File('${dir.path}/c.ivf').lengthSync();
            });
          }
        } finally {
          await dir.delete(recursive: true);
        }
      }

      // Too large to leave on the phone.
      final clips = Directory('${home.path}/avif-phone');
      if (clips.existsSync()) await clips.delete(recursive: true);

      // One photo after another, as a batch does.
      for (final format in [DarkLibFormat.avif, DarkLibFormat.jpeg]) {
        if (_batch == 0) break;
        await Future<void>.delayed(const Duration(minutes: 1));
        final before = _usage();
        final times = <int>[];
        final heat = <int>[_thermalState()];
        for (var n = 0; n < _batch; n++) {
          final clock = Stopwatch()..start();
          final out = await DarkLibCore.transcode(
            photo,
            format: format,
            quality: 80,
          );
          expect(out, isNotNull);
          times.add(clock.elapsedMilliseconds);
          if (n % 10 == 9) heat.add(_thermalState());
        }
        final after = _usage();
        _report({
          'what': 'batch ${format.name}',
          'photos': _batch,
          'mJ': (after.nj - before.nj) ~/ 1000000,
          'firstMs': times.take(10).toList(),
          'lastMs': times.skip(math.max(0, _batch - 10)).toList(),
          'totalMs': times.reduce((a, b) => a + b),
          'thermalState': heat,
        });
      }
    });
  }, timeout: const Timeout(Duration(minutes: 30)));
}

Future<void> _measure(String what, Future<int> Function() work) async {
  // Let the previous run's memory and heat go first.
  await Future<void>.delayed(const Duration(seconds: 2));
  final base = ProcessInfo.currentRss;
  var peak = base;
  final sampler = Timer.periodic(const Duration(milliseconds: 5), (_) {
    peak = math.max(peak, ProcessInfo.currentRss);
  });
  final before = _usage();
  final clock = Stopwatch()..start();
  final bytes = await work();
  clock.stop();
  final after = _usage();
  sampler.cancel();
  _report({
    'what': what,
    'ms': clock.elapsedMilliseconds,
    'mJ': (after.nj - before.nj) ~/ 1000000,
    'Mins': (after.instructions - before.instructions) ~/ 1000000,
    'peakMB': (math.max(peak, ProcessInfo.currentRss) - base) >> 20,
    'KB': bytes >> 10,
    'thermalState': _thermalState(),
  });
}

// ignore: avoid_print
void _report(Map<String, Object> line) =>
    print('AVIFPHONE ${jsonEncode(line)}');

final _system = DynamicLibrary.process();

/// `proc_pid_rusage` into a `rusage_info_v6`, whose fields these offsets are.
({int nj, int instructions}) _usage() {
  final info = _calloc(1, 464);
  try {
    expect(_rusage(pid, 6, info), 0);
    final words = info.cast<Uint64>();
    return (nj: words[336 ~/ 8], instructions: words[248 ~/ 8]);
  } finally {
    _free(info);
  }
}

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

/// `NSProcessInfo.processInfo.thermalState`: 0 nominal to 3 critical.
int _thermalState() {
  Pointer<Uint8> named(String function, String name) {
    final text = _calloc(1, name.length + 1);
    text.asTypedList(name.length).setAll(0, ascii.encode(name));
    final found = _system
        .lookupFunction<
          Pointer<Uint8> Function(Pointer<Uint8>),
          Pointer<Uint8> Function(Pointer<Uint8>)
        >(function)(text);
    _free(text);
    return found;
  }

  final info =
      _system.lookupFunction<
        Pointer<Uint8> Function(Pointer<Uint8>, Pointer<Uint8>),
        Pointer<Uint8> Function(Pointer<Uint8>, Pointer<Uint8>)
      >('objc_msgSend')(
        named('objc_getClass', 'NSProcessInfo'),
        named('sel_registerName', 'processInfo'),
      );
  return _system.lookupFunction<
    Long Function(Pointer<Uint8>, Pointer<Uint8>),
    int Function(Pointer<Uint8>, Pointer<Uint8>)
  >('objc_msgSend')(info, named('sel_registerName', 'thermalState'));
}

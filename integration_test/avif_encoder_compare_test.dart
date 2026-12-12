// ANIM-11: animated AVIF from flutter_avif (libavif + rav1e) against DarkLib
// (rav1e frame by frame, FFmpeg mux), on the same frames and settings. Checks
// that the files carry the same structure and that their pixels match, and
// prints time, peak memory and size for each. Run Rust optimised in a debug
// build (flutter_avif ships optimised):
//   CARGO_PROFILE_DEV_OPT_LEVEL=3 flutter test integration_test/avif_encoder_compare_test.dart -d <device>
// On a phone, profile:
//   flutter drive --profile --driver=test_driver/integration_test.dart --target=integration_test/avif_encoder_compare_test.dart -d <device>
// Memory per encoder in its own process: add --dart-define=AVIF_SOLO=... (below).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ffmpeg_kit_flutter_new_min/ffmpeg_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/animated/data/image_sequence.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

const _cases = [
  (name: 'wide', width: 900, height: 450, frames: 30, alpha: false),
  (name: 'sticker', width: 480, height: 480, frames: 20, alpha: true),
  (name: 'hd', width: 1280, height: 720, frames: 20, alpha: false),
];

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() {
    avifSequenceEncoder = AvifSequenceEncoder.flutterAvif;
    avifDarkLibThreads = 2;
  });

  // Memory alone: one encoder, one case, in a fresh process, so neither
  // reuses pages the other freed (which a shared process hides from RSS).
  //   --dart-define=AVIF_SOLO=<flutterAvif|darklib>:<case>
  const solo = String.fromEnvironment('AVIF_SOLO');
  if (solo.isNotEmpty) {
    final [encoder, name] = solo.split(':');
    final c = _cases.singleWhere((c) => c.name == name);
    testWidgets('$encoder alone ($name)', (tester) async {
      await tester.runAsync(() async {
        final gif = _gif(c.width, c.height, c.frames, alpha: c.alpha);
        avifSequenceEncoder = AvifSequenceEncoder.values.byName(encoder);
        final run = await _encode(
          gif,
          ui.Size(c.width.toDouble(), c.height.toDouble()),
        );
        expect(run.bytes, isNotEmpty);
        // ignore: avoid_print
        print(
          'SOLO ${jsonEncode({'case': name, 'encoder': encoder, 'ms': run.ms, 'peakMB': run.peakMb, 'kB': run.bytes.lengthInBytes ~/ 1024})}',
        );
      });
    }, timeout: const Timeout(Duration(minutes: 20)));
    return;
  }

  for (final c in _cases) {
    testWidgets('flutter_avif and DarkLib give the same AVIF (${c.name})', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final gif = _gif(c.width, c.height, c.frames, alpha: c.alpha);
        final size = ui.Size(c.width.toDouble(), c.height.toDouble());
        final runs = <AvifSequenceEncoder, _Run>{};
        for (final encoder in AvifSequenceEncoder.values) {
          avifSequenceEncoder = encoder;
          // ignore: avoid_print
          print('ENCODE ${c.name} ${encoder.name}');
          runs[encoder] = await _encode(gif, size);
        }
        final old = runs[AvifSequenceEncoder.flutterAvif]!;
        final dark = runs[AvifSequenceEncoder.darklib]!;
        // DarkLib with every core.
        final cores = Platform.numberOfProcessors;
        avifDarkLibThreads = cores;
        final wide = await _encode(gif, size);

        // Structure: dimensions, frames, durations, loop, alpha.
        final facts = [
          for (final r in [old, dark]) await _facts(r.bytes),
        ];

        // Pixels: each frame of one against the other, and both against the
        // source.
        final source = await _frames(gif);
        final a = await _frames(old.bytes);
        final b = await _frames(dark.bytes);
        var identical = 0;
        var maxDiff = 0;
        final between = <double>[], oldVsSource = <double>[];
        final darkVsSource = <double>[];
        for (var i = 0; i < a.length; i++) {
          final d = _maxDiff(a[i], b[i]);
          if (d == 0) identical++;
          maxDiff = math.max(maxDiff, d);
          between.add(_psnr(a[i], b[i]));
          oldVsSource.add(_psnr(a[i], source[i]));
          darkVsSource.add(_psnr(b[i], source[i]));
        }
        double mean(List<double> v) =>
            v.where((x) => x.isFinite).fold(0.0, (s, x) => s + x) /
            math.max(1, v.where((x) => x.isFinite).length);
        final result = {
          'case': c.name,
          'size': '${c.width}x${c.height}',
          'frames': c.frames,
          'alpha': c.alpha,
          'identicalFrames': '$identical/${a.length}',
          'maxChannelDiff': maxDiff,
          'psnrBetween': between.every((x) => x.isInfinite)
              ? 'inf'
              : mean(between).toStringAsFixed(1),
          'psnrOldVsSource': mean(oldVsSource).toStringAsFixed(2),
          'psnrDarkVsSource': mean(darkVsSource).toStringAsFixed(2),
          'oldMs': old.ms,
          'darkMs': dark.ms,
          'oldPeakMB': old.peakMb,
          'darkPeakMB': dark.peakMb,
          'oldKB': old.bytes.lengthInBytes ~/ 1024,
          'darkKB': dark.bytes.lengthInBytes ~/ 1024,
          'darkProgressEvents': dark.progress.length,
          'darkMsAllCores': '${wide.ms} ($cores threads)',
          'tracks': [facts[0].tracks, facts[1].tracks],
          'delays': [facts[0].delays, facts[1].delays],
        };
        // ignore: avoid_print
        print('COMPARE ${jsonEncode(result)}');

        expect(facts[1].size, facts[0].size);
        expect(facts[1].frames, facts[0].frames);
        expect(facts[1].delays, facts[0].delays);
        expect(facts[1].repetitions, facts[0].repetitions);
        expect(facts[1].tracks, facts[0].tracks);
        // libavif writes an alpha track for every RGBA sequence.
        expect(facts[0].tracks, 2);

        // DarkLib reports progress, ending at 1, never going back.
        expect(dark.progress, isNotEmpty);
        expect(dark.progress.last, 1);
        for (var i = 1; i < dark.progress.length; i++) {
          expect(dark.progress[i], greaterThanOrEqualTo(dark.progress[i - 1]));
        }
        expect(old.progress, isEmpty, reason: 'flutter_avif reports none');
        // Same encoder, same settings: the pictures must agree to within
        // rounding, and be as faithful to the source.
        expect(identical, a.length);
        expect(maxDiff, 0);
        // The coded AV1 samples themselves, byte for byte, and the same
        // with more threads (rav1e without tiles is deterministic).
        final samples = await _samples(old.bytes, c.frames);
        expect(await _samples(dark.bytes, c.frames), samples);
        expect(await _samples(wide.bytes, c.frames), samples);
        expect((mean(darkVsSource) - mean(oldVsSource)).abs(), lessThan(0.1));
      });
    }, timeout: const Timeout(Duration(minutes: 20)));
  }
}

class _Run {
  _Run(this.bytes, this.ms, this.peakMb, this.progress);
  final Uint8List bytes;
  final int ms;
  final int peakMb;
  final List<double> progress;
}

/// One preview encode, timed, with the process's peak resident memory above
/// where it started (sampled every 10 ms).
Future<_Run> _encode(Uint8List gif, ui.Size size) async {
  // Let the previous run's memory go first.
  await Future<void>.delayed(const Duration(seconds: 1));
  final base = ProcessInfo.currentRss;
  var peak = base;
  final sampler = Timer.periodic(const Duration(milliseconds: 10), (_) {
    peak = math.max(peak, ProcessInfo.currentRss);
  });
  final progress = <double>[];
  final task = PhotoAnimationTask.recompress(
    sourceAssetId: 'compare',
    format: PhotoFormat.avif,
    maxEdge: null,
    quality: 75,
  )..onEncodeProgress = progress.add;
  final clock = Stopwatch()..start();
  final bytes = await task.preview(gif, size);
  clock.stop();
  sampler.cancel();
  peak = math.max(peak, ProcessInfo.currentRss);
  return _Run(bytes, clock.elapsedMilliseconds, (peak - base) >> 20, progress);
}

typedef _Facts = ({
  ui.Size size,
  int frames,
  List<int> delays,
  int repetitions,
  int tracks,
});

Future<_Facts> _facts(Uint8List bytes) async {
  final dir = await getTemporaryDirectory();
  final file = File('${dir.path}/compare-${bytes.hashCode}.avif');
  await file.writeAsBytes(bytes);
  try {
    final codec = await openImageSequence(bytes);
    final frames = codec.frameCount;
    final repetitions = codec.repetitionCount;
    codec.dispose();
    final timing = (await FfmpegRunner.animationTiming(file.path, frames))!;
    final tracks = await FfmpegRunner.animationTracks(file.path, frames);
    return (
      size: await animationDimensions(bytes),
      frames: frames,
      delays: timing.delays,
      repetitions: repetitions,
      tracks: tracks.length,
    );
  } finally {
    await file.delete();
  }
}

/// MD5 of every coded sample in each sequence track, in order.
Future<String> _samples(Uint8List bytes, int frames) async {
  final dir = await getTemporaryDirectory();
  final file = File('${dir.path}/samples-${bytes.hashCode}.avif');
  await file.writeAsBytes(bytes);
  try {
    final tracks = await FfmpegRunner.animationTracks(file.path, frames);
    expect(tracks, hasLength(2));
    final out = StringBuffer();
    for (final track in tracks) {
      final md5 = File('${file.path}.$track.md5');
      await FFmpegKit.executeWithArguments([
        '-v',
        'error',
        '-y',
        '-i',
        file.path,
        '-map',
        '0:$track',
        '-c',
        'copy',
        '-f',
        'framemd5',
        md5.path,
      ]);
      final lines = (await md5.readAsLines())
          .where((l) => l.isNotEmpty && !l.startsWith('#'))
          .map((l) => l.split(',').last.trim())
          .toList();
      await md5.delete();
      expect(lines, isNotEmpty);
      out.writeln('$track: ${lines.join(' ')}');
    }
    return out.toString();
  } finally {
    await file.delete();
  }
}

Future<List<Uint8List>> _frames(Uint8List bytes) async {
  final codec = await openImageSequence(bytes);
  final out = <Uint8List>[];
  for (var i = 0; i < codec.frameCount; i++) {
    final frame = await codec.getNextFrame();
    final data = await frame.image.toByteData(
      format: ui.ImageByteFormat.rawStraightRgba,
    );
    out.add(data!.buffer.asUint8List());
    frame.image.dispose();
  }
  codec.dispose();
  return out;
}

int _maxDiff(Uint8List a, Uint8List b) {
  var m = 0;
  for (var i = 0; i < a.length; i++) {
    m = math.max(m, (a[i] - b[i]).abs());
  }
  return m;
}

/// PSNR over RGB (alpha left out); infinity when identical.
double _psnr(Uint8List a, Uint8List b) {
  var sum = 0.0;
  var n = 0;
  for (var i = 0; i < a.length; i += 4) {
    for (var c = 0; c < 3; c++) {
      final d = a[i + c] - b[i + c];
      sum += d * d;
      n++;
    }
  }
  if (sum == 0) return double.infinity;
  return 10 * math.log(255 * 255 / (sum / n)) / math.ln10;
}

/// Moving gradients with fine detail; [alpha] cuts a soft transparent hole.
Uint8List _gif(int width, int height, int frames, {required bool alpha}) {
  final encoder = img.GifEncoder(samplingFactor: 30);
  final noise = math.Random(11);
  for (var f = 0; f < frames; f++) {
    final frame = img.Image(width: width, height: height, numChannels: 4);
    final cx = width * (0.2 + 0.6 * f / frames);
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final d = math.sqrt(math.pow(x - cx, 2) + math.pow(y - height / 2, 2));
        final ring = d < height / 4 ? 180 : 0;
        frame.setPixelRgba(
          x,
          y,
          (x * 255 ~/ width + ring) % 256,
          (y * 255 ~/ height + f * 5) % 256,
          (ring + noise.nextInt(50)) % 256,
          alpha && d < height / 6 ? 0 : 255,
        );
      }
    }
    encoder.addFrame(frame, duration: 4 + f % 3);
  }
  return encoder.finish()!;
}

// ANIM-11: animated AVIF from DarkLib (rav1e frame by frame, FFmpeg mux).
// The coded samples are pinned: the same bytes on every device, since a frame
// is split into the same tiles on all (ANIM-20). Before the tiles they
// were byte for byte what flutter_avif (libavif 0.11.1 + rav1e 0.6.6) wrote.
// Last changed by EXP-011 (docs/avif-research), half the work a frame.
// Also checks structure and progress, and prints time and peak memory.
// Rust optimised in a debug build:
//   CARGO_PROFILE_DEV_OPT_LEVEL=3 flutter test integration_test/avif_sequence_encode_test.dart -d <device>
// On a phone, profile:
//   flutter drive --profile --driver=test_driver/integration_test.dart --target=integration_test/avif_sequence_encode_test.dart -d <device>
// Peak memory of one case in a fresh process (a shared one reuses freed
// pages, which RSS does not show): add --dart-define=AVIF_SOLO=<case>.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ffmpeg_kit_flutter_new_min/ffmpeg_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/animated/data/image_sequence.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:hayn/src/rust/api/avif_sequence.dart';

// samples, fast: MD5 per track (colour, alpha) over the coded AV1 samples, from
// FFmpeg's md5 muxer, with the "smaller files" setting at its end and at 0.
const _cases = [
  (
    name: 'wide',
    width: 900,
    height: 450,
    frames: 30,
    alpha: false,
    samples:
        '23a7519cb653cb97e7bc8da1a57cb8e0 97733ecd9984419783144f6450d31cec',
    fast: 'de0beaedc862c24596e6cf3cbe0c3976 9e4f892e1386c79e5e00363d68e0873c',
  ),
  (
    name: 'sticker',
    width: 480,
    height: 480,
    frames: 20,
    alpha: true,
    samples:
        '9cd5c2099fb92d1133a8af3b8a2e398a d4c0a8c76a0156a362b9aa410b5b3828',
    fast: '8e56db78e1b3dd222ae42069ccef4f03 36e7fd2a650b81644ff9d2bb55cd95c0',
  ),
  (
    name: 'hd',
    width: 1280,
    height: 720,
    frames: 20,
    alpha: false,
    samples:
        '69564bf2220a9621c3363a1c0c0b2534 5f772475eb3eb8c2af600c3a09603c8a',
    fast: '78000557251ac6dc519a2daf165977fe f32448d0b84f435f09c27c757dff4c12',
  ),
];

// For the encoder-alone peak only (ANIM-12): a larger frame, and the same
// frame with three times the frames. No flutter_avif fingerprint.
const _peakOnly = [
  (
    name: 'fhd',
    width: 1920,
    height: 1080,
    frames: 20,
    alpha: false,
    samples: '',
    fast: '',
  ),
  (
    name: 'hd60',
    width: 1280,
    height: 720,
    frames: 60,
    alpha: false,
    samples: '',
    fast: '',
  ),
];

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const solo = String.fromEnvironment('AVIF_SOLO');

  // The encoder's peak on real video frames (ANIM-12). The video is copied
  // beforehand into the app's documents (iOS) or external files (Android)
  // folder; FFmpeg takes frames at 15 fps, as RGBA, one file each.
  //   --dart-define=AVIF_REAL=<video file> --dart-define=AVIF_REAL_FRAMES=<n>
  //   --dart-define=AVIF_REAL_EDGE=<long edge, 0 = native>
  const real = String.fromEnvironment('AVIF_REAL');
  if (real.isNotEmpty) {
    const count = int.fromEnvironment('AVIF_REAL_FRAMES', defaultValue: 20);
    const edge = int.fromEnvironment('AVIF_REAL_EDGE');
    testWidgets('DarkLib encoder alone on $real ($count frames)', (
      tester,
    ) async {
      await tester.runAsync(() async {
        expect(await DarkLibCore.ensureReady(), isTrue);
        final home = Platform.isAndroid
            ? (await getExternalStorageDirectory())!
            : await getApplicationDocumentsDirectory();
        final video = File('${home.path}/$real');
        // Copied in once the app is installed (drive removes it after).
        for (var i = 0; i < 120 && !await video.exists(); i++) {
          await Future<void>.delayed(const Duration(seconds: 1));
        }
        expect(await video.exists(), isTrue, reason: video.path);
        final dir = await (await getTemporaryDirectory()).createTemp('real-');
        try {
          const scale = edge == 0
              ? ''
              : ",scale='if(gt(iw,ih),$edge,-2)':'if(gt(iw,ih),-2,$edge)'";
          final session = await FFmpegKit.executeWithArguments([
            '-v', 'error', '-y', '-i', video.path, //
            '-vf', 'fps=15$scale', '-frames:v', '$count', //
            '-pix_fmt', 'rgba', '-f', 'image2', '-c:v', 'rawvideo', //
            '${dir.path}/%d.rgba',
          ]);
          expect((await session.getReturnCode())?.isValueSuccess(), isTrue);
          final probe = await FFmpegKit.executeWithArguments([
            '-v', 'error', '-i', video.path, '-vf', 'fps=15$scale', //
            '-frames:v', '1', '-f', 'image2', '-c:v', 'ppm', //
            '${dir.path}/probe.ppm',
          ]);
          expect((await probe.getReturnCode())?.isValueSuccess(), isTrue);
          final header = String.fromCharCodes(
            (await File('${dir.path}/probe.ppm').readAsBytes()).take(20),
          ).split(RegExp(r'\s+'));
          final (width, height) = (int.parse(header[1]), int.parse(header[2]));
          final frames = [
            for (var f = 1; File('${dir.path}/$f.rgba').existsSync(); f++)
              '${dir.path}/$f.rgba',
          ];
          await Future<void>.delayed(const Duration(seconds: 1));
          final base = ProcessInfo.currentRss;
          var peak = base;
          final sampler = Timer.periodic(const Duration(milliseconds: 10), (_) {
            peak = math.max(peak, ProcessInfo.currentRss);
          });
          final clock = Stopwatch()..start();
          await encodeAvifSequence(
            frames: frames,
            width: width,
            height: height,
            delaysMs: [for (final _ in frames) 67],
            speed: 8,
            threads: 6,
            minQuantizer: 0,
            maxQuantizer: 16,
            colorIvf: '${dir.path}/c.ivf',
            alphaIvf: '${dir.path}/a.ivf',
          ).drain<void>();
          sampler.cancel();
          peak = math.max(peak, ProcessInfo.currentRss);
          // ignore: avoid_print
          print(
            'REALPEAK ${jsonEncode({'video': real, 'size': '${width}x$height', 'frames': frames.length, 'ms': clock.elapsedMilliseconds, 'peakMB': (peak - base) >> 20})}',
          );
        } finally {
          await dir.delete(recursive: true);
        }
      });
    }, timeout: const Timeout(Duration(minutes: 30)));
    return;
  }

  // The encoder's own share of the peak: DarkLib alone on raw frames written
  // beforehand, in a fresh process. With the preview's peak for the same
  // case, the rest is frame preparation, the mux and the checks.
  //   --dart-define=AVIF_SOLO=<case> --dart-define=AVIF_ENCODER_ONLY=true
  if (const bool.fromEnvironment('AVIF_ENCODER_ONLY')) {
    final c = [..._cases, ..._peakOnly].singleWhere((c) => c.name == solo);
    testWidgets('DarkLib encoder alone (${c.name})', (tester) async {
      await tester.runAsync(() async {
        expect(await DarkLibCore.ensureReady(), isTrue);
        final dir = await (await getTemporaryDirectory()).createTemp('enc-');
        try {
          final frames = <String>[];
          for (var f = 0; f < c.frames; f++) {
            final path = '${dir.path}/$f.rgba';
            await File(path).writeAsBytes(
              _rawFrame(c.width, c.height, f, c.frames, alpha: c.alpha),
            );
            frames.add(path);
          }
          await Future<void>.delayed(const Duration(seconds: 1));
          final base = ProcessInfo.currentRss;
          var peak = base;
          final sampler = Timer.periodic(const Duration(milliseconds: 10), (_) {
            peak = math.max(peak, ProcessInfo.currentRss);
          });
          final clock = Stopwatch()..start();
          // As the preview at quality 75: libavif quantizers 0 and 16.
          await encodeAvifSequence(
            frames: frames,
            width: c.width,
            height: c.height,
            delaysMs: [for (var f = 0; f < c.frames; f++) 40 + f % 3 * 10],
            speed: 8,
            threads: 6,
            minQuantizer: 0,
            maxQuantizer: 16,
            colorIvf: '${dir.path}/c.ivf',
            alphaIvf: '${dir.path}/a.ivf',
          ).drain<void>();
          sampler.cancel();
          peak = math.max(peak, ProcessInfo.currentRss);
          // ignore: avoid_print
          print(
            'ENCODERONLY ${jsonEncode({'case': c.name, 'ms': clock.elapsedMilliseconds, 'peakMB': (peak - base) >> 20})}',
          );
        } finally {
          await dir.delete(recursive: true);
        }
      });
    }, timeout: const Timeout(Duration(minutes: 20)));
    return;
  }

  for (final c in _cases) {
    if (solo.isNotEmpty && solo != c.name) continue;
    for (final fast in [false, true]) {
      testWidgets(
        'animated AVIF is unchanged (${c.name}${fast ? ', fast' : ''})',
        (tester) async {
          await tester.runAsync(() async {
            final gif = _gif(c.width, c.height, c.frames, alpha: c.alpha);
            final run = await _encode(
              gif,
              ui.Size(c.width.toDouble(), c.height.toDouble()),
              fast: fast,
            );
            final facts = await _facts(run.bytes);
            final source = await openImageSequence(gif);
            final repetitions = source.repetitionCount;
            source.dispose();
            // ignore: avoid_print
            print(
              'AVIFSEQ ${jsonEncode({'case': c.name, 'fast': fast, 'size': '${c.width}x${c.height}', 'frames': c.frames, 'ms': run.ms, 'peakMB': run.peakMb, 'kB': run.bytes.lengthInBytes ~/ 1024, 'progressEvents': run.progress.length})}',
            );

            expect(
              await _samples(run.bytes, c.frames),
              fast ? c.fast : c.samples,
            );
            expect(
              facts.size,
              ui.Size(c.width.toDouble(), c.height.toDouble()),
            );
            expect(facts.frames, c.frames);
            expect(facts.delays, [
              for (var f = 0; f < c.frames; f++) 40 + f % 3 * 10,
            ]);
            expect(facts.repetitions, repetitions);
            expect(
              facts.tracks,
              2,
              reason: 'colour and alpha, as libavif wrote',
            );

            // Progress: per frame, never back, ending at 1.
            expect(run.progress.length, greaterThanOrEqualTo(c.frames));
            expect(run.progress.last, 1);
            for (var i = 1; i < run.progress.length; i++) {
              expect(
                run.progress[i],
                greaterThanOrEqualTo(run.progress[i - 1]),
              );
            }
          });
        },
        timeout: const Timeout(Duration(minutes: 20)),
      );
    }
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
Future<_Run> _encode(Uint8List gif, ui.Size size, {required bool fast}) async {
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
    smallAvif: fast ? 0 : 2,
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

/// One MD5 over the coded samples of each sequence track, in order.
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
        'md5',
        md5.path,
      ]);
      final hash = (await md5.readAsString()).trim();
      await md5.delete();
      expect(hash, startsWith('MD5='));
      out.write('${out.isEmpty ? '' : ' '}${hash.substring(4)}');
    }
    return out.toString();
  } finally {
    await file.delete();
  }
}

/// One frame of [_gif]'s picture as raw straight RGBA, without the GIF.
Uint8List _rawFrame(
  int width,
  int height,
  int f,
  int frames, {
  required bool alpha,
}) {
  final noise = math.Random(11 + f);
  final out = Uint8List(width * height * 4);
  final cx = width * (0.2 + 0.6 * f / frames);
  var i = 0;
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final d = math.sqrt(math.pow(x - cx, 2) + math.pow(y - height / 2, 2));
      final ring = d < height / 4 ? 180 : 0;
      out[i++] = (x * 255 ~/ width + ring) % 256;
      out[i++] = (y * 255 ~/ height + f * 5) % 256;
      out[i++] = (ring + noise.nextInt(50)) % 256;
      out[i++] = alpha && d < height / 6 ? 0 : 255;
    }
  }
  return out;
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

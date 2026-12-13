// Measures the two ways to keep the animated comparison in step (ANIM-10):
// decoding frames while playing (one clock for both sides), against decoding
// every frame first (as ready images, or as PNG). Prints one JSON line per
// case; nothing is asserted beyond the files being readable.
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/animated/data/image_sequence.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';

const _cases = [
  (name: 'sticker', width: 480, height: 480, frames: 40, delayMs: 40),
  (name: 'wide', width: 900, height: 450, frames: 60, delayMs: 40),
  (name: 'hd', width: 1280, height: 720, frames: 60, delayMs: 33),
];

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // One case only: --dart-define=BENCH_CASE=<name>.
  const only = String.fromEnvironment('BENCH_CASE');
  for (final c in _cases) {
    if (only.isNotEmpty && only != c.name) continue;
    testWidgets('playback bench ${c.name}', (tester) async {
      await tester.runAsync(() async {
        final gif = _gif(c.width, c.height, c.frames, c.delayMs);
        final size = ui.Size(c.width.toDouble(), c.height.toDouble());
        final encode = Stopwatch()..start();
        final avif = await PhotoAnimationTask.recompress(
          sourceAssetId: 'bench',
          format: PhotoFormat.avif,
          maxEdge: null,
          quality: 75,
        ).preview(gif, size);
        encode.stop();

        final result = <String, Object>{
          'case': c.name,
          'size': '${c.width}x${c.height}',
          'frames': c.frames,
          'delayMs': c.delayMs ~/ 10 * 10, // GIF keeps hundredths
          'gifKB': gif.lengthInBytes ~/ 1024,
          'avifKB': avif.lengthInBytes ~/ 1024,
          'avifEncodeMs': encode.elapsedMilliseconds,
        };
        for (final (label, bytes) in [('gif', gif), ('avif', avif)]) {
          // While playing: the time each next frame takes to be ready.
          final codec = await openImageSequence(bytes, maxEdge: 2048);
          final perFrame = <double>[];
          final images = <ui.Image>[];
          final all = Stopwatch()..start();
          for (var i = 0; i < codec.frameCount; i++) {
            final t = Stopwatch()..start();
            final frame = await codec.getNextFrame();
            perFrame.add(t.elapsedMicroseconds / 1000);
            images.add(frame.image);
          }
          all.stop();
          codec.dispose();
          result['${label}Frame'] = _stats(perFrame);
          result['${label}SlowFrames'] = perFrame
              .where((ms) => ms > c.delayMs ~/ 10 * 10)
              .length;
          // Everything first, as ready images: the wait and the memory.
          result['${label}AllReadyMs'] = all.elapsedMilliseconds;
          result['${label}ReadyMB'] = _mb(
            images.fold<int>(0, (s, i) => s + i.width * i.height * 4),
          );

          // Everything first, as PNG: the conversion, its size, and the
          // decode each frame then needs while playing.
          final toPng = Stopwatch()..start();
          final pngs = <Uint8List>[];
          for (final image in images) {
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            pngs.add(data!.buffer.asUint8List());
          }
          toPng.stop();
          for (final image in images) {
            image.dispose();
          }
          final pngDecode = <double>[];
          for (final png in pngs) {
            final t = Stopwatch()..start();
            final c2 = await ui.instantiateImageCodec(png);
            final f = await c2.getNextFrame();
            pngDecode.add(t.elapsedMicroseconds / 1000);
            f.image.dispose();
            c2.dispose();
          }
          result['${label}PngConvertMs'] = toPng.elapsedMilliseconds;
          result['${label}PngMB'] = _mb(
            pngs.fold<int>(0, (s, p) => s + p.lengthInBytes),
          );
          result['${label}PngFrame'] = _stats(pngDecode);
        }
        // ignore: avoid_print
        print('BENCH ${jsonEncode(result)}');
      });
      PaintingBinding.instance.imageCache.clear();
    }, timeout: const Timeout(Duration(minutes: 10)));
  }
}

String _mb(int bytes) => (bytes / 1048576).toStringAsFixed(1);

Map<String, String> _stats(List<double> ms) {
  final s = [...ms]..sort();
  final avg = s.reduce((a, b) => a + b) / s.length;
  return {
    'avg': avg.toStringAsFixed(1),
    'p95': s[(s.length * .95).floor().clamp(0, s.length - 1)].toStringAsFixed(
      1,
    ),
    'max': s.last.toStringAsFixed(1),
  };
}

/// A moving scene with gradients and fine detail, so the encoders work as on
/// real footage rather than on flat colour.
Uint8List _gif(int width, int height, int frames, int delayMs) {
  final encoder = img.GifEncoder(samplingFactor: 30);
  final noise = math.Random(7);
  for (var f = 0; f < frames; f++) {
    final frame = img.Image(width: width, height: height);
    final cx = width * (0.2 + 0.6 * f / frames);
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final d = math.sqrt(math.pow(x - cx, 2) + math.pow(y - height / 2, 2));
        final ring = d < height / 4 ? 200 : 0;
        frame.setPixelRgb(
          x,
          y,
          (x * 255 ~/ width + ring) % 256,
          (y * 255 ~/ height + f * 3) % 256,
          (ring + noise.nextInt(40)) % 256,
        );
      }
    }
    encoder.addFrame(frame, duration: delayMs ~/ 10);
  }
  return encoder.finish()!;
}

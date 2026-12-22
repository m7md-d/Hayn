import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/animated/data/animation_files.dart';
import 'package:image/image.dart' as img;

// M1: FFmpeg's piped PNGs are split back as they were written, and a GIF or
// WebP output is checked from its headers instead of being read whole.
void main() {
  Uint8List png(int width, int seed) {
    final image = img.Image(width: width, height: 7);
    for (final p in image) {
      p.setRgb((p.x * 31 + seed) % 256, (p.y * 17 + seed) % 256, seed % 256);
    }
    return img.encodePng(image);
  }

  group('PngStreamSplitter', () {
    final pngs = [png(5, 1), png(300, 2), png(1, 3)];
    final stream = Uint8List.fromList([for (final p in pngs) ...p]);

    for (final step in [1, 7, 33, 4096, stream.length]) {
      test('read $step bytes at a time: the same PNGs', () {
        final splitter = PngStreamSplitter();
        final out = <Uint8List>[];
        for (var i = 0; i < stream.length; i += step) {
          final end = i + step > stream.length ? stream.length : i + step;
          out.addAll(splitter.add(Uint8List.sublistView(stream, i, end)));
        }
        splitter.close();
        expect(out, pngs);
      });
    }

    test('a stream that ends inside a PNG fails', () {
      final splitter = PngStreamSplitter();
      expect(
        splitter.add(Uint8List.sublistView(stream, 0, pngs[0].length + 20)),
        [pngs[0]],
      );
      expect(splitter.close, throwsFormatException);
    });

    test('bytes that are not a PNG fail', () {
      expect(
        () => PngStreamSplitter().add(Uint8List(16)),
        throwsFormatException,
      );
    });
  });

  group('readAnimationFileFacts', () {
    late Directory dir;
    setUp(
      () async => dir = await Directory.systemTemp.createTemp('anim-files-'),
    );
    tearDown(() => dir.delete(recursive: true));

    Future<String> write(String name, List<int> bytes) async {
      final file = File('${dir.path}/$name');
      await file.writeAsBytes(bytes);
      return file.path;
    }

    // package:image writes the GIF and reads it whole: the reference.
    for (final repeat in [0, 3]) {
      test('a GIF (repeat $repeat) reads as its whole decode does', () async {
        final encoder = img.GifEncoder(repeat: repeat);
        final delays = [7, 7, 12, 1, 300];
        for (final (i, cs) in delays.indexed) {
          final frame = img.Image(width: 40, height: 30)
            ..clear(img.ColorRgb8(i * 50, 90, 200));
          encoder.addFrame(frame, duration: cs);
        }
        final bytes = encoder.finish()!;
        final whole = img.GifDecoder().startDecode(bytes)!;
        final facts = readAnimationFileFacts(await write('a.gif', bytes))!;
        expect((facts.width, facts.height), (whole.width, whole.height));
        expect(facts.delaysMs, [for (final f in whole.frames) f.duration * 10]);
        expect(facts.delaysMs, [for (final cs in delays) cs * 10]);
        expect(facts.loops, repeat);
      });
    }

    test('a cut GIF, or something else, has no facts', () async {
      final encoder = img.GifEncoder();
      for (var i = 0; i < 3; i++) {
        encoder.addFrame(img.Image(width: 8, height: 8), duration: 5);
      }
      final bytes = encoder.finish()!;
      expect(
        readAnimationFileFacts(
          await write('cut.gif', bytes.sublist(0, bytes.length - 12)),
        ),
        isNull,
      );
      expect(readAnimationFileFacts(await write('x.png', png(4, 1))), isNull);
      expect(readAnimationFileFacts(await write('empty', [])), isNull);
    });
  });
}

import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/animated/data/animation_files.dart';
import 'package:hayn/src/rust/api/animation.dart';
import 'package:hayn/src/rust/api/codec.dart';
import 'package:hayn/src/rust/frb_generated.dart';
import 'package:image/image.dart' as img;

// M1: an animated WebP as DarkLib muxes it (libwebp) is checked from its
// headers; package:image's whole-file reader is the reference.
void main() {
  setUpAll(() async {
    const path = String.fromEnvironment('DARKLIB_TEST_LIBRARY');
    if (path.isEmpty) {
      fail('Set DARKLIB_TEST_LIBRARY to the compiled host library');
    }
    await DarkLib.init(externalLibrary: ExternalLibrary.open(path));
  });

  for (final loops in [0, 3]) {
    test('a muxed WebP (loop $loops) reads as its whole decode does', () async {
      final dir = await Directory.systemTemp.createTemp('anim-webp-');
      addTearDown(() => dir.delete(recursive: true));
      final delays = [40, 40, 130, 2000];
      final paths = <String>[];
      for (var i = 0; i < delays.length; i++) {
        final frame = img.Image(width: 50, height: 34, numChannels: 4)
          ..clear(img.ColorRgba8(i * 60, 120, 30, i.isEven ? 255 : 90));
        final webp = await transcode(
          bytes: img.encodePng(frame),
          format: CodecFormat.webp,
          quality: 80,
          maxEdge: 0,
          keepMetadata: false,
          bitDepth: 0,
        );
        final file = File('${dir.path}/$i.webp');
        await file.writeAsBytes(webp.bytes);
        paths.add(file.path);
      }
      final out = '${dir.path}/out.webp';
      await muxPhotoWebp(
        framePaths: paths,
        delaysMs: delays,
        loopCount: loops,
        outPath: out,
      );
      final whole = img.WebPDecoder().startDecode(
        await File(out).readAsBytes(),
      )!;
      final facts = readAnimationFileFacts(out)!;
      expect((facts.width, facts.height), (whole.width, whole.height));
      expect((facts.width, facts.height), (50, 34));
      expect(facts.loops, whole.animLoopCount);
      expect(facts.loops, loops);
      expect(facts.delaysMs, [for (final f in whole.frames) f.duration]);
      expect(facts.delaysMs, delays);
      // Cut inside the last frame: no facts.
      final bytes = await File(out).readAsBytes();
      final cut = File('${dir.path}/cut.webp');
      await cut.writeAsBytes(bytes.sublist(0, bytes.length - 10));
      expect(readAnimationFileFacts(cut.path), isNull);
    });
  }
}

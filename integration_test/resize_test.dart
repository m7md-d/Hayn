import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/storage/app_temp_cleanup.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/platform_pixels.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

// IMG-78: photos compressed to a smaller size, on a phone, through the encoder
// the preview and the task call: the exact upright size, the same picture, its
// metadata and depth, its transparency, and an HDR gain map where it is kept.
//
// HAYN_FIXTURES serves the files and takes the results by PUT, for a reader
// outside the app; without it (an iPhone) they are read from
// Documents/video-research. The gallery is neither read nor written.
const _served = String.fromEnvironment('HAYN_FIXTURES');

/// name:format:percent, with "bare" for no metadata and "keep" where the gain
/// map must stay on this platform.
const _cases = String.fromEnvironment(
  'HAYN_RESIZE',
  defaultValue:
      'photo-12mp.jpg:heic:50,photo-12mp.jpg:heic:1,photo-12mp.jpg:jpeg:1,'
      // 961x721: an odd size through ImageIO.
      'photo-12mp.jpg:heic:23.8426,photo-12mp.jpg:avif:1,hdr12.heic:heic:1.1:keep,'
      'p200.jpg:jpeg:70,photo-12mp.jpg:avif:26,p26r.jpg:jpeg:24.4565,'
      'p48.heic:heic:50,p48.heic:jpeg:18,p200.jpg:heic:50,p200.jpg:heic:89,'
      'hdr12.heic:heic:35.7143:keep,hdr12.heic:jpeg:50:keep,'
      'hdr12.jpg:heic:50:keep:now,hdr12.heic:heic:50:bare,'
      'apple_heic_10bit_p3.heic:heic:50,apple_heic_alpha.heic:heic:50,'
      // An SDR rendition of HLG, which the simulator's ImageIO does not make.
      'apple_heic_hlg.heic:heic:100,apple_heic_hlg.heic:heic:50,'
      'paris_icc_exif_xmp.avif:avif:50,meta_rich.jpg:jpeg:50',
);

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final report = <String, Object?>{};

  Future<File> onPhone(String name) async {
    final docs = await getApplicationDocumentsDirectory();
    return File('${docs.path}/video-research/$name');
  }

  Future<Uint8List> read(String name) async {
    if (_served.isEmpty) return (await onPhone(name)).readAsBytes();
    final client = HttpClient();
    final response = await (await client.getUrl(
      Uri.parse('$_served/$name'),
    )).close();
    expect(response.statusCode, HttpStatus.ok, reason: name);
    final bytes = BytesBuilder(copy: false);
    await response.forEach(bytes.add);
    client.close();
    return bytes.takeBytes();
  }

  Future<void> send(String name, Uint8List bytes) async {
    if (_served.isEmpty) return;
    final client = HttpClient();
    final request = await client.putUrl(Uri.parse('$_served/$name'));
    request.contentLength = bytes.length;
    request.add(bytes);
    await (await request.close()).drain<void>();
    client.close();
  }

  /// What the app shows of [bytes], averaged into 32 columns: the platforms'
  /// own small decodes skip pixels, and would differ by that alone.
  Future<Uint8List> shown(Uint8List bytes, double aspect) async {
    final display = (await PlatformPixels.forDisplay(bytes, maxEdge: 1024));
    final codec = await ui.instantiateImageCodecWithSize(
      await ui.ImmutableBuffer.fromUint8List(display),
      getTargetSize: (w, h) => w <= 2048
          ? const ui.TargetImageSize()
          : ui.TargetImageSize(width: 2048, height: (2048 / aspect).round()),
    );
    final image = (await codec.getNextFrame()).image;
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    final (w, h) = (image.width, image.height);
    image.dispose();
    final px = data!.buffer.asUint8List();
    const columns = 32;
    final rows = math.max(1, (columns / aspect).round());
    final sums = Float64List(columns * rows * 4);
    final counts = Float64List(columns * rows);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final cell = y * rows ~/ h * columns + x * columns ~/ w;
        counts[cell]++;
        for (var c = 0; c < 4; c++) {
          sums[cell * 4 + c] += px[(y * w + x) * 4 + c];
        }
      }
    }
    return Uint8List.fromList([
      for (var i = 0; i < sums.length; i++)
        (sums[i] / math.max(1, counts[i ~/ 4])).round(),
    ]);
  }

  setUpAll(() async => expect(await DarkLibCore.ensureReady(), isTrue));
  tearDownAll(() async {
    if (_served.isNotEmpty) return;
    for (final one in _cases.split(',')) {
      final file = await onPhone(one.split(':').first);
      await AppTempCleanup.deleteFileIfExists(file.path);
    }
  });

  for (final one in _cases.split(',')) {
    testWidgets(one, (tester) async {
      await tester.runAsync(() async {
        final parts = one.split(':');
        final [name, formatName, percent, ...flags] = parts;
        final format = DefaultFormat.values.byName(formatName);
        final source = await read(name);
        final facts = await SourceInspector.inspect(source);
        final full = facts.upright!;
        final scale = double.parse(percent) / 100;
        final want = facts.scaled(scale).upright!;

        final before = ProcessInfo.currentRss;
        var peak = before;
        var done = false;
        final watch = () async {
          while (!done) {
            peak = math.max(peak, ProcessInfo.currentRss);
            await Future<void>.delayed(const Duration(milliseconds: 15));
          }
        }();
        final clock = Stopwatch()..start();
        final EncodedImage out;
        try {
          out = await ImageEncoder.encode(
            source: source,
            target: format,
            quality: 80,
            facts: facts,
            keepMetadata: !flags.contains('bare'),
            keepOriginalTime: !flags.contains('now'),
            scale: scale,
          );
        } on ImageEncodingFailure catch (e) {
          fail('$one: ${e.diagnostics}');
        } finally {
          done = true;
          await watch;
        }
        final ms = clock.elapsedMilliseconds;
        final mb = (peak - before) >> 20;
        await send(
          'resize-${Platform.operatingSystem}-${parts.join('_')}.${out.extension}',
          out.bytes,
        );

        final result = await SourceInspector.inspect(out.bytes);
        expect(out.format, format);
        // An iPhone codes an odd HEIC size as the even one above and crops it
        // back (`clap`), which readers apply and DarkLib's facts do not.
        final seen = Platform.isIOS && format == DefaultFormat.heic
            ? await ui.ImageDescriptor.encoded(
                await ui.ImmutableBuffer.fromUint8List(out.bytes),
              ).then((d) => (width: d.width, height: d.height))
            : result.upright;
        expect(seen, want, reason: 'the size asked');
        expect(result.directHdr, isNot(true));
        if (flags.contains('keep')) expect(result.gainMap, isTrue);
        if (format != DefaultFormat.jpeg && facts.alpha == true) {
          expect(result.alpha, isTrue);
        }
        final aspect = full.width / full.height;
        final a = await shown(source, aspect);
        final b = await shown(out.bytes, aspect);
        expect(b.length, a.length);
        var sum = 0.0;
        var worst = 0;
        for (var i = 0; i < a.length; i++) {
          final d = (a[i] - b[i]).abs();
          sum += d;
          worst = math.max(worst, d);
        }
        final mean = sum / a.length;
        final line =
            '$one ${full.width}x${full.height} -> ${want.width}x${want.height} '
            '${out.bytes.length ~/ 1024} KB $ms ms +$mb MB mean '
            '${mean.toStringAsFixed(2)} worst $worst gain ${result.gainMap} '
            'depth ${result.bitDepth} via ${out.backend?.name} '
            '${out.diagnostics.map((d) => d.code.name).toList()}';
        report[one] = line;
        binding.reportData = report;
        debugPrint('RESIZE $line');
        // A JPEG of a transparent source is on white, which the app draws the
        // source without; HLG is mapped by another engine for display; the
        // smallest results have no cells to compare.
        if ((format != DefaultFormat.jpeg || facts.alpha != true) &&
            facts.directHdr != true &&
            want.width >= 100) {
          expect(mean, lessThan(4), reason: 'the same picture');
        }
      });
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}

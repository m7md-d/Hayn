// The photos' model on a video (VID-59), on a phone in profile mode: the
// size, the time line and the colours of the output, a cancel in the middle,
// and what each video costs (`MODEL` lines, and the files sent back).
//
// Videos come from the computer (`--dart-define=HAYN_FIXTURES=<server>`), or on
// iOS from Documents/video-research. Nothing is saved to the gallery.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

const _served = String.fromEnvironment('HAYN_FIXTURES');

/// name:model, comma separated; a photo-model case follows its video one.
const _cases = String.fromEnvironment(
  'HAYN_RESIZE',
  defaultValue: 'up_540.mp4:video,up_540.mp4:photo',
);

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late Directory work;
  late File current;

  Future<File> sample(String name) async {
    final file = File('${work.path}/$name');
    if (file.existsSync()) return file;
    if (_served.isEmpty) {
      final docs = await getApplicationDocumentsDirectory();
      return File('${docs.path}/video-research/$name').rename(file.path);
    }
    final client = HttpClient();
    final response = await (await client.getUrl(
      Uri.parse('$_served/$name'),
    )).close();
    expect(response.statusCode, HttpStatus.ok, reason: name);
    await response.pipe(file.openWrite());
    client.close();
    return file;
  }

  Future<void> send(String name, File file) async {
    if (_served.isEmpty) {
      final docs = await getApplicationDocumentsDirectory();
      final dir = Directory('${docs.path}/resize-results');
      await dir.create(recursive: true);
      await file.copy('${dir.path}/$name');
      return;
    }
    final client = HttpClient();
    final request = await client.putUrl(Uri.parse('$_served/$name'));
    request.contentLength = await file.length();
    await request.addStream(file.openRead());
    await (await request.close()).drain<void>();
    client.close();
  }

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    work = await (await getTemporaryDirectory()).createTemp('photo-model-');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.fluttercandies/photo_manager'),
      (call) async => switch (call.method) {
        'fetchEntityProperties' => {
          'id': 'video',
          'type': 2,
          'width': 16,
          'height': 16,
          'duration': 1,
          'title': current.path.split('/').last,
        },
        'getFullFile' => current.path,
        'getTitleAsync' => current.path.split('/').last,
        _ => throw MissingPluginException('not expected: ${call.method}'),
      },
    );
  });
  tearDownAll(() => work.delete(recursive: true));

  final others = <String, img.Image>{};
  for (final one in _cases.split(',')) {
    final [name, model] = one.split(':');
    testWidgets(one, (tester) async {
      await tester.runAsync(() async {
        current = await sample(name);
        final source = await rust.videoFacts(path: current.path);
        final task = VideoCompressTask.upscale(
          assetId: 'video',
          stagedInput: current,
          photoModel: model == 'photo',
          reviewBeforeSave: true,
        );
        final base = ProcessInfo.currentRss;
        var peak = base;
        final sampler = Timer.periodic(
          const Duration(milliseconds: 25),
          (_) => peak = math.max(peak, ProcessInfo.currentRss),
        );
        final clock = Stopwatch()..start();
        final events = await task.run().toList();
        sampler.cancel();
        final ms = clock.elapsedMilliseconds;
        expect(events.last, isA<TaskSucceeded>());
        final review = task.review!;
        expect(review.mismatch, isNull);
        final out = await rust.videoFacts(path: review.output.path);
        expect((out.width, out.height), (source.width * 2, source.height * 2));
        final still = img.decodePng(
          await FfmpegRunner.videoStill(
            review.output.path,
            timestampUs: source.durationUs.toInt() ~/ 2,
            maxEdge: 256,
          ),
        )!;
        final other = others[name];
        var difference = 0.0;
        if (other != null) {
          for (final pixel in still) {
            final match = other.getPixel(pixel.x, pixel.y);
            difference +=
                (pixel.r - match.r).abs() +
                (pixel.g - match.g).abs() +
                (pixel.b - match.b).abs();
          }
          difference /= still.width * still.height * 3;
        }
        others[name] = still;
        await send(
          'model-${Platform.operatingSystem}-$model-$name',
          review.output,
        );
        // Print, not debugPrint: the scripts read it from the log.
        // ignore: avoid_print
        print(
          'MODEL $one ${source.width}x${source.height} '
          '${source.durationUs / 1e6} s: $ms ms '
          '+${(peak - base) >> 20} MB, colours apart '
          '${difference.toStringAsFixed(2)}',
        );
        // The two models differ in detail, never in the picture's colours.
        expect(difference, lessThan(3));
        await task.discardResult();
      });
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  testWidgets('a cancel stops the photos\' model at once', (tester) async {
    await tester.runAsync(() async {
      current = await sample(_cases.split(',').last.split(':').first);
      final task = VideoCompressTask.upscale(
        assetId: 'video',
        stagedInput: current,
        photoModel: true,
        reviewBeforeSave: true,
      );
      final started = Completer<void>();
      final done = task.run().listen((event) {
        if (event is TaskProgress &&
            event.progress > .3 &&
            !started.isCompleted) {
          started.complete();
        }
      }).asFuture<void>();
      await started.future;
      final clock = Stopwatch()..start();
      await task.cancel();
      await done;
      // ignore: avoid_print
      print('MODEL cancel ${clock.elapsedMilliseconds} ms');
      expect(clock.elapsed, lessThan(const Duration(seconds: 3)));
      expect(task.review, isNull);
    });
  }, timeout: const Timeout(Duration(minutes: 5)));
}

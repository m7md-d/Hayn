import 'dart:io';
import 'dart:ui' show Rect, Size;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/features/video_ops/data/video_edit_task.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;

// A real video from each phone, on that phone only (docs/17 T-19): the
// iPhone's own clip on the iPhone, the S25's on the S25. Trim, crop and
// compress with the real tasks; each result read back by DarkVid and the
// platform reader. A measurement as much as a gate: the VREAL lines go to
// docs/27. Runners: tool/test_ios_device.sh (build/video-real-ios) and
// tool/test_android_device.sh (HAYN_EXTRA_FIXTURES=build/video-real-android).
// Results stay in the gallery (hayn-test-vreal-*).
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const probe = MethodChannel('hayn/metadata');
  late AssetEntity source;
  late rust.VideoFacts facts;

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    final File file;
    if (Platform.isIOS) {
      final docs = await getApplicationDocumentsDirectory();
      file = File('${docs.path}/video-real/real.mov');
    } else {
      final dir = await getTemporaryDirectory();
      file = File('${dir.path}/real.mp4');
      await file.writeAsBytes(await _fixture('video-real-android/real.mp4'));
    }
    facts = await rust.videoFacts(path: file.path);
    debugPrint(
      'VREAL source ${facts.codec} ${facts.width}x${facts.height} '
      '${facts.fps.toStringAsFixed(2)}fps ${facts.videoBitrate}bps '
      't=${facts.transfer} dv=${facts.dolbyVision} 10bit=${facts.tenBit} '
      '${facts.durationUs}us',
    );
    source = (await GallerySaver.saveVideo(
      file,
      filename: 'hayn-test-vreal${Platform.isIOS ? '.mov' : '.mp4'}',
      creationDate: DateTime(2026, 12, 2, 23),
    ))!;
  });

  Future<File> output(List<String> ids) async =>
      (await (await AssetEntity.fromId(ids.single))!.file)!;

  Future<String> frame(String path, int us) async {
    final m = await probe.invokeMapMethod<String, Object?>('debugVideoProbe', {
      'path': path,
      'timesUs': [us],
    });
    return ((m!['mmrFrames'] ?? m['frames'])! as List).first as String;
  }

  testWidgets('trim 2.5–7.5 s keeps every track and the colour', (_) async {
    final task = VideoEditTask(
      assetId: source.id,
      trim: (
        start: const Duration(milliseconds: 2500),
        end: const Duration(milliseconds: 7500),
      ),
    );
    final w = Stopwatch()..start();
    expect((await task.run().toList()).last, isA<TaskSucceeded>());
    final f = await output(task.outputAssetIds);
    final out = await rust.videoFacts(path: f.path);
    debugPrint(
      'VREAL trim ${w.elapsedMilliseconds}ms ${out.durationUs}us '
      'tracks=${out.tracks}/${facts.tracks} t=${out.transfer} '
      'dv=${out.dolbyVision} frame=${await frame(f.path, 0)}',
    );
    expect((out.durationUs - 5000000).abs(), lessThan(20000));
    expect(out.tracks, facts.tracks);
    expect(out.transfer, facts.transfer);
    expect(out.dolbyVision, facts.dolbyVision);
    await task.cleanup();
  });

  testWidgets('crop the middle half of the width', (_) async {
    final task = VideoEditTask(
      assetId: source.id,
      cropFraction: const Rect.fromLTRB(0.25, 0, 0.75, 1),
    );
    final w = Stopwatch()..start();
    expect((await task.run().toList()).last, isA<TaskSucceeded>());
    final f = await output(task.outputAssetIds);
    final out = await rust.videoFacts(path: f.path);
    final shown = await frame(f.path, 4000000);
    debugPrint(
      'VREAL crop ${w.elapsedMilliseconds}ms ${out.width}x${out.height} '
      'frame=$shown',
    );
    expect((out.width, out.height), (facts.width ~/ 2, facts.height));
    // A cropped stream larger than 4K carries a cover on Android (VID-02).
    final big =
        (facts.width > facts.height ? facts.width : facts.height) > 4096;
    debugPrint('VREAL crop cover=${task.result!.cover}');
    expect(task.result!.cover, Platform.isAndroid && big);
    // Hayn's player and the platform retriever (gallery thumbnails) both
    // show the crop; the retriever needed `pasp` on Android (VID-01).
    final player = VideoPlayerController.file(f);
    await player.initialize();
    final size = player.value.size;
    await player.dispose();
    debugPrint('VREAL crop player ${size.width}x${size.height}');
    expect(size, Size(facts.width / 2, facts.height.toDouble()));
    expect(shown, contains('${facts.width ~/ 2}x${facts.height}'));
    await task.cleanup();
  });

  for (final (codec, side, quality) in [
    (rust.VideoCodec.hevc, 1080, rust.VideoQuality.medium),
    (rust.VideoCodec.hevc, 0, rust.VideoQuality.high),
    (rust.VideoCodec.avc, 720, rust.VideoQuality.low),
  ]) {
    testWidgets('compress $codec ${side == 0 ? 'original' : '${side}p'} '
        '$quality', (_) async {
      final task = VideoCompressTask(
        assetId: source.id,
        request: rust.VideoCompressRequest(
          codec: codec,
          shortSide: side,
          fps: 0,
          videoBitrate: BigInt.zero,
          quality: quality,
          audioBitrate: BigInt.zero,
        ),
      );
      final w = Stopwatch()..start();
      final events = await task.run().toList();
      final ms = w.elapsedMilliseconds;
      expect(events.last, isA<TaskSucceeded>(), reason: '$events');
      final f = await output(task.outputAssetIds);
      final out = await rust.videoFacts(path: f.path);
      final plan = task.plan!;
      final ratio = out.videoBitrate.toDouble() / plan.videoBitrate.toDouble();
      final realtime = facts.durationUs.toDouble() / 1000 / ms;
      debugPrint(
        'VREAL compress $codec $side $quality ${ms}ms (${realtime.toStringAsFixed(2)}x '
        'realtime) ${out.width}x${out.height} plan=${plan.videoBitrate} '
        'got=${out.videoBitrate} ratio=${ratio.toStringAsFixed(2)} '
        'size=${await f.length()} est=${plan.estimatedBytes} '
        't=${out.transfer} 10bit=${out.tenBit} hdr=${plan.hdr} '
        'encoder=${task.encoderReport}',
      );
      expect((out.width - plan.width).abs(), lessThanOrEqualTo(2));
      expect(ratio, inInclusiveRange(0.7, 1.3), reason: 'bit rate kept');
      if (plan.hdr) {
        expect(out.transfer, facts.transfer);
        expect(out.tenBit, isTrue);
      } else {
        expect(out.transfer, isNot(anyOf(16, 18)));
      }
      await task.cleanup();
    });
  }
}

const _served = String.fromEnvironment('HAYN_FIXTURES');

Future<Uint8List> _fixture(String name) async {
  final client = HttpClient();
  try {
    final response = await (await client.getUrl(
      Uri.parse('$_served/$name'),
    )).close();
    expect(response.statusCode, HttpStatus.ok, reason: name);
    return await consolidateHttpClientResponseBytes(response);
  } finally {
    client.close();
  }
}

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;

// Video compression on the phone with its hardware encoder (docs/27 §5): the
// real task on the frame-numbered research videos saved to the gallery, the
// result read back by DarkVid and the platform reader. Covers SDR HEVC and
// H.264 with scaling, and an HLG 10-bit 60 fps portrait clip kept HDR (HEVC)
// or turned SDR (H.264) at 30 fps. Runners: tool/test_android_device.sh
// (HAYN_EXTRA_FIXTURES=test-data/video-research) and tool/test_ios_device.sh.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const probe = MethodChannel('hayn/metadata');

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
  });

  Future<AssetEntity> saved(String name) async {
    final File file;
    if (Platform.isIOS) {
      final docs = await getApplicationDocumentsDirectory();
      file = File('${docs.path}/video-research/$name');
    } else {
      final dir = await getTemporaryDirectory();
      file = File('${dir.path}/$name');
      await file.writeAsBytes(await _fixture('video-research/$name'));
    }
    return (await GallerySaver.saveVideo(
      file,
      filename: 'hayn-test-vcomp-$name',
      creationDate: DateTime(2026, 12, 2, 12),
    ))!;
  }

  Future<(File, VideoCompressTask)> compress(
    String name,
    rust.VideoCodec codec, {
    int shortSide = 0,
    int fps = 0,
    int audioBitrate = 0,
  }) async {
    final src = await saved(name);
    final task = VideoCompressTask(
      assetId: src.id,
      request: rust.VideoCompressRequest(
        codec: codec,
        shortSide: shortSide,
        fps: fps,
        videoBitrate: BigInt.zero,
        quality: rust.VideoQuality.medium,
        audioBitrate: BigInt.from(audioBitrate),
      ),
    );
    final watch = Stopwatch()..start();
    final events = await task.run().toList();
    expect(events.last, isA<TaskSucceeded>(), reason: '$events');
    await task.cleanup();
    final out = (await AssetEntity.fromId(task.outputAssetIds.single))!;
    final f = (await out.file)!;
    debugPrint(
      'VCOMP $name $codec ${watch.elapsedMilliseconds}ms '
      'plan=${task.plan!.width}x${task.plan!.height}@${task.plan!.fps} '
      '${task.plan!.videoBitrate}bps hdr=${task.plan!.hdr} '
      'encoder=${task.encoderReport}',
    );
    return (f, task);
  }

  Future<String> frameAt(String path, int us) async {
    final m = await probe.invokeMapMethod<String, Object?>('debugVideoProbe', {
      'path': path,
      'timesUs': [us],
    });
    return ((m!['mmrFrames'] ?? m['frames'])! as List).first as String;
  }

  testWidgets('SDR HEVC to 480p: the planned size, the frames in place', (
    _,
  ) async {
    final (f, task) = await compress(
      'vt_hevc.mp4',
      rust.VideoCodec.hevc,
      shortSide: 480,
    );
    final facts = await rust.videoFacts(path: f.path);
    debugPrint(
      'VCOMP facts ${facts.codec} ${facts.width}x${facts.height} '
      '${facts.fps} ${facts.videoBitrate}bps t=${facts.transfer}',
    );
    expect((facts.width, facts.height), (854, 480));
    expect(facts.codec, anyOf('hvc1', 'hev1'));
    expect(
      facts.videoBitrate.toDouble(),
      lessThan(task.plan!.videoBitrate.toDouble() * 1.6),
    );
    final frame = await frameAt(f.path, 2500000);
    debugPrint('VCOMP frame $frame');
    expect(frame, contains('854x480'));
    final n = int.parse(RegExp(r'n=(\d+)').firstMatch(frame)![1]!);
    expect(n, inInclusiveRange(74, 76));
  });

  testWidgets('SDR H.264 keeps the size', (_) async {
    final (f, _) = await compress('x264_gop30.mp4', rust.VideoCodec.avc);
    final facts = await rust.videoFacts(path: f.path);
    expect((facts.width, facts.height), (1280, 720));
    expect(facts.codec, anyOf('avc1', 'avc3'));
  });

  testWidgets('HLG 60 fps portrait to HEVC 480p 30 fps stays HDR', (_) async {
    final (f, task) = await compress(
      'hlg60_rot90.mov',
      rust.VideoCodec.hevc,
      shortSide: 480,
      fps: 30,
    );
    expect(task.plan!.hdr, isTrue);
    final facts = await rust.videoFacts(path: f.path);
    debugPrint(
      'VCOMP facts hdr ${facts.codec} ${facts.width}x${facts.height} '
      'rot=${facts.rotation} ${facts.fps}fps t=${facts.transfer} '
      '10bit=${facts.tenBit} audio=${facts.hasAudio}',
    );
    expect(
      (facts.width, facts.height),
      (480, 854),
      reason: 'portrait as shown',
    );
    expect(facts.fps, closeTo(30, 1.5));
    expect(facts.tenBit, isTrue);
    expect(facts.transfer, 18, reason: 'HLG');
    expect(facts.hasAudio, isTrue);
  });

  testWidgets('HLG to H.264 becomes SDR', (_) async {
    final (f, task) = await compress(
      'hlg60_rot90.mov',
      rust.VideoCodec.avc,
      shortSide: 480,
    );
    expect(task.plan!.hdr, isFalse);
    final facts = await rust.videoFacts(path: f.path);
    debugPrint(
      'VCOMP facts sdr ${facts.codec} ${facts.width}x${facts.height} '
      't=${facts.transfer} 10bit=${facts.tenBit}',
    );
    expect(facts.tenBit, isFalse);
    expect(facts.transfer, isNot(anyOf(16, 18)));
    expect((facts.width, facts.height), (480, 854));
  });

  testWidgets('audio re-encoded to AAC at 64 kbps (advanced)', (_) async {
    final (f, task) = await compress(
      'hlg60_rot90.mov',
      rust.VideoCodec.hevc,
      shortSide: 480,
      audioBitrate: 64000,
    );
    expect(task.plan!.copyAudio, isFalse);
    final facts = await rust.videoFacts(path: f.path);
    debugPrint('VCOMP audio ${facts.audioBitrate}bps');
    expect(facts.hasAudio, isTrue);
    expect(facts.audioBitrate.toDouble(), inInclusiveRange(48000, 80000));
  });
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

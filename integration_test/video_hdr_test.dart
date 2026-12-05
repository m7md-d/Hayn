import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/features/video_ops/data/video_selection.dart';
import 'package:hayn/features/video_ops/data/video_source.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

// iOS: bash tool/test_ios_preservation.sh integration_test/video_hdr_test.dart.
// Android: HAYN_EXTRA_FIXTURES=native/darkvid/tests/fixtures
// HAYN_TEST_TARGET=integration_test/video_hdr_test.dart tool/test_android_device.sh <serial>.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const name = 'hevc_pq_colr_unspecified.mp4';
  const selection = VideoSelection(
    crop: Rect.fromLTRB(224 / 640, 104 / 368, 544 / 640, 328 / 368),
  );
  late File input;
  late rust.VideoEncoders encoders;

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    encoders = await VideoEncoderChannel.encoders();
    final docs = await getApplicationDocumentsDirectory();
    input = File('${docs.path}/$name');
    if (Platform.isAndroid) {
      final client = HttpClient();
      try {
        const fixtures = String.fromEnvironment('HAYN_FIXTURES');
        final request = await client.getUrl(
          Uri.parse('$fixtures/fixtures/$name'),
        );
        final response = await request.close();
        expect(response.statusCode, HttpStatus.ok);
        await response.pipe(input.openWrite());
      } finally {
        client.close();
      }
    }
  });

  testWidgets('crop plan reads PQ from HEVC with unspecified colr', (_) async {
    final source = await rust.videoFacts(path: input.path);
    expect((source.transfer, source.tenBit), (16, true));
    // Run the actual Rust planner on simulators without Main10 hardware too.
    final plan = await rust.videoCropEncodePlan(
      path: input.path,
      encoders: const rust.VideoEncoders(
        avc: true,
        hevc: true,
        hevc10Bit: true,
      ),
      region: selection.compressionRegion(source)!,
    );
    expect(plan.codec, rust.VideoCodec.hevc);
    expect(
      (plan.settings.width, plan.settings.height, plan.settings.hdr),
      (320, 224, true),
    );
  });

  testWidgets('rendered crop of unspecified colr is still PQ Main10', (
    _,
  ) async {
    if (!encoders.hevc10Bit) {
      markTestSkipped('The device has no hardware HEVC Main10 encoder.');
      return;
    }
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    final asset = await GallerySaver.saveVideo(
      input,
      filename: 'hayn-pq-source.mp4',
    );
    expect(asset, isNotNull);
    final task = VideoCompressTask.crop(
      assetId: asset!.id,
      selection: selection,
    );
    addTearDown(task.cleanup);
    final events = await task.run().toList();
    expect(events.last, isA<TaskSucceeded>(), reason: '$events');
    final result = await AssetEntity.fromId(task.outputAssetIds.single);
    final file = await VideoSource.current(result!);
    addTearDown(() => VideoSource.release(file));
    final facts = await rust.videoFacts(path: file.path);
    expect(
      (facts.width, facts.height, facts.transfer, facts.tenBit),
      (320, 224, 16, true),
    );

    final bytes = await file.readAsBytes();
    if (Platform.isIOS) {
      final docs = await getApplicationDocumentsDirectory();
      final out = Directory('${docs.path}/video-editor-results');
      await out.create(recursive: true);
      await File('${out.path}/vid14-pq-crop.mp4').writeAsBytes(bytes);
    }
    binding.reportData = {
      'artifacts': {'vid14-pq-crop.mp4': base64Encode(bytes)},
    };
  });
}

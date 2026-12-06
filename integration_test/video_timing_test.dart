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

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final artifacts = <String, String>{};
  late Directory docs;

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    docs = await getApplicationDocumentsDirectory();
  });

  tearDownAll(() => binding.reportData = {'artifacts': artifacts});

  Future<File> fixture(String fileName) async {
    if (Platform.isIOS) return File('${docs.path}/video-research/$fileName');
    const server = String.fromEnvironment('HAYN_FIXTURES');
    final client = HttpClient();
    try {
      final response = await (await client.getUrl(
        Uri.parse('$server/timing/$fileName'),
      )).close();
      expect(response.statusCode, HttpStatus.ok);
      final file = File('${docs.path}/$fileName');
      await response.pipe(file.openWrite());
      return file;
    } finally {
      client.close();
    }
  }

  for (final (name, fps, end) in [
    ('cfr', 24, 5426),
    ('cfr', 15, 5417),
    ('vfr', 24, 5417),
    ('vfr', 0, 5471),
  ]) {
    testWidgets('timed export $name at ${fps == 0 ? 'source' : fps}', (
      _,
    ) async {
      final input = await fixture('timing-$name.mp4');
      final asset = (await GallerySaver.saveVideo(
        input,
        filename: 'hayn-timing-$name.mp4',
      ))!;
      final task = VideoCompressTask(
        assetId: asset.id,
        stagedInput: input,
        sourceRevision: await VideoSource.revision(asset),
        request: rust.VideoCompressRequest(
          codec: rust.VideoCodec.avc,
          shortSide: 0,
          fps: fps,
          videoBitrate: BigInt.from(2_000_000),
          quality: rust.VideoQuality.high,
          audioBitrate: BigInt.zero,
        ),
        selection: VideoSelection(
          crop: const Rect.fromLTRB(.125, .25, .625, .875),
          trim: (
            start: const Duration(milliseconds: 417),
            end: Duration(milliseconds: end),
          ),
        ),
      );
      try {
        final events = await task.run().toList();
        expect(events.last, isA<TaskSucceeded>(), reason: '$events');
        final saved = (await AssetEntity.fromId(task.outputAssetIds.single))!;
        final output = await VideoSource.current(saved);
        try {
          final fileName = 'timing-$name-$fps.mp4';
          if (Platform.isIOS) {
            final results = Directory('${docs.path}/video-editor-results');
            await results.create(recursive: true);
            await output.copy('${results.path}/$fileName');
          } else {
            artifacts[fileName] = base64Encode(await output.readAsBytes());
          }
        } finally {
          await VideoSource.release(output);
        }
      } finally {
        await task.cleanup();
      }
    });
  }
}

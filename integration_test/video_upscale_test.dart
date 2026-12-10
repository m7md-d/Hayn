import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/features/video_ops/data/video_source.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final artifacts = <String, String>{};

  final messenger = binding.defaultBinaryMessenger;
  const channel = VideoEncoderChannel.channel;
  setUpAll(() {
    if (Platform.isIOS && const bool.fromEnvironment('HAYN_TEST_SIMULATOR')) {
      // Match the video-editor suite. The simulator has a software H.264
      // encoder, and the real encoder and gallery remain in the test.
      final native = MethodChannel(
        channel.name,
        channel.codec,
        messenger.delegate,
      );
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'encoders') return {'avc': true};
        return native.invokeMethod<Object?>(call.method, call.arguments);
      });
    }
  });
  tearDownAll(() {
    messenger.setMockMethodCallHandler(channel, null);
    binding.reportData = {'artifacts': artifacts};
  });

  testWidgets(
    'QuickSRNet saves a 2× video with original duration and audio',
    (_) async {
      expect(await DarkLibCore.ensureReady(), isTrue);
      expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
      final docs = await getApplicationDocumentsDirectory();
      final fixture = File('${docs.path}/video-upscale-input.mov');
      if (Platform.isAndroid) {
        const server = String.fromEnvironment('HAYN_FIXTURES');
        final client = HttpClient();
        try {
          final response = await (await client.getUrl(
            Uri.parse('$server/video-upscale/video-upscale-input.mov'),
          )).close();
          expect(response.statusCode, HttpStatus.ok);
          await response.pipe(fixture.openWrite());
        } finally {
          client.close();
        }
      }
      final src = await rust.videoFacts(path: fixture.path);
      expect((src.width, src.height), (304, 640));
      expect(src.hasAudio, isTrue);
      final asset = (await GallerySaver.saveVideo(
        fixture,
        filename: 'hayn-test-upscale-input.mov',
      ))!;
      final task = VideoCompressTask.upscale(assetId: asset.id);
      final watch = Stopwatch()..start();
      try {
        final events = await task.run().toList();
        expect(events.last, isA<TaskSucceeded>());
        final savedId = task.outputAssetIds.single;
        expect(savedId, isNot(asset.id));
        final saved = (await AssetEntity.fromId(savedId))!;
        final output = await VideoSource.current(saved);
        try {
          final dst = await rust.videoFacts(path: output.path);
          expect((dst.width, dst.height), (608, 1280));
          expect(dst.durationUs, closeTo(src.durationUs, 2000));
          expect(dst.hasAudio, isTrue);
          expect(task.encoderReport?['audioEncoder'], isNull);
          const probe = MethodChannel('hayn/metadata');
          final info = await probe.invokeMapMethod<String, Object?>(
            'debugVideoProbe',
            {
              'path': output.path,
              'timesUs': [0],
            },
          );
          expect((info!['mmrFrames'] ?? info['frames']) as List, isNotEmpty);
          debugPrint(
            'QUICKSRNET export ${watch.elapsedMilliseconds}ms ${task.encoderReport}',
          );
          final name = 'video-upscale-output.mp4';
          if (Platform.isIOS) {
            final results = Directory('${docs.path}/video-editor-results');
            await results.create(recursive: true);
            await output.copy('${results.path}/$name');
          } else {
            artifacts[name] = base64Encode(await output.readAsBytes());
          }
        } finally {
          await VideoSource.release(output);
        }
      } finally {
        await task.cleanup();
      }
    },
  );
}

// TEMPORARY PROBE (VID-50): which fixture's preview output DarkVid refuses,
// and the encoder's input and output kept for reading on the Mac.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  const served = String.fromEnvironment('HAYN_FIXTURES');

  setUpAll(() async => expect(await DarkLibCore.ensureReady(), isTrue));
  tearDownAll(() async {
    if (const bool.fromEnvironment('VID50_CLEAN')) {
      final docs = await getApplicationDocumentsDirectory();
      for (final d in ['vid50', 'vid50-in']) {
        final dir = Directory('${docs.path}/$d');
        if (dir.existsSync()) await dir.delete(recursive: true);
      }
    }
  });

  for (final name in [
    'frag_bf.mp4',
    'frag_nobf.mp4',
    'flat_bf.mp4',
    'gap_bf.mp4',
    'gap_nobf.mp4',
  ]) {
    for (final sample in [true, false]) {
      testWidgets('$name sample:$sample', (_) async {
        final docs = await getApplicationDocumentsDirectory();
        final keep = await Directory(
          '${docs.path}/vid50',
        ).create(recursive: true);
        final input = File('${(await getTemporaryDirectory()).path}/$name');
        final copied = File('${docs.path}/vid50-in/$name');
        if (copied.existsSync()) {
          await copied.copy(input.path);
        } else {
          final client = HttpClient();
          final response = await (await client.getUrl(
            Uri.parse('$served/$name'),
          )).close();
          await response.pipe(input.openWrite());
          client.close();
        }
        final facts = await rust.videoFacts(path: input.path);
        const photos = MethodChannel('com.fluttercandies/photo_manager');
        messenger.setMockMethodCallHandler(photos, (call) async {
          if (call.method == 'fetchEntityProperties') {
            return {
              'id': 'vid50',
              'type': 2,
              'width': facts.width,
              'height': 0,
            };
          }
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(photos, null));
        const channel = VideoEncoderChannel.channel;
        final native = MethodChannel(
          channel.name,
          channel.codec,
          messenger.delegate,
        );
        final tag = '${name.split('.').first}-${sample ? 's' : 'f'}';
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'encoders') {
            final m = await native.invokeMethod<Map<Object?, Object?>>(
              'encoders',
            );
            return (m?['avc'] == true || m?['hevc'] == true)
                ? m
                : {'avc': true};
          }
          final answer = await native.invokeMethod<Object?>(
            call.method,
            call.arguments,
          );
          if (call.method == 'compress') {
            final args = call.arguments as Map<Object?, Object?>;
            debugPrint('VID50 $tag args ${{...args}..remove('id')}');
            final inPath = args['input'] as String;
            await File(
              inPath,
            ).copy('${keep.path}/$tag-in.${inPath.split('.').last}');
            await File(
              args['output'] as String,
            ).copy('${keep.path}/$tag-out.mp4');
            debugPrint('VID50 $tag report $answer');
          }
          return answer;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final task = VideoCompressTask(
          assetId: 'vid50',
          stagedInput: input,
          request: rust.VideoCompressRequest(
            codec: rust.VideoCodec.avc,
            shortSide: 0,
            fps: 0,
            videoBitrate: BigInt.zero,
            quality: rust.VideoQuality.low,
            audioBitrate: BigInt.zero,
          ),
          reviewBeforeSave: true,
          sample: sample
              ? (
                  start: const Duration(seconds: 1),
                  end: const Duration(seconds: 2),
                )
              : null,
        );
        Object? failure;
        try {
          final events = await task.run().toList();
          debugPrint(
            'VID50 $tag fragmented ${facts.fragmented} audio ${facts.hasAudio}: ${events.last}',
          );
        } catch (e) {
          failure = e;
          debugPrint(
            'VID50 $tag fragmented ${facts.fragmented} audio ${facts.hasAudio}: FAILED $e',
          );
        } finally {
          await task.discardResult();
        }
        final out = File('${keep.path}/$tag-out.mp4');
        if (out.existsSync()) {
          try {
            final f = await rust.videoFacts(path: out.path);
            debugPrint(
              'VID50 $tag output read: ${f.durationUs} us ${f.width}x${f.height}',
            );
          } catch (e) {
            debugPrint('VID50 $tag output refused: $e');
          }
        }
        expect(failure, anyOf(isNull, isNotNull));
      });
    }
  }
}

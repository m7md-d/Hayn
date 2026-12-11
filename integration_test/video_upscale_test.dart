import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/features/video_ops/data/video_source.dart';
import 'package:hayn/features/video_ops/presentation/video_editor_screen.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_compress_settings.dart';
import 'package:hayn/shared/widgets/widgets.dart';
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

  late Directory docs;
  late rust.VideoFacts src;
  late AssetEntity asset;

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    docs = await getApplicationDocumentsDirectory();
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
    src = await rust.videoFacts(path: fixture.path);
    expect((src.width, src.height), (304, 640));
    expect(src.hasAudio, isTrue);
    asset = (await GallerySaver.saveVideo(
      fixture,
      filename: 'hayn-test-upscale-input.mov',
    ))!;
  });

  for (final compress in [false, true]) {
    testWidgets(
      compress
          ? 'QuickSRNet feeds the compressor at the selected size and bitrate'
          : 'QuickSRNet saves a 2× video with original duration and audio',
      (_) async {
        final task = VideoCompressTask.upscale(
          assetId: asset.id,
          request: compress
              ? rust.VideoCompressRequest(
                  codec: rust.VideoCodec.avc,
                  shortSide: 480,
                  fps: 0,
                  quality: rust.VideoQuality.low,
                  videoBitrate: BigInt.from(220000),
                  audioBitrate: BigInt.zero,
                )
              : null,
        );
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
            expect((
              dst.width,
              dst.height,
            ), compress ? (480, 1010) : (608, 1280));
            if (compress) {
              expect(dst.codec, 'avc1');
              expect(task.plan?.videoBitrate, BigInt.from(220000));
            }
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
            final name = compress
                ? 'video-upscale-compressed-output.mp4'
                : 'video-upscale-output.mp4';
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

  testWidgets('upscale and compression stay enabled together in the editor', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: AppTheme.light,
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: VideoEditorScreen(
            assetId: asset.id,
            initialTool: VideoEditorTool.upscale,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final editor = find.byType(VideoEditorScreen);
    final l = AppLocalizations.of(tester.element(editor));
    final compress = find.text(l.toolCompressVideo);
    final upscale = find.text(l.toolUpscaleVideo);

    Finder toggle(Finder title) => find.descendant(
      of: find.ancestor(of: title, matching: find.byType(HaynListCell)),
      matching: find.byType(Switch),
    );

    await tester.ensureVisible(compress);
    await tester.tap(compress);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(toggle(upscale)).value, isTrue);
    expect(tester.widget<Switch>(toggle(compress)).value, isTrue);
    expect(
      tester
          .widget<VideoCompressSettings>(find.byType(VideoCompressSettings))
          .upscale,
      isTrue,
    );

    // Switching upscale off and back on must keep compression selected.
    await tester.ensureVisible(upscale);
    await tester.tap(upscale);
    await tester.pumpAndSettle();
    await tester.tap(upscale);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(toggle(compress)).value, isTrue);
  });
}

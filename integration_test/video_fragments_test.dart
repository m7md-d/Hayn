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
import 'package:hayn/features/video_ops/data/video_edit_task.dart';
import 'package:hayn/features/video_ops/data/video_source.dart';
import 'package:hayn/features/video_ops/presentation/video_editor_screen.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_timeline.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  final artifacts = <String, String>{};
  late Directory docs;

  setUpAll(() async {
    if (Platform.isIOS && const bool.fromEnvironment('HAYN_TEST_SIMULATOR')) {
      const channel = VideoEncoderChannel.channel;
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
    expect(await DarkLibCore.ensureReady(), isTrue);
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    docs = await getApplicationDocumentsDirectory();
  });

  tearDownAll(() {
    messenger.setMockMethodCallHandler(VideoEncoderChannel.channel, null);
    binding.reportData = {'artifacts': artifacts};
  });

  Future<File> fixture(String name) async {
    final dir = Directory('${docs.path}/video-fragments');
    final file = File('${dir.path}/$name');
    if (Platform.isAndroid) {
      await dir.create(recursive: true);
      const server = String.fromEnvironment('HAYN_FIXTURES');
      final client = HttpClient();
      try {
        final request = await client.getUrl(
          Uri.parse('$server/video-fragments/$name'),
        );
        final response = await request.close();
        expect(response.statusCode, HttpStatus.ok);
        await response.pipe(file.openWrite());
      } finally {
        client.close();
      }
    }
    return file;
  }

  Future<void> archive(String name, File file) async {
    if (Platform.isIOS) {
      final results = Directory('${docs.path}/video-editor-results');
      await results.create(recursive: true);
      await file.copy('${results.path}/$name');
    } else {
      artifacts[name] = base64Encode(await file.readAsBytes());
    }
  }

  for (final name in ['audio.mov', 'silent.mp4']) {
    testWidgets(
      '$name opens, compresses and trims from the fragmented source',
      (tester) async {
        final input = await fixture(name);
        final duration = await fixture('$name.duration');
        final expectedUs =
            (double.parse(await duration.readAsString()) * 1000000).round();
        final facts = await rust.videoFacts(path: input.path);
        expect(facts.fragmented, isTrue);
        expect(facts.durationUs, closeTo(expectedUs, 1000));
        expect(facts.hasAudio, name == 'audio.mov');
        final source = (await GallerySaver.saveVideo(
          input,
          filename: 'fragment-$name',
        ))!;

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: AppTheme.light,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: VideoEditorScreen(
                assetId: source.id,
                initialTool: VideoEditorTool.trim,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(VideoTimeline), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());

        final compress = VideoCompressTask(
          assetId: source.id,
          stagedInput: input,
          request: rust.VideoCompressRequest(
            codec: rust.VideoCodec.avc,
            shortSide: 0,
            fps: 0,
            videoBitrate: BigInt.zero,
            quality: rust.VideoQuality.high,
            audioBitrate: BigInt.zero,
          ),
          reviewBeforeSave: true,
        );
        try {
          expect((await compress.run().toList()).last, isA<TaskSucceeded>());
          final review = compress.review!;
          await archive('$name-compressed.mp4', review.output);
          expect(review.mismatch, isNull);
          expect(compress.outputMedia!.durationUs, closeTo(expectedUs, 2000));
          await compress.saveReview();
          expect(compress.outputAssetIds, hasLength(1));
        } finally {
          await compress.discardResult();
        }

        final trim = VideoEditTask(
          assetId: source.id,
          stagedInput: input,
          trim: (
            start: const Duration(milliseconds: 200),
            end: const Duration(milliseconds: 1700),
          ),
        );
        File? saved;
        try {
          expect((await trim.run().toList()).last, isA<TaskSucceeded>());
          expect(trim.outputMedia!.durationUs, closeTo(1500000, 1000));
          final result = (await AssetEntity.fromId(
            trim.outputAssetIds.single,
          ))!;
          saved = await VideoSource.current(result);
          await archive('$name-trimmed.mp4', saved);
        } finally {
          await VideoSource.release(saved);
          await trim.cleanup();
        }
      },
    );
  }
}

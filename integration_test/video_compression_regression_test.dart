import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/l10n/app_localizations_ar.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/features/video_ops/data/video_selection.dart';
import 'package:hayn/features/video_ops/data/video_source.dart';
import 'package:hayn/features/video_ops/data/video_task.dart';
import 'package:hayn/features/video_ops/presentation/compress_video_screen.dart';
import 'package:hayn/shared/widgets/widgets.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const channel = VideoEncoderChannel.channel;
  late Directory docs;
  late Directory results;

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    docs = await getApplicationDocumentsDirectory();
    results = Directory('${docs.path}/video-editor-results');
    await results.create(recursive: true);
    final messenger = binding.defaultBinaryMessenger;
    final native = MethodChannel(
      channel.name,
      channel.codec,
      messenger.delegate,
    );
    messenger.setMockMethodCallHandler(channel, (call) async {
      // Run the real platform export and Photos save on the simulator.
      // Only the phone's hardware capability lookup is simulated.
      if (call.method == 'encoders') return {'avc': true, 'hevc': true};
      return native.invokeMethod<Object?>(call.method, call.arguments);
    });
  });

  tearDownAll(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  testWidgets('readback rejects a short video with a matching movie header', (
    _,
  ) async {
    final task =
        VideoCompressTask(
            assetId: 'verification-only',
            request: rust.VideoCompressRequest(
              codec: rust.VideoCodec.avc,
              shortSide: 0,
              fps: 0,
              videoBitrate: BigInt.zero,
              quality: rust.VideoQuality.medium,
              audioBitrate: BigInt.zero,
            ),
          )
          ..targetMedia = const VideoTaskMedia(
            container: 'MP4',
            codec: 'H.264',
            width: 320,
            height: 240,
            durationUs: 37333333,
          );
    await expectLater(
      task.verifyVideoOutput(
        File('${docs.path}/video-research/stale-duration.mp4'),
        durationToleranceUs: 100000,
      ),
      throwsA(
        isA<VideoOutputMismatch>().having(
          (e) => e.duration,
          'duration mismatch',
          isTrue,
        ),
      ),
    );
    expect(task.outputMedia!.durationUs, closeTo(18666667, 1000));
  }, skip: !Platform.isIOS);

  testWidgets('compression saves all 560 frames despite a stale movie header', (
    _,
  ) async {
    final input = File('${docs.path}/video-research/stale-duration.mp4');
    final asset = (await GallerySaver.saveVideo(
      input,
      filename: 'hayn-duration-regression.mp4',
    ))!;
    final task = VideoCompressTask(
      assetId: asset.id,
      stagedInput: input,
      sourceRevision: await VideoSource.revision(asset),
      request: rust.VideoCompressRequest(
        codec: rust.VideoCodec.avc,
        shortSide: 0,
        fps: 0,
        videoBitrate: BigInt.from(500000),
        quality: rust.VideoQuality.high,
        audioBitrate: BigInt.zero,
      ),
    );
    try {
      expect((await task.run().toList()).last, isA<TaskSucceeded>());
      expect(task.targetMedia!.durationUs, closeTo(18666667, 1000));
      expect(task.outputMedia!.durationUs, closeTo(18666667, 1000));
      final saved = (await AssetEntity.fromId(task.outputAssetIds.single))!;
      final output = await VideoSource.current(saved);
      addTearDown(() => VideoSource.release(output));
      final facts = await rust.videoFacts(path: output.path);
      expect(facts.fps * facts.durationUs / 1000000, closeTo(560, .05));
      final probe = await const MethodChannel('hayn/metadata')
          .invokeMapMethod<String, Object?>('debugVideoProbe', {
            'path': output.path,
            'timesUs': [18633334],
          });
      expect(probe?['error'], isNull);
      expect(probe?['frames'], [contains('@18633ms')]);
      await output.copy('${results.path}/stale-duration-compressed.mp4');
      await input.copy('${results.path}/stale-duration-source.mp4');
    } finally {
      await task.cleanup();
    }
  }, skip: !Platform.isIOS);

  testWidgets('compression preserves the cadence of a reordered decode tail', (
    _,
  ) async {
    final input = File('${docs.path}/video-research/reordered-tail.mp4');
    final source = (await GallerySaver.saveVideo(
      input,
      filename: 'hayn-reordered-tail.mp4',
    ))!;
    final facts = await rust.videoFacts(path: input.path);
    expect(facts.durationUs, 3000000);
    expect(facts.fps, 60);
    final task = VideoCompressTask(
      assetId: source.id,
      sourceRevision: await VideoSource.revision(source),
      stagedInput: input,
      request: rust.VideoCompressRequest(
        codec: rust.VideoCodec.avc,
        shortSide: 0,
        fps: 0,
        videoBitrate: BigInt.zero,
        quality: rust.VideoQuality.medium,
        audioBitrate: BigInt.zero,
      ),
    );
    try {
      expect((await task.run().toList()).last, isA<TaskSucceeded>());
      expect(task.outputMedia!.durationUs, closeTo(3000000, 20000));
      expect(task.outputMedia!.fps, closeTo(60, .05));
      final asset = (await AssetEntity.fromId(task.outputAssetIds.single))!;
      final saved = await VideoSource.current(asset);
      addTearDown(() => VideoSource.release(saved));
      await saved.copy('${results.path}/reordered-tail-compressed.mp4');
    } finally {
      await task.cleanup();
    }
  }, skip: !Platform.isIOS);

  testWidgets(
    'Arabic compression settings keep the draft and apply at the bottom',
    (tester) async {
      final l = AppLocalizationsAr();
      final input = '${docs.path}/video-research/settings-source.mp4';
      final facts = await rust.videoFacts(path: input);
      final source = (await GallerySaver.saveVideo(
        File(input),
        filename: 'hayn-settings-preview.mp4',
      ))!;
      rust.VideoCompressRequest? draft;
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: AppTheme.dark,
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          builder: (context, child) =>
              Center(child: SizedBox(width: 340, child: child)),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  final request = await Navigator.of(context)
                      .push<rust.VideoCompressRequest>(
                        MaterialPageRoute(
                          builder: (_) => CompressVideoScreen(
                            asset: source,
                            path: input,
                            facts: facts,
                            selection: const VideoSelection(),
                            initialRequest: draft,
                          ),
                        ),
                      );
                  if (request != null) draft = request;
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      final apply = find.widgetWithText(
        HaynPrimaryButton,
        l.videoCompressionApply,
      );
      final settings = find.byType(ListView);
      expect(apply.hitTestable(), findsOneWidget);
      expect(find.text(l.compressEstimatedSize), findsOneWidget);
      final preview = tester.widget<Image>(
        find.byWidgetPredicate(
          (w) => w is Image && w.semanticLabel == l.videoCompressionPreview,
        ),
      );
      expect(preview.image, isA<MemoryImage>());
      final sizeLabels = find.textContaining(RegExp(r'\d [KMG]?B$'));
      expect(sizeLabels, findsNWidgets(2));
      for (final label in tester.widgetList<Text>(sizeLabels)) {
        expect(label.textDirection, TextDirection.ltr);
      }
      expect(find.byType(Slider), findsNothing);
      expect(find.text(l.videoAudio), findsNothing);
      expect(find.text(l.videoFrameRate), findsNothing);
      await File(
        '${results.path}/compression-settings-ar.png',
      ).writeAsBytes(await binding.takeScreenshot('compression-settings-ar'));

      await tester.tap(find.widgetWithText(ChoiceChip, l.videoQualityLow));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ChoiceChip>(
              find.widgetWithText(ChoiceChip, l.videoQualityLow),
            )
            .selected,
        isTrue,
      );
      await tester.tap(find.text(l.videoResolution));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, '480p'));
      await tester.pumpAndSettle();
      expect(find.text('854 × 480'), findsOneWidget);

      await tester.tap(find.text(l.videoCompressionAdvanced));
      await tester.pumpAndSettle();
      final scrollable = find.descendant(
        of: settings,
        matching: find.byType(Scrollable),
      );
      Future<void> choose(String label, String option) async {
        final row = find.text(label);
        await tester.scrollUntilVisible(row, 100, scrollable: scrollable);
        await tester.tap(row);
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(ListTile, option));
        await tester.pumpAndSettle();
      }

      await choose(l.videoEditorCodec, 'H.264');
      await choose(l.videoFrameRate, l.taskVideoFps('24'));
      await choose(l.videoAudio, 'AAC · ${l.taskVideoKbps('64')}');

      final slider = find.byType(Slider);
      await tester.scrollUntilVisible(slider, 120, scrollable: scrollable);
      expect(apply.hitTestable(), findsOneWidget);
      expect(find.text(l.compressEstimatedSize).hitTestable(), findsOneWidget);
      final slide = tester.widget<Slider>(slider);
      slide.onChanged!(.35);
      slide.onChanged!(.8);
      await tester.pump();
      expect(tester.widget<HaynPrimaryButton>(apply).onPressed, isNull);
      await tester.pumpAndSettle();
      expect(tester.widget<HaynPrimaryButton>(apply).onPressed, isNotNull);
      await File(
        '${results.path}/compression-settings-advanced-ar.png',
      ).writeAsBytes(
        await binding.takeScreenshot('compression-settings-advanced-ar'),
      );
      await tester.tap(apply);
      await tester.pumpAndSettle();
      expect(draft!.quality, rust.VideoQuality.low);
      expect(draft!.shortSide, 480);
      expect(draft!.fps, 24);
      expect(draft!.codec, rust.VideoCodec.avc);
      expect(draft!.audioBitrate, BigInt.from(64000));
      expect(draft!.videoBitrate, greaterThan(BigInt.zero));
      final applied = draft;

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(find.text(l.videoCompressionCustomBitrate), findsOneWidget);
      expect(find.text(l.taskVideoFps('24')), findsWidgets);
      await tester.tap(find.widgetWithText(ChoiceChip, l.videoQualityHigh));
      await tester.pumpAndSettle();
      final context = tester.element(find.byType(CompressVideoScreen));
      await tester.tap(
        find.byTooltip(MaterialLocalizations.of(context).closeButtonTooltip),
      );
      await tester.pumpAndSettle();
      expect(draft, same(applied));
      expect(tester.takeException(), isNull);
    },
    skip: !Platform.isIOS,
  );
}

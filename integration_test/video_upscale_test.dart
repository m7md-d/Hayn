import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:hayn/features/library/presentation/widgets/video_playback.dart';
import 'package:hayn/features/settings/presentation/advanced_settings_screen.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/features/tasks/presentation/task_detail_screen.dart';
import 'package:hayn/features/tasks/presentation/tasks_screen.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/features/video_ops/data/video_failure.dart';
import 'package:hayn/features/video_ops/data/video_selection.dart';
import 'package:hayn/features/video_ops/data/video_source.dart';
import 'package:hayn/features/video_ops/data/video_task.dart';
import 'package:hayn/features/video_ops/presentation/video_editor_screen.dart';
import 'package:hayn/features/video_ops/presentation/video_failure_text.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_compress_settings.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_preparation_panel.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_review_panel.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_trim_controls.dart';
import 'package:hayn/shared/widgets/widgets.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

class _SingleVideoLibrary extends LibraryNotifier {
  _SingleVideoLibrary(this.asset);

  final AssetEntity asset;

  @override
  LibraryState build() =>
      LibraryState(entries: [LibraryEntry.fromAsset(asset)]);
}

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
  late AssetEntity largeAsset;

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    docs = await getApplicationDocumentsDirectory();
    final fixture = File('${docs.path}/video-upscale-input.mov');
    final largeFixture = File('${docs.path}/video-upscale-large.mov');
    if (Platform.isAndroid) {
      const server = String.fromEnvironment('HAYN_FIXTURES');
      final client = HttpClient();
      try {
        for (final file in [fixture, largeFixture]) {
          final response = await (await client.getUrl(
            Uri.parse('$server/video-upscale/${file.uri.pathSegments.last}'),
          )).close();
          expect(response.statusCode, HttpStatus.ok);
          await response.pipe(file.openWrite());
        }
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
    largeAsset = (await GallerySaver.saveVideo(
      largeFixture,
      filename: 'hayn-test-upscale-large.mov',
    ))!;
  });

  for (final trim in [
    null,
    (
      start: const Duration(milliseconds: 100),
      end: const Duration(milliseconds: 990),
    ),
  ]) {
    testWidgets(
      trim == null
          ? 'AAC tail survives full upscale on iOS'
          : 'AAC tail respects the explicit trim end on iOS',
      (_) async {
        final source = File('${docs.path}/video-upscale-aac-tail.mp4');
        final sourceFacts = await rust.videoFacts(path: source.path);
        expect(sourceFacts.durationUs, 1001000);
        final fixture = (await GallerySaver.saveVideo(
          source,
          filename: 'hayn-aac-tail-source.mp4',
        ))!;
        final task = VideoCompressTask.upscale(
          assetId: fixture.id,
          selection: VideoSelection(trim: trim),
          reviewBeforeSave: true,
        );
        try {
          final events = await task.run().toList();
          expect(events.last, isA<TaskSucceeded>());
          final review = task.review!;
          final results = Directory('${docs.path}/video-editor-results');
          await results.create(recursive: true);
          await source.copy('${results.path}/aac-tail-source.mp4');
          final label = trim == null ? 'full' : 'trimmed';
          await review.output.copy('${results.path}/aac-tail-$label.mp4');
          final expected = trim == null
              ? sourceFacts.durationUs
              : (trim.end - trim.start).inMicroseconds;
          expect(task.outputMedia?.durationUs, closeTo(expected, 1000));
          expect(review.mismatch, isNull);
          expect(task.plan?.copyAudio, isTrue);
          await task.saveReview();
          expect(task.outputAssetIds, hasLength(1));
        } finally {
          await task.discardResult();
        }
      },
      skip:
          !Platform.isIOS || !const bool.fromEnvironment('HAYN_TEST_SIMULATOR'),
    );
  }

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

  for (final upscale in [false, true]) {
    testWidgets(
      upscale
          ? 'a combined export can be reviewed and saved after leaving the editor'
          : 'compression stays in the editor for comparison before saving',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final runner = container.read(taskRunnerProvider.notifier);
        final router = GoRouter(
          routes: [
            GoRoute(path: '/', builder: (_, _) => const TasksScreen()),
            GoRoute(
              path: '/editor',
              builder: (_, _) => VideoEditorScreen(
                assetId: asset.id,
                initialTool: upscale
                    ? VideoEditorTool.upscale
                    : VideoEditorTool.compress,
              ),
            ),
            GoRoute(
              path: '/task/:id',
              builder: (_, state) =>
                  TaskDetailScreen(taskId: state.pathParameters['id']!),
            ),
          ],
        );
        addTearDown(router.dispose);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp.router(
              routerConfig: router,
              theme: AppTheme.light,
              locale: upscale ? const Locale('en') : const Locale('ar'),
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
            ),
          ),
        );
        router.push<void>('/editor');
        await tester.pumpAndSettle();
        final editor = find.byType(VideoEditorScreen);
        final l = AppLocalizations.of(tester.element(editor));
        if (upscale) {
          final compress = find.text(l.toolCompressVideo);
          await tester.ensureVisible(compress);
          await tester.tap(compress);
          await tester.pumpAndSettle();
        }
        final compare = find.widgetWithText(TextButton, l.videoReviewAction);
        await _waitFor(tester, () => compare.evaluate().isNotEmpty);
        if (!upscale) {
          // Media3's software HEVC fallback on the emulator reduces the output
          // to 512 px, and an iPhone starts on HEVC. Exercise the real,
          // exact-size AVC export here.
          final advanced = find.widgetWithText(
            HaynListCell,
            l.videoCompressionAdvanced,
          );
          tester.widget<HaynListCell>(advanced).onTap!();
          await tester.pumpAndSettle();
          final codec = find.widgetWithText(HaynListCell, l.videoEditorCodec);
          tester.widget<HaynListCell>(codec).onTap?.call();
          await tester.pumpAndSettle();
          final avc = find.widgetWithText(ListTile, 'H.264');
          if (avc.evaluate().isNotEmpty) {
            await tester.tap(avc);
            await tester.pumpAndSettle();
          }
        }
        await _waitFor(tester, () => compare.evaluate().isNotEmpty);
        await tester.tap(compare);
        await tester.pump();
        expect(editor, findsOneWidget);
        final task =
            container.read(taskRunnerProvider).single.task as VideoCompressTask;
        expect(task.request, isNotNull);
        if (!upscale) expect(task.request!.codec, rust.VideoCodec.avc);
        expect(task.isUpscale, upscale);
        expect(task.outputAssetIds, isEmpty);
        if (upscale) {
          router.pop();
          await tester.pumpAndSettle();
          expect(editor, findsNothing);
          expect(find.byType(TasksScreen), findsOneWidget);
        }
        await _waitFor(
          tester,
          () =>
              container.read(taskRunnerProvider).single.status !=
              TaskStatus.running,
        );
        final state = container.read(taskRunnerProvider).single;
        expect(
          state.status,
          TaskStatus.completed,
          reason: state.videoFailureMessage(l),
        );
        expect(task.outputAssetIds, isEmpty);
        if (upscale) {
          await _waitFor(tester, () => compare.evaluate().isNotEmpty);
          await tester.ensureVisible(compare);
          await tester.tap(compare);
          await tester.pumpAndSettle();
          expect(find.byType(TaskDetailScreen), findsOneWidget);
        }
        final reviewed = task.review!.output;
        expect(await reviewed.exists(), isTrue);
        final encoded = await rust.videoFacts(path: reviewed.path);
        expect(encoded.durationUs, closeTo(src.durationUs, 2000));

        final comparison = find.byType(HaynComparisonViewer);
        await _waitFor(tester, () => comparison.evaluate().isNotEmpty);
        expect(
          tester.getCenter(find.text(l.compressOriginalLabel).last).dx,
          lessThan(tester.getCenter(find.text(l.videoReviewResult).last).dx),
        );
        final slider = find.byType(Slider);
        expect(slider, findsOneWidget);
        expect(
          tester.getTopLeft(slider).dy,
          greaterThanOrEqualTo(tester.getBottomLeft(comparison).dy),
        );
        final controllers = await _players(tester);
        // The iOS player does not report its volume.
        if (Platform.isAndroid) {
          expect(controllers.map((c) => c.value.volume), containsAll([0, 1]));
        }
        final bar = tester.widget<Slider>(slider);
        bar.onChangeStart!(0);
        bar.onChanged!(400);
        bar.onChangeEnd!(400);
        await _waitFor(
          tester,
          () =>
              controllers.every((c) => c.value.position.inMilliseconds == 400),
        );
        expect(controllers.every((c) => !c.value.isPlaying), isTrue);
        final play = find.byWidgetPredicate(
          (widget) =>
              widget is IconButton &&
              widget.tooltip == l.photoPlay &&
              widget.onPressed != null,
        );
        await _waitFor(tester, () => play.evaluate().isNotEmpty);
        await tester.tap(play);
        await _waitFor(
          tester,
          () => controllers.every((c) => c.value.position.inMilliseconds > 400),
        );
        await _waitFor(
          tester,
          () => controllers.every((c) => !c.value.isPlaying),
        );

        final save = find.widgetWithText(HaynPrimaryButton, l.cropSaveModeCopy);
        await tester.ensureVisible(save);
        await tester.tap(save);
        await _waitFor(tester, () => task.outputAssetIds.isNotEmpty);
        await _waitFor(
          tester,
          () => container
              .read(taskRunnerProvider)
              .single
              .savedAssetIds
              .isNotEmpty,
        );
        await task.saveReview();
        final saved = (await AssetEntity.fromId(task.outputAssetIds.single))!;
        final galleryFile = await VideoSource.current(saved);
        try {
          final facts = await rust.videoFacts(path: galleryFile.path);
          expect(
            listEquals(
              await galleryFile.readAsBytes(),
              await reviewed.readAsBytes(),
            ),
            isTrue,
            reason:
                'Gallery copy must use the rendered file reviewed in the editor',
          );
          expect(
            (facts.width, facts.height, facts.durationUs, facts.codec),
            (encoded.width, encoded.height, encoded.durationUs, encoded.codec),
          );
        } finally {
          await VideoSource.release(galleryFile);
        }
        runner.remove(task.id);
        await _waitFor(tester, () => !reviewed.existsSync());
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'a changed preview range renders a new sample and keeps the full draft',
    (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const TasksScreen()),
          GoRoute(
            path: '/editor',
            builder: (_, _) => VideoEditorScreen(
              assetId: asset.id,
              initialTool: VideoEditorTool.upscale,
            ),
          ),
          GoRoute(
            path: '/task/:id',
            builder: (_, state) =>
                TaskDetailScreen(taskId: state.pathParameters['id']!),
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(
            routerConfig: router,
            locale: const Locale('en'),
            theme: AppTheme.light,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
          ),
        ),
      );
      router.push<void>('/editor');
      await tester.pumpAndSettle();
      final l = AppLocalizations.of(
        tester.element(find.byType(VideoEditorScreen)),
      );
      final sampleAction = find.text(l.videoReviewSample);
      await _waitFor(tester, () => sampleAction.evaluate().isNotEmpty);
      await tester.ensureVisible(sampleAction);
      await tester.pumpAndSettle();
      await tester.tap(sampleAction);

      Future<VideoCompressTask> render(double start, double end) async {
        await tester.pumpAndSettle();
        final sheet = find.byType(BottomSheet);
        final trim = find.descendant(
          of: sheet,
          matching: find.byType(VideoTrimControls),
        );
        if (start == .2) {
          final initial = tester.widget<VideoTrimControls>(trim);
          final strip = tester.getRect(
            find.byKey(const ValueKey('timeline-position')),
          );
          await tester.tapAt(
            Offset(strip.left + strip.width / 3, strip.center.dy),
          );
          await tester.pump();
          final moved = tester.widget<VideoTrimControls>(trim);
          expect(moved.start, greaterThan(initial.start));
          expect(
            moved.end - moved.start,
            closeTo(initial.end - initial.start, .000001),
          );
        }
        tester.widget<VideoTrimControls>(trim).onChanged(start, end, start);
        await tester.pump();
        await tester.tap(
          find.descendant(
            of: sheet,
            matching: find.widgetWithText(
              HaynPrimaryButton,
              l.videoReviewAction,
            ),
          ),
        );
        await tester.pump();
        final tasks = container.read(taskRunnerProvider);
        final task = tasks.last.task as VideoCompressTask;
        expect(task.sample?.start.inMilliseconds, (start * 1000).round());
        expect(task.sample?.end.inMilliseconds, (end * 1000).round());
        await _waitFor(
          tester,
          () => find.byType(VideoPreparationPanel).evaluate().isNotEmpty,
        );
        await _waitFor(
          tester,
          () =>
              container.read(taskRunnerProvider).last.status !=
              TaskStatus.running,
        );
        final state = container.read(taskRunnerProvider).last;
        expect(
          state.status,
          TaskStatus.completed,
          reason: state.videoFailureMessage(l),
        );
        expect(task.review?.start, task.sample?.start);
        expect(
          task.outputMedia?.durationUs,
          closeTo((end - start) * 1000000, 2000),
        );
        expect(task.outputAssetIds, isEmpty);
        await expectLater(task.saveReview(), throwsA(VideoFailure.saveFailed));
        await tester.pump();
        expect(
          find.widgetWithText(HaynPrimaryButton, l.cropSaveModeCopy),
          findsNothing,
        );
        return task;
      }

      final first = await render(.2, .6);
      final change = find.widgetWithText(TextButton, l.videoReviewChangeRange);
      await tester.ensureVisible(change);
      await tester.pumpAndSettle();
      await tester.tap(change);
      final second = await render(.5, .9);
      expect(second.id, isNot(first.id));
      expect(second.plan?.videoBitrate, first.plan?.videoBitrate);
      router.pop();
      await tester.pumpAndSettle();
      final open = find.widgetWithText(TextButton, l.videoReviewAction).last;
      await tester.ensureVisible(open);
      await tester.tap(open);
      await tester.pumpAndSettle();
      expect(
        tester.widget<TaskDetailScreen>(find.byType(TaskDetailScreen)).taskId,
        second.id,
      );

      final full = find.widgetWithText(HaynPrimaryButton, l.videoReviewFull);
      await tester.ensureVisible(full);
      await tester.pumpAndSettle();
      await tester.tap(full);
      await _waitFor(
        tester,
        () => container.read(taskRunnerProvider).length == 3,
      );
      await _waitFor(
        tester,
        () =>
            container.read(taskRunnerProvider).last.status !=
            TaskStatus.running,
      );
      final state = container.read(taskRunnerProvider).last;
      expect(
        state.status,
        TaskStatus.completed,
        reason: state.videoFailureMessage(l),
      );
      final third = state.task as VideoCompressTask;
      expect(third.sample, isNull);
      expect(third.review?.start, Duration.zero);
      expect(third.outputMedia?.durationUs, closeTo(src.durationUs, 2000));
      expect(third.plan?.videoBitrate, second.plan?.videoBitrate);
      await tester.pumpAndSettle();
      expect(
        find.widgetWithText(HaynPrimaryButton, l.cropSaveModeCopy),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'advanced settings unlock upscaling for videos above 720 on the short edge',
    (tester) async {
      final container = ProviderContainer(
        overrides: [
          libraryProvider.overrideWith(() => _SingleVideoLibrary(largeAsset)),
        ],
      );
      addTearDown(container.dispose);
      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const AdvancedSettingsScreen()),
          GoRoute(
            path: '/asset',
            builder: (_, _) => AssetDetailScreen(assetId: largeAsset.id),
          ),
          GoRoute(
            path: '/upscale-video/:id',
            builder: (_, _) => VideoEditorScreen(
              assetId: largeAsset.id,
              initialTool: VideoEditorTool.upscale,
            ),
          ),
        ],
      );
      addTearDown(router.dispose);
      await container.read(largeVideoUpscaleProvider.future);
      await container
          .read(largeVideoUpscaleProvider.notifier)
          .setAllowed(false);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(
            routerConfig: router,
            locale: const Locale('en'),
            theme: AppTheme.light,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final l = AppLocalizations.of(
        tester.element(find.byType(AdvancedSettingsScreen)),
      );

      Future<void> openMore() async {
        router.push<void>('/asset');
        await tester.pumpAndSettle();
        await tester.tap(find.text(l.selectionMore));
        await _waitFor(
          tester,
          () => find.text(l.toolAnimateFromVideo).evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
      }

      await openMore();
      expect(find.text(l.toolUpscaleVideo), findsNothing);
      router.pop();
      await tester.pumpAndSettle();
      router.push<void>('/upscale-video/${Uri.encodeComponent(largeAsset.id)}');
      await tester.pumpAndSettle();
      await _waitFor(
        tester,
        () => find.text(l.toolCropVideo).evaluate().isNotEmpty,
      );
      expect(find.text(l.toolUpscaleVideo), findsNothing);
      expect(find.text(l.videoReviewAction), findsNothing);
      router.pop();
      await tester.pumpAndSettle();
      final setting = find.widgetWithText(
        HaynListCell,
        l.settingsLargeVideoUpscale,
      );
      await tester.scrollUntilVisible(setting, 180);
      await tester.pumpAndSettle();
      await tester.tap(setting);
      await _waitFor(
        tester,
        () => container.read(largeVideoUpscaleProvider).valueOrNull == true,
      );
      final reopened = ProviderContainer();
      try {
        expect(await reopened.read(largeVideoUpscaleProvider.future), isTrue);
      } finally {
        reopened.dispose();
      }
      await openMore();
      await tester.tap(find.text(l.toolUpscaleVideo));
      await tester.pumpAndSettle();
      await _waitFor(
        tester,
        () => find.text(l.toolUpscaleVideo).evaluate().isNotEmpty,
      );
      expect(
        find.widgetWithText(TextButton, l.videoReviewAction),
        findsOneWidget,
      );
      await container
          .read(largeVideoUpscaleProvider.notifier)
          .setAllowed(false);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a video 23 ms short still opens for comparison and keeps save verification',
    (tester) async {
      final scratch = await (await getTemporaryDirectory()).createTemp(
        'review-mismatch-',
      );
      addTearDown(() => scratch.delete(recursive: true));
      final shorter = File('${scratch.path}/shorter.mov');
      await rust.videoEdit(
        job: 'review-duration-fixture',
        input: '${docs.path}/video-upscale-input.mov',
        output: shorter.path,
        startUs: 0,
        endUs: 877000,
      );
      expect((await rust.videoFacts(path: shorter.path)).durationUs, 877000);

      // Inject a real, playable file at the encoder boundary. The app probes
      // the file with DarkVid, displays it with the platform player, and owns
      // the same temporary paths and result lifetime as a normal export.
      final native = MethodChannel(
        channel.name,
        channel.codec,
        messenger.delegate,
      );
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'compress') {
          final output = call.arguments['output'] as String;
          await shorter.copy(output);
          return <String, Object?>{};
        }
        if (call.method == 'encoders') return {'avc': true};
        return native.invokeMethod<Object?>(call.method, call.arguments);
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const TasksScreen()),
          GoRoute(
            path: '/editor',
            builder: (_, _) => VideoEditorScreen(
              assetId: asset.id,
              initialTool: VideoEditorTool.compress,
            ),
          ),
          GoRoute(
            path: '/task/:id',
            builder: (_, state) =>
                TaskDetailScreen(taskId: state.pathParameters['id']!),
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(
            routerConfig: router,
            theme: AppTheme.light,
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
          ),
        ),
      );
      router.push<void>('/editor');
      await tester.pumpAndSettle();
      final l = AppLocalizations.of(
        tester.element(find.byType(VideoEditorScreen)),
      );
      final compare = find.widgetWithText(TextButton, l.videoReviewAction);
      await _waitFor(tester, () => compare.evaluate().isNotEmpty);
      tester
          .widget<VideoTrimControls>(find.byType(VideoTrimControls))
          .onChanged(0, .9, .9);
      await tester.pumpAndSettle();
      await _waitFor(tester, () => compare.evaluate().isNotEmpty);
      tester
          .widget<VideoCompressSettings>(find.byType(VideoCompressSettings))
          .onChanged(
            rust.VideoCompressRequest(
              codec: rust.VideoCodec.avc,
              shortSide: 0,
              fps: 0,
              videoBitrate: BigInt.zero,
              audioBitrate: BigInt.zero,
              quality: rust.VideoQuality.high,
            ),
          );
      await tester.pump();
      await tester.tap(compare);
      await _waitFor(
        tester,
        () =>
            container.read(taskRunnerProvider).single.status !=
            TaskStatus.running,
      );
      final state = container.read(taskRunnerProvider).single;
      expect(
        state.status,
        TaskStatus.completed,
        reason: state.videoFailureMessage(l),
      );
      final task = state.task as VideoCompressTask;
      expect(
        task.targetMedia!.durationUs - task.outputMedia!.durationUs,
        23000,
      );
      final review = task.review!;
      expect(review.mismatch?.duration, isTrue);
      expect(review.mismatch?.codec, isFalse);
      expect(review.mismatch?.dimensions, isFalse);
      expect(await review.output.exists(), isTrue);

      final comparison = find.byType(HaynComparisonViewer);
      await _waitFor(tester, () => comparison.evaluate().isNotEmpty);
      final controllers = await _players(tester);
      await tester.tap(find.byTooltip(l.photoPlay));
      await _waitFor(
        tester,
        () => controllers.every((c) => c.value.position.inMilliseconds > 0),
      );
      expect(find.text(l.videoReviewMismatchSave), findsOneWidget);
      expect(
        find.widgetWithText(HaynSecondaryButton, l.videoReviewRetry),
        findsOneWidget,
      );
      expect(find.text(l.videoReviewEditSettings), findsOneWidget);
      expect(
        find.widgetWithText(HaynPrimaryButton, l.cropSaveModeCopy),
        findsNothing,
      );
      await expectLater(task.saveReview(), throwsA(isA<VideoOutputMismatch>()));
      expect(task.outputAssetIds, isEmpty);

      router.pop();
      await tester.pumpAndSettle();
      await tester.tap(compare);
      await _waitFor(tester, () => comparison.evaluate().isNotEmpty);
      expect(find.text(l.videoReviewMismatchSave), findsOneWidget);
      container.read(taskRunnerProvider.notifier).remove(task.id);
      await _waitFor(tester, () => !review.output.existsSync());
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

/// The comparison's two players, once both are open (TEST-04: not by the
/// plugin's widget, which iOS does not use there).
Future<List<VideoPlayback>> _players(WidgetTester tester) async {
  final comparison = find.byWidgetPredicate((w) => w is VideoComparisonPlayer);
  List<VideoPlayback> open() =>
      (tester.state(comparison) as dynamic).players as List<VideoPlayback>;
  await _waitFor(
    tester,
    () => comparison.evaluate().isNotEmpty && open().length == 2,
  );
  return open();
}

Future<void> _waitFor(WidgetTester tester, bool Function() condition) async {
  final watch = Stopwatch()..start();
  while (!condition() && watch.elapsed < const Duration(seconds: 60)) {
    await tester.pump(const Duration(milliseconds: 100));
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
  expect(condition(), isTrue);
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/app_orientation.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/animated/presentation/still_frame_screen.dart';
import 'package:hayn/features/audio/data/music_removal_task.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:hayn/features/library/presentation/widgets/asset_video_player.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:hayn/features/video_ops/data/video_selection.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_trim_controls.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_timeline.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late Directory evidence;
  final files = <String, File>{};
  const useNativeMusicEngine = bool.fromEnvironment(
    'HAYN_NATIVE_MUSIC_TEST',
    defaultValue: true,
  );
  final testCases = ['equal', 'short', 'delayed', 'equal-warm'];
  const expectLandscape = bool.fromEnvironment(
    'HAYN_EXPECT_FULLSCREEN_LANDSCAPE',
  );
  const testLongVideo = bool.fromEnvironment('HAYN_TEST_LONG_VIDEO');
  const testNativeDelete = bool.fromEnvironment('HAYN_TEST_NATIVE_DELETE');
  const fixturesUrl = String.fromEnvironment('HAYN_FIXTURES_URL');
  const reportArtifacts = bool.fromEnvironment('HAYN_REPORT_ARTIFACTS');
  const testExtendedMusic = bool.fromEnvironment('HAYN_TEST_EXTENDED_MUSIC');
  final artifacts = <String, List<int>>{};

  Future<void> recordArtifact(String name, List<int> bytes) async {
    await File('${evidence.path}/$name').writeAsBytes(bytes);
    if (reportArtifacts) {
      artifacts[name] = bytes;
    }
  }

  setUpAll(() async {
    await lockAppToPortrait();
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    final documents = await getApplicationDocumentsDirectory();
    evidence = await Directory(
      '${documents.path}/preservation-results',
    ).create(recursive: true);
    final Uint8List packed;
    if (fixturesUrl.isNotEmpty) {
      final client = HttpClient();
      try {
        final req = await client.getUrl(Uri.parse(fixturesUrl));
        final resp = await req.close();
        expect(resp.statusCode, HttpStatus.ok, reason: fixturesUrl);
        final builder = BytesBuilder(copy: false);
        await for (final chunk in resp) {
          builder.add(chunk);
        }
        packed = builder.takeBytes();
      } finally {
        client.close();
      }
    } else {
      packed = await File(
        '${documents.path}/animation-qa-source.mp4',
      ).readAsBytes();
    }
    var cursor = 0;
    for (final name in ['equal', 'short', 'delayed', 'variable']) {
      final length = ByteData.sublistView(
        packed,
        cursor,
        cursor + 4,
      ).getUint32(0, Endian.little);
      cursor += 4;
      files[name] = await File(
        '${documents.path}/followup-$name.mp4',
      ).writeAsBytes(Uint8List.sublistView(packed, cursor, cursor + length));
      cursor += length;
    }
    files['equal-warm'] = files['equal']!;
  });

  if (reportArtifacts) {
    tearDownAll(() {
      binding.reportData = {
        'artifacts': {
          for (final entry in artifacts.entries)
            entry.key: base64Encode(entry.value),
        },
      };
    });
  }

  testWidgets('fullscreen reuses the live video and returns to the viewer', (
    tester,
  ) async {
    final asset = (await GallerySaver.saveVideo(
      files['equal']!,
      filename: 'fullscreen-source.mp4',
    ))!;
    await _mount(
      tester,
      AssetVideoPlayer(
        asset: asset,
        path: files['equal']!.path,
        allowFullscreen: true,
      ),
    );
    await _wait(tester, find.byTooltip('Fullscreen'));
    await tester.tap(find.byTooltip('Fullscreen'));
    await _wait(tester, find.byTooltip('Exit fullscreen'));
    if (expectLandscape) {
      await _waitFor(
        tester,
        () => tester.view.physicalSize.width > tester.view.physicalSize.height,
      );
    }
    expect(find.byTooltip('Fullscreen'), findsNothing);
    await tester.tap(find.byTooltip('Exit fullscreen'));
    await _wait(tester, find.byTooltip('Fullscreen'));
    expect(find.byTooltip('Exit fullscreen'), findsNothing);
    await _waitFor(
      tester,
      () => tester.view.physicalSize.height > tester.view.physicalSize.width,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  if (testNativeDelete && Platform.isAndroid) {
    for (final (type, filename) in [
      (AssetType.image, 'hayn-native-delete-qa.png'),
      (AssetType.video, 'hayn-native-delete-qa.mp4'),
    ]) {
      testWidgets('native delete waits for Android for ${type.name}', (
        tester,
      ) async {
        // MediaStore must own the fixture on behalf of another caller, so
        // Android shows a real confirmation prompt. The host stages it first.
        final albums = await PhotoManager.getAssetPathList(onlyAll: true);
        final assets = await albums.single.getAssetListPaged(
          page: 0,
          size: 100,
        );
        final target = assets.singleWhere((asset) => asset.title == filename);
        expect(target.type, type);
        final neighbour = (await GallerySaver.saveVideo(
          files['short']!,
          filename: 'native-delete-neighbour-${type.name}.mp4',
        ))!;
        final db = MediaIndexDatabase(NativeDatabase.memory());
        final state = ProviderContainer(
          overrides: [mediaIndexDatabaseProvider.overrideWithValue(db)],
        );
        addTearDown(() async {
          state.dispose();
          await db.close();
        });
        await state.read(libraryProvider.notifier).ingestNewAssets([
          target.id,
          neighbour.id,
        ]);
        await _mount(
          tester,
          AssetDetailScreen(assetId: target.id),
          state: state,
        );
        final pagerFinder = find.byType(PageView);
        PageView pager() => tester.widget<PageView>(pagerFinder);
        final initialPage = pager().controller!.page;
        expect(
          state.read(libraryProvider).entries[initialPage!.round()].id,
          target.id,
        );

        final box = find.byWidgetPredicate(
          (widget) => widget is ColoredBox && widget.key == ValueKey(target.id),
        );
        bool locked() => pager().physics is NeverScrollableScrollPhysics;
        void expectTargetVisible() {
          expect(pager().controller!.page, initialPage);
          final fade = tester.widget<ColoredBox>(box).child! as AnimatedScale;
          expect(fade.scale, 1);
          expect((fade.child! as AnimatedOpacity).opacity, 1);
        }

        for (final option in ['cancel', 'confirm']) {
          await tester.tap(find.byType(PopupMenuButton<int>));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Delete'));
          await _waitFor(tester, locked, reason: 'Deletion request pending');
          await tester.pump(const Duration(milliseconds: 750));
          expect(locked(), isTrue);
          expectTargetVisible();
          expect(await AssetEntity.fromId(target.id), isNotNull);
          // The host responds to the actual system dialog after this marker.
          // ignore: avoid_print
          print('HAYN_NATIVE_DELETE ${type.name} $option');
          await _waitFor(
            tester,
            () => !locked(),
            reason: 'System delete reply',
          );
          if (option == 'cancel') {
            expectTargetVisible();
            expect(await AssetEntity.fromId(target.id), isNotNull);
          } else {
            expect(await AssetEntity.fromId(target.id), isNull);
            final entries = state.read(libraryProvider).entries;
            expect(entries.map((entry) => entry.id), [neighbour.id]);
            expect(entries[pager().controller!.page!.round()].id, neighbour.id);
          }
        }
        await tester.pumpWidget(const SizedBox.shrink());
      }, timeout: const Timeout(Duration(minutes: 2)));
    }
  }

  testWidgets(
    'trim shows real thumbnails and stationary hold selects a real frame',
    (tester) async {
      final file = files['equal']!;
      final asset = (await GallerySaver.saveVideo(
        file,
        filename: 'trim-source.mp4',
      ))!;
      final timestamps = await FfmpegRunner.stillFrameTimes(file.path);
      expect(asset, isNotNull);
      final result = ValueNotifier<VideoTrim?>(null);
      addTearDown(result.dispose);
      await _mount(
        tester,
        Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push<void>(
              MaterialPageRoute(
                builder: (_) => _TrimHost(
                  duration: const Duration(seconds: 8),
                  frameDuration: const Duration(microseconds: 33333),
                  path: file.path,
                  result: result,
                ),
              ),
            ),
            child: const Text('Open trim'),
          ),
        ),
      );
      await tester.tap(find.text('Open trim'));
      await _wait(tester, find.byType(_TrimHost));
      await _waitFor(
        tester,
        () => tester.getTopLeft(find.byType(_TrimHost)).dx.abs() < 1.0,
        reason: 'trim host transition settled',
      );
      final thumbnail = find.descendant(
        of: find.byType(VideoTimeline),
        matching: find.byType(Image),
      );
      await _wait(tester, thumbnail);
      final end = find.byKey(const ValueKey('trim-end'));
      final gesture = await _holdTrimStart(tester);
      await gesture.moveBy(const Offset(46, 0));
      await tester.pump();
      await gesture.up();
      await tester.pump();
      expect(end, findsOneWidget);
      final trim = result.value!;
      expect(trim.start, greaterThan(Duration.zero));
      expect(timestamps, contains(trim.start.inMicroseconds));
      expect(trim.end, const Duration(seconds: 8));
    },
  );

  testWidgets(
    'variable-rate fine trim lines up thumbnails and requests one haptic per change',
    (tester) async {
      final file = files['variable']!;
      final times = await FfmpegRunner.stillFrameTimes(file.path);
      expect(times.take(4), [0, 100000, 300000, 600000]);
      expect(await FfmpegRunner.durationMs(file.path), 3000);

      var selectionHaptics = 0;
      await _mount(
        tester,
        Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push<void>(
              MaterialPageRoute(
                builder: (_) => _TrimHost(
                  duration: const Duration(seconds: 3),
                  frameDuration: const Duration(milliseconds: 100),
                  path: file.path,
                ),
              ),
            ),
            child: const Text('Open variable trim'),
          ),
        ),
      );
      await tester.tap(find.text('Open variable trim'));
      await _wait(tester, find.byType(_TrimHost));
      await _waitFor(
        tester,
        () => tester.getTopLeft(find.byType(_TrimHost)).dx.abs() < 1.0,
        reason: 'trim host transition settled',
      );
      double selected() =>
          tester.widget<VideoTimeline>(find.byType(VideoTimeline)).start;
      final thumbnails = find.descendant(
        of: find.byType(VideoTimeline),
        matching: find.byType(Image),
      );
      await _wait(tester, thumbnails);
      final start = find.byKey(const ValueKey('trim-start'));
      final end = find.byKey(const ValueKey('trim-end'));
      final trackWidth = tester.getCenter(end).dx - tester.getCenter(start).dx;
      final gesture = await _holdTrimStart(tester);

      final haptics = SystemChannels.platform;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(haptics, (
        call,
      ) async {
        if (call.method == 'HapticFeedback.vibrate' &&
            call.arguments == 'HapticFeedbackType.selectionClick') {
          selectionHaptics++;
        }
        return null;
      });
      try {
        await gesture.moveBy(Offset(trackWidth * .14, 0));
        await tester.pump();
        expect(selected(), .3);
        await gesture.moveBy(Offset(trackWidth * .16, 0));
        await tester.pump();
        expect(selected(), .6);
        await gesture.moveBy(Offset(trackWidth * .01, 0));
        await tester.pump();
        expect(selected(), .6);
        expect(selectionHaptics, 2);

        await _waitFor(
          tester,
          () => thumbnails.evaluate().length == 10,
          reason: 'Ten decoded frames in the expanded timeline',
        );
        final first = tester.getSize(thumbnails.at(0)).width;
        final second = tester.getSize(thumbnails.at(1)).width;
        final third = tester.getSize(thumbnails.at(2)).width;
        expect(second, closeTo(first * 2, .1));
        expect(third, closeTo(first * 3, .1));
      } finally {
        await gesture.up();
        binding.defaultBinaryMessenger.setMockMethodCallHandler(haptics, null);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  if (testLongVideo) {
    testWidgets(
      'report real playback and frame-index readiness on a longer source',
      (tester) async {
        final docs = await getApplicationDocumentsDirectory();
        final file = File('${docs.path}/ui-followup-long.mp4');
        final asset = (await GallerySaver.saveVideo(
          file,
          filename: 'extract-long.mp4',
        ))!;
        final watch = Stopwatch()..start();
        await _mount(tester, StillFrameScreen(assetId: asset.id));
        await _wait(
          tester,
          find.descendant(
            of: find.byType(AssetVideoPlayer),
            matching: find.byIcon(Icons.play_arrow_rounded),
          ),
        );
        final playerMs = watch.elapsedMilliseconds;
        final first = find.byKey(const ValueKey('still-image-0'));
        await _wait(tester, first);
        final indexMs = watch.elapsedMilliseconds;
        await _wait(
          tester,
          find.descendant(of: first, matching: find.byType(Image)),
        );
        await File(
          '${evidence.path}/long-extraction-timing.json',
        ).writeAsString(
          jsonEncode({
            'playerMs': playerMs,
            'indexMs': indexMs,
            'firstThumbnailMs': watch.elapsedMilliseconds,
          }),
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'image extraction previews the video and saves only the checked positions',
    (tester) async {
      final file = files['equal']!;
      final asset = (await GallerySaver.saveVideo(
        file,
        filename: 'still-source.mp4',
      ))!;
      final state = ProviderContainer();
      addTearDown(state.dispose);
      await _mount(
        tester,
        Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push<void>(
              MaterialPageRoute(
                builder: (_) => StillFrameScreen(assetId: asset.id),
              ),
            ),
            child: const Text('Open extraction'),
          ),
        ),
        state: state,
      );
      final watch = Stopwatch()..start();
      await tester.tap(find.text('Open extraction'));
      await _wait(tester, find.byType(StillFrameScreen));
      await _waitFor(
        tester,
        () => tester.getTopLeft(find.byType(StillFrameScreen)).dx.abs() < 1.0,
        reason: 'StillFrameScreen transition settled',
      );
      await _wait(tester, find.byType(AssetVideoPlayer));
      final playerWidgetMs = watch.elapsedMilliseconds;
      final first = find.byKey(const ValueKey('still-image-0'));
      await _wait(tester, first);
      final indexedMs = watch.elapsedMilliseconds;
      final strip = find.descendant(
        of: find.byType(StillFrameScreen),
        matching: find.byType(Scrollable),
      );
      await tester.tap(first);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('still-image-1')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('still-image-1')));
      await tester.pump();
      tester.state<ScrollableState>(strip).position.jumpTo(64 * 31.0);
      await tester.pump();
      final white = find.byKey(const ValueKey('still-image-32'));
      await _wait(tester, white);
      await tester.tap(white);
      await tester.pump();
      await tester.tap(find.text('Customize export'));
      await _wait(tester, find.byType(AlertDialog));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save (2)'));
      await _waitFor(
        tester,
        () =>
            state.read(taskRunnerProvider).singleOrNull?.status ==
            TaskStatus.completed,
      );
      final task = state.read(taskRunnerProvider).single.task;
      expect(task.outputAssetIds, hasLength(2));
      for (var i = 0; i < 2; i++) {
        final image = (await AssetEntity.fromId(task.outputAssetIds[i]))!;
        final pixels = img.decodePng((await image.originBytes)!)!;
        expect(
          pixels.getPixel(6, 6).r,
          i == 0 ? lessThan(85) : greaterThan(220),
        );
      }
      await File('${evidence.path}/extraction-timing.json').writeAsString(
        jsonEncode({
          'playerWidgetMs': playerWidgetMs,
          'stripAvailableMs': indexedMs,
        }),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  for (final source in ['variable-rate video', 'animated GIF']) {
    testWidgets('image extraction preserves the selected frames from $source', (
      tester,
    ) async {
      final AssetEntity? asset;
      final List<int> selected;
      if (source == 'variable-rate video') {
        asset = await GallerySaver.saveVideo(
          files['variable']!,
          filename: 'still-variable.mp4',
        );
        // Presentation times 0.100 and 0.600, with neighbouring frames
        // explicitly marked in different colours by the fixture generator.
        selected = [1, 3];
      } else {
        final encoder = img.GifEncoder();
        for (final colour in [(255, 0, 0), (0, 255, 0), (0, 0, 255)]) {
          final image = img.Image(width: 48, height: 32);
          image.clear(img.ColorRgb8(colour.$1, colour.$2, colour.$3));
          encoder.addFrame(image, duration: 12);
        }
        asset = await GallerySaver.saveImage(
          encoder.finish()!,
          filename: 'still-animated.gif',
        );
        selected = [0, 2];
      }
      expect(asset, isNotNull);
      final state = ProviderContainer();
      addTearDown(state.dispose);
      await _mount(
        tester,
        Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push<void>(
              MaterialPageRoute(
                builder: (_) => StillFrameScreen(assetId: asset!.id),
              ),
            ),
            child: const Text('Open extraction'),
          ),
        ),
        state: state,
      );
      await tester.tap(find.text('Open extraction'));
      await _wait(tester, find.byType(StillFrameScreen));
      await _waitFor(
        tester,
        () => tester.getTopLeft(find.byType(StillFrameScreen)).dx.abs() < 1.0,
        reason: 'StillFrameScreen transition settled',
      );
      // Select in reverse display order and check that both exact images are saved.
      for (final index in selected.reversed) {
        final frame = find.byKey(ValueKey('still-image-$index'));
        await _wait(tester, frame);
        if (frame.hitTestable().evaluate().isEmpty) {
          await tester.ensureVisible(frame);
        }
        await _wait(
          tester,
          find.descendant(
            of: frame.hitTestable(),
            matching: find.byType(Image),
          ),
        );
        await tester.tap(frame);
        await tester.pump();
      }
      await tester.tap(find.text('Save (2)'));
      await _waitFor(tester, () {
        final status = state.read(taskRunnerProvider).singleOrNull?.status;
        return status == TaskStatus.completed || status == TaskStatus.failed;
      });
      final result = state.read(taskRunnerProvider).single;
      expect(result.status, TaskStatus.completed, reason: '${result.error}');
      expect(result.task.outputAssetIds, hasLength(2));
      for (final (index, id) in result.task.outputAssetIds.indexed) {
        final saved = (await AssetEntity.fromId(id))!;
        final pixels = img.decodePng((await saved.originBytes)!)!;
        final pixel = pixels.getPixel(6, 6);
        expect((
          pixel.r > 200,
          pixel.g > 75,
          pixel.b > 200,
        ), index == 0 ? (true, false, false) : (false, false, true));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }

  for (final name in testCases) {
    testWidgets('music removal retains video duration and packets ($name)', (
      _,
    ) async {
      if (!useNativeMusicEngine) {
        const channel = MethodChannel('hayn/music_removal');
        binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
          call,
        ) async {
          if (call.method == 'progress') return 0.0;
          if (call.method != 'process') return null;
          final args = (call.arguments as Map).cast<String, Object?>();
          final input = args['inputPath']! as String;
          final output = args['outputAudioPath']! as String;
          final run = await FfmpegRunner.run([
            '-v',
            'error',
            '-i',
            input,
            '-map',
            '0:a:0',
            '-af',
            Platform.isAndroid
                ? 'aresample=44100,asetpts=PTS-STARTPTS'
                : 'aresample=44100:async=1:first_pts=0',
            '-c:a',
            'aac',
            output,
          ]);
          expect(await run.success, isTrue);
          return {
            'outputPath': output,
            'sampleRate': 44100,
            'samples': 0,
            'chunks': 0,
            'elapsedMs': 0,
            'accelerator': 'Fixture audio',
          };
        });
        addTearDown(
          () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          ),
        );
      }
      final input = files[name]!;
      final asset = (await GallerySaver.saveVideo(
        input,
        filename: 'music-$name.mp4',
      ))!;
      final task = MusicRemovalTask(
        input: MusicRemovalInput.video(assetId: asset.id),
        saveToGallery: false,
      );
      final watch = Stopwatch()..start();
      final phaseStarted = <String, int>{};
      final etas = <int>[];
      try {
        await for (final event in task.run()) {
          if (event is TaskProgress) {
            phaseStarted.putIfAbsent(
              event.phase,
              () => watch.elapsedMilliseconds,
            );
            if (event.estimatedRemaining case final remaining?) {
              etas.add(remaining.inMilliseconds);
            }
          }
        }
        final result = task.completedResult!;
        if (useNativeMusicEngine) {
          expect(
            result.timingsMs.keys,
            unorderedEquals([
              'modelLoad',
              'audioRead',
              'inference',
              'audioWrite',
            ]),
          );
          expect(
            result.timingsMs.values,
            everyElement(greaterThanOrEqualTo(0)),
          );
          expect(result.timingsMs['inference'], greaterThan(0));
          expect(
            result.timingsMs.values.reduce((a, b) => a + b),
            lessThanOrEqualTo(result.elapsedMs + 1),
          );
        }
        expect(
          await FfmpegRunner.stillFrameTimes(result.outputPath),
          orderedEquals(
            await FfmpegRunner.stillFrameTimes(result.originalPath),
          ),
        );
        // Audio is stream-copied in AAC packets of 1024 samples at 44.1 kHz.
        // The final audio packet can end just past the last video frame.
        final sourceMs = (await FfmpegRunner.durationMs(result.originalPath))!;
        final containerMs = await FfmpegRunner.durationMs(result.outputPath);
        expect(containerMs, inInclusiveRange(8000, sourceMs + 24));
        await recordArtifact(
          '$name-original.mp4',
          await File(result.originalPath).readAsBytes(),
        );
        await recordArtifact(
          '$name-output.mp4',
          await File(result.outputPath).readAsBytes(),
        );
        await recordArtifact(
          '$name-cleaned.m4a',
          await File(result.cleanAudioPath).readAsBytes(),
        );
        await recordArtifact(
          '$name-timing.json',
          utf8.encode(
            jsonEncode({
              'nativeMs': result.elapsedMs,
              'nativeTimingsMs': result.timingsMs,
              'containerMs': containerMs,
              'acceleratorReported': result.accelerator,
              'phaseStartedMs': phaseStarted,
              'etaSamplesMs': etas,
            }),
          ),
        );
      } finally {
        await task.cleanup();
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }

  if (testExtendedMusic) {
    testWidgets(
      'music removal processes standalone audio file and longer 32s video',
      (_) async {
        final docs = await getApplicationDocumentsDirectory();
        final audioPath = '${docs.path}/followup-standalone.m4a';
        final extractRun = await FfmpegRunner.run([
          '-v',
          'error',
          '-y',
          '-i',
          files['equal']!.path,
          '-vn',
          '-c:a',
          'copy',
          audioPath,
        ]);
        expect(await extractRun.success, isTrue);

        final audioTask = MusicRemovalTask(
          input: MusicRemovalInput.audioFile(
            audioFilePath: audioPath,
            displayName: 'followup-standalone.m4a',
          ),
          saveToGallery: false,
        );
        final audioEtas = <int>[];
        try {
          await for (final event in audioTask.run()) {
            if (event is TaskProgress) {
              if (event.estimatedRemaining case final remaining?) {
                audioEtas.add(remaining.inMilliseconds);
              }
            }
          }
          final audioResult = audioTask.completedResult!;
          expect(await File(audioResult.outputPath).exists(), isTrue);
          final outMs = await FfmpegRunner.durationMs(audioResult.outputPath);
          expect(outMs, inInclusiveRange(7800, 8200));
          await recordArtifact(
            'standalone-audio-timing.json',
            utf8.encode(
              jsonEncode({
                'nativeMs': audioResult.elapsedMs,
                'nativeTimingsMs': audioResult.timingsMs,
                'containerMs': outMs,
                'acceleratorReported': audioResult.accelerator,
                'etaSamplesMs': audioEtas,
              }),
            ),
          );
        } finally {
          await audioTask.cleanup();
        }

        final longPath = '${docs.path}/followup-long32.mp4';
        final concatPath = '${docs.path}/followup-long32-concat.txt';
        await File(concatPath).writeAsString(
          List.filled(4, "file '${files['equal']!.path}'").join('\n'),
        );
        final longRun = await FfmpegRunner.run([
          '-v',
          'error',
          '-y',
          '-f',
          'concat',
          '-safe',
          '0',
          '-i',
          concatPath,
          '-c',
          'copy',
          longPath,
        ]);
        expect(await longRun.success, isTrue);
        final longAsset = (await GallerySaver.saveVideo(
          File(longPath),
          filename: 'music-long32.mp4',
        ))!;
        final longTask = MusicRemovalTask(
          input: MusicRemovalInput.video(assetId: longAsset.id),
          saveToGallery: false,
        );
        final longEtas = <int>[];
        try {
          await for (final event in longTask.run()) {
            if (event is TaskProgress) {
              if (event.estimatedRemaining case final remaining?) {
                longEtas.add(remaining.inMilliseconds);
              }
            }
          }
          final longResult = longTask.completedResult!;
          final origTimes = await FfmpegRunner.stillFrameTimes(
            longResult.originalPath,
          );
          final outTimes = await FfmpegRunner.stillFrameTimes(
            longResult.outputPath,
          );
          expect(outTimes.length, origTimes.length);
          for (var i = 0; i < origTimes.length; i++) {
            final origRel = origTimes[i] - origTimes.first;
            final outRel = outTimes[i] - outTimes.first;
            expect((outRel - origRel).abs(), lessThanOrEqualTo(1));
          }
          expect((outTimes.first - origTimes.first).abs(), lessThan(2000));
          final sourceMs = (await FfmpegRunner.durationMs(
            longResult.originalPath,
          ))!;
          final containerMs = await FfmpegRunner.durationMs(
            longResult.outputPath,
          );
          expect(containerMs, inInclusiveRange(32000, sourceMs + 24));
          await recordArtifact(
            'long32-timing.json',
            utf8.encode(
              jsonEncode({
                'nativeMs': longResult.elapsedMs,
                'nativeTimingsMs': longResult.timingsMs,
                'sourceMs': sourceMs,
                'containerMs': containerMs,
                'frameCount': outTimes.length,
                'startShiftUs': outTimes.first - origTimes.first,
                'acceleratorReported': longResult.accelerator,
                'etaSamplesMs': longEtas,
              }),
            ),
          );
        } finally {
          await longTask.cleanup();
        }
      },
      timeout: const Timeout(Duration(minutes: 4)),
    );
  }
}

Future<void> _mount(
  WidgetTester tester,
  Widget home, {
  ProviderContainer? state,
}) async {
  final app = MaterialApp(
    theme: AppTheme.light,
    locale: const Locale('en'),
    supportedLocales: AppLocalizations.supportedLocales,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    home: Scaffold(body: home),
  );
  await tester.pumpWidget(
    state == null
        ? ProviderScope(child: app)
        : UncontrolledProviderScope(container: state, child: app),
  );
}

Future<void> _wait(WidgetTester tester, Finder finder) => _waitFor(
  tester,
  () => finder.evaluate().isNotEmpty,
  reason: finder.describeMatch(Plurality.zero),
);

Future<TestGesture> _holdTrimStart(WidgetTester tester) async {
  final start = find.byKey(const ValueKey('trim-start'));
  final end = find.byKey(const ValueKey('trim-end'));
  await tester.pumpAndSettle();
  final center = tester.getCenter(start);
  final target = tester.renderObject(start);
  expect(
    tester.hitTestOnBinding(center).path.map((entry) => entry.target),
    contains(target),
    reason: 'Trim handle receives pointer at its center',
  );
  final gesture = await tester.startGesture(center);
  await _waitFor(
    tester,
    () => end.evaluate().isEmpty,
    reason: 'Fine trim opened',
  );
  return gesture;
}

Future<void> _waitFor(
  WidgetTester tester,
  bool Function() predicate, {
  String? reason,
}) async {
  final watch = Stopwatch()..start();
  while (!predicate() && watch.elapsed < const Duration(seconds: 30)) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(predicate(), isTrue, reason: reason);
}

/// The editor's trim controls on their own, keeping the last range.
class _TrimHost extends StatefulWidget {
  const _TrimHost({
    required this.duration,
    required this.frameDuration,
    required this.path,
    this.result,
  });
  final Duration duration;
  final Duration frameDuration;
  final String path;
  final ValueNotifier<VideoTrim?>? result;

  @override
  State<_TrimHost> createState() => _TrimHostState();
}

class _TrimHostState extends State<_TrimHost> {
  static double _s(Duration d) => d.inMicroseconds / 1e6;
  late double _start = 0;
  late double _end = _s(widget.duration);

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            VideoTrimControls(
              path: widget.path,
              duration: _s(widget.duration),
              minimumLength: _s(widget.frameDuration),
              start: _start,
              end: _end,
              onChanged: (start, end, _) => setState(() {
                _start = start;
                _end = end;
                Duration at(double v) =>
                    Duration(microseconds: (v * 1e6).round());
                widget.result?.value = (start: at(start), end: at(end));
              }),
            ),
          ],
        ),
      ),
    ),
  );
}

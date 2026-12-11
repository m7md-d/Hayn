import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/image_ops/presentation/widgets/crop_canvas.dart';
import 'package:hayn/features/library/presentation/widgets/asset_video_player.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/features/video_ops/data/video_edit_task.dart';
import 'package:hayn/features/video_ops/data/video_selection.dart';
import 'package:hayn/features/video_ops/data/video_source.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_compress_settings.dart';
import 'package:hayn/shared/widgets/widgets.dart';
import 'package:hayn/features/video_ops/presentation/video_editor_screen.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_timeline.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:video_player/video_player.dart';

// Uses tool/test_ios_preservation.sh and the numbered 30 fps SDR fixture.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const trim = (
    start: Duration(milliseconds: 2500),
    end: Duration(milliseconds: 7500),
  );
  const crop = Rect.fromLTRB(.25, 0, 1, 1);
  const selection = VideoSelection(trim: trim, crop: crop);
  late Directory results;
  late File fixture;
  const channel = VideoEncoderChannel.channel;
  final messenger = binding.defaultBinaryMessenger;

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    final docs = await getApplicationDocumentsDirectory();
    fixture = File('${docs.path}/video-research/x264_gop30.mp4');
    results = Directory('${docs.path}/video-editor-results');
    await results.create(recursive: true);
    await fixture.copy('${results.path}/source.mp4');
    if (const bool.fromEnvironment('HAYN_TEST_SIMULATOR')) {
      final native = MethodChannel(
        channel.name,
        channel.codec,
        messenger.delegate,
      );
      messenger.setMockMethodCallHandler(channel, (call) async {
        // AVFoundation can export H.264 on the simulator. Only the device's
        // hardware capability check is substituted; export and save are real.
        if (call.method == 'encoders') return {'avc': true};
        return native.invokeMethod<Object?>(call.method, call.arguments);
      });
    }
  });

  tearDownAll(() => messenger.setMockMethodCallHandler(channel, null));

  Future<AssetEntity> importSource(String name) async =>
      (await GallerySaver.saveVideo(fixture, filename: name))!;

  Future<File> current(AssetEntity asset) async {
    final source = await VideoSource.current(asset);
    addTearDown(() => VideoSource.release(source));
    return source;
  }

  Widget app(Widget editor) => MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: AppTheme.light,
    locale: const Locale('en'),
    supportedLocales: AppLocalizations.supportedLocales,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    home: editor,
  );

  Future<void> openEditor(
    WidgetTester tester,
    ProviderContainer container,
    AssetEntity source,
  ) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: app(
          Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => VideoEditorScreen(
                      assetId: source.id,
                      initialTool: VideoEditorTool.trim,
                    ),
                  ),
                ),
                child: const Text('Open editor'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open editor'));
    await tester.pumpAndSettle();
    // The trim is on the editor itself; no screen to confirm.
    tester
        .widget<VideoTimeline>(find.byType(VideoTimeline))
        .onChanged(2.5, 7.5);
    await tester.pumpAndSettle();
  }

  Finder saveButton() => find.widgetWithText(HaynPrimaryButton, 'Save');

  /// The app bar's Save: always on screen, enabled exactly when the bottom
  /// button is.
  Finder barSave() => find.widgetWithText(TextButton, 'Save');

  Future<void> tapSave(WidgetTester tester) async {
    await tester.scrollUntilVisible(
      saveButton(),
      200,
      scrollable: find
          .descendant(
            of: find.byType(ListView).last,
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.tap(saveButton());
    await tester.pumpAndSettle();
  }

  Future<TaskState> savedTask(
    WidgetTester tester,
    ProviderContainer container,
  ) async {
    for (var attempt = 0; attempt < 60; attempt++) {
      if (container.read(taskRunnerProvider).single.status ==
          TaskStatus.completed) {
        break;
      }
      await tester.pump(const Duration(milliseconds: 100));
    }
    final saved = container.read(taskRunnerProvider).single;
    expect(saved.status, TaskStatus.completed, reason: '${saved.error}');
    final notice = find.text('Saving video').hitTestable();
    if (notice.evaluate().isNotEmpty) {
      await tester.tap(notice);
      await tester.pumpAndSettle();
    }
    return saved;
  }

  Future<void> checkFrame(File output) async {
    const channel = MethodChannel('hayn/metadata');
    final probe = await channel.invokeMapMethod<String, Object?>(
      'debugVideoProbe',
      {
        'path': output.path,
        'timesUs': [0],
      },
    );
    final frames = (probe!['mmrFrames'] ?? probe['frames'])! as List;
    expect(
      frames.single,
      matches(RegExp(r'n=7[4-6] 960x720 split=3[12][0-9]')),
    );
  }

  testWidgets('one spatial encode updates the same Photos item', (_) async {
    final source = await importSource('hayn-editor-save.mp4');
    final revision = await VideoSource.revision(source);
    final task = VideoCompressTask.crop(
      assetId: source.id,
      selection: selection,
      saveOriginal: true,
      sourceRevision: revision,
    );
    try {
      expect((await task.run().toList()).last, isA<TaskSucceeded>());
      expect(task.outputAssetIds, [source.id]);
      final saved = (await AssetEntity.fromId(source.id))!;
      final file = await current(saved);
      final facts = await rust.videoFacts(path: file.path);
      expect((facts.width, facts.height), (960, 720));
      expect(facts.durationUs, closeTo(5000000, 50000));
      expect(task.plan?.copyAudio, isTrue);
      await file.copy('${results.path}/saved-current.mov');
      await checkFrame(file);
    } finally {
      await task.cleanup();
    }
  }, skip: !Platform.isIOS);

  testWidgets(
    'save choices follow the draft and only the final choice queues work',
    (tester) async {
      final source = await importSource('hayn-editor-ui.mp4');
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await openEditor(tester, container, source);
      expect(container.read(taskRunnerProvider), isEmpty);
      // Crop opens its canvas in place of the player, on the same screen.
      await tester.tap(find.text('Crop'));
      await tester.pumpAndSettle();
      final cropCanvas = tester.widget<CropCanvas>(find.byType(CropCanvas));
      expect((cropCanvas.imageWidth, cropCanvas.imageHeight), (1280, 720));
      cropCanvas.onChange(crop);
      await tester.pumpAndSettle();
      expect(find.text('960 × 720'), findsOneWidget);
      final original = find.text('Edit original');
      final copyChoice = find.text('Save as copy');
      expect(original, findsOneWidget);
      expect(copyChoice, findsOneWidget);
      expect(tester.widget<TextButton>(barSave()).onPressed, isNotNull);
      await File(
        '${results.path}/video-editor-crop.png',
      ).writeAsBytes(await binding.takeScreenshot('video-editor-crop'));

      // Compression on: its settings join the screen and only a copy is
      // possible. Its request is given directly, whatever the simulator's
      // encoders allow.
      final compression = find.widgetWithText(HaynListCell, 'Compress');
      await tester.ensureVisible(compression);
      await tester.pumpAndSettle();
      await tester.tap(compression);
      await tester.pumpAndSettle();
      expect(find.byType(VideoCompressSettings), findsOneWidget);
      tester
          .widget<VideoCompressSettings>(find.byType(VideoCompressSettings))
          .onChanged(
            rust.VideoCompressRequest(
              codec: rust.VideoCodec.avc,
              shortSide: 0,
              fps: 0,
              videoBitrate: BigInt.zero,
              quality: rust.VideoQuality.high,
              audioBitrate: BigInt.zero,
            ),
          );
      await tester.pumpAndSettle();
      expect(container.read(taskRunnerProvider), isEmpty);
      expect(original, findsNothing);
      expect(barSave(), findsNothing);
      final compare = find.widgetWithText(TextButton, 'Compare video');
      expect(tester.widget<TextButton>(compare).onPressed, isNotNull);
      await File(
        '${results.path}/video-editor-compress.png',
      ).writeAsBytes(await binding.takeScreenshot('video-editor-compress'));

      // Off again: the save choice returns; save a copy.
      await tester.ensureVisible(compression);
      await tester.pumpAndSettle();
      await tester.tap(compression);
      await tester.pumpAndSettle();
      expect(find.byType(VideoCompressSettings), findsNothing);
      await tester.ensureVisible(copyChoice);
      await tester.pumpAndSettle();
      await tester.tap(copyChoice);
      await tester.pumpAndSettle();
      expect(container.read(taskRunnerProvider), isEmpty);
      await tapSave(tester);
      final saved = await savedTask(tester, container);
      expect(saved.task.outputAssetIds.single, isNot(source.id));
      final copy = (await AssetEntity.fromId(
        saved.task.outputAssetIds.single,
      ))!;
      await checkFrame(await current(copy));
      expect(find.text('Open editor'), findsOneWidget);
    },
    skip: !Platform.isIOS,
  );

  testWidgets('the primary Save button saves the same Photos item', (
    tester,
  ) async {
    final source = await importSource('hayn-editor-direct-save.mp4');
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await openEditor(tester, container, source);
    await tapSave(tester);
    final saved = await savedTask(tester, container);
    expect(saved.task.outputAssetIds, [source.id]);
    expect(find.byType(BottomSheet), findsNothing);
  }, skip: !Platform.isIOS);

  testWidgets('the copy-only button saves directly when Photos denies edits', (
    tester,
  ) async {
    const channel = MethodChannel('hayn/video');
    final messenger = binding.defaultBinaryMessenger;
    final native = MethodChannel(
      channel.name,
      channel.codec,
      messenger.delegate,
    );
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'canSaveEdit') return false;
      return native.invokeMethod<Object?>(call.method, call.arguments);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final source = await importSource('hayn-editor-direct-copy.mp4');
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await openEditor(tester, container, source);
    // Photos denies edits: no choice to edit the original is offered.
    expect(find.text('Edit original'), findsNothing);
    await tapSave(tester);
    final saved = await savedTask(tester, container);
    expect(saved.task.outputAssetIds.single, isNot(source.id));
    expect(find.byType(BottomSheet), findsNothing);
  }, skip: !Platform.isIOS);

  testWidgets(
    'a rotated video keeps its shown orientation and audio after spatial encoding',
    (tester) async {
      final docs = await getApplicationDocumentsDirectory();
      final portrait = File('${docs.path}/video-research/x264_gop30_rot90.mov');
      final source = (await GallerySaver.saveVideo(
        portrait,
        filename: 'hayn-editor-portrait.mov',
      ))!;
      final first = await rust.videoFacts(path: portrait.path);
      expect((first.width, first.height, first.hasAudio), (720, 1280, true));
      final task = VideoCompressTask.crop(
        assetId: source.id,
        selection: const VideoSelection(
          trim: trim,
          crop: Rect.fromLTRB(0, .25, 1, 1),
        ),
        saveOriginal: true,
        sourceRevision: await VideoSource.revision(source),
      );
      try {
        expect((await task.run().toList()).last, isA<TaskSucceeded>());
        final changed = (await AssetEntity.fromId(source.id))!;
        final output = await current(changed);
        final info = await rust.videoFacts(path: output.path);
        expect(
          (info.width, info.height, info.rotation, info.hasAudio),
          (720, 960, 0, true),
        );
        await portrait.copy('${results.path}/source-portrait.mov');
        await output.copy('${results.path}/saved-portrait.mov');
        await tester.pumpWidget(
          app(
            Scaffold(
              body: AssetVideoPlayer(asset: changed, path: output.path),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final player = tester.widget<VideoPlayer>(find.byType(VideoPlayer));
        expect(player.controller.value.size, const Size(720, 960));
        await player.controller.seekTo(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        final png = await binding.takeScreenshot('saved-portrait-playback');
        await File(
          '${results.path}/saved-portrait-playback.png',
        ).writeAsBytes(png);
      } finally {
        await task.cleanup();
      }
    },
    skip: !Platform.isIOS,
  );

  testWidgets('crop without a trim preserves full duration and audio', (
    _,
  ) async {
    final docs = await getApplicationDocumentsDirectory();
    final input = File('${docs.path}/video-research/x264_gop30_rot90.mov');
    final source = (await GallerySaver.saveVideo(
      input,
      filename: 'hayn-crop-audio-source.mov',
    ))!;
    final task = VideoCompressTask.crop(
      assetId: source.id,
      selection: const VideoSelection(crop: Rect.fromLTRB(0, .25, 1, 1)),
    );
    try {
      expect((await task.run().toList()).last, isA<TaskSucceeded>());
      final asset = (await AssetEntity.fromId(task.outputAssetIds.single))!;
      final file = await current(asset);
      final output = await rust.videoFacts(path: file.path);
      expect((output.width, output.height, output.hasAudio), (720, 960, true));
      expect(output.durationUs, closeTo(10000000, 40000));
      await file.copy('${results.path}/crop-audio.mov');
    } finally {
      await task.cleanup();
    }
  }, skip: !Platform.isIOS);

  testWidgets(
    'trim on Photos preserves video and audio for packet comparison',
    (_) async {
      final docs = await getApplicationDocumentsDirectory();
      final input = File('${docs.path}/video-research/x264_gop30_rot90.mov');
      final source = (await GallerySaver.saveVideo(
        input,
        filename: 'hayn-editor-trim-audio.mov',
      ))!;
      final task = VideoEditTask(
        assetId: source.id,
        trim: trim,
        saveOriginal: true,
      );
      try {
        expect((await task.run().toList()).last, isA<TaskSucceeded>());
        expect(task.outputAssetIds, [source.id]);
        final file = await current((await AssetEntity.fromId(source.id))!);
        final output = await rust.videoFacts(path: file.path);
        expect(
          (output.width, output.height, output.durationUs, output.hasAudio),
          (720, 1280, 5000000, true),
        );
        await file.copy('${results.path}/trim-only.mov');
      } finally {
        await task.cleanup();
      }
    },
    skip: !Platform.isIOS,
  );

  testWidgets('crop and trim are applied during one compression', (_) async {
    final source = await importSource('hayn-editor-compress.mp4');
    final encoders = await VideoEncoderChannel.encoders();
    if (!encoders.avc && !encoders.hevc) {
      // Simulators may have only a software encoder. Exercise the actual
      // AVFoundation export independently of the app's hardware-only gate.
      expect(Platform.isIOS, isTrue);
      final file = File('${results.path}/combined-simulator.mp4');
      if (await file.exists()) await file.delete();
      final path = file.path;
      await VideoEncoderChannel.channel.invokeMethod<Object?>('compress', {
        'id': 'editor-sim-test',
        'input': fixture.path,
        'output': path,
        'hevc': false,
        'bitrate': 5000000,
        'width': 960,
        'height': 720,
        'startUs': trim.start.inMicroseconds,
        'endUs': trim.end.inMicroseconds,
        'crop': [.25, 0.0, 1.0, 1.0],
      });
      final out = await rust.videoFacts(path: path);
      expect((out.width, out.height), (960, 720));
      expect(out.durationUs, closeTo(5000000, 100000));
      await checkFrame(File(path));
      return;
    }
    final task = VideoCompressTask(
      assetId: source.id,
      request: rust.VideoCompressRequest(
        codec: encoders.avc ? rust.VideoCodec.avc : rust.VideoCodec.hevc,
        shortSide: 0,
        fps: 0,
        videoBitrate: BigInt.from(5000000),
        quality: rust.VideoQuality.high,
        audioBitrate: BigInt.zero,
      ),
      selection: selection,
    );
    try {
      expect((await task.run().toList()).last, isA<TaskSucceeded>());
      expect(task.outputAssetIds.single, isNot(source.id));
      final saved = (await AssetEntity.fromId(task.outputAssetIds.single))!;
      final file = await current(saved);
      await file.copy('${results.path}/combined.mp4');
      await checkFrame(file);
    } finally {
      await task.cleanup();
    }
  });

  testWidgets('asymmetric crops keep both seams in the library player', (
    tester,
  ) async {
    final docs = await getApplicationDocumentsDirectory();
    for (final (name, colors) in [
      ('quadrants.mp4', [1, 2, 3, 4]),
      ('quadrants-rot90.mov', [2, 4, 1, 3]),
      ('quadrants-rot180.mov', [4, 3, 2, 1]),
      ('quadrants-rot270.mov', [3, 1, 4, 2]),
    ]) {
      final rotated = name.endsWith('.mov');
      final swapsAxes = name.contains('rot90') || name.contains('rot270');
      final rectangle = rotated
          ? const Rect.fromLTRB(.4, .30, .97, .85)
          : const Rect.fromLTRB(224 / 640, 104 / 368, 544 / 640, 328 / 368);
      final source = (await GallerySaver.saveVideo(
        File('${docs.path}/video-research/$name'),
        filename: 'hayn-asymmetric-$name',
      ))!;
      final task = VideoCompressTask.crop(
        assetId: source.id,
        selection: VideoSelection(crop: rectangle),
        saveOriginal: true,
      );
      try {
        expect((await task.run().toList()).last, isA<TaskSucceeded>());
        final changed = (await AssetEntity.fromId(source.id))!;
        final saved = await current(changed);
        await saved.copy('${results.path}/asymmetric-$name');
        await tester.pumpWidget(
          app(
            Scaffold(
              body: AssetVideoPlayer(key: ValueKey(name), asset: changed),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final surface = find.byType(VideoPlayer);
        expect(surface, findsOneWidget);
        final rect = tester.getRect(surface);
        await tester.tapAt(rect.center);
        await tester.pump(const Duration(milliseconds: 450));
        await tester.pumpAndSettle();
        final bool simulator = const bool.fromEnvironment(
          'HAYN_TEST_SIMULATOR',
        );
        final expectedSize = Size(
          rectangle.width * (swapsAxes ? 368 : 640),
          rectangle.height * (swapsAxes ? 640 : 368),
        );
        final controller = tester.widget<VideoPlayer>(surface).controller;
        expect(controller.value.size.width, closeTo(expectedSize.width, 2));
        expect(controller.value.size.height, closeTo(expectedSize.height, 2));
        // Profile-drive screenshots omit the UIKit video plane. On the phone
        // sample AVFoundation's decoded frame from the same saved resource.
        final Uint8List sample;
        if (simulator) {
          sample = Uint8List.fromList(
            await binding.takeScreenshot('asymmetric-$name'),
          );
          await File(
            '${results.path}/asymmetric-$name.png',
          ).writeAsBytes(sample);
        } else {
          sample = (await VideoSource.previewFrame(
            changed,
            path: saved.path,
            width: controller.value.size.width.toInt(),
            height: controller.value.size.height.toInt(),
          ))!;
        }
        final codec = await ui.instantiateImageCodec(sample);
        final image = (await codec.getNextFrame()).image;
        final data = (await image.toByteData())!;
        final scale = tester.view.devicePixelRatio;
        int color(double u, double v) {
          final x =
              (simulator
                      ? (rect.left + rect.width * u) * scale
                      : image.width * u)
                  .round();
          final y =
              (simulator
                      ? (rect.top + rect.height * v) * scale
                      : image.height * v)
                  .round();
          final i = (y * image.width + x) * 4;
          final r = data.getUint8(i) > 140;
          final g = data.getUint8(i + 1) > 140;
          final b = data.getUint8(i + 2) > 140;
          return switch ((r, g, b)) {
            (true, false, false) => 1,
            (false, true, false) => 2,
            (false, false, true) => 3,
            (true, true, false) => 4,
            _ => 0,
          };
        }

        final u = rotated ? .25 : .45;
        expect(
          [color(.10, .25), color(u, .25), color(.10, .48), color(u, .48)],
          colors,
          reason: name,
        );
        image.dispose();
        codec.dispose();
      } finally {
        await task.cleanup();
      }
    }
  }, skip: !Platform.isIOS);

  testWidgets(
    'spatial edit preserves HEVC Main10 and HLG on a capable iPhone',
    (_) async {
      if (!(await VideoEncoderChannel.encoders()).hevc10Bit) return;
      final docs = await getApplicationDocumentsDirectory();
      final input = File('${docs.path}/video-research/hlg60_rot90.mov');
      final source = (await GallerySaver.saveVideo(
        input,
        filename: 'hayn-editor-hlg.mov',
      ))!;
      final task = VideoCompressTask.crop(
        assetId: source.id,
        selection: const VideoSelection(crop: Rect.fromLTRB(0, .25, 1, 1)),
      );
      try {
        expect((await task.run().toList()).last, isA<TaskSucceeded>());
        final file = await current(
          (await AssetEntity.fromId(task.outputAssetIds.single))!,
        );
        final output = await rust.videoFacts(path: file.path);
        expect(
          (output.width, output.height, output.tenBit, output.transfer),
          (720, 960, true, 18),
        );
        expect(output.fps, closeTo(60, .05));
        await file.copy('${results.path}/crop-hlg.mov');
      } finally {
        await task.cleanup();
      }
    },
    skip: !Platform.isIOS,
  );

  testWidgets('compression converts 60 fps to the requested 24 fps', (_) async {
    final docs = await getApplicationDocumentsDirectory();
    final input = '${docs.path}/video-research/fast-source.mp4';
    final output = '${results.path}/24fps.mp4';
    final file = File(output);
    if (await file.exists()) await file.delete();
    await VideoEncoderChannel.channel.invokeMethod<Object?>('compress', {
      'id': 'editor-fps-test',
      'input': input,
      'output': output,
      'hevc': false,
      'bitrate': 500000,
      'width': 640,
      'height': 360,
      'fps': 24,
    });
    final facts = await rust.videoFacts(path: output);
    expect(facts.durationUs, closeTo(2450000, 42000));
    expect(facts.fps, closeTo(24, .25));
  }, skip: !Platform.isIOS);

  testWidgets('compression crops inside the existing display aperture', (
    _,
  ) async {
    final docs = await getApplicationDocumentsDirectory();
    final intermediate = File('${docs.path}/video-research/clap_x264.mp4');
    final output = File('${results.path}/combined-recrop.mp4');
    if (await output.exists()) await output.delete();
    await VideoEncoderChannel.channel.invokeMethod<Object?>('compress', {
      'id': 'editor-recrop-test',
      'input': intermediate.path,
      'output': output.path,
      'hevc': false,
      'bitrate': 5000000,
      'width': 840,
      'height': 720,
      'crop': [.125, 0.0, 1.0, 1.0],
    });
    const channel = MethodChannel('hayn/metadata');
    final probe = await channel.invokeMapMethod<String, Object?>(
      'debugVideoProbe',
      {
        'path': output.path,
        'timesUs': [2500000],
      },
    );
    final frames = probe!['frames']! as List;
    expect(frames.single, matches(RegExp(r'840x720 split=(19[0-9]|20[0-9])')));
  }, skip: !Platform.isIOS);

  testWidgets('the source is staged in the app and preserves its bytes', (
    _,
  ) async {
    final asset = await importSource('hayn-editor-source-stage.mp4');
    final revision = (await VideoSource.revision(asset))!;
    final source = await VideoSource.current(asset, revision: revision);
    try {
      expect(source.path, contains('/hayn-video-source-'));
      expect(await source.readAsBytes(), await fixture.readAsBytes());
      await expectLater(
        VideoSource.current(asset, revision: revision + 1),
        throwsA(
          isA<PlatformException>().having(
            (error) => error.code,
            'code',
            'video-changed',
          ),
        ),
      );
    } finally {
      await VideoSource.release(source);
    }
    expect(await source.exists(), isFalse);
  }, skip: !Platform.isIOS);

  testWidgets(
    'crop explains iCloud-only input and retries with download permission',
    (tester) async {
      final asset = await importSource('hayn-editor-cloud-diagnostic.mp4');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = 'hayn/video';
      const codec = StandardMethodCodec();
      bool requestedDownload = false;
      messenger.setMockMessageHandler(channel, (message) {
        final call = codec.decodeMethodCall(message);
        if (call.method == 'currentFile') {
          requestedDownload = call.arguments['allowDownload'] == true;
          if (!requestedDownload) {
            return Future.value(
              codec.encodeErrorEnvelope(code: 'video-download-required'),
            );
          }
        }
        return messenger.delegate.send(channel, message);
      });
      addTearDown(() => messenger.setMockMessageHandler(channel, null));
      await tester.pumpWidget(
        ProviderScope(
          child: app(
            VideoEditorScreen(
              assetId: asset.id,
              initialTool: VideoEditorTool.crop,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Download this video from iCloud before editing.'),
        findsOneWidget,
      );
      expect(find.text('Playback unavailable'), findsNothing);
      await tester.tap(find.text('Download video'));
      await tester.pumpAndSettle();
      expect(requestedDownload, isTrue);
      expect(find.byType(CropCanvas), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !Platform.isIOS,
  );

  testWidgets('compression identifies a Photos composition during load', (
    tester,
  ) async {
    final asset = await importSource('hayn-editor-composition-diagnostic.mp4');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = 'hayn/video';
    const codec = StandardMethodCodec();
    messenger.setMockMessageHandler(channel, (message) {
      if (codec.decodeMethodCall(message).method == 'currentFile') {
        return Future.value(
          codec.encodeErrorEnvelope(code: 'video-composition'),
        );
      }
      return messenger.delegate.send(channel, message);
    });
    addTearDown(() => messenger.setMockMessageHandler(channel, null));
    await tester.pumpWidget(
      ProviderScope(
        child: app(
          VideoEditorScreen(
            assetId: asset.id,
            initialTool: VideoEditorTool.compress,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Photos needs to export this edited video before Hayn can open it as a file.',
      ),
      findsOneWidget,
    );
    expect(find.text('Playback unavailable'), findsNothing);
  }, skip: !Platform.isIOS);
}

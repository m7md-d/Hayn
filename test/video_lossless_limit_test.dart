import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/app/theme/design_tokens.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/core/isolates/media_task.dart';
import 'package:hayn/features/audio/presentation/separate_audio_screen.dart';
import 'package:hayn/features/settings/providers/advanced_preferences.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/features/video_ops/presentation/video_editor_screen.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_trim_controls.dart';
import 'package:hayn/features/image_ops/presentation/widgets/crop_canvas.dart';
import 'package:hayn/features/library/presentation/widgets/asset_video_player.dart';
import 'package:hayn/features/library/presentation/widgets/video_playback.dart';
import 'package:video_player/video_player.dart';
import 'package:hayn/src/rust/api/video.dart';
import 'package:hayn/shared/widgets/widgets.dart';
import 'package:hayn/src/rust/frb_generated.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/pump_until.dart';

// VID-48: past the editor's row limit, a trim without re-encoding is refused
// with the user's message before anything is queued.

class _Api extends Fake implements DarkLibApi {
  bool lossless = false;
  bool tooLong = true;

  @override
  Future<VideoFacts> crateApiVideoVideoFacts({required String path}) async =>
      VideoFacts(
        durationUs: (3 * 3600 + 12 * 60 + 5) * 1000000,
        fragmented: false,
        width: 1920,
        height: 1080,
        rotation: 0,
        codec: 'hvc1',
        tracks: 2,
        hasAudio: true,
        cropStep: 2,
        frameUs: 4167,
        fps: 240,
        videoBitrate: BigInt.one,
        audioBitrate: BigInt.one,
        transfer: 1,
        dolbyVision: false,
        tenBit: false,
        losslessEdit: lossless,
        losslessTooLong: !lossless && tooLong,
      );

  @override
  Future<Int64List?> crateApiVideoVideoFrameTimes({required String path}) =>
      Future.value(Int64List.fromList([0, 4167]));
}

class _Playback extends VideoPlayback {
  _Playback([Size size = const Size(1920, 1080)])
    : super(
        VideoPlayerValue(
          duration: const Duration(minutes: 5),
          size: size,
          isInitialized: true,
        ),
      );
  static const surfaceKey = Key('surface');
  final seeks = <Duration>[];

  @override
  Widget surface() => const ColoredBox(key: surfaceKey, color: Colors.blue);
  @override
  Future<void> play() async => value = value.copyWith(isPlaying: true);
  @override
  Future<void> pause() async => value = value.copyWith(isPlaying: false);
  @override
  Future<void> seekTo(Duration position) async {
    seeks.add(position);
    value = value.copyWith(position: position);
  }

  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> close() async => dispose();
}

class _Runner extends TaskRunner {
  final queued = <MediaTask>[];

  @override
  List<TaskState> build() => const [];

  @override
  Future<void> enqueue(MediaTask task) async => queued.add(task);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const photos = MethodChannel('com.fluttercandies/photo_manager');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final api = _Api();
  late File clip;

  setUpAll(() async {
    DarkLib.initMock(api: api);
    await DarkLibCore.ensureReady();
    clip = File('${Directory.systemTemp.createTempSync('vid48-').path}/v.mp4')
      ..writeAsBytesSync([0]);
  });

  setUp(() {
    messenger.setMockMethodCallHandler(photos, (call) async {
      final id = (call.arguments as Map?)?['id'];
      return switch (call.method) {
        'fetchEntityProperties' => {
          'id': id,
          'type': 2,
          'width': 1920,
          'height': 1080,
          'duration': 11525,
        },
        'getFullFile' => clip.path,
        'getTitleAsync' => 'v.mp4',
        _ => null,
      };
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(photos, null));

  Future<_Runner> openAndTrim(
    WidgetTester tester, {
    required bool lossless,
    bool tooLong = true,
  }) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    api.lossless = lossless;
    api.tooLong = tooLong;
    final runner = _Runner();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [taskRunnerProvider.overrideWith(() => runner)],
        child: MaterialApp(
          theme: AppTheme.light,
          locale: const Locale('ar'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const VideoEditorScreen(
            assetId: 'v',
            initialTool: VideoEditorTool.trim,
          ),
        ),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    tester
        .widget<VideoTrimControls>(find.byType(VideoTrimControls))
        .onChanged(60, 120, 60);
    await tester.pump();
    return runner;
  }

  // UI-73. 4:3 fills the whole preview, so rounded corners would show on it.
  for (final size in const [Size(576, 1024), Size(1440, 1080)]) {
    for (final screen in ['editor', 'music']) {
      testWidgets('$screen: ${size.width.toInt()}×${size.height.toInt()} keeps '
          'its corners, under a timeline as wide as the preview', (
        tester,
      ) async {
        VideoPlayback.debugOpen = (_) async => _Playback(size);
        addTearDown(() => VideoPlayback.debugOpen = null);
        if (screen == 'editor') {
          await openAndTrim(tester, lossless: true);
        } else {
          tester.view.physicalSize = const Size(1080, 2000);
          tester.view.devicePixelRatio = 2;
          addTearDown(tester.view.reset);
          await tester.pumpWidget(
            ProviderScope(
              child: MaterialApp(
                theme: AppTheme.light,
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                home: const SeparateAudioScreen(assetId: 'v'),
              ),
            ),
          );
        }
        final video = find.byKey(_Playback.surfaceKey);
        await pumpUntil(tester, () => video.evaluate().isNotEmpty);

        expect(
          tester.getSize(find.byType(VideoPlaybackBar)).width,
          540 - 2 * AppSpacing.md,
        );
        expect(
          find.ancestor(of: video, matching: find.byType(ClipRRect)),
          findsNothing,
        );
        await tester.pump(const Duration(seconds: 3));
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }

  testWidgets('the crop canvas plays the video and follows the trim', (
    tester,
  ) async {
    final playback = _Playback();
    VideoPlayback.debugOpen = (_) async => playback;
    addTearDown(() => VideoPlayback.debugOpen = null);
    await openAndTrim(tester, lossless: true);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.tap(find.byIcon(Icons.crop_rounded));
    await tester.pump();
    final canvas = find.byType(CropCanvas);
    // The player itself is what is cropped, not a still of the first frame.
    expect(
      find.descendant(of: canvas, matching: find.byKey(_Playback.surfaceKey)),
      findsOneWidget,
    );
    expect(playback.seeks.last, const Duration(seconds: 60));
    final trim = tester.widget<VideoTrimControls>(
      find.byType(VideoTrimControls),
    );
    trim.onChanged(65, 120, 65);
    await tester.pump();
    await tester.pump();
    expect(playback.seeks.last, const Duration(seconds: 65));

    final play = find.widgetWithIcon(IconButton, Icons.play_arrow_rounded);
    expect(
      tester.getRect(play).top,
      greaterThanOrEqualTo(tester.getRect(canvas).bottom),
      reason: 'under the canvas, clear of its handles',
    );
    await tester.tap(play);
    await tester.pump();
    expect(playback.value.isPlaying, isTrue);

    // Two fingers bring the video closer under the crop frame.
    Size size() => tester.getSize(find.byKey(_Playback.surfaceKey));
    Rect drawn() => tester.getRect(find.byKey(_Playback.surfaceKey));
    final before = drawn().width;
    final center = tester.getCenter(canvas);
    final a = await tester.startGesture(center - const Offset(30, 0));
    final b = await tester.startGesture(center + const Offset(30, 0));
    for (var i = 0; i < 6; i++) {
      await a.moveBy(const Offset(-10, 0));
      await b.moveBy(const Offset(10, 0));
      await tester.pump();
    }
    await a.up();
    await b.up();
    expect(drawn().width, greaterThan(before * 1.5));
    expect(size().width, closeTo(before, 1), reason: 'zoomed, not laid out');
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('past the limit, the trim says so and queues nothing', (
    tester,
  ) async {
    final runner = await openAndTrim(tester, lossless: false);
    await tester.tap(
      find.descendant(
        of: find.byType(HaynModalAppBar),
        matching: find.text('حفظ'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('لا يمكن تنفيذ العملية بدون إعادة ترميز'), findsOneWidget);
    expect(
      find.text('من جدك انت جايب فديو مدته \u20663:12:05\u2069 على جوال!؟'),
      findsOneWidget,
    );
    expect(runner.queued, isEmpty);
    await tester.tap(find.text('إغلاق'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('within it, the trim is queued', (tester) async {
    final runner = await openAndTrim(tester, lossless: true);
    await tester.tap(
      find.descendant(
        of: find.byType(HaynModalAppBar),
        matching: find.text('حفظ'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(runner.queued, hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10)); // the queued snack
  });

  // VID-50: a file the editor cannot rewrite (an unknown sample table box,
  // an edit list of another shape) offers the trim re-encoded.
  for (final go in [false, true]) {
    testWidgets(
      'a file it cannot rewrite: ${go ? 'continue re-encodes' : 'close queues nothing'}',
      (tester) async {
        final runner = await openAndTrim(
          tester,
          lossless: false,
          tooLong: false,
        );
        await tester.tap(
          find.descendant(
            of: find.byType(HaynModalAppBar),
            matching: find.text('حفظ'),
          ),
        );
        await tester.pump(const Duration(milliseconds: 400));
        expect(
          find.text('لا يمكن تنفيذ العملية بدون إعادة ترميز'),
          findsOneWidget,
        );
        expect(find.textContaining('من جدك'), findsNothing);
        await tester.tap(find.text(go ? 'متابعة' : 'إغلاق'));
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(Dialog), findsNothing);
        if (!go) {
          expect(runner.queued, isEmpty);
          return;
        }
        expect(runner.queued, hasLength(1));
        final task = runner.queued.single as VideoCompressTask;
        expect(task.type, TaskType.trim);
        expect(task.selection.crop, isNull);
        expect(task.selection.trim, isNotNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 10)); // the queued snack
      },
    );
  }

  // VID-59: the advanced setting chooses the model of the editor's upscale.
  for (final photoModel in [false, true]) {
    testWidgets('upscaling with the photo model $photoModel', (tester) async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({
        'allow_large_video_upscale': true, // the clip is 1080p
      });
      final runner = _Runner();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            taskRunnerProvider.overrideWith(() => runner),
            advancedSettingsProvider.overrideWith(
              () => AdvancedSettingsNotifier(
                initial: AdvancedSettings(photoModelVideo: photoModel),
              ),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('ar'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const VideoEditorScreen(
              assetId: 'v',
              initialTool: VideoEditorTool.upscale,
            ),
          ),
        ),
      );
      final compare = find.descendant(
        of: find.byType(HaynModalAppBar),
        matching: find.text('مقارنة الفيديو'),
      );
      await pumpUntil(tester, () => compare.evaluate().isNotEmpty);
      await pumpUntil(tester, () {
        if (runner.queued.isEmpty) {
          tester
              .widget<HaynModalAppBar>(find.byType(HaynModalAppBar))
              .onDone
              ?.call();
        }
        return runner.queued.isNotEmpty;
      });
      final task = runner.queued.single as VideoCompressTask;
      expect((task.isUpscale, task.photoModel), (true, photoModel));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 10));
    });
  }
}

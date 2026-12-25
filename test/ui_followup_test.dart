import 'dart:io';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/router/app_router.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/diagnostics/media_diagnostics.dart';
import 'package:hayn/core/isolates/media_task.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/features/about/presentation/about_screen.dart';
import 'package:hayn/features/audio/data/music_removal_task.dart';
import 'package:hayn/features/audio/data/native_music_remover.dart';
import 'package:hayn/features/audio/presentation/separate_audio_result_screen.dart';
import 'package:hayn/features/audio/presentation/separate_audio_screen.dart';
import 'package:hayn/features/image_ops/domain/compress_edit_spec.dart';
import 'package:hayn/features/image_ops/presentation/compress_screen.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:hayn/features/onboarding/presentation/onboarding_screen.dart';
import 'package:hayn/features/settings/presentation/settings_screen.dart';
import 'package:hayn/features/settings/providers/advanced_preferences.dart';
import 'package:hayn/features/library/presentation/providers/asset_entity_cache.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:hayn/features/library/presentation/widgets/selection_toolbar.dart';
import 'package:hayn/features/onboarding/providers/onboarding_provider.dart';
import 'package:hayn/features/tasks/presentation/tasks_screen.dart';
import 'package:hayn/features/trash/providers/trash_provider.dart';
import 'package:hayn/features/library/presentation/widgets/asset_filmstrip.dart';
import 'package:hayn/features/video_ops/data/remove_audio_task.dart';
import 'package:hayn/features/video_ops/data/video_batch.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/features/video_ops/data/video_selection.dart';
import 'package:hayn/features/video_ops/presentation/video_batch_screen.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;
import 'package:hayn/shared/widgets/app_bars.dart';
import 'package:hayn/shared/widgets/buttons.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Library extends LibraryNotifier {
  _Library(this.initial);
  final LibraryState initial;

  @override
  LibraryState build() => initial;

  @override
  Future<void> init() async {}

  @override
  Future<void> loadMore() async {}

  void publish(List<LibraryEntry> entries) =>
      state = state.copyWith(entries: entries);

  int refreshes = 0;

  @override
  Future<void> refresh() async => refreshes++;

  @override
  Future<void> removeAssets(Set<String> ids) async {
    publish(state.entries.where((entry) => !ids.contains(entry.id)).toList());
  }
}

class _Trash extends TrashNotifier {
  @override
  List<TrashItem> build() => [];
}

/// Each video's facts as DarkVid would read them; [compressed] are already
/// at or under the medium bit rate.
class _Estimator implements VideoBatchEstimator {
  _Estimator({this.compressed = const {}, this.encoders = true});
  final Set<String> compressed;

  /// False: no hardware encoder (the simulator), so DarkVid plans nothing.
  final bool encoders;
  static const _sizes = {'a': (1920, 1080), 'b': (1280, 720), 'c': (640, 480)};

  @override
  Future<VideoBatchEstimate?> estimate(String assetId) async {
    if (assetId == 'broken') return null;
    final (w, h) = _sizes[assetId] ?? (100, 100);
    return (
      width: w,
      height: h,
      duration: const Duration(seconds: 30),
      fps: 30.0,
      bytes: 100 << 20,
      outcomes: {
        if (encoders)
          rust.VideoCodec.hevc: [
            for (final mb in [60, 40, 20])
              (
                bytes: mb << 20,
                alreadyCompressed: compressed.contains(assetId) && mb <= 40,
              ),
          ],
      },
    );
  }
}

class _Tasks extends TaskRunner {
  _Tasks(this.initial);
  final List<TaskState> initial;
  final enqueued = <MediaTask>[];

  @override
  List<TaskState> build() => initial;

  @override
  Future<void> enqueue(MediaTask task) async => enqueued.add(task);
}

/// A comparison ready to save, held until the history is cleared.
class _Review extends VideoCompressTask {
  _Review() : super.crop(assetId: 'a', selection: const VideoSelection());

  @override
  VideoReviewFiles? get review => (
    original: File('/missing/a.mp4'),
    output: File('/missing/b.mp4'),
    start: Duration.zero,
    crop: null,
    mismatch: null,
  );
}

void main() {
  const photoChannel = MethodChannel('com.fluttercandies/photo_manager');
  const editorChannel = MethodChannel('hayn/metadata');
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      photoChannel,
      (_) async => null,
    );
  });

  tearDown(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(photoChannel, null);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      editorChannel,
      null,
    );
    AssetEntityCache.clear();
  });

  ProviderContainer container(
    _Library library,
    _Tasks tasks, {
    VideoBatchEstimator? estimator,
    AdvancedSettings advanced = const AdvancedSettings(),
  }) => ProviderContainer(
    overrides: [
      libraryProvider.overrideWith(() => library),
      taskRunnerProvider.overrideWith(() => tasks),
      advancedSettingsProvider.overrideWith(
        () => AdvancedSettingsNotifier(initial: advanced),
      ),
      videoBatchEstimatorProvider.overrideWithValue(
        estimator ?? _Estimator(compressed: {'c'}),
      ),
      trashProvider.overrideWith(_Trash.new),
      onboardingCompletedProvider.overrideWith(
        () => OnboardingNotifier(initial: true),
      ),
    ],
  );

  Future<void> prepare(
    WidgetTester tester,
    ProviderContainer state, {
    Widget? home,
    Locale locale = const Locale('ar'),
    double textScale = 1,
    bool firstFrameOnly = false,
  }) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: state,
        child: home != null
            ? MaterialApp(
                theme: AppTheme.light,
                locale: locale,
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(textScaler: TextScaler.linear(textScale)),
                  child: child!,
                ),
                supportedLocales: AppLocalizations.supportedLocales,
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                home: home,
              )
            : MaterialApp.router(
                theme: AppTheme.light,
                locale: const Locale('ar'),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(textScaler: TextScaler.linear(textScale)),
                  child: child!,
                ),
                supportedLocales: AppLocalizations.supportedLocales,
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                routerConfig: state.read(appRouterProvider),
              ),
      ),
    );
    if (firstFrameOnly) return;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  for (final type in [AssetType.image, AssetType.video]) {
    testWidgets(
      'gallery notification and a declined delete keep the current ${type.name}',
      (tester) async {
        final reply = Completer<String>();
        binding.defaultBinaryMessenger.setMockMethodCallHandler(
          editorChannel,
          (call) async => call.method == 'deleteAssets' ? reply.future : null,
        );
        final first = LibraryEntry(id: 'first', type: type);
        final middle = LibraryEntry(id: 'middle', type: type);
        final last = LibraryEntry(id: 'last', type: type);
        final library = _Library(LibraryState(entries: [first, middle, last]));
        final state = container(library, _Tasks([]));
        addTearDown(state.dispose);
        await prepare(
          tester,
          state,
          home: const AssetDetailScreen(assetId: 'middle'),
        );

        final pager = tester
            .widget<PageView>(find.byType(PageView))
            .controller!;
        final l = AppLocalizations.of(
          tester.element(find.byType(AssetDetailScreen)),
        );
        await tester.tap(find.byType(PopupMenuButton<int>));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.text(l.commonDelete));
        await tester.pump();
        library.publish([middle, last]);
        await tester.pump();
        expect(pager.page, 1);
        expect(
          tester.widget<PageView>(find.byType(PageView)).physics,
          isA<NeverScrollableScrollPhysics>(),
        );

        reply.complete('denied');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(pager.page, 0);
        expect(library.state.entries.map((entry) => entry.id), [
          'middle',
          'last',
        ]);
      },
    );

    testWidgets(
      'confirmed ${type.name} delete fades first and selects the original next asset',
      (tester) async {
        final reply = Completer<String>();
        binding.defaultBinaryMessenger.setMockMethodCallHandler(
          editorChannel,
          (call) async => call.method == 'deleteAssets' ? reply.future : null,
        );
        final entries = [
          'first',
          'middle',
          'last',
          'extra',
        ].map((id) => LibraryEntry(id: id, type: type)).toList();
        final library = _Library(LibraryState(entries: entries));
        final state = container(library, _Tasks([]));
        addTearDown(state.dispose);
        await prepare(
          tester,
          state,
          home: const AssetDetailScreen(assetId: 'middle'),
        );

        final pager = tester
            .widget<PageView>(find.byType(PageView))
            .controller!;
        final l = AppLocalizations.of(
          tester.element(find.byType(AssetDetailScreen)),
        );
        await tester.tap(find.byType(PopupMenuButton<int>));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.text(l.commonDelete));
        await tester.pump();
        library.publish([entries[0], entries[2], entries[3]]);
        await tester.pump();
        expect(pager.page, 1);
        expect(
          find.descendant(
            of: find.byType(PageView),
            matching: find.byWidgetPredicate(
              (w) => w is AnimatedScale && w.scale < 1,
            ),
          ),
          findsNothing,
        );

        reply.complete('ok');
        await tester.pump();
        expect(
          find.descendant(
            of: find.byType(PageView),
            matching: find.byWidgetPredicate(
              (w) => w is AnimatedScale && w.scale < 1,
            ),
          ),
          findsOneWidget,
        );
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));
        expect(pager.page, 1);
        expect(library.state.entries[pager.page!.round()].id, 'last');
        await tester.pump(const Duration(seconds: 4));
      },
    );
  }

  testWidgets('a running task shows its time left only when it has one', (
    tester,
  ) async {
    TaskState running(String id, Duration? remaining) => TaskState(
      task: RemoveAudioTask(assetId: id),
      status: TaskStatus.running,
      enqueuedAt: DateTime(2026),
      progress: TaskProgress(
        progress: .4,
        phase: 'encode',
        estimatedRemaining: remaining,
      ),
    );
    final state = container(
      _Library(const LibraryState()),
      _Tasks([
        running('timed', const Duration(milliseconds: 12300)),
        running('untimed', null),
      ]),
    );
    // 320 points wide at 200% text: the line, the filter and the tab bar fit
    // (UI-48, UI-49); tall enough to build both cards.
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 1100);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(state.dispose);
    await prepare(tester, state, textScale: 2);
    await tester.tap(find.byIcon(Icons.task_alt_outlined));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    // At 200% the cards are tall: count the one below the fold too.
    expect(
      find.byType(LinearProgressIndicator, skipOffstage: false),
      findsNWidgets(2),
    );
    expect(find.text('الوقت المتبقي نحو 13 ث'), findsOneWidget);
    expect(
      find.textContaining('الوقت المتبقي', skipOffstage: false),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('middle tab clears finished history and leaves ongoing tasks', (
    tester,
  ) async {
    final runner = _Tasks([
      for (final status in TaskStatus.values)
        TaskState(
          task: RemoveAudioTask(assetId: status.name),
          status: status,
          enqueuedAt: DateTime(2026),
        ),
    ]);
    final state = container(_Library(const LibraryState()), runner);
    addTearDown(state.dispose);
    await prepare(tester, state);
    expect(find.byIcon(Icons.task_alt_rounded), findsNothing);
    await tester.tap(find.byIcon(Icons.task_alt_outlined));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(TasksScreen), findsOneWidget);
    await tester.tap(find.text('مسح السجل'));
    await tester.pump();
    // A paused batch is not finished: it stays to be resumed (docs/36).
    expect(state.read(taskRunnerProvider).map((entry) => entry.status), [
      TaskStatus.pending,
      TaskStatus.running,
      TaskStatus.paused,
    ]);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'music removal has one start action and no guessed ETA at 200% text',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 568);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final state = container(_Library(const LibraryState()), _Tasks([]));
      addTearDown(state.dispose);
      await prepare(
        tester,
        state,
        textScale: 2,
        home: const SeparateAudioScreen(
          audioFile: PickedAudioFile(path: '/music.m4a', name: 'music.m4a'),
        ),
      );
      expect(find.byType(Slider), findsNothing);
      expect(find.textContaining('الوقت المتوقع'), findsNothing);
      final l = AppLocalizations.of(
        tester.element(find.byType(SeparateAudioScreen)),
      );
      expect(
        find.widgetWithText(HaynPrimaryButton, l.audioStartSeparation),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  for (final lang in ['ar', 'en']) {
    testWidgets('connection copy stays in onboarding ($lang)', (tester) async {
      final state = container(_Library(const LibraryState()), _Tasks([]));
      addTearDown(state.dispose);
      final locale = Locale(lang);
      final offline = RegExp(
        r'\b(offline|no network|no internet|without internet)\b|إنترنت|لا اتصال',
        caseSensitive: false,
      );
      // About carries the user's own statement (2026-12-13), offline
      // included; Settings stays free of connection copy.
      await prepare(
        tester,
        state,
        home: const SettingsScreen(),
        locale: locale,
      );
      await tester.pump(const Duration(seconds: 1));
      expect(find.textContaining(offline), findsNothing);
      await prepare(
        tester,
        state,
        home: const OnboardingScreen(),
        locale: locale,
      );
      final pages = tester.widget<PageView>(find.byType(PageView)).controller!;
      pages.jumpToPage(1);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final l = AppLocalizations.of(
        tester.element(find.byType(OnboardingScreen)),
      );
      expect(find.text(l.onboardingPrivacyTitle), findsOneWidget);
      expect(find.text(l.onboardingPrivacyMessage), findsOneWidget);
    });

    testWidgets('permission page has one continue button ($lang)', (
      tester,
    ) async {
      final state = container(_Library(const LibraryState()), _Tasks([]));
      addTearDown(state.dispose);
      await prepare(
        tester,
        state,
        home: const OnboardingScreen(),
        locale: Locale(lang),
      );
      final pages = tester.widget<PageView>(find.byType(PageView)).controller!;
      pages.jumpToPage(2);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final l = AppLocalizations.of(
        tester.element(find.byType(OnboardingScreen)),
      );
      expect(find.byType(HaynPlainButton), findsNothing);
      expect(
        find.widgetWithText(HaynPrimaryButton, l.onboardingContinue),
        findsOneWidget,
      );
    });

    testWidgets('about links the privacy policy ($lang)', (tester) async {
      final state = container(_Library(const LibraryState()), _Tasks([]));
      addTearDown(state.dispose);
      await prepare(
        tester,
        state,
        home: const AboutScreen(),
        locale: Locale(lang),
      );
      await tester.pump(const Duration(seconds: 1));
      final l = AppLocalizations.of(tester.element(find.byType(AboutScreen)));
      expect(find.text(l.aboutPrivacyPolicy), findsOneWidget);
      expect(
        AboutScreen.privacyUrl(Locale(lang)),
        endsWith('/PRIVACY/PRIVACY.$lang.md'),
      );
      // Plain builds pass no BUILD_TAG: the version line must not say "dev".
      expect(find.textContaining('· build'), findsNothing);
    });
  }

  for (final selection in [false, true]) {
    testWidgets(
      'remove sound confirm and cancel from ${selection ? 'selection' : 'viewer'}',
      (tester) async {
        const id = 'video';
        const entry = LibraryEntry(id: id, type: AssetType.video);
        final library = _Library(LibraryState(entries: [entry]));
        final runner = _Tasks([]);
        final state = container(library, runner);
        addTearDown(state.dispose);
        await prepare(
          tester,
          state,
          home: selection ? null : const AssetDetailScreen(assetId: id),
        );
        if (selection) {
          library.enterSelectionMode();
          library.toggleSelection(id, AssetType.video);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(find.byType(SelectionToolbar), findsOneWidget);
        }
        final l = AppLocalizations.of(
          tester.element(
            find.byType(selection ? SelectionToolbar : AssetDetailScreen),
          ),
        );
        final remove = find.text(l.toolRemoveAudio);
        Future<void> openMore() async {
          // The viewer's bar keeps three video tools; the sound is in "more".
          if (selection) return;
          if (remove.evaluate().isNotEmpty) return;
          await tester.tap(find.text(l.selectionMore));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
        }

        await openMore();
        await tester.tap(remove);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text(l.removeAudioConfirmMessage), findsOneWidget);
        await tester.tap(
          find.descendant(
            of: find.byType(Dialog),
            matching: find.text(l.commonCancel),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(runner.enqueued, isEmpty);

        await openMore();
        await tester.tap(remove);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text(l.removeAudioConfirmAction));
        await tester.pump();
        expect(
          runner.enqueued.single,
          isA<RemoveAudioTask>().having((task) => task.assetId, 'assetId', id),
        );
        await tester.pump(const Duration(seconds: 4));
      },
    );
  }

  for (final selection in [false, true]) {
    testWidgets(
      'more opens a row of tools in the ${selection ? 'selection' : 'viewer'} bar',
      (tester) async {
        final entries = selection
            ? const [
                LibraryEntry(id: 'a', type: AssetType.image),
                LibraryEntry(id: 'b', type: AssetType.image),
              ]
            : const [LibraryEntry(id: 'video', type: AssetType.video)];
        final library = _Library(LibraryState(entries: entries));
        final state = container(library, _Tasks([]));
        addTearDown(state.dispose);
        await prepare(
          tester,
          state,
          home: selection ? null : const AssetDetailScreen(assetId: 'video'),
        );
        if (selection) {
          library.enterSelectionMode();
          library.toggleSelection('a', AssetType.image);
          library.toggleSelection('b', AssetType.image);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
        }
        final l = AppLocalizations.of(
          tester.element(
            find.byType(selection ? SelectionToolbar : AssetDetailScreen),
          ),
        );
        final tools = selection
            ? [l.actionShare, l.commonDelete]
            : [
                l.toolRemoveAudio,
                l.stillExtract,
                l.toolAnimateFromVideo,
                l.toolSeparateMusic,
              ];
        for (final tool in tools) {
          expect(find.text(tool), findsNothing);
        }
        // Four cells: three tools and "more" (UI-45).
        for (final tool
            in selection
                ? [
                    l.selectionCompress,
                    l.selectionStripMetadata,
                    l.toolAnimateFromPhotos,
                  ]
                : [l.toolTrim, l.toolCropVideo, l.toolCompressVideo]) {
          expect(find.text(tool), findsOneWidget);
        }
        final more = find.text(l.selectionMore);
        final barAt = tester.getRect(more);
        await tester.tap(more);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        for (final tool in tools) {
          expect(find.text(tool), findsOneWidget);
          // Laid over what is above the bar.
          expect(tester.getRect(find.text(tool)).bottom, lessThan(barAt.top));
        }
        if (!selection) {
          // Spread over the whole width, not packed to one side (UI-45).
          final width = tester.getSize(find.byType(AssetDetailScreen)).width;
          final xs = [for (final t in tools) tester.getCenter(find.text(t)).dx];
          expect(xs.reduce((a, b) => a < b ? a : b), lessThan(width * .2));
          expect(xs.reduce((a, b) => a > b ? a : b), greaterThan(width * .8));
        }
        // The bar stays where it was, and no sheet of buttons opens.
        expect(tester.getRect(more), barAt);
        expect(find.byType(BottomSheet), findsNothing);
        expect(find.byType(HaynPrimaryButton), findsNothing);

        await tester.tap(more);
        await tester.pump();
        // It leaves with a motion, not at once.
        expect(find.text(tools.first), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 300));
        for (final tool in tools) {
          expect(find.text(tool), findsNothing);
        }
        await tester.pump(const Duration(seconds: 4));
      },
    );
  }

  testWidgets('one selected photo has its four tools on the bar (UI-45)', (
    tester,
  ) async {
    // Animating needs two photos: with one, share and delete fill the bar's
    // last cells and there is no "more".
    final library = _Library(
      const LibraryState(
        entries: [LibraryEntry(id: 'a', type: AssetType.image)],
      ),
    );
    final state = container(library, _Tasks([]));
    addTearDown(state.dispose);
    await prepare(tester, state);
    library.enterSelectionMode();
    library.toggleSelection('a', AssetType.image);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final l = AppLocalizations.of(
      tester.element(find.byType(SelectionToolbar)),
    );
    for (final tool in [
      l.selectionCompress,
      l.selectionStripMetadata,
      l.actionShare,
      l.commonDelete,
    ]) {
      expect(find.text(tool), findsOneWidget);
    }
    expect(find.text(l.selectionMore), findsNothing);
    await tester.pump(const Duration(seconds: 4));
  });

  for (final (megapixels, dimmed) in [(30, true), (12, false)]) {
    testWidgets('upscale is ${dimmed ? 'grey' : 'available'} for a '
        '$megapixels MP photo', (tester) async {
      final (w, h) = dimmed ? (6000, 5000) : (4000, 3000);
      AssetEntityCache.put(
        'photo',
        AssetEntity(id: 'photo', typeInt: 1, width: w, height: h),
      );
      final library = _Library(
        const LibraryState(
          entries: [LibraryEntry(id: 'photo', type: AssetType.image)],
        ),
      );
      final state = container(library, _Tasks([]));
      addTearDown(state.dispose);
      await prepare(
        tester,
        state,
        home: const AssetDetailScreen(assetId: 'photo'),
      );
      final l = AppLocalizations.of(
        tester.element(find.byType(AssetDetailScreen)),
      );
      await tester.pump(const Duration(milliseconds: 300));
      // A photo's four tools fit the bar's four cells: no "more" (UI-45).
      expect(find.text(l.selectionMore), findsNothing);
      for (final tool in [
        l.toolCompress,
        l.toolCrop,
        l.toolStripMetadata,
        l.toolUpscale,
      ]) {
        expect(find.text(tool), findsOneWidget);
      }
      final upscale = find.text(l.toolUpscale);
      expect(
        tester.widget<Text>(upscale).style!.color,
        dimmed ? Colors.white38 : Colors.white,
      );
      if (dimmed) {
        await tester.tap(upscale);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text(l.upscaleLimit), findsOneWidget);
        expect(find.byType(AssetDetailScreen), findsOneWidget);
      }
      await tester.pump(const Duration(seconds: 4));
    });
  }

  testWidgets('the bar keeps the last tools until the next photo is read '
      '(UI-45)', (tester) async {
    // The bar never shows a photo's tools half known: it stays on the video
    // it came from, ignores taps, and changes once the photo is read.
    AssetEntityCache.put(
      'video',
      AssetEntity(id: 'video', typeInt: 2, width: 1920, height: 1080),
    );
    final read = Completer<void>();
    const photoManager = MethodChannel('com.fluttercandies/photo_manager');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(photoManager, (_) async {
      await read.future;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(photoManager, null));
    int late() => MediaDiagnostics.recent
        .where((e) => e.code == MediaDiagnosticCode.toolsLate)
        .length;
    final lateBefore = late();
    final library = _Library(
      const LibraryState(
        entries: [
          LibraryEntry(id: 'video', type: AssetType.video),
          LibraryEntry(id: 'photo', type: AssetType.image),
        ],
      ),
    );
    final state = container(library, _Tasks([]));
    addTearDown(state.dispose);
    await prepare(
      tester,
      state,
      home: const AssetDetailScreen(assetId: 'video'),
    );
    final l = AppLocalizations.of(
      tester.element(find.byType(AssetDetailScreen)),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text(l.toolCropVideo), findsOneWidget);

    tester.widget<PageView>(find.byType(PageView)).controller!.jumpToPage(1);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    // Still the video's bar, and its tools do nothing for the photo.
    expect(find.text(l.toolCropVideo), findsOneWidget);
    expect(find.text(l.toolStripMetadata), findsNothing);
    await tester.tap(find.text(l.toolCropVideo));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(AssetDetailScreen), findsOneWidget);
    expect(late(), lateBefore);

    // Past the deadline the wait is a fault, recorded internally.
    await tester.pump(const Duration(milliseconds: 400));
    expect(late(), lateBefore + 1);

    read.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    // One change, straight to the photo's four tools.
    expect(find.text(l.toolCropVideo), findsNothing);
    for (final tool in [
      l.toolCompress,
      l.toolCrop,
      l.toolStripMetadata,
      l.toolUpscale,
    ]) {
      expect(find.text(tool), findsOneWidget);
    }
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('pulling past the top of the library refreshes it', (
    tester,
  ) async {
    final library = _Library(
      const LibraryState(
        entries: [LibraryEntry(id: 'a', type: AssetType.image)],
      ),
    );
    final state = container(library, _Tasks([]));
    addTearDown(state.dispose);
    await prepare(tester, state);
    await tester.pump(const Duration(milliseconds: 400));
    expect(library.refreshes, 0);
    await tester.fling(
      find.byType(CustomScrollView).first,
      const Offset(0, 400),
      1000,
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(RefreshProgressIndicator), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(library.refreshes, 1);
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets(
    'UI-16: SeparateAudioScreen stops loading and shows error for missing video',
    (tester) async {
      final state = container(_Library(const LibraryState()), _Tasks([]));
      addTearDown(state.dispose);
      await prepare(
        tester,
        state,
        home: const SeparateAudioScreen(assetId: 'missing-video'),
      );
      await tester.pump();
      final l = AppLocalizations.of(
        tester.element(find.byType(SeparateAudioScreen)),
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text(l.videoPlaybackReadFailed), findsOneWidget);
      expect(find.byType(HaynDetailAppBar), findsOneWidget);
    },
  );

  for (final upscale in [true, false]) {
    testWidgets(
      'UI-16: CompressScreen stops loading and shows source read error (${upscale ? 'upscale' : 'compress'})',
      (tester) async {
        tester.view.devicePixelRatio = 2.0;
        tester.view.physicalSize = const Size(1080, 2340);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final state = container(_Library(const LibraryState()), _Tasks([]));
        addTearDown(state.dispose);
        await prepare(
          tester,
          state,
          home: CompressScreen(
            assetIds: const ['missing-img'],
            edit: upscale ? const UpscaleCompressEdit() : null,
          ),
        );
        await tester.pump();
        final l = AppLocalizations.of(
          tester.element(find.byType(CompressScreen)),
        );
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text(l.upscaleReadFailed), findsWidgets);
        expect(find.text(l.compressPreviewFailed), findsNothing);
        final appBar = tester.widget<HaynModalAppBar>(
          find.byType(HaynModalAppBar),
        );
        expect(appBar.onDone, isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  }

  testWidgets(
    'UI-17: SeparateAudioResultScreen stops spinning and keeps Save usable on preview failure',
    (tester) async {
      final state = container(_Library(const LibraryState()), _Tasks([]));
      addTearDown(state.dispose);
      await prepare(
        tester,
        state,
        home: const SeparateAudioResultScreen(
          result: MusicRemovalResult(
            isVideo: true,
            originalPath: '/missing/orig.mp4',
            cleanAudioPath: '/missing/clean.m4a',
            outputPath: '/missing/out.mp4',
            displayName: 'missing.mp4',
            strength: 1.0,
            elapsedMs: 100,
            accelerator: 'test',
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      final l = AppLocalizations.of(
        tester.element(find.byType(SeparateAudioResultScreen)),
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text(l.videoPlaybackDecodeFailed), findsOneWidget);
      final saveButton = tester.widget<HaynPrimaryButton>(
        find.widgetWithText(HaynPrimaryButton, l.commonSave),
      );
      final discardButton = tester.widget<HaynSecondaryButton>(
        find.widgetWithText(HaynSecondaryButton, l.audioDiscardRedo),
      );
      expect(saveButton.onPressed, isNotNull);
      expect(discardButton.onPressed, isNotNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets('leaving an unsaved result asks first (AUD-50)', (tester) async {
    final state = container(_Library(const LibraryState()), _Tasks([]));
    addTearDown(state.dispose);
    await prepare(tester, state, home: const Text('before'));
    tester
        .state<NavigatorState>(find.byType(Navigator).first)
        .push(
          MaterialPageRoute<void>(
            builder: (_) => const SeparateAudioResultScreen(
              result: MusicRemovalResult(
                isVideo: true,
                originalPath: '/missing/orig.mp4',
                cleanAudioPath: '/missing/clean.m4a',
                outputPath: '/missing/out.mp4',
                displayName: 'missing.mp4',
                strength: 1.0,
                elapsedMs: 100,
                accelerator: 'test',
              ),
            ),
          ),
        );
    await tester.pumpAndSettle();
    final screen = find.byType(SeparateAudioResultScreen);
    final l = AppLocalizations.of(tester.element(screen));

    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.text(l.discardChangesMessage), findsOneWidget);
    await tester.tap(find.text(l.commonCancel));
    await tester.pumpAndSettle();
    expect(screen, findsOneWidget);

    await tester.binding.handlePopRoute(); // Android's back
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.discardChanges).last);
    await tester.pumpAndSettle();
    expect(screen, findsNothing);
  });

  testWidgets('Clear history asks only over an unsaved video (AUD-50)', (
    tester,
  ) async {
    TaskState done(MediaTask task, [List<String> saved = const []]) =>
        TaskState(
          task: task,
          status: TaskStatus.completed,
          enqueuedAt: DateTime.now(),
          savedAssetIds: saved,
        );
    for (final (tasks, asks) in [
      ([done(_Review())], true),
      (
        [
          done(_Review(), ['copy']),
        ],
        false,
      ),
      (
        [
          done(RemoveAudioTask(assetId: 'a'), ['copy']),
        ],
        false,
      ),
    ]) {
      final state = container(_Library(const LibraryState()), _Tasks(tasks));
      await prepare(tester, state, home: const TasksScreen());
      final l = AppLocalizations.of(tester.element(find.byType(TasksScreen)));
      await tester.tap(find.text(l.tasksClearCompleted));
      await tester.pumpAndSettle();
      if (asks) {
        expect(find.text(l.discardChangesMessage), findsOneWidget);
        expect(state.read(taskRunnerProvider), hasLength(1));
        await tester.tap(find.text(l.tasksClearAll));
        await tester.pumpAndSettle();
      }
      expect(find.text(l.discardChangesMessage), findsNothing);
      expect(state.read(taskRunnerProvider), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    }
  });

  testWidgets(
    'UI-56: the result scrubber runs left to right in Arabic, like the viewer',
    (tester) async {
      final state = container(_Library(const LibraryState()), _Tasks([]));
      addTearDown(state.dispose);
      await prepare(
        tester,
        state,
        home: const SeparateAudioResultScreen(
          result: MusicRemovalResult(
            isVideo: true,
            originalPath: '/missing/orig.mp4',
            cleanAudioPath: '/missing/clean.m4a',
            outputPath: '/missing/out.mp4',
            displayName: 'missing.mp4',
            strength: 1.0,
            elapsedMs: 100,
            accelerator: 'test',
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      final screen = tester.element(find.byType(SeparateAudioResultScreen));
      expect(Directionality.of(screen), TextDirection.rtl);
      final slider = find.byType(Slider);
      expect(
        Directionality.of(tester.element(slider)),
        TextDirection.ltr,
        reason: 'time runs left to right, as in the viewer',
      );
      // Elapsed time on the left of the bar, total on the right.
      final times = find.text('0:00');
      expect(times, findsNWidgets(2));
      final bar = tester.getRect(slider);
      expect(tester.getRect(times.first).right, lessThanOrEqualTo(bar.left));
      expect(tester.getRect(times.last).left, greaterThanOrEqualTo(bar.right));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'several videos open the batch screen from the selection bar (VID-33)',
    (tester) async {
      final library = _Library(
        const LibraryState(
          entries: [
            LibraryEntry(id: 'a', type: AssetType.video),
            LibraryEntry(id: 'b', type: AssetType.video),
          ],
        ),
      );
      final state = container(library, _Tasks([]));
      addTearDown(state.dispose);
      await prepare(tester, state);
      library.enterSelectionMode();
      library.toggleSelection('a', AssetType.video);
      await tester.pump();
      final l = AppLocalizations.of(
        tester.element(find.byType(SelectionToolbar)),
      );
      expect(find.text(l.toolTrim), findsOneWidget, reason: 'one video');
      expect(find.text(l.toolSeparateMusic), findsNothing);

      library.toggleSelection('b', AssetType.video);
      await tester.pump();
      expect(find.text(l.toolTrim), findsNothing, reason: 'trim is per video');
      for (final tool in [
        l.selectionCompress,
        l.toolSeparateMusic,
        l.toolRemoveAudio,
      ]) {
        expect(find.text(tool), findsOneWidget);
      }
      await tester.tap(find.text(l.toolSeparateMusic));
      await tester.pumpAndSettle();
      final screen = tester.widget<VideoBatchScreen>(
        find.byType(VideoBatchScreen),
      );
      expect(screen.assetIds, ['a', 'b']);
      expect(screen.initialTool, VideoBatchTool.removeMusic);
      expect(find.byIcon(Icons.music_off_rounded), findsNWidgets(2));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'the batch screen keeps a music choice under a removed sound and runs one batch of videos (VID-33)',
    (tester) async {
      final library = _Library(const LibraryState());
      final tasks = _Tasks([]);
      final state = container(library, tasks);
      addTearDown(state.dispose);
      await prepare(tester, state);
      unawaited(
        state
            .read(appRouterProvider)
            .push(
              '/video-batch',
              extra: (ids: ['a', 'b', 'c'], tool: VideoBatchTool.compress),
            ),
      );
      await tester.pumpAndSettle();
      final l = AppLocalizations.of(
        tester.element(find.byType(VideoBatchScreen)),
      );
      final compress = find.byIcon(Icons.compress_rounded);
      final music = find.byIcon(Icons.music_off_rounded);
      final mute = find.byIcon(Icons.volume_off_rounded);
      expect(
        compress,
        findsNWidgets(3),
        reason: 'opened on compress, all chosen',
      );
      // c spends no more than «medium» already: told, and left as it is.
      expect(find.text(l.videoBatchAlreadyCompressed), findsOneWidget);
      expect(
        find.text('≈ 40.0MB'),
        findsNothing,
        reason: 'sizes use MB rounding',
      );
      expect(
        find.text('≈ 40MB'),
        findsNWidgets(2),
        reason: 'a and b at medium',
      );

      Future<void> tab(String label) async {
        await tester.tap(
          find.descendant(
            of: find.byWidgetPredicate(
              (w) => w.runtimeType.toString() == '_Tabs',
            ),
            matching: find.text(label),
          ),
        );
        await tester.pump();
      }

      await tab(l.toolSeparateMusic);
      await tester.tap(find.text('1920×1080'));
      await tester.pump();
      expect(music, findsOneWidget);

      await tab(l.toolRemoveAudio);
      await tester.tap(find.text('1920×1080'));
      await tester.pump();
      expect(mute, findsOneWidget);
      expect(music, findsNothing, reason: 'covered by the removed sound');

      await tester.tap(find.text('1920×1080'));
      await tester.pump();
      expect(mute, findsNothing);
      expect(music, findsOneWidget, reason: 'the music choice came back');

      await tester.tap(find.text(l.commonStart));
      await tester.pumpAndSettle();
      expect(find.byType(VideoBatchScreen), findsNothing);
      // One batch, resumable between videos (docs/36).
      final batch = tasks.enqueued.single as VideoBatchTask;
      expect(batch.batchIds, ['a', 'b'], reason: 'c has nothing to do');
      final job = videoChoiceTask(batch.choices[0])! as VideoJobTask;
      expect(job.assetId, 'a');
      expect(job.sound, VideoSoundEdit.removeMusic);
      expect(job.compress.codec, rust.VideoCodec.hevc);
      expect(job.compress.quality, rust.VideoQuality.medium);
      final plain = videoChoiceTask(batch.choices[1])! as VideoCompressTask;
      expect(plain.assetId, 'b');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('nothing left to compress leaves Start off (AUD-52)', (
    tester,
  ) async {
    final tasks = _Tasks([]);
    final state = container(_Library(const LibraryState()), tasks);
    addTearDown(state.dispose);
    await prepare(tester, state);
    unawaited(
      state
          .read(appRouterProvider)
          .push(
            '/video-batch',
            extra: (ids: ['c'], tool: VideoBatchTool.compress),
          ),
    );
    await tester.pumpAndSettle();
    final l = AppLocalizations.of(
      tester.element(find.byType(VideoBatchScreen)),
    );
    HaynPrimaryButton start() =>
        tester.widget(find.widgetWithText(HaynPrimaryButton, l.commonStart));
    expect(find.text(l.videoBatchAlreadyCompressed), findsOneWidget);
    expect(start().onPressed, isNull);

    // The estimator plans work for this video at high quality.
    await tester.tap(find.text(l.videoQualityHigh));
    await tester.pump();
    expect(start().onPressed, isNotNull);
    await tester.tap(find.text(l.commonStart));
    await tester.pumpAndSettle();
    expect(tasks.enqueued.single, isA<VideoCompressTask>());
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a video that cannot be read does not hold the totals (AUD-40)', (
    tester,
  ) async {
    for (final (ids, sized) in [
      (['a', 'broken'], true),
      (['broken'], false),
    ]) {
      final state = container(
        _Library(const LibraryState()),
        _Tasks([]),
        estimator: _Estimator(),
      );
      await prepare(
        tester,
        state,
        home: VideoBatchScreen(
          assetIds: ids,
          initialTool: VideoBatchTool.compress,
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.textContaining('≈'), sized ? findsWidgets : findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    }
  });

  test('batch choices become one batch of per-video tasks (VID-33)', () {
    final request = videoBatchRequest(
      rust.VideoCodec.avc,
      rust.VideoQuality.low,
    );
    final batch =
        videoBatchTask([
              (assetId: 'keep', compress: null, sound: VideoSoundEdit.keep),
              (assetId: 'mute', compress: null, sound: VideoSoundEdit.remove),
              (
                assetId: 'music',
                compress: null,
                sound: VideoSoundEdit.removeMusic,
              ),
              (assetId: 'small', compress: request, sound: VideoSoundEdit.keep),
              (
                assetId: 'both',
                compress: request,
                sound: VideoSoundEdit.remove,
              ),
            ])!
            as VideoBatchTask;
    final tasks = [for (final c in batch.choices) videoChoiceTask(c)!];
    expect(batch.batchIds, ['mute', 'music', 'small', 'both']);
    expect(tasks[0], isA<RemoveAudioTask>());
    expect(tasks[1], isA<MusicRemovalTask>());
    expect(tasks[2], isA<VideoCompressTask>());
    expect((tasks[3] as VideoJobTask).sound, VideoSoundEdit.remove);
    // A single video is its own task: Pause is for batches only.
    expect(
      videoBatchTask([
        (assetId: 'one', compress: request, sound: VideoSoundEdit.keep),
        (assetId: 'keep', compress: null, sound: VideoSoundEdit.keep),
      ]),
      isA<VideoCompressTask>(),
    );
  });

  testWidgets(
    'the batch screen player is the viewer without its two bars (VID-33)',
    (tester) async {
      final library = _Library(
        const LibraryState(
          entries: [
            LibraryEntry(id: 'a', type: AssetType.video),
            LibraryEntry(id: 'b', type: AssetType.video),
          ],
        ),
      );
      final state = container(library, _Tasks([]));
      addTearDown(state.dispose);
      await prepare(tester, state);
      unawaited(state.read(appRouterProvider).push('/asset/a?bare=video'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final l = AppLocalizations.of(
        tester.element(find.byType(AssetDetailScreen)),
      );
      expect(find.byType(AssetFilmstrip), findsNothing);
      expect(
        find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == '_DetailActionBar',
        ),
        findsNothing,
      );
      expect(find.text(l.toolTrim), findsNothing);
      expect(find.text(l.toolCompressVideo), findsNothing);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('no size is shown when no video could be planned (VID-33)', (
    tester,
  ) async {
    final state = container(
      _Library(const LibraryState()),
      _Tasks([]),
      estimator: _Estimator(encoders: false),
    );
    addTearDown(state.dispose);
    await prepare(tester, state);
    unawaited(
      state
          .read(appRouterProvider)
          .push(
            '/video-batch',
            extra: (ids: ['a', 'b'], tool: VideoBatchTool.compress),
          ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('≈'), findsNothing);
    expect(find.text('100MB'), findsNWidgets(2), reason: 'each source size');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the viewer bar follows the toolbar settings (SET-01)', (
    tester,
  ) async {
    AssetEntityCache.put(
      'video',
      AssetEntity(id: 'video', typeInt: 2, width: 1920, height: 1080),
    );
    final state = container(
      _Library(
        const LibraryState(
          entries: [LibraryEntry(id: 'video', type: AssetType.video)],
        ),
      ),
      _Tasks([]),
      advanced: const AdvancedSettings(
        barSlots: 5,
        tools: {
          ViewerKind.video: ViewerToolOrder(
            order: [
              ViewerTool.separateMusic,
              ViewerTool.trim,
              ViewerTool.cropVideo,
              ViewerTool.compressVideo,
              ViewerTool.removeAudio,
              ViewerTool.upscaleVideo,
              ViewerTool.still,
              ViewerTool.animate,
            ],
            hidden: {ViewerTool.trim},
          ),
        },
      ),
    );
    addTearDown(state.dispose);
    await prepare(
      tester,
      state,
      home: const AssetDetailScreen(assetId: 'video'),
    );
    await tester.pump(const Duration(milliseconds: 100));
    final l = AppLocalizations.of(
      tester.element(find.byType(AssetDetailScreen)),
    );
    // Six tools for a 1080p video (no upscale) on five cells: four, then
    // "more"; trim is hidden; music comes first (rightmost in Arabic).
    final bar = [
      l.toolSeparateMusic,
      l.toolCropVideo,
      l.toolCompressVideo,
      l.toolRemoveAudio,
      l.selectionMore,
    ];
    final centres = [
      for (final label in bar) tester.getCenter(find.text(label)).dx,
    ];
    for (var i = 1; i < centres.length; i++) {
      expect(centres[i], lessThan(centres[i - 1]), reason: bar[i]);
    }
    expect(find.text(l.toolTrim), findsNothing);
    expect(find.text(l.stillExtract), findsNothing, reason: 'in "more"');
    await tester.tap(find.text(l.selectionMore));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(l.stillExtract), findsOneWidget);
    expect(find.text(l.toolAnimateFromVideo), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
  });
}

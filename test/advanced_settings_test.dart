import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/haptics_gate.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/settings/presentation/advanced_settings_screen.dart';
import 'package:hayn/features/settings/presentation/toolbar_settings_screen.dart';
import 'package:hayn/features/settings/providers/advanced_preferences.dart';
import 'package:hayn/features/settings/providers/avif_pace.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/shared/widgets/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

// SET-01: the advanced settings — the viewer's tools per kind, the bar's
// cells, quality down to 1, and haptics.
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() => HapticsGate.enabled = true);

  group('tool order', () {
    const photo = ViewerToolOrder(
      order: [
        ViewerTool.compress,
        ViewerTool.crop,
        ViewerTool.strip,
        ViewerTool.upscale,
      ],
    );

    test('moves among the shown tools, skipping hidden ones', () {
      final hidden = photo.hide(ViewerTool.crop);
      expect(hidden.shown, [
        ViewerTool.compress,
        ViewerTool.strip,
        ViewerTool.upscale,
      ]);
      // Strip goes before compress, over the hidden crop.
      expect(hidden.move(ViewerTool.strip, -1).shown, [
        ViewerTool.strip,
        ViewerTool.compress,
        ViewerTool.upscale,
      ]);
      expect(hidden.move(ViewerTool.compress, -1), hidden, reason: 'first');
      expect(hidden.show(ViewerTool.crop).shown, photo.shown);
    });

    test('the last shown tool cannot be hidden', () {
      var tools = photo;
      for (final tool in photo.order) {
        tools = tools.hide(tool);
      }
      expect(tools.shown, [ViewerTool.upscale]);
    });

    test('saved order drops unknown names and keeps new tools', () {
      final read = ViewerToolOrder.fromJson({
        'order': ['strip', 'gone', 'compress'],
        'hidden': ['compress'],
      }, defaultViewerTools[ViewerKind.photo]!);
      expect(read.order, [
        ViewerTool.strip,
        ViewerTool.compress,
        ViewerTool.crop,
        ViewerTool.upscale,
      ]);
      expect(read.shown, [
        ViewerTool.strip,
        ViewerTool.crop,
        ViewerTool.upscale,
      ]);
    });

    test('settings survive saving, and broken ones read as defaults', () {
      final settings = AdvancedSettings(
        barSlots: 5,
        tools: {ViewerKind.video: _videoMusicFirst},
        lowQuality: true,
        smallDimensions: true,
        largeUpscale: true,
        photoModelVideo: true,
        smallAvif: 2,
        stillAvif: 2,
        haptics: false,
      );
      final read = AdvancedSettings.decode(settings.encode());
      expect(read.barSlots, 5);
      expect(read.toolsFor(ViewerKind.video), _videoMusicFirst);
      expect(
        read.toolsFor(ViewerKind.photo).order,
        defaultViewerTools[ViewerKind.photo],
      );
      expect(read.lowQuality, isTrue);
      expect(read.smallDimensions, isTrue);
      expect(read.largeUpscale, isTrue);
      expect(read.photoModelVideo, isTrue);
      expect(read.smallAvif, 2);
      expect(read.stillAvif, 2);
      expect(read.haptics, isFalse);

      for (final raw in [
        null,
        'not json',
        '[]',
        '{"barSlots": 9, "smallAvif": true, "stillAvif": 3}',
      ]) {
        final fallback = AdvancedSettings.decode(raw);
        expect(fallback.barSlots, 4, reason: raw);
        expect(fallback.largeUpscale, isFalse, reason: raw);
        expect(fallback.photoModelVideo, isFalse, reason: raw);
        expect(fallback.smallDimensions, isFalse, reason: raw);
        expect(fallback.haptics, isTrue, reason: raw);
        expect(fallback.smallAvif, 0, reason: raw);
        expect(fallback.stillAvif, 1, reason: raw);
      }
    });
  });

  test('haptics off drops only vibrations on the platform channel', () {
    final codec = SystemChannels.platform.codec;
    final vibrate = codec.encodeMethodCall(
      const MethodCall('HapticFeedback.vibrate', 'HapticFeedbackType.light'),
    );
    final chrome = codec.encodeMethodCall(
      const MethodCall('SystemChrome.setPreferredOrientations', []),
    );
    final platform = SystemChannels.platform.name;
    expect(HapticsGate.drops(platform, vibrate), isFalse, reason: 'on');
    HapticsGate.enabled = false;
    expect(HapticsGate.drops(platform, vibrate), isTrue);
    expect(HapticsGate.drops(platform, chrome), isFalse);
    expect(HapticsGate.drops('flutter/textinput', vibrate), isFalse);
  });

  Future<ProviderContainer> pump(
    WidgetTester tester,
    Widget child, {
    double? pace = 1,
    double? strongestPace = 1,
  }) async {
    final state = ProviderContainer(
      overrides: [
        avifPaceProvider.overrideWith(
          (ref, of) async => of.strongest ? strongestPace : pace,
        ),
      ],
    );
    addTearDown(state.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: state,
        child: MaterialApp(
          theme: AppTheme.dark,
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: child,
        ),
      ),
    );
    await tester.pumpAndSettle();
    return state;
  }

  testWidgets('the toolbar screen arranges tools and the bar follows', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final state = await pump(tester, const ToolbarSettingsScreen());
    final l = AppLocalizations.of(
      tester.element(find.byType(ToolbarSettingsScreen)),
    );
    // Photos: four tools, all on a bar of four.
    expect(find.text(l.selectionMore), findsNothing);

    await tester.tap(find.text(l.toolbarKindVideo));
    await tester.pumpAndSettle();
    // Eight tools on four cells: three, then "more".
    expect(find.text(l.selectionMore), findsWidgets);

    await tester.tap(find.byTooltip(l.toolbarEarlier(l.toolSeparateMusic)));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(l.toolbarHide(l.toolTrim)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('5'));
    await tester.pumpAndSettle();

    final settings = state.read(advancedSettingsProvider);
    expect(settings.barSlots, 5);
    final video = settings.toolsFor(ViewerKind.video);
    expect(video.hidden, {ViewerTool.trim});
    expect(video.shown.indexOf(ViewerTool.separateMusic), 5);
    expect(find.text(l.toolbarHidden), findsOneWidget);

    // Saved for the next launch.
    final saved = await AdvancedSettings.load();
    expect(saved.barSlots, 5);
    expect(saved.toolsFor(ViewerKind.video), video);

    await tester.tap(find.text(l.toolbarReset));
    await tester.pumpAndSettle();
    expect(state.read(advancedSettingsProvider).barSlots, 4);
    expect(
      state.read(advancedSettingsProvider).toolsFor(ViewerKind.video).order,
      defaultViewerTools[ViewerKind.video],
    );
  });

  testWidgets('quality down to 1 opens the compress slider from 1', (
    tester,
  ) async {
    final state = await pump(
      tester,
      Scaffold(
        body: SingleChildScrollView(
          child: HaynAdvancedSettingsCard(
            format: DefaultFormat.jpeg,
            quality: 50,
            keepMetadata: true,
            onFormatChanged: (_) {},
            onQualityChanged: (_) {},
            onKeepMetaChanged: (_) {},
          ),
        ),
      ),
    );
    final steps = tester.widget<Slider>(find.byType(Slider));
    expect(steps.min, 30);
    expect(steps.divisions, 14, reason: 'without the option: as before');
    await state.read(advancedSettingsProvider.notifier).setLowQuality(true);
    await tester.pumpAndSettle();
    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(slider.min, 1);
    // Undivided, so Flutter draws the thumb under the finger instead of
    // easing it 75 ms toward each of 99 values.
    expect(slider.divisions, isNull);
  });

  testWidgets(
    'the dimensions slider is the compress screen\'s, from 10% or 1%',
    (tester) async {
      Widget card(ValueChanged<double>? onScale) => Scaffold(
        body: SingleChildScrollView(
          child: HaynAdvancedSettingsCard(
            format: DefaultFormat.jpeg,
            quality: 50,
            keepMetadata: true,
            size: (width: 4000, height: 3000),
            onScaleChanged: onScale,
            onFormatChanged: (_) {},
            onQualityChanged: (_) {},
            onKeepMetaChanged: (_) {},
          ),
        ),
      );
      final state = await pump(tester, card((_) {}));
      double min() => tester.widget<Slider>(find.byType(Slider).last).min;
      expect(find.byType(Slider), findsNWidgets(2));
      expect(min(), 300);
      await state
          .read(advancedSettingsProvider.notifier)
          .setSmallDimensions(true);
      await tester.pumpAndSettle();
      expect(min(), 30);
      await pump(tester, card(null));
      expect(find.byType(Slider), findsOneWidget);
    },
  );

  testWidgets('dragging the quality track tells the screen once, where it '
      'ends, while its number follows the finger', (tester) async {
    final heard = <double>[];
    final state = await pump(
      tester,
      Scaffold(
        body: SingleChildScrollView(
          child: HaynAdvancedSettingsCard(
            format: DefaultFormat.jpeg,
            quality: 80,
            keepMetadata: true,
            onFormatChanged: (_) {},
            onQualityChanged: heard.add,
            onKeepMetaChanged: (_) {},
          ),
        ),
      ),
    );
    await state.read(advancedSettingsProvider.notifier).setLowQuality(true);
    await tester.pumpAndSettle();
    final track = tester.getRect(find.byType(Slider));
    final drag = await tester.startGesture(
      Offset(track.right - 30, track.center.dy),
    );
    final shown = <String>{};
    var lastShown = '';
    for (var i = 0; i < 60; i++) {
      await drag.moveBy(Offset(-track.width / 60, 0));
      await tester.pump(const Duration(milliseconds: 8));
      lastShown = tester
          .widget<HaynValueSlider>(find.byType(HaynValueSlider))
          .valueLabel!;
      shown.add(lastShown);
    }
    expect(heard, isEmpty, reason: 'nothing above rebuilds mid-drag');
    expect(shown.length, greaterThan(40), reason: 'the number follows');
    await drag.up();
    await tester.pump();
    // The last number shown is what the screen hears (RTL here: 100).
    expect(heard, [double.parse(lastShown)]);
    expect(heard.single, isNot(80));
  });

  testWidgets('from 1 the track gives whole values, one haptic tick each', (
    tester,
  ) async {
    var haptics = 0;
    final heard = <double>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method.startsWith('HapticFeedback')) haptics++;
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final state = await pump(
      tester,
      Scaffold(
        body: SingleChildScrollView(
          child: HaynAdvancedSettingsCard(
            format: DefaultFormat.jpeg,
            quality: 50,
            keepMetadata: true,
            onFormatChanged: (_) {},
            onQualityChanged: heard.add,
            onKeepMetaChanged: (_) {},
          ),
        ),
      ),
    );
    await state.read(advancedSettingsProvider.notifier).setLowQuality(true);
    await tester.pumpAndSettle();
    final track = tester.getRect(find.byType(Slider));
    final drag = await tester.startGesture(track.center);
    final values = <double>[];
    // Pixel by pixel: many reports per value on an undivided track.
    for (var i = 0; i < 90; i++) {
      await drag.moveBy(const Offset(-1, 0));
      await tester.pump(const Duration(milliseconds: 8));
      final v = tester.widget<Slider>(find.byType(Slider)).value;
      if (values.isEmpty || values.last != v) values.add(v);
    }
    await drag.up();
    await tester.pump();

    expect(values.length, greaterThan(10));
    expect(values.every((v) => v == v.roundToDouble()), isTrue);
    expect(haptics, values.length - 1, reason: 'a tick per new value only');
    expect(heard.single, heard.single.roundToDouble());
  });

  testWidgets('a settings row leaves no touch ink (it lit the card corners)', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pump(tester, const AdvancedSettingsScreen());
    final l = AppLocalizations.of(
      tester.element(find.byType(AdvancedSettingsScreen)),
    );
    final row = find.ancestor(
      of: find.text(l.advancedHaptics),
      matching: find.byType(InkWell),
    );
    final theme = Theme.of(tester.element(row));
    expect(theme.splashFactory, NoSplash.splashFactory);
    expect(theme.highlightColor.a, 0);
    expect(theme.splashColor.a, 0);
    // Held down: no splash on the page's Material (slider thumbs are circles
    // too, so the paint itself cannot tell).
    final press = await tester.startGesture(tester.getCenter(row));
    await tester.pump(const Duration(milliseconds: 200));
    final page = Material.of(tester.element(row)) as dynamic;
    expect(
      (page.debugInkFeatures as List<InkFeature>?) ?? const <InkFeature>[],
      everyElement(
        isNot(anyOf(isA<InkSplash>(), isA<InkRipple>(), isA<InkSparkle>())),
      ),
    );
    await press.up();
  });

  testWidgets('the photo model for videos is off, says its cost, and is saved '
      '(VID-59)', (tester) async {
    tester.view.physicalSize = const Size(390, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pump(tester, const AdvancedSettingsScreen());
    final context = tester.element(find.byType(AdvancedSettingsScreen));
    final l = AppLocalizations.of(context);
    final container = ProviderScope.containerOf(context);
    expect(container.read(advancedSettingsProvider).photoModelVideo, isFalse);
    expect(
      find.widgetWithText(HaynWarningBadge, l.advancedPhotoModelVideoCost),
      findsOneWidget,
    );
    await tester.tap(find.text(l.advancedPhotoModelVideo));
    await tester.pumpAndSettle();
    expect((await AdvancedSettings.load()).photoModelVideo, isTrue);
    await container.read(advancedSettingsProvider.notifier).resetTools();
    expect(container.read(advancedSettingsProvider).photoModelVideo, isTrue);
  });

  test('an upscale keeps its model when it is run again (VID-59)', () {
    for (final photo in [false, true]) {
      final task = VideoCompressTask.upscale(
        assetId: 'video',
        photoModel: photo,
      );
      expect((task.retryTask() as VideoCompressTask).photoModel, photo);
    }
  });

  testWidgets('the advanced screen turns haptics off for the whole app', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pump(tester, const AdvancedSettingsScreen());
    final l = AppLocalizations.of(
      tester.element(find.byType(AdvancedSettingsScreen)),
    );
    expect(HapticsGate.enabled, isTrue);
    await tester.tap(find.text(l.advancedHaptics));
    await tester.pumpAndSettle();
    expect(HapticsGate.enabled, isFalse);
    expect((await AdvancedSettings.load()).haptics, isFalse);
  });

  testWidgets('the AVIF sliders save each level and say what it costs', (
    tester,
  ) async {
    addTearDown(() => DarkLibCore.stillAvif = 1);
    final state = await pump(tester, const AdvancedSettingsScreen());
    final l = AppLocalizations.of(
      tester.element(find.byType(AdvancedSettingsScreen)),
    );
    String one(String value) => '\u2066$value\u2069';
    String to(String from, String after) => '${one(from)} ← ${one(after)}';
    final sliders = find.byType(Slider);
    expect(sliders, findsNWidgets(2));
    // Untouched: the usual cost alone, nothing to compare it with.
    expect(
      find.text(
        '${l.advancedSmallAvifHint(one('2.9'), one('323 KB'))} '
        '(${l.advancedAvifDefault} · ${l.advancedAvifFastest})',
      ),
      findsOne,
    );
    expect(
      find.text(
        '${l.advancedStillAvifHint(one('0.9'), one('235 KB'))} '
        '(${l.advancedAvifDefault})',
      ),
      findsOne,
    );

    // A tap in the middle is the middle strength.
    await tester.tap(sliders.first);
    await tester.pumpAndSettle();
    expect(
      find.text(
        l.advancedSmallAvifHint(to('2.9', '5.3'), to('323 KB', '288 KB')),
      ),
      findsOne,
    );

    final notifier = state.read(advancedSettingsProvider.notifier);
    await notifier.setSmallAvif(2);
    await notifier.setStillAvif(0);
    await tester.pumpAndSettle();
    expect(
      find.text(
        '${l.advancedStillAvifHint(to('0.9', '0.7'), to('235 KB', '275 KB'))} '
        '(${l.advancedAvifFastest})',
      ),
      findsOne,
    );
    expect(DarkLibCore.stillAvif, 0);
    await notifier.setStillAvif(2);
    await tester.pumpAndSettle();
    // Arabic reads from the right: what it was stands right of the arrow and
    // what it becomes left of it, for the time and for the size.
    for (final (hint, before, after) in [
      (l.advancedSmallAvifHint, ('2.9', '323 KB'), ('8.7', '275 KB')),
      (l.advancedStillAvifHint, ('0.9', '235 KB'), ('7.6', '218 KB')),
    ]) {
      final text =
          '${hint(to(before.$1, after.$1), to(before.$2, after.$2))} '
          '(${l.advancedAvifStrongest})';
      final paragraph = tester.renderObject<RenderParagraph>(find.text(text));
      ({double left, double right, double top}) at(String value) {
        final start = text.indexOf(one(value)) + 1;
        final box = paragraph
            .getBoxesForSelection(
              TextSelection(
                baseOffset: start,
                extentOffset: start + value.length,
              ),
            )
            .first
            .toRect();
        return (left: box.left, right: box.right, top: box.top);
      }

      for (final (was, becomes) in [
        (before.$1, after.$1),
        (before.$2, after.$2),
      ]) {
        final (a, b) = (at(was), at(becomes));
        expect(
          b.top > a.top || a.left > b.right,
          isTrue,
          reason: '$was then $becomes in "$text"',
        );
      }
    }
    // Resetting the toolbar is not resetting these.
    await notifier.resetTools();
    final saved = await AdvancedSettings.load();
    expect((saved.smallAvif, saved.stillAvif), (2, 2));
    expect(DarkLibCore.stillAvif, 2);
  });

  testWidgets("the AVIF examples show this phone's time (IMG-74)", (
    tester,
  ) async {
    addTearDown(() => DarkLibCore.stillAvif = 1);
    Future<AppLocalizations> open(double? pace, double? strongest) async {
      await tester.pumpWidget(const SizedBox.shrink());
      final state = await pump(
        tester,
        const AdvancedSettingsScreen(),
        pace: pace,
        strongestPace: strongest,
      );
      await state.read(advancedSettingsProvider.notifier).setStillAvif(2);
      await tester.pumpAndSettle();
      return AppLocalizations.of(
        tester.element(find.byType(AdvancedSettingsScreen)),
      );
    }

    String one(String value) => '\u2066$value\u2069';
    Finder still(AppLocalizations l, String was, String becomes) =>
        find.textContaining(
          l.advancedStillAvifHint(
            '${one(was)} ← ${one(becomes)}',
            '${one('235 KB')} ← ${one('218 KB')}',
          ),
        );
    // Half the time at the usual setting, a third at the strongest.
    expect(still(await open(0.5, 1 / 3), '0.5', '2.5'), findsOne);
    // Three times slower: whole seconds from ten on.
    expect(still(await open(3, 3), '2.7', '23'), findsOne);
    // Not timed yet, or it cannot be: no other phone's number.
    expect(still(await open(null, null), '…', '…'), findsOne);
  });
}

const _videoMusicFirst = ViewerToolOrder(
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
);

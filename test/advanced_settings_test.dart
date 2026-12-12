import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/haptics_gate.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/settings/presentation/advanced_settings_screen.dart';
import 'package:hayn/features/settings/presentation/toolbar_settings_screen.dart';
import 'package:hayn/features/settings/providers/advanced_preferences.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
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
      expect(read.haptics, isFalse);

      for (final raw in [null, 'not json', '[]', '{"barSlots": 9}']) {
        final fallback = AdvancedSettings.decode(raw);
        expect(fallback.barSlots, 4, reason: raw);
        expect(fallback.haptics, isTrue, reason: raw);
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

  Future<ProviderContainer> pump(WidgetTester tester, Widget child) async {
    final state = ProviderContainer();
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
    expect(tester.widget<Slider>(find.byType(Slider)).min, 30);
    await state.read(advancedSettingsProvider.notifier).setLowQuality(true);
    await tester.pumpAndSettle();
    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(slider.min, 1);
    expect(slider.divisions, 99);
  });

  testWidgets('the advanced screen turns haptics off for the whole app', (
    tester,
  ) async {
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

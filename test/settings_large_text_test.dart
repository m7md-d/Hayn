import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/settings/presentation/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

// AUD-71: at the system's largest text a settings row keeps its name whole and
// its value on screen. With the app's own font: the test one is far wider.
void main() {
  const photos = MethodChannel('com.fluttercandies/photo_manager');
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(photos, (_) async => null);
    final font = FontLoader(kFontFamily)
      ..addFont(rootBundle.load('assets/fonts/IBMPlexSansArabic-Regular.ttf'));
    await font.load();
  });

  for (final (width, scale) in [(360.0, 2.0), (412.0, 2.0), (360.0, 1.3)]) {
    testWidgets('settings rows hold their text at $scale, $width wide', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 2400);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('ar'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            ),
            home: const SettingsScreen(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      for (final name in ['اللغة', 'الصيغة الافتراضية']) {
        final text = tester.renderObject<RenderBox>(find.text(name));
        // As wide as its longest word at least: no word is broken.
        final longest = TextPainter(
          text: TextSpan(
            text: name.split(' ').last,
            style: tester
                .widget<Text>(find.text(name))
                .style
                ?.copyWith(fontFamily: kFontFamily),
          ),
          textDirection: TextDirection.rtl,
          textScaler: TextScaler.linear(scale),
        )..layout();
        expect(
          text.size.width,
          greaterThanOrEqualTo(longest.width - 1),
          reason: name,
        );
      }
    });
  }
}

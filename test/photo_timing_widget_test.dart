import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/presentation/photo_timing.dart';

void main() {
  testWidgets('Arabic timing list edits one photo and restores its default', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.fluttercandies/photo_manager'),
      (_) async => null,
    );
    var frames = [const PhotoFrame('a'), const PhotoFrame('b')];
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ar'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: PhotoTimingScreen(
          frames: frames,
          defaultMs: 500,
          format: PhotoFormat.webp,
          onChange: (f) => frames = f,
        ),
      ),
    );
    await tester.tap(find.byType(ListTile).last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '٠٫٣٧٥');
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(frames.map((f) => f.durationMs), [null, 375]);
    await tester.tap(find.byType(ListTile).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('استخدام المدة الافتراضية'));
    await tester.pumpAndSettle();
    expect(frames.map((f) => f.durationMs), [null, null]);
  });
}

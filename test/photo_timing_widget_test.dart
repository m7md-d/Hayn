import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/image_ops/presentation/widgets/crop_canvas.dart';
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
  testWidgets('frame framing reuses the crop canvas and keeps duration', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.fluttercandies/photo_manager'),
      (_) async => null,
    );
    final bytes = img.encodePng(img.Image(width: 48, height: 24));
    var frames = [const PhotoFrame('a', 375)];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: PhotoTimingScreen(
          frames: frames,
          defaultMs: 500,
          format: PhotoFormat.webp,
          onChange: (value) => frames = value,
          loadPhoto: (_) async => (bytes: bytes, size: const Size(48, 24)),
        ),
      ),
    );
    await tester.tap(find.byTooltip('Crop and position'));
    await tester.pumpAndSettle();
    expect(find.byType(CropCanvas), findsOneWidget);
    final sliders = find.byType(Slider);
    await tester.tapAt(
      tester.getTopRight(sliders.last) - const Offset(32, -20),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Done').first);
    await tester.pumpAndSettle();
    expect(frames.single.durationMs, 375);
    expect(frames.single.framing.position.dy, greaterThan(.5));
  });
}

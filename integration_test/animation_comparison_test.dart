import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/animated/data/image_sequence.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:hayn/features/animated/presentation/animation_comparison_images.dart';
import 'package:hayn/features/animated/presentation/compress_animation_screen.dart';
import 'package:hayn/shared/file_size.dart';
import 'package:hayn/shared/widgets/comparison_viewer.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('comparison restarts both animations in the same display frame', (
    tester,
  ) async {
    final original = _wideGif();
    final sourceSize = await animationDimensions(original);
    final task = PhotoAnimationTask.recompress(
      sourceAssetId: 'fixture',
      format: PhotoFormat.webp,
      maxEdge: null,
      quality: 75,
    );
    final preview = await task.preview(original, sourceSize);
    expect(sourceSize, const Size(1200, 24));
    expect(await animationDimensions(preview), sourceSize);
    expect(task.outputAssetIds, isEmpty);

    final comparison = AnimationComparisonImages(original, preview);
    final before = comparison.before.resolve(ImageConfiguration.empty);
    final firstBefore = Completer<(Duration, int)>();
    final firstAfter = Completer<(Duration, int)>();
    ImageStreamListener listen(Completer<(Duration, int)> first) {
      var receivedFirst = false;
      return ImageStreamListener((info, synchronous) async {
        try {
          if (receivedFirst) return;
          receivedFirst = true;
          final timestamp = SchedulerBinding.instance.currentFrameTimeStamp;
          final rgba = (await info.image.toByteData())!;
          first.complete((timestamp, rgba.getUint8(0)));
        } catch (error, trace) {
          first.completeError(error, trace);
        } finally {
          info.dispose();
        }
      }, onError: first.completeError);
    }

    final beforeListener = listen(firstBefore);
    final afterListener = listen(firstAfter);
    before.addListener(beforeListener);
    await tester.pump(const Duration(milliseconds: 16));
    final after = comparison.after.resolve(ImageConfiguration.empty);
    after.addListener(afterListener);
    try {
      await _pumpUntil(
        tester,
        () => firstBefore.isCompleted && firstAfter.isCompleted,
      );
      final (beforeTime, beforeRed) = await firstBefore.future.timeout(
        const Duration(seconds: 1),
      );
      final (afterTime, afterRed) = await firstAfter.future.timeout(
        const Duration(seconds: 1),
      );
      expect(beforeTime, afterTime);
      expect(beforeRed, greaterThan(220));
      expect(afterRed, greaterThan(220));
      debugPrint(
        'First frame (µs): source=${beforeTime.inMicroseconds}, '
        'preview=${afterTime.inMicroseconds}; source and preview: 1200×24',
      );
    } finally {
      before.removeListener(beforeListener);
      after.removeListener(afterListener);
      comparison.evict();
    }
  });

  testWidgets(
    'animated compression uses the comparison and source-size choices',
    (tester) async {
      await tester.pumpWidget(_screen(_wideGif()));
      final comparison = find.byType(HaynComparisonViewer);
      final original = find.widgetWithText(ChoiceChip, 'Original size');
      final smaller = find.widgetWithText(ChoiceChip, '1080 × 22');
      await _pumpUntil(tester, () => original.evaluate().isNotEmpty);
      expect(comparison, findsOneWidget);
      final viewerState = tester.state(comparison);
      expect(tester.widget<ChoiceChip>(original).selected, isTrue);
      expect(find.text('1200 × 24'), findsOneWidget);
      expect(smaller, findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, '1440 × 29'), findsNothing);
      expect(find.widgetWithText(ChoiceChip, '2160 × 43'), findsNothing);
      Finder renderedWidth(int width) => find.descendant(
        of: comparison,
        matching: find.byWidgetPredicate(
          (widget) => widget is RawImage && widget.image?.width == width,
        ),
      );
      await _pumpUntil(
        tester,
        () => renderedWidth(1200).evaluate().length == 2,
      );

      final divider = find.descendant(
        of: comparison,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is GestureDetector &&
              widget.onHorizontalDragUpdate != null,
        ),
      );
      final initialDivider = tester.getCenter(divider).dx;
      await tester.drag(divider, const Offset(48, 0));
      await tester.pump();
      final movedDivider = tester.getCenter(divider).dx;
      expect(movedDivider, greaterThan(initialDivider + 20));

      final zoom = tester
          .widget<InteractiveViewer>(find.byType(InteractiveViewer))
          .transformationController!;
      final viewport = tester.getRect(comparison);
      final zoomTarget = viewport.centerLeft + const Offset(45, 0);
      await tester.tapAt(zoomTarget);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(zoomTarget);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(zoom.value.getMaxScaleOnAxis(), closeTo(2.5, .01));
      final zoomed = zoom.value.clone();

      await tester.ensureVisible(smaller);
      await tester.tap(smaller);
      await tester.pump();
      expect(tester.widget<ChoiceChip>(smaller).selected, isTrue);
      await _pumpUntil(tester, () => renderedWidth(1080).evaluate().isNotEmpty);
      expect(tester.state(comparison), same(viewerState));
      expect(tester.getCenter(divider).dx, closeTo(movedDivider, .5));
      expect(zoom.value, zoomed);
      debugPrint('Reduced preview: 1080×22; divider and 2.5× zoom retained');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('animated compression shows bytes for the current preview', (
    tester,
  ) async {
    final source = _wideGif();
    final dimensions = await animationDimensions(source);
    Future<String> expectedSize(int? edge) async {
      final task = PhotoAnimationTask.recompress(
        sourceAssetId: 'fixture',
        format: PhotoFormat.gif,
        maxEdge: edge,
        quality: 75,
      );
      return formatFileSize((await task.preview(source, dimensions)).length);
    }

    final originalPreview = await expectedSize(null);
    final smallerPreview = await expectedSize(360);
    expect(smallerPreview, isNot(originalPreview));

    await tester.pumpWidget(_screen(source));
    Finder inSizeColumn(String label, String value) => find.descendant(
      of: find.byWidgetPredicate(
        (widget) =>
            widget is Column &&
            widget.children.any(
              (child) => child is Text && child.data == label,
            ),
      ),
      matching: find.text(value),
    );

    final before = inSizeColumn(
      'Original file size',
      formatFileSize(source.length),
    );
    Finder after(String value) => inSizeColumn('Compressed file size', value);
    expect(before, findsOneWidget);
    expect(after('—'), findsOneWidget);
    expect(find.text('Compressing…'), findsOneWidget);
    await _pumpUntil(
      tester,
      () =>
          after(originalPreview).evaluate().isNotEmpty &&
          find.text('Compressing…').evaluate().isEmpty,
    );

    final smaller = find.widgetWithText(ChoiceChip, '360 × 7');
    await tester.ensureVisible(smaller);
    await tester.tap(smaller);
    await tester.pump();
    expect(after(originalPreview), findsNothing);
    expect(after('—'), findsOneWidget);
    expect(before, findsOneWidget);
    await _pumpUntil(
      tester,
      () =>
          after(smallerPreview).evaluate().isNotEmpty &&
          find.text('Compressing…').evaluate().isEmpty,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

Widget _screen(Uint8List source) => ProviderScope(
  child: MaterialApp(
    theme: AppTheme.light,
    locale: const Locale('en'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: CompressAnimationScreen(assetId: 'fixture', bytes: source),
  ),
);

Uint8List _wideGif() {
  final encoder = img.GifEncoder();
  for (final red in [true, false]) {
    final frame = img.Image(width: 1200, height: 24);
    frame.clear(img.ColorRgb8(red ? 255 : 0, red ? 0 : 255, 0));
    encoder.addFrame(frame, duration: 70);
  }
  return encoder.finish()!;
}

Future<void> _pumpUntil(WidgetTester tester, bool Function() done) async {
  final deadline = Stopwatch()..start();
  while (!done() && deadline.elapsed < const Duration(seconds: 10)) {
    await tester.pump(const Duration(milliseconds: 25));
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  expect(done(), isTrue);
}

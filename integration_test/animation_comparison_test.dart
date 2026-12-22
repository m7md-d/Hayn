import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/isolates/media_task.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/features/animated/data/image_sequence.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:hayn/features/animated/presentation/animation_comparison_player.dart';
import 'package:hayn/features/animated/presentation/compress_animation_screen.dart';
import 'package:hayn/features/settings/providers/advanced_preferences.dart';
import 'package:hayn/shared/file_size.dart';
import 'package:hayn/shared/widgets/comparison_viewer.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('comparison plays a GIF and its AVIF on one clock (ANIM-10)', (
    tester,
  ) async {
    final original = _colourGif();
    final sourceSize = await animationDimensions(original);
    final preview = await PhotoAnimationTask.recompress(
      sourceAssetId: 'fixture',
      format: PhotoFormat.avif,
      maxEdge: null,
      quality: 75,
    ).preview(original, sourceSize);
    expect(await animationDimensions(preview), sourceSize);

    final player = await AnimationComparisonPlayer.prepare(original, preview);
    addTearDown(player.dispose);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Row(
          children: [
            Expanded(
              child: AnimationComparisonSide(player: player, after: false),
            ),
            Expanded(
              child: AnimationComparisonSide(player: player, after: true),
            ),
          ],
        ),
      ),
    );
    player.play(const TestVSync());
    final seen = <int>{};
    // Three seconds: about seven plays of 400 ms.
    for (var step = 0; step < 60; step++) {
      await tester.pump(const Duration(milliseconds: 50));
      final before = player.before!.clone(), after = player.after!.clone();
      final (b, a) = (await _colour(before), await _colour(after));
      before.dispose();
      after.dispose();
      expect(a, b, reason: 'step $step: the same frame on both sides');
      expect(b, player.index);
      seen.add(b);
    }
    expect(seen, {0, 1, 2, 3});
    debugPrint(
      'GIF and AVIF (${sourceSize.width.toInt()}×'
      '${sourceSize.height.toInt()}): same frame in 60 of 60 steps, '
      'frames ${player.frames.name}',
    );
    await tester.pumpWidget(const SizedBox.shrink());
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

  testWidgets('AVIF compression shows its progress and time left (ANIM-11)', (
    tester,
  ) async {
    await tester.pumpWidget(_screen(_busyGif()));
    final avifChip = find.widgetWithText(ChoiceChip, 'AVIF');
    await _pumpUntil(tester, () => avifChip.evaluate().isNotEmpty);
    await tester.ensureVisible(avifChip);
    await tester.tap(avifChip);
    await tester.pump();

    HaynComparisonViewer viewer() =>
        tester.widget(find.byType(HaynComparisonViewer));
    final progress = <double>[];
    final labels = <String>{};
    final deadline = Stopwatch()..start();
    while (find.byType(AnimationComparisonSide).evaluate().length < 2 &&
        deadline.elapsed < const Duration(minutes: 3)) {
      await tester.pump(const Duration(milliseconds: 50));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (viewer().statusProgress case final p?) progress.add(p);
      if (viewer().statusLabel case final label?) labels.add(label);
    }
    expect(find.byType(AnimationComparisonSide), findsNWidgets(2));
    debugPrint('AVIF progress seen: ${progress.toSet()}; labels: $labels');
    expect(progress, isNotEmpty);
    expect(progress.first, greaterThan(0));
    expect(progress.last, 1);
    for (var i = 1; i < progress.length; i++) {
      expect(progress[i], greaterThanOrEqualTo(progress[i - 1]));
    }
    expect(labels, contains('Compressing…'));
    expect(
      labels.where(RegExp(r'^About \d+ s remaining$').hasMatch),
      isNotEmpty,
    );
    // Ready: no status, no bar.
    expect(viewer().statusLabel, isNull);
    expect(viewer().statusProgress, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('saving frees the comparison frames before the task is queued', (
    tester,
  ) async {
    final runner = _OrderedRunner();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [taskRunnerProvider.overrideWith(() => runner)],
        child: MaterialApp(
          theme: AppTheme.light,
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => CompressAnimationScreen(
                    assetId: 'fixture',
                    bytes: _wideGif(),
                  ),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await _pumpUntil(
      tester,
      () => find.byType(AnimationComparisonSide).evaluate().length == 2,
    );
    expect(AnimationComparisonPlayer.live, 1);
    await tester.tap(find.text('Save'));
    await _pumpUntil(tester, () => runner.queued.isNotEmpty);
    expect(runner.queued, hasLength(1));
    expect(runner.playersAtQueue, [0], reason: 'frames freed first');
    debugPrint('Save: players alive when the task was queued: 0');
    await tester.pumpWidget(const SizedBox.shrink());
  });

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

  testWidgets('the smaller AVIF setting reaches the encoder (ANIM-20)', (
    tester,
  ) async {
    final source = _busyGif(edge: 200, frames: 6);
    final dimensions = await animationDimensions(source);
    final sizes = <String>[];
    for (final small in [false, true]) {
      final task = PhotoAnimationTask.recompress(
        sourceAssetId: 'fixture',
        format: PhotoFormat.avif,
        maxEdge: null,
        quality: 75,
        smallAvif: small,
      );
      sizes.add(
        formatFileSize((await task.preview(source, dimensions)).length),
      );
    }
    expect(sizes[0], isNot(sizes[1]));
    for (final small in [false, true]) {
      await tester.pumpWidget(
        _screen(source, advanced: AdvancedSettings(smallAvif: small)),
      );
      final avifChip = find.widgetWithText(ChoiceChip, 'AVIF');
      await _pumpUntil(tester, () => avifChip.evaluate().isNotEmpty);
      await tester.ensureVisible(avifChip);
      await tester.tap(avifChip);
      await _pumpUntil(
        tester,
        () => find.text(sizes[small ? 1 : 0]).evaluate().isNotEmpty,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}

Widget _screen(
  Uint8List source, {
  AdvancedSettings advanced = const AdvancedSettings(),
}) => ProviderScope(
  overrides: [
    advancedSettingsProvider.overrideWith(
      () => AdvancedSettingsNotifier(initial: advanced),
    ),
  ],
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

/// Detailed square frames, 16 of 480 px unless told: AVIF takes seconds, frame by frame.
Uint8List _busyGif({int edge = 480, int frames = 16}) {
  final encoder = img.GifEncoder(samplingFactor: 30);
  for (var f = 0; f < frames; f++) {
    final frame = img.Image(width: edge, height: edge);
    for (var y = 0; y < edge; y++) {
      for (var x = 0; x < edge; x++) {
        frame.setPixelRgb(
          x,
          y,
          (x + f * 15) % 256,
          (y * 3) % 256,
          (x ^ y) % 256,
        );
      }
    }
    encoder.addFrame(frame, duration: 5);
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

// Red, green, blue, white, 100 ms each: a frame is told by its colour.
const _colours = [(255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 255)];

Uint8List _colourGif() {
  final encoder = img.GifEncoder();
  for (final (r, g, b) in _colours) {
    encoder.addFrame(
      img.Image(width: 320, height: 160)..clear(img.ColorRgb8(r, g, b)),
      duration: 10,
    );
  }
  return encoder.finish()!;
}

Future<int> _colour(ui.Image image) async {
  final rgba = (await image.toByteData())!;
  final at = (image.height ~/ 2 * image.width + image.width ~/ 2) * 4;
  final (r, g, b) = (
    rgba.getUint8(at),
    rgba.getUint8(at + 1),
    rgba.getUint8(at + 2),
  );
  return _colours.indexWhere(
    (c) =>
        (c.$1 - r).abs() < 40 && (c.$2 - g).abs() < 40 && (c.$3 - b).abs() < 40,
  );
}

class _OrderedRunner extends TaskRunner {
  final queued = <MediaTask>[];
  final playersAtQueue = <int>[];

  @override
  Future<void> enqueue(MediaTask task) async {
    playersAtQueue.add(AnimationComparisonPlayer.live);
    queued.add(task);
  }
}

import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/shared/widgets/comparison_viewer.dart';

void main() {
  testWidgets('comparison progress stays in the viewport while images move', (
    tester,
  ) async {
    final transform = TransformationController();
    addTearDown(transform.dispose);
    const pane = ValueKey('preview pane');
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Center(
          child: SizedBox(
            width: 320,
            height: 240,
            child: HaynComparisonViewer(
              beforeLabel: 'Original',
              afterLabel: 'Preview',
              controller: transform,
              before: const SizedBox.expand(),
              after: const SizedBox.expand(key: pane),
              statusLabel: 'Compressing…',
              statusLoading: true,
            ),
          ),
        ),
      ),
    );
    final label = find.text('Compressing…');
    final progress = find.byType(CircularProgressIndicator);
    expect(progress, findsOneWidget);
    final originalLabel = tester.getRect(label);
    final originalProgress = tester.getRect(progress);
    final originalPane = tester.getRect(find.byKey(pane));

    transform.value = Matrix4.identity()
      ..translateByDouble(-100, -80, 0, 1)
      ..scaleByDouble(2.5, 2.5, 1, 1);
    await tester.pump();

    expect(tester.getRect(find.byKey(pane)), isNot(originalPane));
    expect(tester.getRect(label), originalLabel);
    expect(tester.getRect(progress), originalProgress);
  });

  // UI-36: upscaling shows the share of tiles done, not only a spinner.
  testWidgets('a status with progress draws a bar that follows it', (
    tester,
  ) async {
    Widget viewer(double? progress) => MaterialApp(
      theme: AppTheme.dark,
      home: Center(
        child: SizedBox(
          width: 320,
          height: 240,
          child: HaynComparisonViewer(
            beforeLabel: 'Original',
            afterLabel: 'Upscaled',
            before: const SizedBox.expand(),
            after: const SizedBox.expand(),
            statusLabel: 'Upscaling…',
            statusProgress: progress,
          ),
        ),
      ),
    );
    await tester.pumpWidget(viewer(null));
    expect(find.byType(LinearProgressIndicator), findsNothing);

    await tester.pumpWidget(viewer(0));
    LinearProgressIndicator bar() =>
        tester.widget(find.byType(LinearProgressIndicator));
    expect(bar().value, 0);
    await tester.pumpWidget(viewer(.5));
    await tester.pumpAndSettle();
    expect(bar().value, .5);
    await tester.pumpWidget(viewer(1));
    await tester.pumpAndSettle();
    expect(bar().value, 1);
  });

  // A result with half-empty pixels let the original through, so a photo at 1%
  // of its size looked sharp.
  testWidgets('the original does not show through a see-through result', (
    tester,
  ) async {
    final transform = TransformationController();
    addTearDown(transform.dispose);
    Widget viewer({required bool ready}) => MaterialApp(
      theme: AppTheme.dark,
      home: Center(
        child: RepaintBoundary(
          key: const ValueKey('shot'),
          child: SizedBox(
            width: 320,
            height: 240,
            child: HaynComparisonViewer(
              beforeLabel: '',
              afterLabel: '',
              controller: transform,
              afterReady: ready,
              before: const ColoredBox(
                color: Color(0xFFFF0000),
                child: SizedBox.expand(),
              ),
              after: const ColoredBox(
                color: Color(0x800000FF),
                child: SizedBox.expand(),
              ),
            ),
          ),
        ),
      ),
    );
    Future<(int, int)> reds() async {
      final shot = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(const ValueKey('shot')),
      );
      return (await tester.runAsync(() async {
        final image = await shot.toImage();
        final data = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        image.dispose();
        int red(int x) => data.getUint8((200 * 320 + x) * 4);
        return (red(60), red(260));
      }))!;
    }

    await tester.pumpWidget(viewer(ready: true));
    expect(await reds(), (255, 0));
    transform.value = Matrix4.identity()
      ..translateByDouble(-100, -80, 0, 1)
      ..scaleByDouble(2.5, 2.5, 1, 1);
    await tester.pump();
    expect(await reds(), (255, 0), reason: 'zoomed and moved');

    // Until there is a result, the original stays whole under its stand-in.
    await tester.pumpWidget(viewer(ready: false));
    expect((await reds()).$2, greaterThan(100));

    // The right half still takes the gestures.
    await tester.pumpWidget(viewer(ready: true));
    transform.value = Matrix4.identity();
    await tester.pump();
    final right =
        tester.getCenter(find.byKey(const ValueKey('shot'))) +
        const Offset(100, 0);
    await tester.tapAt(right);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tapAt(right);
    await tester.pumpAndSettle();
    expect(transform.value.getMaxScaleOnAxis(), closeTo(2.5, .01));
  });
}

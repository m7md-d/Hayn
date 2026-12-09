import 'package:flutter/material.dart';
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
}

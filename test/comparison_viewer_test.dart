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
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/shared/widgets/dialogs.dart';

void main() {
  Future<double> openDialog(WidgetTester tester, Size screen) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = screen;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showHaynDestructiveConfirm(
              context: context,
              title: 'Clean image data',
              message: 'Remove camera info & location',
              confirmLabel: 'Continue',
              cancelLabel: 'Cancel',
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    final card = find.descendant(
      of: find.byType(Dialog),
      matching: find.byType(Material),
    );
    expect(tester.getCenter(card.first).dx, screen.width / 2);
    return tester.getSize(card.first).width;
  }

  // UI-65: the dialog stretched across the whole iPad screen.
  testWidgets('a confirm dialog stays narrow and centred on an iPad', (
    tester,
  ) async {
    expect(await openDialog(tester, const Size(1032, 1376)), 400);
  });

  testWidgets('a confirm dialog keeps its width on the widest iPhone', (
    tester,
  ) async {
    // 440 pt minus the 24 pt inset on each side.
    expect(await openDialog(tester, const Size(440, 956)), 392);
  });
}

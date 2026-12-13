import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/shared/widgets/controls.dart';

// UI-48: on a 320-point screen at 200% text, the tasks screen's filter
// overflowed its segments. Every label must stay inside its own segment.

void main() {
  for (final (lang, labels) in [
    ('ar', ['الكل', 'جارية', 'مكتملة', 'فاشلة']),
    ('en', ['All', 'Running', 'Done', 'Failed']),
  ]) {
    testWidgets('four labels fit a 288-point pill at 200% text ($lang)', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 568);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: Directionality(
            textDirection: lang == 'ar' ? TextDirection.rtl : TextDirection.ltr,
            child: MediaQuery(
              data: const MediaQueryData(
                size: Size(320, 568),
                textScaler: TextScaler.linear(2),
              ),
              child: Scaffold(
                body: Center(
                  child: SizedBox(
                    width: 288,
                    child: HaynSegmentedPill<int>(
                      value: 1,
                      onChanged: (_) {},
                      items: [
                        for (var i = 0; i < labels.length; i++)
                          HaynSegmentItem(value: i, label: labels[i]),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
      final pill = tester.getRect(find.byType(HaynSegmentedPill<int>));
      final segment = (pill.width - 6) / labels.length;
      for (final label in labels) {
        final text = tester.getRect(find.text(label));
        expect(
          text.width,
          lessThanOrEqualTo(segment),
          reason: '$label: ${text.width} wide',
        );
        expect(
          text.height,
          lessThanOrEqualTo(pill.height),
          reason: '$label: ${text.height} tall',
        );
      }
    });
  }
}

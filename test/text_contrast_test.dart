import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/app/theme/app_theme_extension.dart';
import 'package:hayn/shared/widgets/controls.dart';

// AUD-71: small text reads at 4.5:1 or more (WCAG AA), measured on the colours
// the widgets draw.
void main() {
  double contrast(Color a, Color b) {
    final (x, y) = (a.computeLuminance(), b.computeLuminance());
    return (math.max(x, y) + .05) / (math.min(x, y) + .05);
  }

  for (final (name, theme, colors) in [
    ('light', AppTheme.light, HaynColors.light),
    ('dark', AppTheme.dark, HaynColors.dark),
  ]) {
    testWidgets('segments and slider values read, $name', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(
            body: Column(
              children: [
                HaynSegmentedPill<int>(
                  value: 0,
                  onChanged: (_) {},
                  items: const [
                    HaynSegmentItem(value: 0, label: 'All'),
                    HaynSegmentItem(value: 1, label: 'Photos'),
                  ],
                ),
                HaynValueSlider(
                  label: 'Quality',
                  valueLabel: '80',
                  value: 80,
                  min: 0,
                  max: 100,
                  onChanged: (_) {},
                ),
              ],
            ),
          ),
        ),
      );
      Color drawn(String text) => tester
          .renderObject<RenderParagraph>(find.text(text))
          .text
          .style!
          .color!;
      expect(
        contrast(drawn('Photos'), colors.surfaceSunken),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        contrast(
          drawn('80'),
          Color.alphaBlend(colors.accentSoft, colors.surface),
        ),
        greaterThanOrEqualTo(4.5),
      );
    });
  }
}

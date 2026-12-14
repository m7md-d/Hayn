import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/presentation/compress_screen.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/shared/file_size.dart';

// UI-54 / UI-55: in Arabic a size read "KB 506.4" and a change read "93%-".
// A Latin number with its unit or sign sat in an RTL paragraph without a
// direction isolate, so the bidi algorithm moved the unit and the sign to the
// other end. These tests lay the text out in RTL and compare where the glyphs
// land, not what the string holds.

void main() {
  Future<void> showRtl(WidgetTester tester, Widget child) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('ar'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(body: Center(child: child)),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
  }

  /// Left edge, in the paragraph, of the first occurrence of [char].
  double leftOf(RenderParagraph p, String char) {
    final text = p.text.toPlainText();
    final i = text.indexOf(char);
    expect(i, isNonNegative, reason: '"$char" not in "$text"');
    final boxes = p.getBoxesForSelection(
      TextSelection(baseOffset: i, extentOffset: i + char.length),
    );
    expect(boxes, isNotEmpty);
    return boxes.first.left;
  }

  RenderParagraph paragraphWith(WidgetTester tester, String part) {
    final finder = find.byWidgetPredicate(
      (w) => w is RichText && w.text.toPlainText().contains(part),
    );
    expect(finder, findsOneWidget, reason: part);
    return tester.renderObject<RenderParagraph>(finder);
  }

  testWidgets('a size reads number then unit in RTL (UI-54)', (tester) async {
    await showRtl(tester, Text(formatFileSize(518554)));
    final p = paragraphWith(tester, 'KB');
    expect(leftOf(p, '5'), lessThan(leftOf(p, 'K')));
  });

  testWidgets('the result card keeps number before unit and sign before '
      'percent in RTL (UI-54, UI-55)', (tester) async {
    await showRtl(
      tester,
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: CompressResultCard(
          encoding: false,
          failed: false,
          beforeBytes: 6920000,
          encoded: EncodedImage(Uint8List(518554), DefaultFormat.heic),
        ),
      ),
    );
    expect(tester.takeException(), isNull);

    final before = paragraphWith(tester, 'MB');
    expect(leftOf(before, '6'), lessThan(leftOf(before, 'M')));
    final after = paragraphWith(tester, 'KB');
    expect(leftOf(after, '5'), lessThan(leftOf(after, 'K')));

    final badge = paragraphWith(tester, '%');
    expect(leftOf(badge, '−'), lessThan(leftOf(badge, '9')));
    expect(leftOf(badge, '9'), lessThan(leftOf(badge, '%')));
  });
}

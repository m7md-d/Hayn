import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/image_ops/data/compress_estimate_controller.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/domain/compress_estimator.dart';
import 'package:hayn/features/image_ops/presentation/compress_screen.dart';
import 'package:hayn/features/image_ops/presentation/widgets/compress_estimate_card.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/features/trash/presentation/trash_screen.dart';
import 'package:hayn/features/trash/providers/trash_provider.dart';
import 'package:hayn/shared/file_size.dart';

// UI-54 / UI-55: in Arabic a size read "KB 506.4" and a change read "93%-".
// A Latin number with its unit or sign sat in an RTL paragraph without a
// direction isolate, so the bidi algorithm moved the unit and the sign to the
// other end. These tests lay the text out in RTL and compare where the glyphs
// land, not what the string holds.

class _Trash extends TrashNotifier {
  @override
  List<TrashItem> build() => [
    TrashItem(
      id: 'a',
      filename: 'a.heic',
      deletedAt: DateTime.now(),
      originalBytes: 6920000,
      backupPath: '/missing/a.heic',
      width: 4000,
      height: 3000,
    ),
  ];
}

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

  testWidgets('the batch estimate and the trash keep number before unit and '
      'width before height in RTL (AUD-30)', (tester) async {
    await showRtl(
      tester,
      const CompressEstimateCard(
        originalBytes: 6920000,
        estimate: EstimateResult(
          size: SizeEstimate(
            low: 518554,
            expected: 518554,
            high: 518554,
            confidence: 1,
          ),
          refining: false,
        ),
      ),
    );
    final before = paragraphWith(tester, 'MB');
    expect(leftOf(before, '6'), lessThan(leftOf(before, 'M')));
    final after = paragraphWith(tester, 'KB');
    expect(leftOf(after, '5'), lessThan(leftOf(after, 'K')));

    await tester.pumpWidget(const SizedBox.shrink());
    await showRtl(
      tester,
      ProviderScope(
        overrides: [trashProvider.overrideWith(_Trash.new)],
        child: const TrashScreen(),
      ),
    );
    final specs = paragraphWith(tester, '4000');
    expect(leftOf(specs, '4000'), lessThan(leftOf(specs, '3000')));
    expect(leftOf(specs, '6.6'), lessThan(leftOf(specs, 'MB')));
  });
}

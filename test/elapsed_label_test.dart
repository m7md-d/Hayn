import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/image_ops/data/compress_estimate_controller.dart';
import 'package:hayn/features/image_ops/domain/compress_estimator.dart';
import 'package:hayn/features/image_ops/presentation/widgets/compress_estimate_card.dart';
import 'package:hayn/features/tasks/presentation/tasks_screen.dart';

// AUD-71: how long a task took, and the compress estimate, in the app's
// language. Hours are the last unit: a longer time stays in them.
void main() {
  test('the time a task took, in its own letters', () {
    final ar = lookupAppLocalizations(const Locale('ar'));
    final en = lookupAppLocalizations(const Locale('en'));
    for (final (time, arabic, english) in [
      (const Duration(milliseconds: 2400), '2.4 ث', '2.4s'),
      (const Duration(milliseconds: 59970), '59.9 ث', '59.9s'),
      (const Duration(seconds: 64), '1 د 04 ث', '1m 04s'),
      (const Duration(minutes: 59, seconds: 59), '59 د 59 ث', '59m 59s'),
      (const Duration(minutes: 64, seconds: 9), '1 س 04 د', '1h 04m'),
      (const Duration(hours: 999, minutes: 5), '999 س 05 د', '999h 05m'),
    ]) {
      expect(taskElapsedLabel(time, ar), arabic);
      expect(taskElapsedLabel(time, en), english);
    }
  });

  testWidgets('the compress estimate, in Arabic letters', (tester) async {
    for (final (seconds, text) in [
      (12.4, '≈ 12 ث'),
      (59.8, '≈ 1 د 00 ث'),
      (65.0, '≈ 1 د 05 ث'),
      (3900.0, '≈ 1 س 05 د'),
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            body: CompressEstimateCard(
              originalBytes: 6920000,
              estimate: EstimateResult(
                size: const SizeEstimate(
                  low: 1000000,
                  expected: 2000000,
                  high: 3000000,
                  confidence: .8,
                ),
                refining: false,
                etaSeconds: seconds,
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining(text), findsOneWidget, reason: text);
    }
  });
}

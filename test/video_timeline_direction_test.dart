import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_timeline.dart';

void main() {
  testWidgets('preview frames run left to right in Arabic like the handles', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('ar'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 360,
              child: VideoTimeline(
                path: 'missing.mp4',
                duration: 10,
                start: 0,
                end: 10,
                onChanged: (_, _) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      Directionality.of(tester.element(find.byType(VideoTimeline))),
      TextDirection.rtl,
    );

    // Children are built in time order; the earliest must sit on the left,
    // where the start handle and time zero are.
    final frames = find.descendant(
      of: find.byType(VideoTimeline),
      matching: find.byType(Expanded),
    );
    expect(frames, findsNWidgets(8));
    final first = tester.getTopLeft(frames.first).dx;
    final last = tester.getTopLeft(frames.last).dx;
    expect(first, lessThan(last));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

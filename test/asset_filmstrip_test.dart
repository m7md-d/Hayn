import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:hayn/features/library/presentation/widgets/asset_filmstrip.dart';
import 'package:hayn/features/library/presentation/widgets/id_thumbnail.dart';
import 'package:photo_manager/photo_manager.dart' show AssetType;

// AUD-32: the strip opens on its photo and builds only the tiles around it.
void main() {
  const photos = MethodChannel('com.fluttercandies/photo_manager');

  for (final direction in TextDirection.values) {
    testWidgets('opens deep in a library, $direction (AUD-32)', (tester) async {
      final asked = <String>{};
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(photos, (
        call,
      ) async {
        if (call.method == 'fetchEntityProperties') {
          asked.add((call.arguments as Map)['id'] as String);
        }
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          photos,
          null,
        ),
      );
      final entries = [
        for (var i = 0; i < 20000; i++)
          LibraryEntry(id: '$direction-$i', type: AssetType.image),
      ];
      Widget strip(int current) => MaterialApp(
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        theme: AppTheme.light,
        home: Directionality(
          textDirection: direction,
          child: Center(
            child: AssetFilmstrip(
              entries: entries,
              currentIndex: current,
              onSelect: (_) {},
              onScrub: (_) {},
            ),
          ),
        ),
      );
      Finder tile(int i) => find.byWidgetPredicate(
        (w) => w is IdThumbnail && w.id == '$direction-$i',
      );
      final middle =
          tester.view.physicalSize.width / tester.view.devicePixelRatio / 2;

      await tester.pumpWidget(strip(15000));
      expect(tester.getCenter(tile(15000)).dx, closeTo(middle, 0.5));
      await tester.pump();
      expect(tester.getCenter(tile(15000)).dx, closeTo(middle, 0.5));
      expect(asked.length, lessThan(60), reason: 'tiles built on the way');

      // A swipe of the main photo moves the strip with it, and both ends
      // still reach the centre.
      for (final i in [15001, 19999, 0]) {
        await tester.pumpWidget(strip(i));
        await tester.pumpAndSettle();
        expect(tester.getCenter(tile(i)).dx, closeTo(middle, 0.5));
      }
    });
  }
}

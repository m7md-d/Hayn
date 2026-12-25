import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/library/presentation/widgets/album_strip.dart';
import 'package:hayn/features/settings/presentation/toolbar_settings_screen.dart';
import 'package:hayn/shared/widgets/widgets.dart';
import 'package:photo_manager/photo_manager.dart';

Future<void> _show(WidgetTester tester, Widget home) => tester.pumpWidget(
  ProviderScope(
    child: MaterialApp(
      theme: AppTheme.light,
      locale: const Locale('ar'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: home,
    ),
  ),
);

/// How many points tall the area is that taps [finder]'s column through.
Future<int> _tall(
  WidgetTester tester,
  Finder finder,
  bool Function() tapped,
) async {
  final r = tester.getRect(finder);
  var tall = 0;
  for (var y = r.center.dy - 40; y <= r.center.dy + 40; y++) {
    await tester.tapAt(Offset(r.center.dx, y + .5));
    await tester.pump();
    if (tapped()) tall++;
  }
  return tall;
}

void main() {
  testWidgets('small controls take taps over 44 pt, unmoved (AUD-30)', (
    tester,
  ) async {
    var taps = 0;
    bool tapped() {
      final hit = taps > 0;
      taps = 0;
      return hit;
    }

    // As in the library: no space above, 12 below.
    await _show(
      tester,
      Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 60),
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: HaynSegmentedPill<int>(
                  value: 0,
                  onChanged: (_) => taps++,
                  items: const [
                    HaynSegmentItem(value: 0, label: 'zero'),
                    HaynSegmentItem(value: 1, label: 'one'),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: AlbumStrip(
                  albums: [
                    for (final name in ['Recent', 'Camera', 'Selfies'])
                      AssetPathEntity(id: name, name: name),
                  ],
                  selectedId: null,
                  onSelected: (_) => taps++,
                ),
              ),
              const SizedBox(height: 60),
            ],
          ),
        ),
      ),
    );
    expect(tester.getSize(find.byType(HaynSegmentedPill<int>)).height, 36);
    expect(
      await _tall(tester, find.text('one'), tapped),
      greaterThanOrEqualTo(44),
    );
    expect(
      await _tall(tester, find.text('Camera'), tapped),
      greaterThanOrEqualTo(44),
    );
  });

  testWidgets('a drag from the added area still moves the list', (
    tester,
  ) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await _show(
      tester,
      Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: HaynTapTarget(
              child: SizedBox(
                key: const Key('strip'),
                height: 30,
                child: ListView(
                  controller: scroll,
                  scrollDirection: Axis.horizontal,
                  children: const [SizedBox(width: 3000)],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final below =
        tester.getRect(find.byKey(const Key('strip'))).bottomCenter +
        const Offset(0, 5);
    await tester.dragFrom(below, const Offset(100, 0));
    expect(scroll.offset, greaterThan(60));
  });

  testWidgets('one control does not take its neighbour\'s taps', (
    tester,
  ) async {
    final taps = <int>[];
    await _show(
      tester,
      Scaffold(
        body: Center(
          child: Wrap(
            direction: Axis.vertical,
            spacing: 8,
            children: [
              for (final i in [0, 1])
                HaynTapTarget(
                  child: GestureDetector(
                    key: ValueKey(i),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => taps.add(i),
                    child: const SizedBox(width: 60, height: 34),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    final first = tester.getRect(find.byKey(const ValueKey(0)));
    await tester.tapAt(first.bottomCenter - const Offset(0, .5));
    await tester.tapAt(first.bottomCenter + const Offset(0, 4));
    expect(taps, [0, 1]);
  });

  testWidgets('the toolbar settings pills take taps over 44 pt', (
    tester,
  ) async {
    await _show(tester, const ToolbarSettingsScreen());
    await tester.pumpAndSettle();
    expect(find.byType(HaynSegmentedPill<int>), findsWidgets);
    for (final pill in find.byType(HaynSegmentedPill<int>).evaluate()) {
      final box = pill.renderObject! as RenderBox;
      final rect = box.localToGlobal(Offset.zero) & box.size;
      final path = tester.hitTestOnBinding(
        rect.bottomCenter + const Offset(0, 3),
      );
      expect(path.path.any((e) => e.target == box), isTrue);
    }
  });
}

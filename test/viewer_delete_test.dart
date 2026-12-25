import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:hayn/features/library/presentation/widgets/asset_filmstrip.dart';
import 'package:hayn/features/library/presentation/widgets/id_thumbnail.dart';
import 'package:photo_manager/photo_manager.dart' show AssetType;
import 'package:shared_preferences/shared_preferences.dart';

// UI-72: what the viewer does with a photo that leaves, frame by frame. The
// strip kept the deleted tile until the photo's own animation was over, then
// jumped to the wrong tile and slid back.

class _Library extends LibraryNotifier {
  _Library(this.ids);
  final List<String> ids;
  final standIns = <String, String>{};

  static List<LibraryEntry> entries(Iterable<String> ids) => [
    for (final id in ids) LibraryEntry(id: id, type: AssetType.image),
  ];

  @override
  LibraryState build() => LibraryState(entries: entries(ids));
  @override
  Future<void> init() async {}
  @override
  Future<void> loadMore() async {}
  @override
  String? standInFor(String id) => standIns[id];

  void publish(Iterable<String> ids) =>
      state = state.copyWith(entries: entries(ids));

  @override
  Future<void> removeAssets(Set<String> ids) async =>
      publish([for (final e in state.entries) e.id]..removeWhere(ids.contains));
}

void main() {
  const photos = MethodChannel('com.fluttercandies/photo_manager');
  const editor = MethodChannel('hayn/metadata');
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  late Completer<Object?> answer;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    messenger.setMockMethodCallHandler(
      photos,
      (call) async => call.method == 'deleteWithIds' ? answer.future : null,
    );
    messenger.setMockMethodCallHandler(
      editor,
      (call) async => call.method == 'deleteAssets' ? answer.future : null,
    );
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(photos, null);
    messenger.setMockMethodCallHandler(editor, null);
  });

  Finder tile(String id) => find.descendant(
    of: find.byType(AssetFilmstrip),
    matching: find.byWidgetPredicate((w) => w is IdThumbnail && w.id == id),
  );

  Future<_Library> open(
    WidgetTester tester,
    List<String> ids,
    String on, {
    required Locale locale,
  }) async {
    answer = Completer(); // here, so that it answers in the test's own time
    final library = _Library(ids);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [libraryProvider.overrideWith(() => library)],
        child: MaterialApp(
          theme: AppTheme.light,
          locale: locale,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: AssetDetailScreen(assetId: on),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    return library;
  }

  for (final locale in const [Locale('ar'), Locale('en')]) {
    for (final (gone, next) in const [('c', 'd'), ('a', 'b'), ('e', 'd')]) {
      testWidgets('deleting $gone closes the strip on $next with the photo, '
          '${locale.languageCode}', (tester) async {
        await open(tester, ['a', 'b', 'c', 'd', 'e'], gone, locale: locale);
        final middle = tester.getCenter(find.byType(AssetFilmstrip)).dx;
        final l = AppLocalizations.of(
          tester.element(find.byType(AssetDetailScreen)),
        );
        expect(tester.getCenter(tile(gone)).dx, closeTo(middle, .5));
        await tester.tap(find.byType(PopupMenuButton<int>));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.text(l.commonDelete));
        await tester.pump(const Duration(milliseconds: 350));

        final others = [
          for (final id in ['a', 'b', 'c', 'd', 'e'])
            if (id != gone) id,
        ];
        var last = {for (final id in others) id: tester.getCenter(tile(id)).dx};
        answer.complete('ok');
        await tester.pump();
        int? goneAt;
        int? arrivedAt;
        final page = find.descendant(
          of: find.byType(PageView),
          matching: find.byKey(ValueKey(next)),
        );
        State? sliding;
        for (var ms = 0; ms < 900; ms += 16) {
          await tester.pump(const Duration(milliseconds: 16));
          final left = tile(gone).evaluate();
          if (goneAt == null &&
              (left.isEmpty || tester.getRect(tile(gone)).width < 1)) {
            goneAt = ms;
          }
          final now = {
            for (final id in others) id: tester.getCenter(tile(id)).dx,
          };
          for (final id in others) {
            expect(
              (now[id]! - last[id]!).abs(),
              lessThan(9),
              reason: '$id jumped at $ms ms',
            );
          }
          if ((now[next]! - middle).abs() < .5) arrivedAt ??= ms;
          last = now;
          if (ms == 400) sliding = tester.state(page.last);
        }
        // The page that slid in stays: a new one is black until decoded.
        expect(tester.state(page.last), same(sliding));
        // Its tile goes with the photo, before the gap closes.
        expect(goneAt, lessThan(260));
        // …and the neighbour is in place as the pager's slide ends.
        expect(arrivedAt, inInclusiveRange(480, 600));
        expect(last[next], closeTo(middle, .5));
        expect(tile(gone), findsNothing);
        final pager = tester.widget<PageView>(find.byType(PageView));
        final entries = ['a', 'b', 'c', 'd', 'e']..remove(gone);
        expect(pager.controller!.page, entries.indexOf(next));
        await tester.pump(const Duration(seconds: 4));
      });
    }
  }

  testWidgets('a replaced original leaves its copy on screen, unmoved', (
    tester,
  ) async {
    final library = await open(
      tester,
      ['a', 'b', 'c', 'd'],
      'b',
      locale: const Locale('ar'),
    );
    final middle = tester.getCenter(find.byType(AssetFilmstrip)).dx;
    library.standIns['b'] = 'copy';
    for (final ids in [
      // Listed already, before the original by its id: the strip still slid.
      ['copy', 'a', 'c', 'd'],
      ['a', 'copy', 'c', 'd'],
      ['a', 'c', 'copy', 'd'], // the same length: nothing else lays it out
      ['new', 'a', 'copy', 'c', 'd'],
    ]) {
      library.publish(ids);
      await tester.pump();
      final pager = tester.widget<PageView>(find.byType(PageView));
      expect(pager.controller!.page, ids.indexOf('copy'));
      final page = find.descendant(
        of: find.byType(PageView),
        matching: find.byKey(const ValueKey('copy')),
      );
      expect(tester.getCenter(page.first).dx, closeTo(middle, .5));
      expect(tester.getCenter(tile('copy')).dx, closeTo(middle, .5));
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.getCenter(tile('copy')).dx, closeTo(middle, .5));
    }
    await tester.pump(const Duration(seconds: 1));
  });
}

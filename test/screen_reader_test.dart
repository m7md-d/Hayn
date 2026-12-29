import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:hayn/features/library/presentation/widgets/asset_filmstrip.dart';
import 'package:hayn/features/library/presentation/widgets/asset_video_player.dart';
import 'package:hayn/features/library/presentation/widgets/media_thumbnail.dart';
import 'package:hayn/features/library/presentation/widgets/video_playback.dart';
import 'package:hayn/features/image_ops/presentation/widgets/aspect_ratio_chips.dart';
import 'package:hayn/features/image_ops/presentation/widgets/crop_canvas.dart';
import 'package:hayn/features/library/domain/entities/library_sort_filter.dart';
import 'package:hayn/features/library/presentation/widgets/album_strip.dart';
import 'package:hayn/features/library/presentation/widgets/sort_filter_sheet.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/shared/widgets/advanced_settings_card.dart';
import 'package:hayn/shared/widgets/controls.dart';
import 'package:hayn/shared/widgets/sheets.dart';
import 'package:photo_manager/photo_manager.dart'
    show AssetPathEntity, AssetType;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

// AUD-29: what VoiceOver and TalkBack say. The words are iOS's own Arabic.

class _Library extends LibraryNotifier {
  @override
  LibraryState build() => LibraryState(
    entries: [
      for (final id in ['a', 'b', 'c'])
        LibraryEntry(
          id: id,
          type: id == 'b' ? AssetType.video : AssetType.image,
          created: DateTime(2026, 12, 25, 15, 2),
        ),
    ],
  );
  @override
  Future<void> init() async {}
  @override
  Future<void> loadMore() async {}
}

class _Playback extends VideoPlayback {
  _Playback()
    : super(
        const VideoPlayerValue(
          duration: Duration(seconds: 20),
          position: Duration(seconds: 5),
          isInitialized: true,
        ),
      );
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  const photos = MethodChannel('com.fluttercandies/photo_manager');
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    messenger.setMockMethodCallHandler(photos, (_) async => null);
  });
  tearDown(() => messenger.setMockMethodCallHandler(photos, null));

  Widget app(Widget home) => ProviderScope(
    overrides: [libraryProvider.overrideWith(_Library.new)],
    child: MaterialApp(
      theme: AppTheme.light,
      locale: const Locale('ar'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: home,
    ),
  );

  testWidgets('a library tile says what it is, when, and if it is selected', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    Future<void> show({required bool selecting, required bool selected}) =>
        tester.pumpWidget(
          app(
            Center(
              child: SizedBox.square(
                dimension: 120,
                child: MediaThumbnail(
                  id: 'a',
                  type: AssetType.image,
                  created: DateTime(2026, 12, 25, 15, 2),
                  isSelecting: selecting,
                  isSelected: selected,
                  onTap: () {},
                  onLongPress: () {},
                ),
              ),
            ),
          ),
        );
    final tile = find.bySemanticsLabel(RegExp(r'^صورة\n.*ديسمبر.*'));
    await show(selecting: false, selected: false);
    expect(tile, findsOneWidget);
    expect(
      tester.getSemantics(tile),
      isSemantics(isButton: true, hasTapAction: true, hasSelectedState: false),
    );
    await show(selecting: true, selected: false);
    expect(
      tester.getSemantics(tile),
      isSemantics(hasSelectedState: true, isSelected: false),
    );
    await show(selecting: true, selected: true);
    expect(tester.getSemantics(tile), isSemantics(isSelected: true));
    semantics.dispose();
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('the viewer names its buttons and the strip its photos', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(app(const AssetDetailScreen(assetId: 'a')));
    await tester.pump(const Duration(milliseconds: 400));
    for (final name in ['رجوع', 'معلومات', 'المزيد']) {
      expect(find.byTooltip(name), findsOneWidget, reason: name);
    }
    Finder inStrip(String kind) => find.descendant(
      of: find.byType(AssetFilmstrip),
      matching: find.bySemanticsLabel(RegExp('^$kind\n')),
    );
    expect(inStrip('صورة'), findsNWidgets(2));
    expect(inStrip('فيديو'), findsOneWidget);
    expect(
      tester.getSemantics(inStrip('صورة').first),
      isSemantics(isSelected: true),
    );
    expect(
      tester.getSemantics(inStrip('فيديو')),
      isSemantics(isSelected: false),
    );
    semantics.dispose();
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('the video timeline is a slider a screen reader can move', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final playback = _Playback();
    final seeks = <double>[];
    await tester.pumpWidget(
      app(
        Material(
          child: VideoPlaybackBar(
            playback: playback,
            start: Duration.zero,
            end: const Duration(seconds: 20),
            onSeek: seeks.add,
          ),
        ),
      ),
    );
    final bar = find.bySemanticsLabel('الموقع الحالي');
    expect(
      tester.getSemantics(bar),
      isSemantics(
        isSlider: true,
        value: '0:05',
        increasedValue: '0:07',
        decreasedValue: '0:03',
        hasIncreaseAction: true,
        hasDecreaseAction: true,
      ),
    );
    tester.semantics.increase(find.semantics.byLabel('الموقع الحالي'));
    expect(seeks.single, closeTo(.35, 1e-9));
    semantics.dispose();
  });

  // AUD-70: a chosen one of several says it is a button and which is chosen.
  testWidgets('segments, chips and lists say which is chosen', (tester) async {
    final semantics = tester.ensureSemantics();
    void chosen(String label, {String? other}) {
      Finder named(String text) => find.bySemanticsLabel(RegExp('^$text'));
      expect(
        tester.getSemantics(named(label)),
        isSemantics(isButton: true, isSelected: true, hasTapAction: true),
        reason: label,
      );
      if (other != null) {
        expect(
          tester.getSemantics(named(other)),
          isSemantics(
            isButton: true,
            hasSelectedState: true,
            isSelected: false,
          ),
          reason: other,
        );
      }
    }

    await tester.pumpWidget(
      app(
        Scaffold(
          body: Column(
            children: [
              HaynSegmentedPill<int>(
                value: 1,
                onChanged: (_) {},
                items: const [
                  HaynSegmentItem(value: 0, label: 'قطعة'),
                  HaynSegmentItem(value: 1, label: 'صور'),
                ],
              ),
              AspectRatioChips(
                value: CropAspectRatio.square,
                onChanged: (_) {},
              ),
              AlbumStrip(
                albums: [
                  AssetPathEntity(id: 'all', name: 'Recents', isAll: true),
                  AssetPathEntity(id: 'selfies', name: 'Selfies'),
                ],
                selectedId: 'selfies',
                onSelected: (_) {},
              ),
              Builder(
                builder: (context) => TextButton(
                  onPressed: () => showHaynPickerSheet<int>(
                    context: context,
                    title: 'اللغة',
                    currentValue: 0,
                    options: const [
                      HaynPickerOption(value: 0, label: 'العربية'),
                      HaynPickerOption(value: 1, label: 'English'),
                    ],
                    onChanged: (_) {},
                  ),
                  child: const Text('افتح'),
                ),
              ),
              Builder(
                builder: (context) => TextButton(
                  onPressed: () => showSortFilterSheet(
                    context: context,
                    current: const LibrarySortFilter(),
                  ),
                  child: const Text('الفرز'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    chosen('صور', other: 'قطعة');
    chosen('1:1', other: '4:3');
    chosen('Selfies', other: 'الكل');
    await tester.tap(find.text('افتح'));
    await tester.pumpAndSettle();
    chosen('العربية', other: 'English');
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    await tester.tap(find.text('الفرز'));
    await tester.pumpAndSettle();
    expect(
      find.semantics.byPredicate(
        (node) =>
            node.getSemanticsData().flagsCollection.isButton &&
            node.getSemanticsData().flagsCollection.isSelected ==
                Tristate.isTrue,
      ),
      findsAtLeast(3),
    );
    semantics.dispose();
  });

  testWidgets('a value slider says its name and its value', (tester) async {
    final semantics = tester.ensureSemantics();
    var quality = 80.0;
    await tester.pumpWidget(
      app(
        Scaffold(
          body: HaynValueSlider(
            label: 'الجودة',
            valueLabel: '80',
            value: quality,
            min: 30,
            max: 100,
            step: 1,
            semanticFormatter: (v) => '${v.round()}',
            onChanged: (v) => quality = v,
          ),
        ),
      ),
    );
    expect(find.bySemanticsLabel(RegExp('الجودة')), findsOneWidget);
    expect(
      tester.getSemantics(find.bySemanticsLabel('الجودة')),
      isSemantics(isSlider: true, value: '80', hasIncreaseAction: true),
    );
    expect(find.bySemanticsLabel('80'), findsNothing, reason: 'said once');
    tester.semantics.increase(find.semantics.byLabel('الجودة'));
    expect(quality, greaterThan(80));
    semantics.dispose();
  });

  testWidgets('a switch is one stop with its name', (tester) async {
    final semantics = tester.ensureSemantics();
    var on = false;
    await tester.pumpWidget(
      app(
        Scaffold(
          body: HaynToggleRow(
            label: 'الاهتزاز',
            value: on,
            onChanged: (v) => on = v,
          ),
        ),
      ),
    );
    final row = find.semantics.byPredicate(
      (node) =>
          !node.isMergedIntoParent &&
          node.getSemanticsData().flagsCollection.isToggled != Tristate.none,
    );
    expect(row, findsOne);
    expect(row.evaluate().single.getSemanticsData().label, 'الاهتزاز');
    tester.semantics.tap(row);
    expect(on, isTrue);
    semantics.dispose();
  });

  testWidgets('the compress card names its slider and switches', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      app(
        Scaffold(
          body: SingleChildScrollView(
            child: HaynAdvancedSettingsCard(
              format: DefaultFormat.jpeg,
              quality: 80,
              keepMetadata: true,
              onFormatChanged: (_) {},
              onQualityChanged: (_) {},
              onKeepMetaChanged: (_) {},
              keepOriginalTime: true,
              onKeepOriginalTimeChanged: (_) {},
              keepTrashBackup: false,
              onKeepTrashChanged: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      tester.getSemantics(find.bySemanticsLabel('الجودة')),
      isSemantics(isSlider: true, value: '80'),
    );
    final switches = find.semantics.byPredicate(
      (node) =>
          !node.isMergedIntoParent &&
          node.getSemanticsData().flagsCollection.isToggled != Tristate.none,
    );
    expect(switches, findsNWidgets(3));
    for (final node in switches.evaluate()) {
      expect(node.getSemanticsData().label, isNotEmpty);
    }
    semantics.dispose();
  });

  // AUD-70: each side of the crop frame says how much it cuts, and moves.
  testWidgets('a screen reader reads and moves the crop frame', (tester) async {
    final semantics = tester.ensureSemantics();
    var crop = Rect.zero;
    Future<void> show({double? ratio}) => tester.pumpWidget(
      app(
        Center(
          child: SizedBox(
            width: 300,
            height: 400,
            child: CropCanvas(
              key: ValueKey(ratio),
              image: const ColoredBox(color: Colors.green),
              imageWidth: 400,
              imageHeight: 400,
              rotationQuarters: 0,
              flipH: false,
              flipV: false,
              aspectRatio: ratio,
              onChange: (r) => crop = r,
            ),
          ),
        ),
      ),
    );
    void says(String side, String value, {bool less = true}) => expect(
      tester.getSemantics(find.bySemanticsLabel('معالج القص $side')),
      isSemantics(
        isSlider: true,
        value: value,
        hasIncreaseAction: true,
        hasDecreaseAction: less,
      ),
      reason: side,
    );
    Future<void> move(String side, {bool more = true}) async {
      final node = find.semantics.byLabel('معالج القص $side');
      more ? tester.semantics.increase(node) : tester.semantics.decrease(node);
      await tester.pump();
    }

    await show();
    await tester.pump();
    for (final side in ['الأيمن', 'الأيسر', 'العلوي', 'السفلي']) {
      says(side, '0%', less: false);
      await move(side);
      says(side, '5%');
    }
    expect(crop.left, closeTo(.05, 1e-6));
    expect(crop.top, closeTo(.05, 1e-6));
    expect(crop.right, closeTo(.95, 1e-6));
    expect(crop.bottom, closeTo(.95, 1e-6));

    await move('الأيمن', more: false);
    expect(crop.right, closeTo(1, 1e-6), reason: 'the right side is on screen');
    expect(crop.left, closeTo(.05, 1e-6));

    // A locked shape stays: the frame shrinks on both axes.
    await show(ratio: 1);
    await tester.pump();
    await move('الأيسر');
    expect(crop.width, closeTo(.95, 1e-6));
    expect(crop.height, closeTo(.95, 1e-6));

    // Down to the smallest frame, then no further.
    for (var i = 0; i < 30; i++) {
      final node = find.semantics
          .byLabel('معالج القص الأيسر')
          .evaluate()
          .single;
      if (!node.getSemanticsData().hasAction(SemanticsAction.increase)) break;
      await move('الأيسر');
    }
    expect(crop.width, closeTo(60 / 300, 1e-6));
    semantics.dispose();
  });
}

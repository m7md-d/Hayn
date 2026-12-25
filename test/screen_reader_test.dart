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
import 'package:photo_manager/photo_manager.dart' show AssetType;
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
}

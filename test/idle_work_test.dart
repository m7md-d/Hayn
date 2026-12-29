import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/shell/swipeable_tabs.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/animated/presentation/animation_comparison.dart';
import 'package:hayn/features/animated/presentation/animation_comparison_player.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/presentation/widgets/platform_file_image.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:hayn/features/library/presentation/providers/asset_entity_cache.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:hayn/features/library/presentation/providers/thumbnail_cache.dart';
import 'package:hayn/features/library/presentation/widgets/album_picker_sheet.dart';
import 'package:hayn/features/library/presentation/widgets/asset_filmstrip.dart';
import 'package:image/image.dart' as img;
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

// AUD-75: work done again, or for something not on screen.

final Uint8List _png = Uint8List.fromList(
  img.encodePng(img.Image(width: 4, height: 4)),
);

class _Photo extends AssetEntity {
  _Photo(String id) : super(id: id, typeInt: 1, width: 40, height: 40);
  static var asked = 0;

  @override
  Future<Uint8List?> thumbnailDataWithSize(
    ThumbnailSize size, {
    ThumbnailFormat format = ThumbnailFormat.jpeg,
    int quality = 95,
    PMProgressHandler? progressHandler,
    int frame = 0,
    PMCancelToken? cancelToken,
  }) async {
    asked++;
    return _png;
  }

  @override
  Future<String> get titleAsync async => 'a.png';
}

class _Album extends Fake implements AssetPathEntity {
  _Album(this.id);
  @override
  final String id;
  @override
  String get name => 'Album $id';
  @override
  Future<int> get assetCountAsync async => 3;
  @override
  Future<List<AssetEntity>> getAssetListRange({
    required int start,
    required int end,
  }) async => [_Photo('cover-$id')];
}

class _Library extends LibraryNotifier {
  @override
  LibraryState build() => const LibraryState(
    entries: [
      LibraryEntry(id: 'a', type: AssetType.image),
      LibraryEntry(id: 'b', type: AssetType.image),
    ],
  );
  @override
  Future<void> init() async {}
}

Widget _app(Widget home) => MaterialApp(
  theme: AppTheme.light,
  supportedLocales: AppLocalizations.supportedLocales,
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  home: home,
);

void main() {
  const photos = MethodChannel('com.fluttercandies/photo_manager');
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    messenger.setMockMethodCallHandler(photos, (_) async => null);
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(photos, null);
    AssetEntityCache.clear();
    ThumbnailCache.clear();
  });

  testWidgets('album covers are asked for once and are there on the way back', (
    tester,
  ) async {
    _Photo.asked = 0;
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: AlbumPickerSheet(
            albums: [for (var i = 0; i < 100; i++) _Album('$i')],
            currentId: null,
          ),
        ),
      ),
    );
    final list = find.byType(ListView);
    Finder covers() => find.descendant(of: list, matching: find.byType(Image));
    await tester.pumpAndSettle();
    final shown = covers().evaluate().length;
    final asked = _Photo.asked;
    expect(shown, greaterThan(3));

    tester
        .state<ScrollableState>(
          find.descendant(of: list, matching: find.byType(Scrollable)),
        )
        .position
      ..jumpTo(3000)
      ..jumpTo(3000);
    await tester.pumpAndSettle();
    final below = _Photo.asked;
    expect(below, greaterThan(asked));
    tester
        .state<ScrollableState>(
          find.descendant(of: list, matching: find.byType(Scrollable)),
        )
        .position
        .jumpTo(0);
    await tester.pump();
    expect(covers(), findsNWidgets(shown), reason: 'in the first frame');
    await tester.pumpAndSettle();
    expect(_Photo.asked, below);
  });

  testWidgets('a trash picture is read through the bridge once', (
    tester,
  ) async {
    final android = NativeImageEncoder.onAndroid;
    NativeImageEncoder.onAndroid = true;
    addTearDown(() => NativeImageEncoder.onAndroid = android);
    final dir = Directory.systemTemp.createTempSync('trash_row');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/a.heic')
      ..writeAsBytesSync([
        0,
        0,
        0,
        24,
        ...'ftypheic'.codeUnits,
        ...Uint8List(64),
      ]);
    var baked = 0;
    messenger.setMockMethodCallHandler(NativeImageEncoder.channel, (
      call,
    ) async {
      if (call.method != 'bakeUprightFile') return null;
      baked++;
      final out = File('${dir.path}/out$baked.png')..writeAsBytesSync(_png);
      return out.path;
    });
    addTearDown(
      () =>
          messenger.setMockMethodCallHandler(NativeImageEncoder.channel, null),
    );
    Future<void> show(bool row) async {
      await tester.pumpWidget(
        _app(row ? PlatformFileImage(file.path, maxEdge: 112) : const Text('')),
      );
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
    }

    await show(true);
    expect(baked, 1);
    expect(find.byType(Image), findsOneWidget);
    await show(false);
    await tester.pumpWidget(_app(PlatformFileImage(file.path, maxEdge: 112)));
    expect(find.byType(Image), findsOneWidget, reason: 'in the first frame');
    await show(true);
    expect(baked, 1);
  });

  testWidgets('pulling the info sheet leaves the viewer around it alone', (
    tester,
  ) async {
    AssetEntityCache.put('a', _Photo('a'));
    AssetEntityCache.put('b', _Photo('b'));
    ThumbnailCache.put('a', _png);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [libraryProvider.overrideWith(_Library.new)],
        child: _app(const AssetDetailScreen(assetId: 'a')),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    double barOpacity() => tester
        .widget<Opacity>(
          find
              .ancestor(
                of: find.byType(AssetFilmstrip),
                matching: find.byType(Opacity),
              )
              .first,
        )
        .opacity;
    final finger = await tester.startGesture(const Offset(400, 400));
    await finger.moveBy(const Offset(0, -30));
    await finger.moveBy(const Offset(0, -30));
    await tester.pump();
    final strip = tester.widget(find.byType(AssetFilmstrip));
    final before = barOpacity();
    expect(before, lessThan(1));
    for (var i = 0; i < 5; i++) {
      await finger.moveBy(const Offset(0, -10));
      await tester.pump();
    }
    expect(barOpacity(), lessThan(before), reason: 'the bar still fades');
    expect(
      tester.widget(find.byType(AssetFilmstrip)),
      same(strip),
      reason: 'and is not built again for it',
    );
    await finger.up();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a comparison scrolled out of its list reads no frames', (
    tester,
  ) async {
    final gif = img.GifEncoder();
    for (var i = 0; i < 4; i++) {
      gif.addFrame(
        img.Image(width: 40, height: 20)..clear(img.ColorRgb8(i * 60, 0, 0)),
        duration: 10,
      );
    }
    final bytes = gif.finish()!;
    final player = (await tester.runAsync(
      () => AnimationComparisonPlayer.prepare(bytes, bytes),
    ))!;
    var frames = 0;
    player.addListener(() => frames++);
    await tester.pumpWidget(
      _app(
        ListView(
          children: [
            _Kept(player: player),
            for (var i = 0; i < 40; i++) const SizedBox(height: 300),
          ],
        ),
      ),
    );
    Future<int> second() async {
      final before = frames;
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      return frames - before;
    }

    final list = tester.state<ScrollableState>(find.byType(Scrollable));
    expect(await second(), greaterThan(5));
    // Just out of view, still laid out; then far away, only kept alive.
    for (final away in [230.0, 3000.0]) {
      list.position.jumpTo(away);
      await tester.pump();
      expect(await second(), 0, reason: 'at $away');
    }
    list.position.jumpTo(0);
    await tester.pump();
    expect(await second(), greaterThan(5), reason: 'plays on once shown');
  });

  testWidgets('a hidden tab does not animate', (tester) async {
    var ticks = 0;
    Widget tabs(int current) => _app(
      SwipeableTabs(
        currentIndex: current,
        onPageChanged: (_) {},
        children: [
          const Text('library'),
          _Spinner(onTick: () => ticks++),
        ],
      ),
    );
    Future<int> second() async {
      final before = ticks;
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      return ticks - before;
    }

    await tester.pumpWidget(tabs(1));
    expect(await second(), greaterThan(30));
    await tester.pumpWidget(tabs(0));
    await second();
    expect(await second(), 0);

    // In view during a swipe, before the tab is the current one.
    final finger = await tester.startGesture(const Offset(600, 300));
    await finger.moveBy(const Offset(-40, 0));
    await finger.moveBy(const Offset(-200, 0));
    await tester.pump();
    expect(await second(), greaterThan(30));
    await finger.up();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpWidget(tabs(1));
    expect(await second(), greaterThan(30));
  });
}

/// As the compress screen holds it: alive while scrolled away.
class _Kept extends StatefulWidget {
  const _Kept({required this.player});
  final AnimationComparisonPlayer player;
  @override
  State<_Kept> createState() => _KeptState();
}

class _KeptState extends State<_Kept>
    with SingleTickerProviderStateMixin, AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  @override
  void initState() {
    super.initState();
    widget.player.play(this, hidden: () => scrolledOut(context));
  }

  @override
  void dispose() {
    widget.player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return const SizedBox(height: 200);
  }
}

class _Spinner extends StatefulWidget {
  const _Spinner({required this.onTick});
  final VoidCallback onTick;
  @override
  State<_Spinner> createState() => _SpinnerState();
}

class _SpinnerState extends State<_Spinner>
    with SingleTickerProviderStateMixin {
  late final _spin = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 1),
  )..addListener(widget.onTick);
  @override
  void initState() {
    super.initState();
    unawaited(_spin.repeat());
  }

  @override
  void dispose() {
    _spin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

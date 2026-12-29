import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/features/library/presentation/library_screen.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:hayn/features/library/presentation/widgets/animated_asset_image.dart';
import 'package:hayn/features/library/presentation/widgets/selection_toolbar.dart';
import 'package:hayn/features/video_ops/data/video_batch.dart';
import 'package:hayn/features/video_ops/presentation/video_batch_screen.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;
import 'package:hayn/src/rust/frb_generated.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_size_batch.dart';

class _Library extends LibraryNotifier {
  @override
  LibraryState build() => const LibraryState(isSelecting: true);
}

class _Index extends MediaIndexDatabase {
  _Index() : super(NativeDatabase.memory());
  final asked = <List<String>>[];

  @override
  estimateFactsFor(List<String> ids) {
    asked.add(ids);
    return super.estimateFactsFor(ids);
  }
}

class _Estimator implements VideoBatchEstimator {
  @override
  Future<VideoBatchEstimate?> estimate(String assetId) async => (
    width: 1920,
    height: 1080,
    duration: const Duration(seconds: 30),
    fps: 30.0,
    bytes: 100 << 20,
    outcomes: {
      rust.VideoCodec.hevc: [
        for (final mb in [60, 40, 20])
          (bytes: mb << 20, alreadyCompressed: false),
      ],
    },
  );
}

// ignore: must_be_immutable
class _Photo extends AssetEntity {
  _Photo(this.bytes)
    : super(id: 'moving', typeInt: 1, width: 48, height: 32, title: 'a.gif');
  final Completer<Uint8List> bytes;
  int reads = 0;

  @override
  Future<Uint8List?> get originBytes {
    reads++;
    return bytes.future;
  }
}

void main() {
  const photos = MethodChannel('com.fluttercandies/photo_manager');
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  setUpAll(() async {
    DarkLib.initMock(api: FakeSizeApi());
    // Kept from the first call on, which must not be inside a test's own time.
    await DarkLibCore.ensureReady();
  });
  tearDownAll(DarkLib.dispose);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    messenger.setMockMethodCallHandler(photos, (_) async => null);
  });
  tearDown(() => messenger.setMockMethodCallHandler(photos, null));

  Widget app(Widget home) => MaterialApp(
    theme: AppTheme.light,
    locale: const Locale('ar'),
    supportedLocales: AppLocalizations.supportedLocales,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    home: home,
  );

  testWidgets('a tap in a selection reads its own photo only (AUD-52)', (
    tester,
  ) async {
    final index = _Index();
    final state = ProviderContainer(
      overrides: [
        libraryProvider.overrideWith(_Library.new),
        mediaIndexDatabaseProvider.overrideWithValue(index),
      ],
    );
    addTearDown(state.dispose);
    final library = state.read(libraryProvider.notifier);
    await tester.runAsync(
      () => index.upsertAll([
        for (final id in ['a', 'b', 'c'])
          MediaAssetsCompanion.insert(
            id: id,
            type: 1,
            width: const Value(4000),
            height: const Value(3000),
            sizeBytes: const Value(2 << 20),
          ),
      ]),
    );
    library.setSelection({'a', 'b'});
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: state,
        child: app(
          Scaffold(
            bottomNavigationBar: SelectionToolbar(
              hasSelection: true,
              isVideo: false,
              onCompress: () {},
              onStripMetadata: () {},
              onVideoEdit: () {},
              onTrim: null,
              onRemoveAudio: () {},
              moreActions: () => const [],
            ),
          ),
        ),
      ),
    );
    Future<void> settle() async {
      // Reading a photo goes back and forth to the platform.
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
    }

    await settle();
    expect(index.asked, [
      ['a', 'b'],
    ]);
    expect(find.textContaining('4.0 MB'), findsOneWidget);

    library.toggleSelection('c', AssetType.image);
    await tester.pump();
    await settle();
    expect(index.asked.last, ['c']);
    expect(find.textContaining('6.0 MB'), findsOneWidget);

    library.toggleSelection('a', AssetType.image);
    await tester.pump();
    await settle();
    expect(index.asked.last, isEmpty);
    expect(find.textContaining('4.0 MB'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(index.close);
  });

  // IMG-97: the thumbnails alone promise too much, so their number is not
  // shown.
  testWidgets('the chip waits for the photos, counts a GIF by its bytes, one '
      'alone not at all, and never a growth', (tester) async {
    final ready = Completer<void>();
    messenger.setMockMethodCallHandler(photos, (call) async {
      if (call.method != 'fetchEntityProperties') return null;
      await ready.future;
      return null;
    });
    final index = _Index();
    final state = ProviderContainer(
      overrides: [
        libraryProvider.overrideWith(_Library.new),
        mediaIndexDatabaseProvider.overrideWithValue(index),
      ],
    );
    addTearDown(state.dispose);
    final library = state.read(libraryProvider.notifier);
    await tester.runAsync(
      () => index.upsertAll([
        for (final (id, bytes) in [
          ('a.jpg', 5000),
          ('b.GIF', 40000),
          ('c.jpg', 600),
        ])
          MediaAssetsCompanion.insert(
            id: id,
            type: 1,
            width: const Value(4000),
            height: const Value(3000),
            title: Value(id),
            sizeBytes: Value(bytes),
          ),
      ]),
    );
    library.setSelection({'a.jpg', 'b.GIF'});
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: state,
        child: app(
          Scaffold(
            bottomNavigationBar: SelectionToolbar(
              hasSelection: true,
              isVideo: false,
              onCompress: () {},
              onStripMetadata: () {},
              onVideoEdit: () {},
              onTrim: null,
              onRemoveAudio: () {},
              moreActions: () => const [],
            ),
          ),
        ),
      ),
    );
    Future<void> settle() async {
      // Reading a photo goes back and forth to the platform.
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
    }

    await settle();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.textContaining('%'), findsNothing);
    ready.complete();
    await settle();
    // 1000 of 5000, and 18000 of 40000 as the WebP that Auto makes of a GIF.
    expect(find.textContaining('−58%'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    library.setSelection({'b.GIF'});
    await tester.pump();
    await settle();
    expect(find.textContaining('%'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    library.setSelection({'c.jpg'});
    await tester.pump();
    await settle();
    expect(find.textContaining('−0%'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(index.close);
  });

  test('more photos than one SQLite statement takes (AUD-55)', () async {
    final index = _Index();
    addTearDown(index.close);
    await index.upsertAll([
      for (final id in ['0', '39999', 'kept'])
        MediaAssetsCompanion.insert(
          id: id,
          type: 1,
          sizeBytes: const Value(10),
        ),
    ]);
    final ids = [for (var i = 0; i < 40000; i++) '$i'];
    expect(
      [for (final f in await index.estimateFactsFor(ids)) f.id],
      ['0', '39999'],
    );
    expect(await index.factsFor(ids), hasLength(2));
    await index.deleteIds(ids);
    expect((await index.modifiedDates()).keys, ['kept']);
  });

  testWidgets('a batch of 300 videos builds the rows in view (AUD-51)', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          videoBatchEstimatorProvider.overrideWithValue(_Estimator()),
        ],
        child: app(
          VideoBatchScreen(
            assetIds: [for (var i = 0; i < 300; i++) '$i'],
            initialTool: VideoBatchTool.compress,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    final rows = find.text('1920×1080', skipOffstage: false);
    expect(rows.evaluate().length, inInclusiveRange(3, 20));

    // The end of the list, and what is under it, are still reached.
    final l = AppLocalizations.of(
      tester.element(find.byType(VideoBatchScreen)),
    );
    await tester.scrollUntilVisible(
      find.text(l.videoQualityHigh),
      2000,
      maxScrolls: 60,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const ValueKey('299')), findsOneWidget);
    expect(find.text(l.videoBatchAdd), findsOneWidget);

    // A video taken off leaves the others in their order.
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('298')),
        matching: find.byIcon(Icons.close_rounded),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('298')), findsNothing);
    expect(find.byKey(const ValueKey('299')), findsOneWidget);
    expect(find.text(l.videoBatchCount(299)), findsOneWidget);
  });

  test(
    'the bar and the page share one read of a moving photo (AUD-25)',
    () async {
      final photo = _Photo(Completer());
      final both = [loadAnimatedAsset(photo), loadAnimatedAsset(photo)];
      await pumpEventQueue();
      expect(photo.reads, 1);
      photo.bytes.complete(Uint8List.fromList('not a picture'.codeUnits));
      expect(await Future.wait(both), [null, null]);
      // Asked again later, it is read again: it may have been edited since.
      await loadAnimatedAsset(photo);
      expect(photo.reads, 2);
    },
  );

  testWidgets('the first frame does not say the library is empty (AUD-30)', (
    tester,
  ) async {
    messenger.setMockMethodCallHandler(
      photos,
      (call) async => call.method == 'requestPermissionExtend'
          ? PermissionState.denied.index
          : null,
    );
    await tester.pumpWidget(ProviderScope(child: app(const LibraryScreen())));
    final l = AppLocalizations.of(tester.element(find.byType(LibraryScreen)));
    expect(find.text(l.libraryEmptyTitle), findsNothing);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text(l.libraryPermissionTitle), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

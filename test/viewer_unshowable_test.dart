import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:hayn/features/library/presentation/providers/asset_entity_cache.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:hayn/src/rust/frb_generated.dart';
import 'package:image/image.dart' as img;
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

// UI-64: a photo nothing can decode opens on the viewer's black background and
// ends in "couldn't show", never in an endless spinner over the library.

/// Decodes an AVIF as iOS does: to a black picture, whatever state it is in.
class _Binding extends AutomatedTestWidgetsFlutterBinding {
  int avifs = 0;

  @override
  Future<ui.Codec> instantiateImageCodecWithSize(
    ui.ImmutableBuffer buffer, {
    ui.TargetImageSizeCallback? getTargetSize,
  }) async {
    if (buffer.length != _avif.length) {
      return super.instantiateImageCodecWithSize(
        buffer,
        getTargetSize: getTargetSize,
      );
    }
    avifs++;
    return super.instantiateImageCodecWithSize(
      await ui.ImmutableBuffer.fromUint8List(
        img.encodePng(img.Image(width: 4, height: 4)),
      ),
    );
  }
}

final _avif = Uint8List.fromList([
  0, 0, 0, 20, //
  ...'ftypavif0000mif1'.codeUnits,
]);

/// DarkLib, only asked whether the picture data is damaged.
class _Api extends Fake implements DarkLibApi {
  bool damaged = false;

  @override
  Future<bool> crateApiVerifyAvifDamaged({required List<int> bytes}) async =>
      damaged;
}

class _Library extends LibraryNotifier {
  @override
  LibraryState build() => const LibraryState(
    entries: [LibraryEntry(id: 'broken', type: AssetType.image)],
  );

  @override
  Future<void> init() async {}

  @override
  Future<void> loadMore() async {}
}

/// A photo Photos makes no thumbnail for; [origin] is what its file holds.
class _Asset extends AssetEntity {
  _Asset(this.origin)
    : super(id: 'broken', typeInt: 1, width: 4920, height: 4920);

  final Uint8List? origin;

  @override
  Future<Uint8List?> thumbnailDataWithSize(
    ThumbnailSize size, {
    ThumbnailFormat format = ThumbnailFormat.jpeg,
    int quality = 95,
    PMProgressHandler? progressHandler,
    int frame = 0,
    PMCancelToken? cancelToken,
  }) async => null;

  @override
  Future<Uint8List?> get originBytes async => origin;
}

void main() {
  final binding = _Binding();
  final api = _Api();
  setUpAll(() async {
    DarkLib.initMock(api: api);
    // Here, not first inside a test: its future would belong to that test's
    // fake time, and later tests would wait on it forever.
    await DarkLibCore.ensureReady();
  });
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(AssetEntityCache.clear);

  const behind = Color(0xFFFF0000);

  /// The viewer over a red page, as it opens over the library.
  Future<AppLocalizations> open(WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [libraryProvider.overrideWith(_Library.new)],
        child: MaterialApp(
          theme: AppTheme.light,
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: const ColoredBox(
            color: behind,
            child: AssetDetailScreen(assetId: 'broken'),
          ),
        ),
      ),
    );
    await tester.pump();
    return AppLocalizations.of(tester.element(find.byType(AssetDetailScreen)));
  }

  /// Black fills the page behind whatever it shows.
  void expectBlackPage(WidgetTester tester) {
    final black = find.descendant(
      of: find.byType(PageView),
      matching: find.byWidgetPredicate(
        (w) => w is ColoredBox && w.color == Colors.black,
      ),
    );
    expect(black, findsWidgets);
    expect(
      tester.getSize(black.first),
      tester.getSize(find.byType(AssetDetailScreen)),
    );
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('a photo still loading is on black, not over the library', (
    tester,
  ) async {
    AssetEntityCache.put('broken', _Asset(null));
    await open(tester);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expectBlackPage(tester);
    await settle(tester);
  });

  final cases = <String, _Asset?>{
    'the library no longer gives it': null,
    'its file is missing': _Asset(null),
    'its bytes decode nowhere': _Asset(
      Uint8List.fromList(List.generate(64, (i) => i)),
    ),
  };
  for (final MapEntry(key: name, value: asset) in cases.entries) {
    testWidgets('says it could not show a photo when $name', (tester) async {
      if (asset != null) AssetEntityCache.put('broken', asset);
      final l = await open(tester);
      await settle(tester);
      expect(find.text(l.viewerUnshowable), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expectBlackPage(tester);
    });
  }

  // IMG-55: iOS decodes a damaged AVIF to black without an error.
  for (final damaged in [true, false]) {
    testWidgets('an AVIF, damaged $damaged, on iOS', (tester) async {
      api.damaged = damaged;
      binding.avifs = 0;
      final android = NativeImageEncoder.onAndroid;
      NativeImageEncoder.onAndroid = false;
      addTearDown(() => NativeImageEncoder.onAndroid = android);
      AssetEntityCache.put('broken', _Asset(Uint8List.fromList(_avif)));
      final l = await open(tester);
      await settle(tester);
      expect(
        find.text(l.viewerUnshowable),
        damaged ? findsOneWidget : findsNothing,
      );
      expect(binding.avifs, damaged ? 0 : greaterThan(0));
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });
  }
}

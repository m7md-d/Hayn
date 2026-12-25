import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:hayn/features/library/presentation/providers/asset_entity_cache.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:hayn/features/library/presentation/providers/thumbnail_cache.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

// AUD-64: a photo cropped in place from the open viewer shows its new picture
// at its new shape, without closing and reopening it.

class _Asset extends AssetEntity {
  _Asset(this.thumb, {required super.width, required super.height})
    : super(id: 'a', typeInt: 1);
  final Uint8List thumb;

  @override
  Future<Uint8List?> thumbnailDataWithSize(
    ThumbnailSize size, {
    ThumbnailFormat format = ThumbnailFormat.jpeg,
    int quality = 95,
    PMProgressHandler? progressHandler,
    int frame = 0,
    PMCancelToken? cancelToken,
  }) async => thumb;

  @override
  Future<String> get titleAsync async => 'a.png';
}

class _Library extends LibraryNotifier {
  @override
  LibraryState build() => const LibraryState(
    entries: [LibraryEntry(id: 'a', type: AssetType.image)],
  );
  @override
  Future<void> init() async {}
}

void main() {
  const photos = MethodChannel('com.fluttercandies/photo_manager');

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(photos, (call) async => null);
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(photos, null);
    AssetEntityCache.clear();
    ThumbnailCache.clear();
  });

  testWidgets('an open photo edited in place shows the edit', (tester) async {
    Future<Uint8List> png(int width, Color color) async =>
        (await tester.runAsync(() async {
          final recorder = ui.PictureRecorder();
          Canvas(recorder).drawColor(color, BlendMode.src);
          final image = await recorder.endRecording().toImage(width, 40);
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          return data!.buffer.asUint8List();
        }))!;
    final before = await png(80, const Color(0xFF0000FF));
    final after = await png(40, const Color(0xFFFF0000));
    AssetEntityCache.put('a', _Asset(before, width: 80, height: 40));
    ThumbnailCache.put('a', before);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [libraryProvider.overrideWith(_Library.new)],
        child: MaterialApp(
          theme: AppTheme.light,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: const AssetDetailScreen(assetId: 'a'),
        ),
      ),
    );
    final sharp = find.byKey(const ValueKey('hi-loaded'));
    Uint8List shown() =>
        (tester.widget<Image>(sharp).image as MemoryImage).bytes;
    double shape() => tester
        .widget<AspectRatio>(
          find.ancestor(of: sharp, matching: find.byType(AspectRatio)).first,
        )
        .aspectRatio;
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(shown(), same(before));
    expect(shape(), 2);

    // What the library does with an in-place output (ingestNewAssets).
    AssetEntityCache.put('a', _Asset(after, width: 40, height: 40));
    ThumbnailCache.evict('a');
    await tester.pump();
    expect(
      find.byWidgetPredicate(
        (w) => w is Image && w.image == MemoryImage(before),
      ),
      findsWidgets,
      reason: 'the old picture stays until the new one is read',
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(shown(), same(after));
    expect(shape(), 1);
    expect(
      find.byWidgetPredicate(
        (w) => w is Image && w.image == MemoryImage(before),
      ),
      findsNothing,
      reason: 'nothing of the old one shows under it',
    );
  });
}

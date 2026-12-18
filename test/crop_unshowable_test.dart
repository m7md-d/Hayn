import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/image_ops/presentation/crop_screen.dart';
import 'package:hayn/features/library/presentation/providers/asset_entity_cache.dart';
import 'package:hayn/shared/widgets/widgets.dart';
import 'package:image/image.dart' as img;
import 'package:photo_manager/photo_manager.dart';

// UI-64 for the crop screen: bytes nothing decodes (a damaged file Android's
// decoder gave back as it was) end in "couldn't show", not in a decode error
// and an empty canvas.

class _Asset extends AssetEntity {
  _Asset(this.thumbnail)
    : super(id: 'photo', typeInt: 1, width: 64, height: 48);

  final Uint8List thumbnail;

  @override
  Future<Uint8List?> thumbnailDataWithSize(
    ThumbnailSize size, {
    ThumbnailFormat format = ThumbnailFormat.jpeg,
    int quality = 95,
    PMProgressHandler? progressHandler,
    int frame = 0,
    PMCancelToken? cancelToken,
  }) async => thumbnail;
}

void main() {
  tearDown(AssetEntityCache.clear);

  Future<AppLocalizations> open(WidgetTester tester, Uint8List bytes) async {
    AssetEntityCache.put('photo', _Asset(bytes));
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: AppTheme.light,
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: const CropScreen(assetId: 'photo'),
        ),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    return AppLocalizations.of(tester.element(find.byType(CropScreen)));
  }

  bool canContinue(WidgetTester tester) =>
      tester.widget<HaynModalAppBar>(find.byType(HaynModalAppBar)).onDone !=
      null;

  testWidgets('bytes that decode nowhere say so', (tester) async {
    final l = await open(
      tester,
      Uint8List.fromList(List.generate(64, (i) => i)),
    );
    expect(tester.takeException(), isNull);
    expect(find.text(l.viewerUnshowable), findsOneWidget);
    expect(canContinue(tester), isFalse);
  });

  testWidgets('a picture opens', (tester) async {
    final png = img.encodePng(img.Image(width: 64, height: 48));
    final l = await open(tester, Uint8List.fromList(png));
    expect(tester.takeException(), isNull);
    expect(find.text(l.viewerUnshowable), findsNothing);
    expect(canContinue(tester), isTrue);
  });
}

import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/image_ops/data/current_asset_bytes.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/image_ops/data/native_in_place_editor.dart';
import 'package:hayn/features/image_ops/domain/compress_edit_spec.dart';
import 'package:hayn/features/image_ops/presentation/compress_screen.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:photo_manager/photo_manager.dart';

// AUD-74 on both platforms: a photo edited in another app while the save
// screen is open on it, then "replace original". The edit must be in what
// takes its place, not the picture of the older preview. The test photos are
// left in the gallery (`hayn-test-stale-*`).
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  Uint8List flat(int r, int g, int b) => img.encodeJpg(
    img.fill(img.Image(width: 640, height: 480), color: img.ColorRgb8(r, g, b)),
  );

  for (final edited in [true, false]) {
    testWidgets(
      edited ? 'the edit is kept' : 'an unedited photo uses the preview',
      (tester) async {
        expect(await DarkLibCore.ensureReady(), isTrue);
        expect(
          (await PhotoManager.requestPermissionExtend()).hasAccess,
          isTrue,
        );
        final asset = (await GallerySaver.saveImage(
          flat(20, 40, 220),
          filename: 'hayn-test-stale-$edited.jpg',
        ))!;
        final db = MediaIndexDatabase(NativeDatabase.memory());
        final container = ProviderContainer(
          overrides: [mediaIndexDatabaseProvider.overrideWithValue(db)],
        );
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: AppTheme.light,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              locale: const Locale('en'),
              home: const SizedBox.shrink(),
            ),
          ),
        );
        Navigator.of(tester.element(find.byType(SizedBox).first)).push(
          MaterialPageRoute<void>(
            builder: (_) => CompressScreen(
              assetIds: [asset.id],
              edit: const CropCompressEdit(
                rotationQuarters: 0,
                flipH: false,
                flipV: false,
                cropFraction: Rect.fromLTWH(0, 0, 0.5, 0.5),
                outWidth: 320,
                outHeight: 240,
              ),
            ),
          ),
        );
        // The preview's own result is ready.
        await _until(
          tester,
          () =>
              find.text('Save').evaluate().isNotEmpty &&
              find.text('Compressing…').evaluate().isEmpty,
        );
        await _pumpFor(tester, const Duration(seconds: 3));

        if (edited) {
          final edit = await NativeInPlaceEditor.editInPlace(
            assetId: asset.id,
            bytes: flat(220, 40, 20),
            format: 'jpeg',
          );
          expect(edit.status, InPlaceStatus.ok, reason: edit.reason);
        }
        await tester.tap(find.text('Save').first);
        await _until(tester, () {
          final tasks = container.read(taskRunnerProvider);
          return tasks.isNotEmpty && tasks.single.status != TaskStatus.running;
        });
        expect(
          container.read(taskRunnerProvider).single.status,
          TaskStatus.completed,
        );

        final now = (await AssetEntity.fromId(asset.id))!;
        final shown = (await now.thumbnailDataWithSize(
          const ThumbnailSize(200, 200),
        ))!;
        final pixel = img.decodeImage(shown)!.getPixel(50, 50);
        debugPrint(
          'edited $edited: shown ${pixel.r},${pixel.g},${pixel.b}, '
          '${(await CurrentAssetBytes.read(now))!.length} bytes, '
          '${now.width}x${now.height}',
        );
        expect(pixel.r > pixel.b, edited, reason: 'red is the edit');

        await tester.pumpWidget(const SizedBox.shrink());
        await _pumpFor(tester, const Duration(milliseconds: 300));
        container.dispose();
        await db.close();
      },
    );
  }
}

Future<void> _pumpFor(WidgetTester tester, Duration time) async {
  final end = DateTime.now().add(time);
  while (DateTime.now().isBefore(end)) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _until(WidgetTester tester, bool Function() done) async {
  final end = DateTime.now().add(const Duration(seconds: 60));
  while (!done()) {
    if (DateTime.now().isAfter(end)) fail('timed out');
    await tester.pump(const Duration(milliseconds: 50));
  }
}

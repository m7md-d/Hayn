import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/image_ops/data/image_crop_task.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:hayn/features/trash/data/trash_repository.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:photo_manager/photo_manager.dart';

// AUD-64: a photo cropped in place, its viewer open: the viewer shows the
// crop, at its shape. Adds one small photo to the gallery.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the open viewer shows a crop made in place', (tester) async {
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    // Red on the left, blue on the right; the crop keeps the blue.
    final picture = img.Image(width: 1600, height: 1200);
    for (final p in picture) {
      p.x < 800 ? p.setRgb(220, 30, 30) : p.setRgb(30, 60, 220);
    }
    final photo = (await GallerySaver.saveImage(
      img.encodeJpg(picture, quality: 90),
      filename: 'viewer-edited.jpg',
    ))!;
    final db = MediaIndexDatabase(NativeDatabase.memory());
    final state = ProviderContainer(
      overrides: [mediaIndexDatabaseProvider.overrideWithValue(db)],
    );
    addTearDown(() async {
      state.dispose();
      await db.close();
    });
    await state.read(libraryProvider.notifier).ingestNewAssets([photo.id]);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: state,
        child: MaterialApp(
          theme: AppTheme.dark,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: AssetDetailScreen(assetId: photo.id),
        ),
      ),
    );

    final sharp = find.byKey(const ValueKey('hi-loaded'));
    // The frame's shape, and the red at the left of the picture on screen.
    Future<(double, num)> shown() async {
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      final image = tester.widget<Image>(sharp).image as MemoryImage;
      final pixels = img.decodeImage(image.bytes)!;
      final frame = find.ancestor(
        of: sharp,
        matching: find.byType(AspectRatio),
      );
      return (
        tester.widget<AspectRatio>(frame.first).aspectRatio,
        pixels.getPixel(pixels.width ~/ 4, pixels.height ~/ 2).r,
      );
    }

    final (shape, red) = await shown();
    expect(shape, closeTo(4 / 3, .01));
    expect(red, greaterThan(180));

    await state
        .read(taskRunnerProvider.notifier)
        .enqueue(
          ImageCropTask(
            assetId: photo.id,
            rotationQuarters: 0,
            flipH: false,
            flipV: false,
            cropFraction: const Rect.fromLTWH(.5, 0, .5, 1),
            replaceOriginal: true,
            trash: state.read(trashRepositoryProvider),
          ),
        );
    final (newShape, newRed) = await shown();
    expect(state.read(taskRunnerProvider).single.status, TaskStatus.completed);
    expect(newShape, closeTo(2 / 3, .01));
    expect(newRed, lessThan(80));
  });
}

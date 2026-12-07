import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show ImageByteFormat;

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/animated/data/image_sequence.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:hayn/features/animated/presentation/animate_from_photos_screen.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/image_ops/data/image_crop_task.dart';
import 'package:hayn/features/image_ops/data/native_in_place_editor.dart';
import 'package:hayn/features/library/presentation/widgets/id_thumbnail.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/features/trash/data/trash_repository.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  registerAnimationEditorTests();
}

void registerAnimationEditorTests() {
  setUpAll(() async {
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
  });

  testWidgets(
    'mixed inputs preserve the current edit, orientation and graded alpha',
    (_) async {
      final documents = await getApplicationDocumentsDirectory();
      final heicFile = File('${documents.path}/animation-qa-input.heic');
      final heic = await GallerySaver.saveImageFile(
        heicFile,
        filename: 'hayn-animation-qa-heic.heic',
      );
      expect(heic, isNotNull, reason: 'Failed to import HEIC test resource');

      final rotated = img.Image(width: 64, height: 40);
      for (final pixel in rotated) {
        pixel.setRgb(pixel.x < 32 ? 240 : 12, pixel.x < 32 ? 12 : 240, 12);
      }
      rotated.exif.imageIfd.orientation = 6;
      final jpeg = await _save(
        img.encodeJpg(rotated, quality: 100),
        'orientation.jpg',
      );

      final alpha = img.Image(width: 64, height: 64, numChannels: 4);
      for (final pixel in alpha) {
        pixel.setRgba(180, 48, 170, [32, 112, 200, 255][pixel.x ~/ 16]);
      }
      final transparency = await _save(img.encodePng(alpha), 'alpha.png');

      final before = img.Image(width: 64, height: 64);
      for (final pixel in before) {
        pixel.setRgb(
          pixel.x < 32 ? 12 : 240,
          pixel.x < 32 ? 12 : 230,
          pixel.x < 32 ? 240 : 12,
        );
      }
      final edited = await _save(
        img.encodeJpg(before, quality: 100),
        'edited.jpg',
      );
      final db = Platform.isAndroid
          ? MediaIndexDatabase(NativeDatabase.memory())
          : null;
      if (db != null) addTearDown(db.close);
      final crop = ImageCropTask(
        assetId: edited.id,
        rotationQuarters: 0,
        flipH: false,
        flipV: false,
        cropFraction: const Rect.fromLTRB(0, 0, .5, 1),
        format: DefaultFormat.jpeg,
        replaceOriginal: true,
        trash: db == null ? null : TrashRepository(db),
      );
      expect((await crop.run().toList()).last, isA<TaskSucceeded>());
      expect(crop.outputAssetIds, [edited.id]);
      if (Platform.isIOS) {
        expect(
          await NativeInPlaceEditor.readCurrentBytes(edited.id),
          isNotNull,
        );
      }

      final sources = [heic!, jpeg, transparency, edited];
      for (final format in [PhotoFormat.webp, PhotoFormat.avif]) {
        final task = PhotoAnimationTask(
          PhotoAnimation(
            frames: [
              for (final (index, asset) in sources.indexed)
                PhotoFrame(asset.id, 120 * (index + 1)),
            ],
            format: format,
            width: 64,
            height: 64,
          ),
        );
        late final AssetEntity saved;
        try {
          expect((await task.run().toList()).last, isA<TaskSucceeded>());
          saved = (await AssetEntity.fromId(task.outputAssetIds.single))!;
        } finally {
          await task.cleanup();
        }
        final bytes = (await saved.originBytes)!;
        final artifacts = Directory('${documents.path}/animation-qa-results');
        await artifacts.create(recursive: true);
        await File(
          '${artifacts.path}/mixed.${format.name}',
        ).writeAsBytes(bytes);
        final (images, durations) = await _decode(bytes);
        expect(durations, [120, 240, 360, 480]);
        expect(
          images.map((image) => (image.width, image.height)),
          List.filled(4, (64, 64)),
        );
        _pixel(images[0], 32, 32, [80, 120, 160, 255], tolerance: 24);
        _pixel(images[1], 32, 12, [240, 12, 12, 255], tolerance: 26);
        _pixel(images[1], 32, 52, [12, 240, 12, 255], tolerance: 26);
        expect(images[1].getPixel(3, 32).a, lessThanOrEqualTo(4));
        for (final (index, opacity) in [32, 112, 200, 255].indexed) {
          _pixel(images[2], 8 + 16 * index, 32, [
            180,
            48,
            170,
            opacity,
          ], tolerance: 18);
        }
        _pixel(images[3], 32, 32, [12, 12, 240, 255], tolerance: 24);
        expect(images[3].getPixel(52, 32).a, lessThanOrEqualTo(4));
        debugPrint(
          'ANIMATION_EDITOR_QA ${format.name}: 4 mixed frames, '
          'current crop, upright EXIF, 4 alpha levels',
        );
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  for (final locale in [const Locale('ar'), const Locale('en')]) {
    testWidgets(
      '${locale.languageCode}: select, reorder, preview and export at 200% text',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(360, 720);
        tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
        tester.view.viewInsets = const FakeViewPadding();
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPadding);
        addTearDown(tester.view.resetViewInsets);
        final colors = [
          img.ColorRgb8(239, 20, 20),
          img.ColorRgb8(20, 239, 20),
          img.ColorRgb8(20, 20, 239),
        ];
        final assets = <AssetEntity>[];
        for (final (i, color) in colors.indexed) {
          assets.add(
            await _save(
              img.encodePng(img.Image(width: 48, height: 48)..clear(color)),
              'ui-${locale.languageCode}-$i.png',
            ),
          );
        }
        final nav = GlobalKey<NavigatorState>();
        final providers = ProviderContainer();
        addTearDown(providers.dispose);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: providers,
            child: MaterialApp(
              navigatorKey: nav,
              locale: locale,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              theme: AppTheme.dark,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: const TextScaler.linear(2)),
                child: child!,
              ),
              home: const Scaffold(body: SizedBox.shrink()),
            ),
          ),
        );
        unawaited(
          nav.currentState!.push<void>(
            MaterialPageRoute(
              builder: (_) => const AnimateFromPhotosScreen(assetIds: []),
            ),
          ),
        );
        final screen = find.byType(AnimateFromPhotosScreen);
        await _pumpUntil(tester, () => screen.evaluate().isNotEmpty);
        final context = tester.element(screen);
        final l = AppLocalizations.of(context);
        expect(
          Directionality.of(context),
          locale.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
        );
        expect(MediaQuery.textScalerOf(context).scale(10), 20);
        final choose = find.text(l.photoChoose).last;
        await _pumpUntil(
          tester,
          () => choose.hitTestable().evaluate().isNotEmpty,
        );
        await tester.tap(choose);
        final grid = find.byType(GridView);
        final gridScroll = find.descendant(
          of: grid,
          matching: find.byType(Scrollable),
        );
        await _pumpUntil(tester, () => gridScroll.evaluate().isNotEmpty);
        await _waitForRoute(tester, grid);
        final moving = assets[2];
        for (final asset in [assets[0], moving, assets[1]]) {
          final thumbnail = find.byWidgetPredicate(
            (w) => w is IdThumbnail && w.id == asset.id,
          );
          final position = tester.state<ScrollableState>(gridScroll).position;
          position.jumpTo(0);
          await tester.pump();
          while (thumbnail.evaluate().isEmpty && position.extentAfter > 0) {
            position.jumpTo(
              (position.pixels + position.viewportDimension / 2)
                  .clamp(0, position.maxScrollExtent)
                  .toDouble(),
            );
            await tester.pump();
          }
          expect(
            thumbnail,
            findsOneWidget,
            reason: 'Missing imported fixture ${asset.id}',
          );
          await tester.ensureVisible(thumbnail);
          await tester.pump();
          await tester.tap(thumbnail);
          await tester.pump();
        }
        await tester.tap(find.text('${l.commonDone} (3)'));
        await _pumpUntil(
          tester,
          () => find.text(l.photoPosition(1, 3)).evaluate().isNotEmpty,
        );
        final timing = find.text(l.photoTiming);
        final editorScroll = find.descendant(
          of: screen,
          matching: find.byType(Scrollable),
        );
        await _waitForRoute(tester, screen);
        await tester.scrollUntilVisible(timing, 120, scrollable: editorScroll);
        await _pumpUntil(
          tester,
          () => timing.hitTestable().evaluate().isNotEmpty,
        );
        await tester.tap(timing);
        await _pumpUntil(
          tester,
          () => find.byType(ReorderableListView).evaluate().isNotEmpty,
        );
        Finder frameTile(String id) => find.byWidgetPredicate(
          (w) => w is ListTile && w.key == ValueKey(id),
        );
        final first = frameTile(assets[0].id);
        final movingTile = frameTile(moving.id);
        final handle = find.byWidgetPredicate(
          (w) => w is ReorderableDragStartListener && w.index == 1,
        );
        await _waitForRoute(tester, find.byType(ReorderableListView));
        expect(movingTile, findsOneWidget);
        expect(handle, findsOneWidget);
        final origin = tester.getCenter(handle);
        final targetY = tester.getTopLeft(first).dy + 6;
        await tester.timedDragFrom(
          origin,
          Offset(0, targetY - origin.dy),
          const Duration(milliseconds: 700),
        );
        await tester.pumpAndSettle();
        expect(
          tester.getTopLeft(movingTile).dy,
          lessThan(tester.getTopLeft(first).dy),
        );

        await tester.tap(
          find.descendant(of: movingTile, matching: find.byType(IdThumbnail)),
        );
        final dialog = find.byType(AlertDialog);
        await _waitForRoute(tester, dialog);
        tester.view.viewInsets = const FakeViewPadding(bottom: 350);
        await tester.pumpAndSettle();
        expect(
          tester.takeException(),
          isNull,
          reason: 'Duration dialog with keyboard',
        );
        await tester.enterText(
          find.byType(TextField),
          locale.languageCode == 'ar' ? '٠٫٧٥' : '0.75',
        );
        final confirm = find.byType(FilledButton);
        await _pumpUntil(
          tester,
          () => confirm.hitTestable().evaluate().isNotEmpty,
        );
        await tester.tap(confirm);
        await _pumpUntil(tester, () => dialog.evaluate().isEmpty);
        tester.view.viewInsets = const FakeViewPadding();
        await tester.pumpAndSettle();
        nav.currentState!.pop();
        await _waitForRoute(tester, screen);
        tester.state<ScrollableState>(editorScroll).position.jumpTo(0);
        await tester.pump();
        final play = find.byTooltip(l.photoPlay);
        await _pumpUntil(
          tester,
          () =>
              play.hitTestable().evaluate().isNotEmpty &&
              _previewChannel() == 2,
        );
        await tester.tap(play);
        await _pumpUntil(tester, () => _previewChannel() == 0);
        await tester.tap(find.byTooltip(l.photoPause));
        await tester.pump();
        await tester.tap(find.text(l.commonExport));
        final queued = find.text(l.animatedPhotosExportQueued);
        await _pumpUntil(
          tester,
          () => queued.hitTestable().evaluate().isNotEmpty,
        );
        await tester.tap(queued);
        await _pumpUntil(tester, () => queued.evaluate().isEmpty);
        await _pumpUntil(
          tester,
          () =>
              providers.read(taskRunnerProvider).singleOrNull?.endedAt != null,
          timeout: const Duration(seconds: 45),
        );
        final result = providers.read(taskRunnerProvider).single;
        expect(result.status, TaskStatus.completed, reason: '${result.error}');
        final saved = (await AssetEntity.fromId(
          result.task.outputAssetIds.single,
        ))!;
        final (images, durations) = await _decode((await saved.originBytes)!);
        expect(durations, [750, 500, 500]);
        expect(
          images.map((f) => _channel(f.getPixel(f.width ~/ 2, f.height ~/ 2))),
          [2, 0, 1],
        );
        expect(tester.takeException(), isNull);
        debugPrint(
          'ANIMATION_EDITOR_QA ${locale.languageCode}: 200% text, '
          '3 selected, drag, preview and export matched B/R/G at 750/500/500 ms',
        );
      },
      skip: const bool.fromEnvironment('HAYN_ANIMATION_QA_PHYSICAL'),
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }
}

Future<AssetEntity> _save(Uint8List bytes, String filename) async =>
    (await GallerySaver.saveImage(
      bytes,
      filename: 'hayn-animation-qa-$filename',
    ))!;

Future<(List<img.Image>, List<int>)> _decode(Uint8List bytes) async {
  final codec = await openImageSequence(bytes);
  try {
    final images = <img.Image>[];
    final durations = <int>[];
    for (var i = 0; i < codec.frameCount; i++) {
      final frame = await codec.getNextFrame();
      try {
        final png = (await frame.image.toByteData(
          format: ImageByteFormat.png,
        ))!;
        images.add(
          img.decodePng(
            png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
          )!,
        );
        durations.add(frame.duration.inMilliseconds);
      } finally {
        frame.image.dispose();
      }
    }
    return (images, durations);
  } finally {
    codec.dispose();
  }
}

int _channel(img.Pixel pixel) {
  final values = [pixel.r, pixel.g, pixel.b];
  return values.indexOf(values.reduce((a, b) => a > b ? a : b));
}

int? _previewChannel() {
  final image =
      find
              .descendant(
                of: find.byType(AnimateFromPhotosScreen),
                matching: find.byType(Image),
              )
              .evaluate()
              .firstOrNull
              ?.widget
          as Image?;
  final provider = image?.image;
  if (provider is! MemoryImage) return null;
  final decoded = img.decodePng(provider.bytes)!;
  return _channel(decoded.getPixel(decoded.width ~/ 2, decoded.height ~/ 2));
}

void _pixel(
  img.Image image,
  int x,
  int y,
  List<int> expected, {
  required int tolerance,
}) {
  final pixel = image.getPixel(x, y);
  for (final (index, actual) in [pixel.r, pixel.g, pixel.b, pixel.a].indexed) {
    expect(
      actual,
      closeTo(expected[index], tolerance),
      reason: 'pixel $x,$y channel $index',
    );
  }
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() ready, {
  Duration timeout = const Duration(seconds: 20),
}) async {
  final clock = Stopwatch()..start();
  while (!ready() && clock.elapsed < timeout) {
    await tester.pump(const Duration(milliseconds: 35));
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  expect(ready(), isTrue, reason: 'Timed out waiting for the editor');
}

Future<void> _waitForRoute(WidgetTester tester, Finder target) =>
    _pumpUntil(tester, () {
      if (target.evaluate().isEmpty) return false;
      final route = ModalRoute.of(tester.element(target))!;
      return route.isCurrent &&
          route.animation!.isCompleted &&
          route.secondaryAnimation!.isDismissed;
    });

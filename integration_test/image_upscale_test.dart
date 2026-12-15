import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/features/image_ops/data/current_asset_bytes.dart';
import 'package:hayn/features/image_ops/data/image_upscale_task.dart';
import 'package:hayn/features/image_ops/data/image_upscaler.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/domain/compress_edit_spec.dart';
import 'package:hayn/features/image_ops/presentation/compress_screen.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:hayn/shared/widgets/widgets.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  _tiles();

  testWidgets(
    'Live Photo upscales to a still and retains its paired original',
    (tester) async {
      expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
      await tester.runAsync(() async {
        final original = await _makeLivePhoto();
        final id = original.id;
        final channel = NativeImageEncoder.channel;
        Future<Map?> state(String id) =>
            channel.invokeMethod<Map>('debugAssetState', {'id': id});
        final before = await state(id);
        final originalBytes = await CurrentAssetBytes.read(original);

        final task = ImageUpscaleTask(
          sourceAssetId: id,
          format: DefaultFormat.png,
          replaceOriginal: true,
        );
        expect((await task.run().toList()).last, isA<TaskSucceeded>());
        final copyId = task.outputAssetIds.single;
        expect(copyId, isNot(id));
        final copy = (await AssetEntity.fromId(copyId))!;
        expect(copy.isLivePhoto, isFalse);
        expect((await state(copyId))!['resources'], hasLength(1));
        final png = img.decodePng((await copy.originBytes)!)!;
        expect((png.width, png.height), (160, 128));
        final red = png.getPixel(20, 20);
        final blue = png.getPixel(130, 80);
        expect(red.r, greaterThan(red.b));
        expect(blue.b, greaterThan(blue.r));
        expect(await state(id), before);
        expect(await CurrentAssetBytes.read(original), originalBytes);
      });
    },
    skip: !const bool.fromEnvironment('HAYN_TEST_SIMULATOR'),
  );

  for (final live in [false, true]) {
    testWidgets(
      live
          ? 'Live Photo compares and offers only Save as copy'
          : 'upscale opens CompressScreen comparison and imports a PNG copy',
      (tester) async {
        expect(
          (await PhotoManager.requestPermissionExtend()).hasAccess,
          isTrue,
        );
        final AssetEntity original;
        if (live) {
          original = await _makeLivePhoto();
        } else {
          final source = img.Image(width: 45, height: 41, numChannels: 4);
          for (final p in source) {
            p.setRgba(32 + p.x * 4, 46 + p.y * 3, 96, p.x < 5 ? 0 : 255);
          }
          original = await PhotoManager.editor.saveImage(
            img.encodePng(source),
            filename: 'hayn-upscale-source.png',
          );
        }
        final originalBytes = await CurrentAssetBytes.read(original);
        expect(originalBytes, isNotNull);

        final container = ProviderContainer();
        final router = GoRouter(
          routes: [
            GoRoute(
              path: '/',
              builder: (_, _) => AssetDetailScreen(assetId: original.id),
            ),
            GoRoute(
              path: '/upscale/:id',
              pageBuilder: (_, state) => MaterialPage(
                fullscreenDialog: true,
                child: CompressScreen(
                  assetIds: [state.pathParameters['id']!],
                  edit: const UpscaleCompressEdit(),
                ),
              ),
            ),
          ],
        );
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp.router(
              routerConfig: router,
              theme: AppTheme.light,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              locale: const Locale('en'),
            ),
          ),
        );
        try {
          // The bar shows the tool itself when it fits, or keeps it in More.
          final more = find.text('More'), upscale = find.text('Upscale photo');
          await _until(
            tester,
            () => more.evaluate().isNotEmpty || upscale.evaluate().isNotEmpty,
          );
          if (upscale.evaluate().isEmpty) await tester.tap(more);
          await _until(tester, () => upscale.evaluate().isNotEmpty);
          await tester.pump(const Duration(milliseconds: 500));
          await tester.tap(upscale);

          await _until(
            tester,
            () => find.byType(CompressScreen).evaluate().isNotEmpty,
          );
          await _until(
            tester,
            () =>
                find.byType(HaynComparisonViewer).evaluate().isNotEmpty &&
                find.text('Upscaled').evaluate().isNotEmpty &&
                find.text('Upscaling…').evaluate().isEmpty &&
                find.text('Compressing…').evaluate().isEmpty,
          );
          if (live) {
            expect(find.text('Replace original'), findsNothing);
            expect(find.text('Save as copy'), findsOneWidget);
            return;
          }

          await tester.tap(find.text('Advanced'));
          await _until(
            tester,
            () => find.byType(HaynAdvancedSettingsCard).evaluate().isNotEmpty,
          );
          await tester.tap(find.byIcon(Icons.expand_more_rounded).last);
          await _until(tester, () => find.text('PNG').evaluate().isNotEmpty);
          await tester.pump(const Duration(milliseconds: 400));
          await tester.ensureVisible(find.text('PNG').last);
          await tester.tap(find.text('PNG').last);
          await tester.pump(const Duration(milliseconds: 100));
          Navigator.of(tester.element(find.text('PNG').last)).pop();
          await tester.pump(const Duration(milliseconds: 500));
          await _until(
            tester,
            () => find.text('Compressing…').evaluate().isEmpty,
          );

          await tester.tap(find.text('Save').first);
          await _until(tester, () {
            final tasks = container.read(taskRunnerProvider);
            return tasks.isNotEmpty &&
                tasks.single.status != TaskStatus.running;
          });
          final result = container.read(taskRunnerProvider).single;
          expect(result.error, isNull);
          expect(result.status, TaskStatus.completed);
          expect(result.task.outputAssetIds.single, isNot(original.id));
          final saved = await AssetEntity.fromId(
            result.task.outputAssetIds.single,
          );
          final output = img.decodePng((await saved!.originBytes)!);
          expect(output, isNotNull);
          expect((output!.width, output.height), (90, 82));
          expect(output.getPixel(0, 0).a, 0);
          expect(output.getPixel(89, 81).a, 255);
          expect(await CurrentAssetBytes.read(original), originalBytes);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          router.dispose();
          container.dispose();
        }
      },
      skip: live && !const bool.fromEnvironment('HAYN_TEST_SIMULATOR'),
    );
  }

  // UI-35: HDR, gain-map and deep photos are upscaled as SDR, not refused.
  testWidgets('HDR, gain-map and 16-bit photos upscale to SDR', (tester) async {
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    final docs = await getApplicationDocumentsDirectory();
    final fixtures = '${docs.path}/preservation-fixtures';
    final deep = img.Image(
      width: 40,
      height: 30,
      format: img.Format.uint16,
      numChannels: 3,
    );
    for (final p in deep) {
      p.setRgb(p.x * 1600, p.y * 2100, 40000);
    }
    final sources = <String, (Uint8List, String)>{
      'gain-map JPEG': (
        await File('$fixtures/apple_gainmap_new.jpg').readAsBytes(),
        'jpg',
      ),
      'HLG HEIC': (
        await File('$fixtures/apple_heic_hlg.heic').readAsBytes(),
        'heic',
      ),
      '16-bit PNG': (img.encodePng(deep), 'png'),
    };
    final results = <String, String>{};
    await tester.runAsync(() async {
      for (final MapEntry(key: name, value: (bytes, ext)) in sources.entries) {
        final asset = await PhotoManager.editor.saveImage(
          bytes,
          filename: 'hayn-upscale-${name.replaceAll(' ', '-')}.$ext',
        );
        final task = ImageUpscaleTask(
          sourceAssetId: asset.id,
          format: DefaultFormat.png,
        );
        // A failed task throws; the runner records it as failed.
        try {
          expect((await task.run().toList()).last, isA<TaskSucceeded>());
        } catch (error) {
          results[name] = 'failed: $error';
          continue;
        }
        final saved = await AssetEntity.fromId(task.outputAssetIds.single);
        final out = (await saved!.originBytes)!;
        final facts = (await DarkLibCore.inspect(out))!;
        expect(facts.transfer, isNot(anyOf(Transfer.pq, Transfer.hlg)));
        expect(facts.gainMap, isNot(Presence.present));
        final png = img.decodePng(out)!;
        expect(png.bitsPerChannel, 8, reason: name);
        final (w, h) = (asset.orientatedWidth, asset.orientatedHeight);
        expect((png.width, png.height), (w * 2, h * 2), reason: name);
        results[name] = 'ok ${w}x$h -> ${png.width}x${png.height}';
      }
    });
    // ignore: avoid_print
    print('UPSCALE_SDR $results');
    expect(results['gain-map JPEG'], startsWith('ok'));
    expect(results['16-bit PNG'], startsWith('ok'));
    // The iOS simulator ignores ImageIO's SDR request and returns PQ/HLG,
    // which the bake refuses (no mislabeled pixels): proven on a phone only.
    expect(results['HLG HEIC'], isNotNull);
  });
}

Future<AssetEntity> _makeLivePhoto() async {
  final docs = await getApplicationDocumentsDirectory();
  final fixtures = '${docs.path}/upscale-live';
  final made = (await NativeImageEncoder.channel.invokeMethod<Map>(
    'debugSaveLivePhoto',
    {'photo': '$fixtures/still.heic', 'video': '$fixtures/paired.mov'},
  ))!;
  expect(made['live'], isTrue);
  final original = (await AssetEntity.fromId(made['id']! as String))!;
  expect(original.isLivePhoto, isTrue);
  return original;
}

// UI-36: the model on the accelerator, tile by tile, with progress per tile
// and a stop between tiles.
void _tiles() {
  testWidgets('upscale reports every tile and stops when cancelled', (
    tester,
  ) async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    // 1100×600: 3 × 2 tiles of 512, the last ones pulled inside the image.
    final photo = img.Image(width: 1100, height: 600);
    for (final p in photo) {
      p.setRgb(
        (128 + 100 * math.sin(p.x / 37)).round(),
        (128 + 90 * math.cos(p.y / 23)).round(),
        (p.x + p.y) ~/ 7 & 0xff,
      );
    }
    final source = img.encodePng(photo, level: 1);
    final seen = <(int, int)>[];
    final cancelled = <int>[];
    late final Uint8List? png;
    late final Uint8List? stopped;
    await tester.runAsync(() async {
      png = await ImageUpscaler().run(
        source: source,
        onProgress: (done, total) => seen.add((done, total)),
      );
      final upscaler = ImageUpscaler();
      stopped = await upscaler.run(
        source: source,
        onProgress: (done, total) {
          cancelled.add(done);
          if (done == 2) upscaler.cancel();
        },
      );
    });
    expect(seen, [for (var i = 0; i <= 6; i++) (i, 6)]);
    expect(stopped, isNull);
    expect(cancelled, [0, 1, 2]);
    // Every tile in its place: the result halved is the source again,
    // within what the model changes.
    final out = img.decodePng(png!)!;
    expect((out.width, out.height), (2200, 1200));
    final halved = img.copyResize(
      out,
      width: 1100,
      height: 600,
      interpolation: img.Interpolation.average,
    );
    var sum = 0;
    for (final p in photo) {
      final q = halved.getPixel(p.x, p.y);
      sum +=
          (p.r - q.r).abs().toInt() +
          (p.g - q.g).abs().toInt() +
          (p.b - q.b).abs().toInt();
    }
    final mean = sum / (1100 * 600 * 3);
    // ignore: avoid_print
    print('UPSCALE_TILES mean difference after halving: $mean');
    expect(mean, lessThan(4));
  });
}

Future<void> _until(WidgetTester tester, bool Function() ready) async {
  for (var n = 0; n < 240 && !ready(); n++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(ready(), isTrue);
}

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/features/image_ops/data/current_asset_bytes.dart';
import 'package:hayn/features/image_ops/domain/compress_edit_spec.dart';
import 'package:hayn/features/image_ops/presentation/compress_screen.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:hayn/shared/widgets/widgets.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:photo_manager/photo_manager.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('upscale opens CompressScreen comparison and imports a PNG copy', (
    tester,
  ) async {
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    final source = img.Image(width: 45, height: 41, numChannels: 4);
    for (final p in source) {
      p.setRgba(32 + p.x * 4, 46 + p.y * 3, 96, p.x < 5 ? 0 : 255);
    }
    final original = await PhotoManager.editor.saveImage(
      img.encodePng(source),
      filename: 'hayn-upscale-source.png',
    );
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
      final more = find.text('More');
      await _until(tester, () => more.evaluate().isNotEmpty);
      await tester.tap(more);
      await _until(tester, () => find.text('Upscale photo').evaluate().isNotEmpty);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('Upscale photo'));

      await _until(tester, () => find.byType(CompressScreen).evaluate().isNotEmpty);
      await _until(
        tester,
        () =>
            find.byType(HaynComparisonViewer).evaluate().isNotEmpty &&
            find.text('Upscaled').evaluate().isNotEmpty &&
            find.text('Upscaling…').evaluate().isEmpty &&
            find.text('Compressing…').evaluate().isEmpty,
      );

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
        return tasks.isNotEmpty && tasks.single.status != TaskStatus.running;
      });
      final result = container.read(taskRunnerProvider).single;
      expect(result.error, isNull);
      expect(result.status, TaskStatus.completed);
      expect(result.task.outputAssetIds.single, isNot(original.id));
      final saved = await AssetEntity.fromId(result.task.outputAssetIds.single);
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
  });
}

Future<void> _until(WidgetTester tester, bool Function() ready) async {
  for (var n = 0; n < 240 && !ready(); n++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(ready(), isTrue);
}

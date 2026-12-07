import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/features/image_ops/data/current_asset_bytes.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:photo_manager/photo_manager.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('photo action runs DarkLib and imports a separate PNG', (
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
          path: '/task/:id',
          builder: (_, _) => const Scaffold(body: Text('Task opened')),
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
      await _until(tester, () => find.text('Task opened').evaluate().isNotEmpty);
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

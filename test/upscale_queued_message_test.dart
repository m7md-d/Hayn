import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/heavy_work.dart';
import 'package:hayn/core/isolates/media_task.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/image_ops/data/image_compress_task.dart';
import 'package:hayn/features/image_ops/data/image_upscale_task.dart';
import 'package:hayn/features/image_ops/domain/compress_edit_spec.dart';
import 'package:hayn/features/image_ops/presentation/compress_screen.dart';
import 'package:hayn/features/library/presentation/providers/asset_entity_cache.dart';
import 'package:hayn/shared/widgets/buttons.dart';
import 'package:hayn/src/rust/api/upscale.dart';
import 'package:hayn/src/rust/engine/inspect.dart';
import 'package:hayn/src/rust/frb_generated.dart';
import 'package:image/image.dart' as img;
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/pump_until.dart';

// UI-67: saving an upscaled photo says an upscale was queued, not a
// compression; compressing still says compression.

final _png = Uint8List.fromList(img.encodePng(img.Image(width: 8, height: 6)));

/// An upscale with no tiles left for the model: the result is ready at once.
class _Job extends Fake implements ImageUpscaleJob {
  @override
  int tileCount() => 0;
  @override
  Future<Uint8List> finish() async => _png;
  @override
  void dispose() {}
}

class _DarkLib extends Fake implements DarkLibApi {
  @override
  Future<Facts> crateApiInspectInspectImage({required List<int> bytes}) async =>
      const Facts(
        transfer: Transfer.noHdrSignal,
        gainMap: Presence.absent,
        alpha: Presence.absent,
        width: 8,
        height: 6,
        orientation: 1,
        bitDepth: 8,
      );
  @override
  Future<ImageUpscalePlan> crateApiUpscalePlanImageUpscale({
    required List<int> source,
    required bool allowLarge,
  }) async => const ImageUpscalePlan(
    platformDecode: false,
    large: false,
    workingBytes: 1,
  );
  @override
  Future<ImageUpscaleJob> crateApiUpscaleOpenImageUpscale({
    required List<int> source,
    Uint8List? normalized,
    String? output,
  }) async => _Job();
}

class _Runner extends TaskRunner {
  final enqueued = <MediaTask>[];
  @override
  Future<void> enqueue(MediaTask task) async => enqueued.add(task);
}

class _Asset extends AssetEntity {
  _Asset() : super(id: 'photo', typeInt: 1, width: 8, height: 6);
  @override
  Future<Uint8List?> thumbnailDataWithSize(
    ThumbnailSize size, {
    ThumbnailFormat format = ThumbnailFormat.jpeg,
    int quality = 95,
    PMProgressHandler? progressHandler,
    int frame = 0,
    PMCancelToken? cancelToken,
  }) async => _png;
  @override
  Future<Uint8List?> get originBytes async => _png;
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const upscaler = MethodChannel('hayn/upscale');
  setUpAll(() async {
    DarkLib.initMock(api: _DarkLib());
    // Cached once for the app: made here, outside any test's fake clock, or
    // the second test would wait on the first one's.
    await DarkLibCore.ensureReady();
  });
  setUp(() {
    // A test that ends inside a job would hold the next one's.
    HeavyWork.instance = HeavyWork();
    SharedPreferences.setMockInitialValues({});
    AssetEntityCache.put('photo', _Asset());
    messenger.setMockMethodCallHandler(upscaler, (_) async => null);
  });
  tearDown(() {
    AssetEntityCache.clear();
    messenger.setMockMethodCallHandler(upscaler, null);
  });

  for (final (upscale, locale, message) in [
    (true, 'ar', 'أُضيفت مهمة رفع الدقة'),
    (true, 'en', 'Upscale task queued'),
    (false, 'ar', 'أُضيفت مهمة ضغط'),
    (false, 'en', 'Compression task queued'),
  ]) {
    testWidgets('saving says "$message"', (tester) async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      final db = MediaIndexDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final runner = _Runner();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            taskRunnerProvider.overrideWith(() => runner),
            mediaIndexDatabaseProvider.overrideWithValue(db),
          ],
          child: MaterialApp(
            theme: AppTheme.light,
            locale: Locale(locale),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => CompressScreen(
                      assetIds: const ['photo'],
                      edit: upscale ? const UpscaleCompressEdit() : null,
                    ),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      final buttons = find.byType(HaynPrimaryButton);
      await pumpUntil(
        tester,
        () =>
            buttons.evaluate().isNotEmpty &&
            tester.widget<HaynPrimaryButton>(buttons.last).onPressed != null,
      );
      await tester.pump(const Duration(milliseconds: 400)); // the page's slide
      await tester.tap(buttons.last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(
        runner.enqueued.single,
        upscale ? isA<ImageUpscaleTask>() : isA<ImageCompressTask>(),
      );
      expect(find.text(message), findsOneWidget);
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(seconds: 1));
    });
  }
}

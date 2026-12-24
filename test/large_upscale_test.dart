import 'dart:async';
import 'dart:io';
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
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/core/storage/app_temp_cleanup.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/image_ops/data/image_upscale_task.dart';
import 'package:hayn/features/image_ops/data/large_upscale.dart';
import 'package:hayn/features/image_ops/domain/compress_edit_spec.dart';
import 'package:hayn/features/image_ops/presentation/compress_screen.dart';
import 'package:hayn/features/library/presentation/providers/asset_entity_cache.dart';
import 'package:hayn/features/settings/providers/advanced_preferences.dart';
import 'package:hayn/src/rust/api/upscale.dart';
import 'package:hayn/src/rust/engine/inspect.dart';
import 'package:hayn/src/rust/frb_generated.dart';
import 'package:image/image.dart' as img;
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/pump_until.dart';

// IMG-75: a photo above the upscale's limit, with the limit turned off.

final _png = Uint8List.fromList(img.encodePng(img.Image(width: 8, height: 6)));

/// Each tile waits for [next].
class _Job extends Fake implements ImageUpscaleJob {
  _Job(this.output);
  final String output;
  static var next = Completer<void>();

  @override
  int tileCount() => 100;
  @override
  Future<Uint8List> tile({required int index}) async {
    await next.future;
    next = Completer<void>();
    return Uint8List(1);
  }

  @override
  Future<void> put({required int index, required List<int> enlarged}) async =>
      File(output).writeAsBytesSync(_png);
  @override
  void dispose() {}
}

class _DarkLib extends Fake implements DarkLibApi {
  bool? allowed;
  String? output;

  @override
  Future<Facts> crateApiInspectInspectImage({required List<int> bytes}) async =>
      const Facts(
        transfer: Transfer.noHdrSignal,
        gainMap: Presence.absent,
        alpha: Presence.absent,
        width: 8064,
        height: 6048,
        orientation: 1,
        bitDepth: 8,
      );
  @override
  Future<ImageUpscalePlan> crateApiUpscalePlanImageUpscale({
    required List<int> source,
    required bool allowLarge,
  }) async {
    allowed = allowLarge;
    if (!allowLarge) throw 'tooLarge';
    return const ImageUpscalePlan(
      platformDecode: false,
      large: true,
      workingBytes: 1,
    );
  }

  @override
  Future<ImageUpscaleJob> crateApiUpscaleOpenImageUpscale({
    required List<int> source,
    Uint8List? normalized,
    String? output,
  }) async => _Job(this.output = output!);
}

class _Asset extends AssetEntity {
  _Asset() : super(id: 'photo', typeInt: 1, width: 8064, height: 6048);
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
  const photos = MethodChannel('com.fluttercandies/photo_manager');
  final darklib = _DarkLib();
  late Directory temp;
  setUpAll(() async {
    DarkLib.initMock(api: darklib);
    await DarkLibCore.ensureReady();
  });
  setUp(() {
    // A test that ends inside a job would hold the next one's.
    HeavyWork.instance = HeavyWork();
    temp = Directory.systemTemp.createTempSync('large-upscale-');
    AppTempCleanup.setTempDirProviderForTest(() async => temp);
    AssetEntityCache.put('photo', _Asset());
    messenger.setMockMethodCallHandler(upscaler, (_) async => Uint8List(1));
  });
  tearDown(() {
    AssetEntityCache.clear();
    AppTempCleanup.setTempDirProviderForTest(null);
    messenger.setMockMethodCallHandler(upscaler, null);
    temp.deleteSync(recursive: true);
  });

  test('the time left follows the pace of the last tiles', () {
    var now = Duration.zero;
    final pace = TilePace(clock: () => now);
    expect(pace.left(0, 100), isNull);
    // The first tile loads the model: 5 s that no other tile takes.
    now = const Duration(seconds: 5);
    expect(pace.left(1, 100), isNull);
    Duration? left;
    for (var done = 2; done <= 40; done++) {
      now += const Duration(milliseconds: 200);
      left = pace.left(done, 100);
      if (done < 4) expect(left, isNull, reason: '$done');
    }
    expect(left, const Duration(seconds: 12));
    // The phone warms up and each tile takes twice as long.
    for (var done = 41; done <= 70; done++) {
      now += const Duration(milliseconds: 400);
      left = pace.left(done, 100);
    }
    expect(left, const Duration(seconds: 12));
    expect(pace.left(100, 100), Duration.zero);
  });

  Future<void> open(WidgetTester tester, {required bool on}) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final db = MediaIndexDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final container = ProviderContainer(
      overrides: [mediaIndexDatabaseProvider.overrideWithValue(db)],
    );
    addTearDown(container.dispose);
    await container.read(advancedSettingsProvider.notifier).setLargeUpscale(on);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light,
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: const CompressScreen(
            assetIds: ['photo'],
            edit: UpscaleCompressEdit(),
          ),
        ),
      ),
    );
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('the bar moves with the tiles and shows the time left', (
    tester,
  ) async {
    await open(tester, on: true);
    await pumpUntil(tester, () => darklib.output != null);
    expect(darklib.allowed, isTrue);
    expect(darklib.output, startsWith(temp.path));
    double bar() => tester
        .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
        .value!;
    final left = find.textContaining('الوقت المقدّر المتبقي');
    await pumpUntil(
      tester,
      () => find.byType(LinearProgressIndicator).evaluate().isNotEmpty,
    );
    expect(left, findsNothing);
    for (var done = 1; done <= 6; done++) {
      _Job.next.complete();
      await pumpUntil(tester, () => (bar() - done / 100).abs() < .001);
    }
    expect(left, findsOneWidget);
    expect(
      tester.widget<Text>(left).data,
      matches(RegExp(r'^الوقت المقدّر المتبقي \d+:\d\d$')),
    );

    // Leaving stops the work and takes the file with it.
    expect(File(darklib.output!).existsSync(), isTrue);
    await tester.pumpWidget(const SizedBox());
    _Job.next.complete();
    await pumpUntil(tester, () => temp.listSync().isEmpty);
  });

  // IMG-86: tried again from the tasks, the task enlarges by itself. The
  // runner's order: cancel, end the stream, clean up.
  test('a cancelled task takes its file with it', () async {
    final library = Directory.systemTemp.createTempSync('large-upscale-lib-');
    addTearDown(() => library.deleteSync(recursive: true));
    final photo = File('${library.path}/photo.png')..writeAsBytesSync(_png);
    messenger.setMockMethodCallHandler(photos, (call) async {
      return switch (call.method) {
        'fetchEntityProperties' => {
          'id': 'photo',
          'type': 1,
          'width': 8064,
          'height': 6048,
        },
        'getFullFile' => photo.path,
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(photos, null));
    darklib.output = null;
    _Job.next = Completer<void>();
    final task = ImageUpscaleTask(sourceAssetId: 'photo', allowLarge: true);
    final tiled = Completer<void>();
    final running = task.run().listen((event) {
      if (event case TaskProgress(
        phase: 'process',
        :final progress,
      ) when progress > .2 && !tiled.isCompleted) {
        tiled.complete();
      }
    });
    while (darklib.output == null) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    _Job.next.complete();
    await tiled.future.timeout(const Duration(seconds: 5));
    expect(File(darklib.output!).existsSync(), isTrue);
    await task.cancel();
    final ended = running.cancel();
    final cleaned = task.cleanup();
    // The tile it was in ends, and is written, after the cancel.
    _Job.next.complete();
    await ended;
    await cleaned;
    expect(task.holdsPayload, isFalse, reason: 'the history keeps the task');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(temp.listSync(), isEmpty);
  });

  testWidgets('with the limit on the photo is refused as before', (
    tester,
  ) async {
    darklib
      ..allowed = null
      ..output = null;
    await open(tester, on: false);
    await pumpUntil(tester, () => darklib.allowed != null);
    await settle(tester);
    expect(darklib.allowed, isFalse);
    expect(darklib.output, isNull);
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  });
}

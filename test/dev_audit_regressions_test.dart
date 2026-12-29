import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:drift/native.dart';
import 'package:ffmpeg_kit_flutter_new_min/abstract_session.dart';
import 'package:ffmpeg_kit_flutter_new_min/src/ffmpeg_kit_factory.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/shared/widgets/advanced_settings_card.dart';
import 'package:hayn/features/image_ops/data/image_compress_task.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/core/isolates/media_task.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/core/diagnostics/media_diagnostics.dart';
import 'package:hayn/core/isolates/heavy_work.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/image_ops/presentation/compress_screen.dart';
import 'package:hayn/features/library/presentation/providers/asset_entity_cache.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_timeline.dart';
import 'package:image/image.dart' as img;
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Strict `57c0385 (GREEN) -> HEAD (RED)` regression tests documented in
// `docs/37-DEV-AUDIT-REVIEW.md`. Uses only APIs present at BOTH commit
// `57c03850467d691ef0429da2a3029c36660379a0` and `HEAD`, with DarkLib left
// uninitialized so `DarkLibCore.ensureReady()` returns `false` on both.

final Uint8List _tinyPng = Uint8List.fromList(
  img.encodePng(img.Image(width: 8, height: 6)),
);

final Uint8List _noisyJpeg = () {
  final random = Random(11);
  final image = img.Image(width: 48, height: 32);
  for (final p in image) {
    p.setRgb(random.nextInt(256), random.nextInt(256), random.nextInt(256));
  }
  return Uint8List.fromList(img.encodeJpg(image, quality: 100));
}();

class _FakeAsset extends AssetEntity {
  _FakeAsset({
    required super.id,
    super.typeInt = 1,
    super.width = 48,
    super.height = 32,
  });

  @override
  Future<Uint8List?> thumbnailDataWithSize(
    ThumbnailSize size, {
    ThumbnailFormat format = ThumbnailFormat.jpeg,
    int quality = 95,
    PMProgressHandler? progressHandler,
    int frame = 0,
    PMCancelToken? cancelToken,
  }) async => _tinyPng;

  @override
  Future<Uint8List?> get originBytes async => _noisyJpeg;
}

class _RecordingRunner extends TaskRunner {
  final tasks = <MediaTask>[];
  @override
  List<TaskState> build() => const [];
  @override
  Future<void> enqueue(MediaTask task) async => tasks.add(task);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const photos = MethodChannel('com.fluttercandies/photo_manager');
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  const metadata = MethodChannel('hayn/metadata');
  const ffmpeg = MethodChannel('flutter.arthenica.com/ffmpeg_kit');
  const ffmpegEvents = MethodChannel('flutter.arthenica.com/ffmpeg_kit_event');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('hayn-dev-audit-');
  });

  tearDownAll(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  setUp(() {
    HeavyWork.instance = HeavyWork(memory: () async => null);
    SharedPreferences.setMockInitialValues({});
    messenger.setMockMethodCallHandler(paths, (_) async => tempDir.path);
  });

  tearDown(() {
    AssetEntityCache.clear();
    messenger.setMockMethodCallHandler(photos, null);
    messenger.setMockMethodCallHandler(paths, null);
    messenger.setMockMethodCallHandler(metadata, null);
    messenger.setMockMethodCallHandler(ffmpeg, null);
    messenger.setMockMethodCallHandler(ffmpegEvents, null);
  });

  test(
    'REV-02a (G1): SourceInspector must not fabricate dims via TgaDecoder',
    () async {
      final bytes = Uint8List(20)
        ..[2] =
            2 // uncompressed true-color byte pattern
        ..[12] = 1
        ..[14] = 1
        ..[16] = 0x20; // ASCII space — accepted by TgaDecoder as 32 bpp
      final facts = await SourceInspector.inspect(bytes);
      expect(facts.width, isNull);
      expect(facts.height, isNull);
    },
  );

  testWidgets(
    'REV-08 (C2): CompressScreen _waiting must not bypass debounce and duplicate encode',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);

      final db = MediaIndexDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      AssetEntityCache.put('photo', _FakeAsset(id: 'photo'));

      final encodeHold = Completer<void>();
      addTearDown(() {
        if (!encodeHold.isCompleted) encodeHold.complete();
      });
      var encodeCalls = 0;
      final qualities = <Object?>[];
      messenger.setMockMethodCallHandler(metadata, (call) async {
        if (call.method == 'encodeImage') {
          encodeCalls++;
          qualities.add((call.arguments as Map?)?['quality']);
          if (encodeCalls == 1) await encodeHold.future;
          return _noisyJpeg;
        }
        return null;
      });
      messenger.setMockMethodCallHandler(photos, (call) async {
        if (call.method == 'fetchEntityProperties') {
          return {'id': 'photo', 'type': 1, 'width': 48, 'height': 32};
        }
        if (call.method == 'getTitleAsync') return 'photo.jpg';
        if (call.method == 'getOriginBytes') return _noisyJpeg;
        return null;
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            mediaIndexDatabaseProvider.overrideWithValue(db),
            // Through the platform channel this test holds.
            defaultFormatProvider.overrideWith(_JpegDefault.new),
            formatCapabilitiesProvider.overrideWithValue(
              const FormatCapabilities(
                supportsHeic: false,
                supportsHeif: false,
                supportsWebp: false,
              ),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const CompressScreen(assetIds: ['photo']),
          ),
        ),
      );
      for (var i = 0; i < 15 && encodeCalls == 0; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(encodeCalls, 1);

      await tester.tap(find.text('Advanced'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      // Quality; the dimensions slider is under it.
      final slider = find.byType(Slider).first;
      tester.widget<Slider>(slider).onChangeEnd!(50);
      await tester.pump(const Duration(milliseconds: 360));
      // Job 1 still running -> on HEAD, _waiting = true.
      tester.widget<Slider>(slider).onChangeEnd!(40);
      // Complete Job 1 before the second 350ms debounce elapses.
      encodeHold.complete();
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();
      }
      final qualitiesBeforeDebounce = List<Object?>.of(qualities);
      await tester.pump(const Duration(milliseconds: 400));
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();
      }

      expect(
        qualitiesBeforeDebounce,
        isNot(contains(40)),
        reason:
            'must not start quality 40 before 350ms debounce elapses ($qualitiesBeforeDebounce)',
      );
      expect(
        qualities.where((q) => q == 40).length,
        1,
        reason: 'must not encode final quality 40 twice ($qualities)',
      );
    },
  );

  testWidgets('Auto is the defaults, whatever Advanced holds (AUD-49)', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final db = MediaIndexDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    AssetEntityCache.put('photo', _FakeAsset(id: 'photo'));
    final encodes = <Map<Object?, Object?>>[];
    messenger.setMockMethodCallHandler(metadata, (call) async {
      if (call.method != 'encodeImage') return null;
      encodes.add(call.arguments as Map);
      return _noisyJpeg;
    });
    final runner = _RecordingRunner();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mediaIndexDatabaseProvider.overrideWithValue(db),
          taskRunnerProvider.overrideWith(() => runner),
          defaultFormatProvider.overrideWith(_JpegDefault.new),
          formatCapabilitiesProvider.overrideWithValue(
            const FormatCapabilities(
              supportsHeic: false,
              supportsHeif: false,
              supportsWebp: false,
            ),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light,
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const CompressScreen(assetIds: ['photo']),
        ),
      ),
    );
    Future<void> settle() async {
      // The first encode may start later than that on a busy machine.
      for (var i = 0; i < 12 || encodes.isEmpty && i < 250; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    await settle();
    expect(encodes.last['quality'], 80);

    // The same settings: a look at Advanced encodes nothing.
    final first = encodes.length;
    await tester.tap(find.text('Advanced'));
    await settle();
    expect(encodes, hasLength(first));

    HaynAdvancedSettingsCard card() =>
        tester.widget(find.byType(HaynAdvancedSettingsCard));
    card().onQualityChanged(40);
    card().onKeepMetaChanged(false);
    await settle();
    expect(encodes.last['quality'], 40);
    expect(encodes.last['keepMetadata'], isFalse);

    await tester.tap(find.text('Auto').first);
    await settle();
    expect(encodes.last['quality'], 80);
    expect(encodes.last['keepMetadata'], isTrue);

    // Advanced still holds what was picked there.
    await tester.tap(find.text('Advanced'));
    await settle();
    expect(card().quality, 40);
    expect(card().keepMetadata, isFalse);

    // And Auto saves what it shows.
    await tester.tap(find.text('Auto').first);
    await settle();
    await tester.tap(find.text('Done'));
    await tester.pump(const Duration(seconds: 1));
    final task = runner.tasks.single as ImageCompressTask;
    expect(task.quality, 80);
    expect(task.keepMetadata, isTrue);
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets(
    'REV-17b (T1/T2): disposing VideoTimeline during FFprobe fallback logs no exception',
    (tester) async {
      final probeIds = <int>{};
      final ffmpegIds = <int>{};
      final cancelledIds = <int>{};
      var nextId = 700;
      messenger.setMockMethodCallHandler(ffmpegEvents, (_) async => null);
      messenger.setMockMethodCallHandler(ffmpeg, (call) async {
        switch (call.method) {
          case 'ffmpegSession':
            final id = ++nextId;
            ffmpegIds.add(id);
            return {'sessionId': id, 'createTime': 0};
          case 'asyncFFmpegSessionExecute':
            final id = (call.arguments as Map)['sessionId'] as int;
            scheduleMicrotask(() {
              FFmpegKitFactory.getFFmpegSessionCompleteCallback(id)?.call(
                AbstractSession.createFFmpegSessionFromMap({
                  'sessionId': id,
                  'command': '-thumb',
                }),
              );
            });
            return null;
          case 'ffprobeSession':
            final id = ++nextId;
            probeIds.add(id);
            return {'sessionId': id, 'createTime': 0};
          case 'cancelSession':
            final id = (call.arguments as Map)['sessionId'] as int;
            cancelledIds.add(id);
            scheduleMicrotask(() {
              if (probeIds.contains(id)) {
                FFmpegKitFactory.getFFprobeSessionCompleteCallback(id)?.call(
                  AbstractSession.createFFprobeSessionFromMap({
                    'sessionId': id,
                    'command': '-probe',
                  }),
                );
              } else if (ffmpegIds.contains(id)) {
                FFmpegKitFactory.getFFmpegSessionCompleteCallback(id)?.call(
                  AbstractSession.createFFmpegSessionFromMap({
                    'sessionId': id,
                    'command': '-thumb',
                  }),
                );
              }
            });
            return null;
          case 'abstractSessionGetReturnCode':
            final id = (call.arguments as Map)['sessionId'] as int;
            return cancelledIds.contains(id) ? 255 : 0;
          case 'getPlatform' || 'getArch':
            return 'test';
          case 'isLTSBuild':
            return false;
          case 'getExternalLibraries':
            return <String>[];
          default:
            return null;
        }
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SizedBox(
              width: 384,
              child: VideoTimeline(
                path: '/v.mp4',
                duration: 10,
                start: 2,
                end: 5,
                onChanged: (_, _, _) {},
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 40 && probeIds.isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(probeIds, isNotEmpty, reason: 'FFprobe fallback never started');
      final before = MediaDiagnostics.recent.length;

      await tester.pumpWidget(const SizedBox.shrink());
      // On 57c0385, dispose does not cancel FFprobe; finish it cleanly with rc=0
      // so both revisions terminate without hanging.
      for (final id in probeIds) {
        if (!cancelledIds.contains(id)) {
          FFmpegKitFactory.getFFprobeSessionCompleteCallback(id)?.call(
            AbstractSession.createFFprobeSessionFromMap({
              'sessionId': id,
              'command': '-probe',
            }),
          );
        }
      }
      for (var i = 0; i < 2; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
      final added = MediaDiagnostics.recent.skip(before);
      expect(
        added.where((e) => e.code == MediaDiagnosticCode.exception),
        isEmpty,
      );
    },
  );
}

class _JpegDefault extends DefaultFormatNotifier {
  @override
  DefaultFormat build() => DefaultFormat.jpeg;
}

import 'dart:io';
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/l10n/app_localizations_ar.dart';
import 'package:hayn/app/l10n/app_localizations_en.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/core/isolates/heavy_work.dart';
import 'package:hayn/core/isolates/media_task.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/features/image_ops/data/image_crop_task.dart';
import 'package:hayn/features/image_ops/data/image_probe.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/data/native_in_place_editor.dart';
import 'package:hayn/features/image_ops/data/region_image.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/image_ops/presentation/compress_screen.dart';
import 'package:hayn/features/image_ops/presentation/crop_screen.dart';
import 'package:hayn/shared/widgets/widgets.dart';
import 'package:hayn/features/image_ops/presentation/widgets/crop_canvas.dart';
import 'package:hayn/features/image_ops/presentation/widgets/region_tiles.dart';
import 'package:hayn/features/library/domain/entities/library_sort_filter.dart';
import 'package:hayn/features/library/domain/entities/media_filter.dart';
import 'package:hayn/features/library/presentation/providers/asset_entity_cache.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/src/rust/api/metadata.dart';
import 'package:hayn/src/rust/engine/inspect.dart';
import 'package:hayn/src/rust/frb_generated.dart';
import 'package:image/image.dart' as img;
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/shared/file_size.dart';
import 'support/encoded_headers.dart';

class _TransplantDarkLib extends Fake implements DarkLibApi {
  int transplantCalls = 0;
  bool failTransplant = false;

  @override
  Future<Facts> crateApiInspectInspectImage({required List<int> bytes}) async {
    return const Facts(
      transfer: Transfer.noHdrSignal,
      gainMap: Presence.absent,
      alpha: Presence.absent,
      width: 400,
      height: 300,
      orientation: 1,
      bitDepth: 8,
    );
  }

  @override
  Future<Transplanted> crateApiMetadataTransplantMetadata({
    required List<int> source,
    required List<int> target,
  }) async {
    transplantCalls++;
    if (failTransplant) throw 'transplant failed';
    return Transplanted(bytes: Uint8List.fromList(target), dropped: const []);
  }
}

class _CapturingTaskRunner extends TaskRunner {
  final List<MediaTask> enqueued = [];

  @override
  Future<void> enqueue(MediaTask task) async {
    enqueued.add(task);
  }
}

class _FakeThumbAsset extends Fake implements AssetEntity {
  _FakeThumbAsset(this.id, this.thumbBytes);

  @override
  final String id;
  final Uint8List thumbBytes;

  @override
  DateTime get modifiedDateTime => DateTime(2026);

  @override
  int get orientatedWidth => 4000;

  @override
  int get orientatedHeight => 3000;

  @override
  Future<Uint8List?> thumbnailDataWithSize(
    ThumbnailSize size, {
    ThumbnailFormat format = ThumbnailFormat.jpeg,
    int quality = 95,
    PMProgressHandler? progressHandler,
    int frame = 0,
    PMCancelToken? cancelToken,
  }) async => thumbBytes;
}

/// A photo whose readable bytes are smaller than the size the library lists,
/// as an edited iOS photo reads its rendition (IMG-51).
class _EditedAsset extends _FakeThumbAsset {
  _EditedAsset(super.id, super.thumbBytes, this.current, {this.read});

  final Uint8List current;
  final Future<void>? read;

  @override
  AssetType get type => AssetType.image;

  @override
  Future<Uint8List?> get originBytes async {
    await read;
    return current;
  }
}

class _RecordingRegion extends RegionImage {
  _RecordingRegion(this.width, this.height);

  @override
  final int width;
  @override
  final int height;

  final List<({Rect row, List<double> cuts, int sample})> requests = [];

  @override
  Future<List<ui.Image>?> tiles(Rect row, List<double> cuts, int sample) async {
    requests.add((row: row, cuts: List<double>.from(cuts), sample: sample));
    final count = cuts.length + 1;
    final out = <ui.Image>[];
    for (var i = 0; i < count; i++) {
      final c = Completer<ui.Image>();
      ui.decodeImageFromPixels(
        Uint8List(4 * 4 * 4),
        4,
        4,
        ui.PixelFormat.rgba8888,
        c.complete,
      );
      out.add(await c.future);
    }
    return out;
  }

  @override
  Future<void> close() async {}
}

void main() {
  test(
    'HeavyWorkTicket.child withdraws when parent ticket withdraws',
    () async {
      final gate = HeavyWork(maxConcurrent: 1);
      final blocker = Completer<void>();
      final firstRunning = Completer<void>();

      final f1 = gate.run<void>(
        estimateBytes: 100,
        body: () async {
          firstRunning.complete();
          await blocker.future;
        },
      );
      await firstRunning.future;

      final parent = HeavyWorkTicket();
      final child = parent.child();
      final f2 = gate.run<void>(
        estimateBytes: 100,
        ticket: child,
        body: () async {},
      );

      parent.withdraw();
      await expectLater(f2, throwsA(isA<HeavyWorkWithdrawn>()));

      blocker.complete();
      await f1;
    },
  );

  test(
    'HeavyWork.grow serializes concurrent requests against free room',
    () async {
      const mb = 1024 * 1024;
      var calls = 0;
      final gate = HeavyWork(
        maxConcurrent: 2,
        memory: () async {
          calls++;
          await Future<void>.delayed(const Duration(milliseconds: 10));
          return const DeviceMemory(available: 1000 * mb, reserve: 100 * mb);
        },
      );

      final started = Completer<void>();
      final finish = Completer<void>();
      final t1 = HeavyWorkTicket();
      final t2 = HeavyWorkTicket();
      var running = 0;

      final j1 = gate.run<void>(
        estimateBytes: 200 * mb,
        ticket: t1,
        body: () async {
          if (++running == 2) started.complete();
          await finish.future;
        },
      );
      final j2 = gate.run<void>(
        estimateBytes: 200 * mb,
        ticket: t2,
        body: () async {
          if (++running == 2) started.complete();
          await finish.future;
        },
      );
      await started.future;

      final results = await Future.wait([
        gate.grow(t1, 600 * mb),
        gate.grow(t2, 600 * mb),
      ]);
      expect(results.where((ok) => ok).length, 1);
      expect(results.where((ok) => !ok).length, 1);
      expect(calls, greaterThanOrEqualTo(4));

      finish.complete();
      await Future.wait([j1, j2]);
    },
  );

  test('LibrarySortFilter value equality prevents redundant reloads', () {
    const a = LibrarySortFilter(
      sort: LibrarySort.largestFirst,
      sizeFilter: LibrarySizeFilter.large,
      formatFilter: 'heic',
    );
    const b = LibrarySortFilter(
      sort: LibrarySort.largestFirst,
      sizeFilter: LibrarySizeFilter.large,
      formatFilter: 'heic',
    );
    const c = LibrarySortFilter(
      sort: LibrarySort.newestFirst,
      sizeFilter: LibrarySizeFilter.large,
      formatFilter: 'heic',
    );
    expect(a, equals(b));
    expect(a.hashCode, equals(b.hashCode));
    expect(a, isNot(equals(c)));
  });

  test(
    'LibraryState keeps selectionType locked when filter hides selected items',
    () {
      final s = const LibraryState().copyWith(
        entries: const [LibraryEntry(id: 'p1', type: AssetType.image)],
        selectedIds: {'p1'},
        selectionLockType: AssetType.image,
        isSelecting: true,
      );
      final switched = s.copyWith(
        filter: MediaFilter.videos,
        entries: const [LibraryEntry(id: 'v1', type: AssetType.video)],
      );
      expect(switched.selectionType, AssetType.image);
      final cleared = switched.copyWith(selectedIds: const <String>{});
      expect(cleared.selectionType, isNull);
    },
  );

  testWidgets(
    'CropCanvas emits post-transform crop coordinates matching transformRgba',
    (tester) async {
      final im = img.Image(width: 40, height: 20, numChannels: 4);
      img.fill(im, color: img.ColorRgba8(0, 0, 255, 255));
      for (var y = 0; y < 10; y++) {
        for (var x = 0; x < 20; x++) {
          im.setPixelRgba(x, y, 255, 0, 0, 255);
        }
      }
      final png = Uint8List.fromList(img.encodePng(im));

      Rect? latest;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 200,
                height: 200,
                child: CropCanvas(
                  imageBytes: png,
                  imageWidth: 40,
                  imageHeight: 20,
                  rotationQuarters: 1,
                  flipH: true,
                  flipV: false,
                  aspectRatio: null,
                  onChange: (r) => latest = r,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(latest, isNotNull);
      expect(latest!.left, closeTo(0.0, 0.02));
      expect(latest!.top, closeTo(0.0, 0.02));
      expect(latest!.right, closeTo(1.0, 0.02));
      expect(latest!.bottom, closeTo(1.0, 0.02));

      final rgba = Uint8List.fromList(im.toUint8List());
      final out = transformRgba(
        rgba,
        40,
        20,
        1,
        true,
        false,
        0.0,
        0.0,
        0.5,
        0.5,
      );
      expect(out, isNotNull);
      expect((out!.width, out.height), (10, 20));
      final decoded = img.decodePng(out.png)!;
      final px = decoded.getPixel(5, 10);
      expect((px.r, px.g, px.b), (255, 0, 0));
    },
  );

  testWidgets(
    'RegionTiles never merges non-contiguous uncached columns into one row request',
    (tester) async {
      final region = _RecordingRegion(2048, 512);
      final ctrl = TransformationController();
      addTearDown(ctrl.dispose);

      Widget buildViewer(double width) {
        return MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(1536, 512),
              devicePixelRatio: 1.0,
            ),
            child: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: width,
                  height: 512,
                  child: InteractiveViewer(
                    transformationController: ctrl,
                    maxScale: 8,
                    child: SizedBox(
                      width: 2048,
                      height: 512,
                      child: RegionTiles(
                        region: region,
                        transform: ctrl,
                        baseLongEdge: 256,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      }

      // First view only col 1 (x: 512..1024) at scale 1 so col 1 gets cached.
      ctrl.value = Matrix4.identity()..translateByDouble(-512.0, 0.0, 0.0, 1.0);
      await tester.pumpWidget(buildViewer(512));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));

      // Now widen view to show cols 0, 1, 2 (0..1536) while col 1 is cached.
      region.requests.clear();
      ctrl.value = Matrix4.identity();
      await tester.pumpWidget(buildViewer(1536));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));

      for (final req in region.requests) {
        final expectedWidth = 512.0 * req.sample * (req.cuts.length + 1);
        expect(req.row.width, lessThanOrEqualTo(expectedWidth + 0.1));
      }
    },
  );

  test(
    'Settings preferences persist across provider containers via SharedPreferences',
    () async {
      SharedPreferences.setMockInitialValues({});
      final first = ProviderContainer();
      addTearDown(first.dispose);

      await first
          .read(defaultFormatProvider.notifier)
          .setFormat(DefaultFormat.heic);
      await first
          .read(defaultQualityProvider.notifier)
          .setQuality(DefaultQuality.highest);
      await first.read(trashRetentionProvider.notifier).setRetention(30);

      // As main.dart does before the first frame (AUD-35).
      final format = await DefaultFormatNotifier.load();
      final quality = await DefaultQualityNotifier.load();
      final second = ProviderContainer(
        overrides: [
          defaultFormatProvider.overrideWith(
            () => DefaultFormatNotifier(initial: format),
          ),
          defaultQualityProvider.overrideWith(
            () => DefaultQualityNotifier(initial: quality),
          ),
        ],
      );
      addTearDown(second.dispose);

      final retention = await second
          .read(trashRetentionProvider.notifier)
          .ensureLoaded();

      expect(retention, 30);
      expect(second.read(trashRetentionProvider), 30);
      expect(second.read(defaultFormatProvider), DefaultFormat.heic);
      expect(second.read(defaultQualityProvider), DefaultQuality.highest);
    },
  );

  test('Arabic and English ARB plurals and platform-neutral copy', () {
    final ar = AppLocalizationsAr();
    final en = AppLocalizationsEn();

    expect(ar.taskItemsCount(2), 'صورتان');
    expect(ar.taskItemsCount(5), '5 صور');
    expect(ar.taskItemsCount(12), '12 صورة');
    expect(ar.timeMinutesAgo(2), 'قبل دقيقتين');
    expect(ar.timeMinutesAgo(5), 'قبل 5 دقائق');
    expect(ar.timeHoursAgo(2), 'قبل ساعتين');
    expect(ar.timeDaysAgo(2), 'قبل يومين');
    expect(ar.stripMetadataQueued(2), contains('لصورتين'));

    expect(en.deleteConfirmMessage.toLowerCase(), isNot(contains('ios')));
    expect(ar.deleteConfirmMessage.toLowerCase(), isNot(contains('ios')));
    expect(
      en.trashEmptyStateMessage(14).toLowerCase(),
      isNot(contains('surgic')),
    );
    expect(ar.trashEmptyStateMessage(14), isNot(contains('جراحي')));
  });

  final darkLibApi = _TransplantDarkLib();
  setUpAll(() async {
    DarkLib.initMock(api: darkLibApi);
    // Kept for the whole run: first asked for inside a widget test, it would
    // hang the next one, whose clock is another.
    await DarkLibCore.ensureReady();
  });

  test('Android PNG crop for WebP fails when its colours cannot be carried '
      '(IMG-45)', () async {
    final prevAndroid = NativeImageEncoder.onAndroid;
    NativeImageEncoder.onAndroid = true;
    darkLibApi.failTransplant = true;
    final dir = await Directory.systemTemp.createTemp('hayn-crop-');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('hayn/metadata');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cropImageFile') {
        final f = File('${dir.path}/crop.png');
        await f.writeAsBytes(img.encodePng(img.Image(width: 4, height: 4)));
        return {'path': f.path};
      }
      return null;
    });
    addTearDown(() async {
      NativeImageEncoder.onAndroid = prevAndroid;
      darkLibApi.failTransplant = false;
      messenger.setMockMethodCallHandler(channel, null);
      await dir.delete(recursive: true);
    });
    await expectLater(
      ImageCropTask.crop(
        encodedHeader(DefaultFormat.jpeg),
        rotationQuarters: 0,
        flipH: false,
        flipV: false,
        cropFraction: const Rect.fromLTWH(0, 0, 0.5, 0.5),
        format: DefaultFormat.webp,
        quality: 80,
        caps: const FormatCapabilities(
          supportsHeic: true,
          supportsHeif: false,
          supportsWebp: true,
          heicTenBit: true,
        ),
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('colours'),
        ),
      ),
    );
  });

  test(
    'iOS ImageIO routes non-gain-map metadata through DarkLib and keeps native copy for gain maps and stripped dates',
    () async {
      darkLibApi.transplantCalls = 0;
      final prevAndroid = NativeImageEncoder.onAndroid;
      NativeImageEncoder.onAndroid = false;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('hayn/metadata');
      final calls = <Map<Object?, Object?>>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'encodeImage') {
          calls.add(call.arguments as Map<Object?, Object?>);
          return encodedHeader(DefaultFormat.jpeg);
        }
        return null;
      });
      addTearDown(() {
        NativeImageEncoder.onAndroid = prevAndroid;
        messenger.setMockMethodCallHandler(channel, null);
      });

      // 1. Plain SDR photo with keepMetadata + keepOriginalTime → DarkLib canonical path.
      await ImageEncoder.encode(
        source: encodedHeader(DefaultFormat.jpeg),
        target: DefaultFormat.jpeg,
        quality: 85,
        facts: const SourceFacts.sdr(alpha: false),
        keepMetadata: true,
        keepOriginalTime: true,
      );
      expect(calls.last['keepMetadata'], isFalse);
      expect(calls.last['bakeOrientation'], isTrue);
      expect(darkLibApi.transplantCalls, 1);

      // 2. keepOriginalTime == false → Swift strips dates natively (IMG-12).
      await ImageEncoder.encode(
        source: encodedHeader(DefaultFormat.jpeg),
        target: DefaultFormat.jpeg,
        quality: 85,
        facts: const SourceFacts.sdr(alpha: false),
        keepMetadata: true,
        keepOriginalTime: false,
      );
      expect(calls.last['keepMetadata'], isTrue);
      expect(calls.last.containsKey('bakeOrientation'), isFalse);
      expect(darkLibApi.transplantCalls, 1);

      // 3. HDR gain-map photo → Swift keeps auxiliary gain map & MakerNotes natively.
      await ImageEncoder.encode(
        source: encodedHeader(DefaultFormat.heic),
        target: DefaultFormat.jpeg,
        quality: 85,
        facts: const SourceFacts(alpha: false, directHdr: false, gainMap: true),
        keepMetadata: true,
        keepOriginalTime: true,
      );
      expect(calls.last['keepMetadata'], isTrue);
      expect(calls.last.containsKey('bakeOrientation'), isFalse);
      expect(darkLibApi.transplantCalls, 1);
    },
  );

  test(
    'ImageCropTask uses bounded native crop estimate and forwards format/quality/metadata/bitDepth',
    () async {
      darkLibApi.transplantCalls = 0;
      final prevAndroid = NativeImageEncoder.onAndroid;
      NativeImageEncoder.onAndroid = false;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('hayn/metadata');
      final cropCalls = <Map<Object?, Object?>>[];
      var stripDateCalls = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cropImage') {
          cropCalls.add(call.arguments as Map<Object?, Object?>);
          return encodedHeader(DefaultFormat.heic);
        }
        if (call.method == 'stripDates') {
          stripDateCalls++;
          return encodedHeader(DefaultFormat.heic);
        }
        return null;
      });
      addTearDown(() {
        NativeImageEncoder.onAndroid = prevAndroid;
        messenger.setMockMethodCallHandler(channel, null);
      });

      const caps = FormatCapabilities(
        supportsHeic: true,
        supportsHeif: false,
        supportsWebp: true,
        heicTenBit: true,
      );
      const giant = SourceFacts(
        alpha: false,
        directHdr: false,
        gainMap: false,
        width: 16128,
        height: 12096,
      );
      final heicEstMb =
          ImageCropTask.memoryEstimate(
            giant,
            40 << 20,
            format: DefaultFormat.auto,
            caps: caps,
            source: SniffedFormat.jpeg,
          ) >>
          20;
      expect(
        heicEstMb,
        lessThan(600),
        reason: 'tiled 200 MP HEIC crop stays bounded',
      );

      final res = await ImageCropTask.crop(
        encodedHeader(DefaultFormat.jpeg),
        rotationQuarters: 1,
        flipH: true,
        flipV: false,
        cropFraction: const Rect.fromLTWH(0.1, 0.2, 0.5, 0.6),
        format: DefaultFormat.heic,
        quality: 75,
        keepMetadata: true,
        keepOriginalTime: false,
        bitDepth: 10,
        caps: caps,
      );
      expect(res, isNotNull);
      expect(res!.format, DefaultFormat.heic);
      expect(cropCalls, hasLength(1));
      expect(cropCalls.single['format'], 'heic');
      expect(cropCalls.single['quality'], 75);
      expect(cropCalls.single['bitDepth'], 10);
      expect(cropCalls.single['rotationQuarters'], 1);
      expect(cropCalls.single['flipH'], isTrue);
      expect(darkLibApi.transplantCalls, 1);
      expect(stripDateCalls, 1);
    },
  );

  testWidgets(
    'CropScreen opens CompressScreen instead of saving immediately, preserves edits on back, and forwards chosen options on save',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      SharedPreferences.setMockInitialValues({});
      final db = MediaIndexDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final thumb = Uint8List.fromList(
        img.encodePng(img.Image(width: 40, height: 30)),
      );
      final asset = _FakeThumbAsset('crop-test-asset', thumb);
      AssetEntityCache.put('crop-test-asset', asset);

      final runner = _CapturingTaskRunner();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            taskRunnerProvider.overrideWith(() => runner),
            mediaIndexDatabaseProvider.overrideWithValue(db),
          ],
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('en'),
            theme: AppTheme.light,
            home: const CropScreen(assetId: 'crop-test-asset'),
          ),
        ),
      );
      // The screen decodes the picture before showing it (UI-64), in real
      // time, which pumpAndSettle's fake clock never gives.
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      // Rotate right once (dimensions flip from 4000×3000 to 3000×4000).
      await tester.tap(find.text('Rotate right'));
      await tester.pumpAndSettle();
      expect(find.text('3000 × 4000'), findsOneWidget);

      // Tap Continue: must open CompressScreen with comparison & options and NOT enqueue yet!
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.byType(CompressScreen), findsOneWidget);
      expect(find.byType(HaynComparisonViewer), findsOneWidget);
      expect(find.text('Auto'), findsOneWidget);
      expect(find.text('Advanced'), findsOneWidget);
      expect(find.text('Edit original'), findsOneWidget);
      expect(find.text('Save as copy'), findsOneWidget);
      expect(runner.enqueued, isEmpty);

      // Go back: edits remain intact on CropScreen.
      Navigator.of(tester.element(find.byType(CompressScreen))).pop();
      await tester.pumpAndSettle();
      expect(find.byType(CompressScreen), findsNothing);
      expect(find.text('3000 × 4000'), findsOneWidget);
      expect(runner.enqueued, isEmpty);

      // Open CompressScreen again and tap Save: forwards crop & options to ImageCropTask.
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save').last);
      await tester.pumpAndSettle();

      expect(runner.enqueued, hasLength(1));
      final task = runner.enqueued.single as ImageCropTask;
      expect(task.assetId, 'crop-test-asset');
      expect(task.rotationQuarters, 1);
      expect(task.keepMetadata, isTrue);
      expect(task.replaceOriginal, isTrue);

      // Verify platform format gating for in-place editing.
      expect(
        NativeInPlaceEditor.supportsFormat(
          DefaultFormat.jpeg,
          isAndroid: false,
        ),
        isTrue,
      );
      expect(
        NativeInPlaceEditor.supportsFormat(
          DefaultFormat.heic,
          isAndroid: false,
        ),
        isTrue,
      );
      expect(
        NativeInPlaceEditor.supportsFormat(DefaultFormat.png, isAndroid: false),
        isFalse,
      );
      expect(
        NativeInPlaceEditor.supportsFormat(
          DefaultFormat.avif,
          isAndroid: false,
        ),
        isFalse,
      );
      expect(
        NativeInPlaceEditor.supportsFormat(DefaultFormat.png, isAndroid: true),
        isTrue,
      );
      expect(
        NativeInPlaceEditor.supportsFormat(DefaultFormat.avif, isAndroid: true),
        isTrue,
      );

      // Flush HaynSnack's auto-dismiss timer before teardown.
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'CompressScreen places size comparison card directly below Auto/Advanced pill and above Advanced settings',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      SharedPreferences.setMockInitialValues({});
      final db = MediaIndexDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final thumb = Uint8List.fromList(
        img.encodePng(img.Image(width: 40, height: 30)),
      );
      final asset = _FakeThumbAsset('compress-layout-asset', thumb);
      AssetEntityCache.put('compress-layout-asset', asset);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [mediaIndexDatabaseProvider.overrideWithValue(db)],
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('en'),
            theme: AppTheme.light,
            home: const CompressScreen(assetIds: ['compress-layout-asset']),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Advanced'));
      await tester.pumpAndSettle();

      final pillRect = tester.getRect(find.text('Auto'));
      final settingsRect = tester.getRect(
        find.byType(HaynAdvancedSettingsCard),
      );
      final cardRect = tester.getRect(
        find.text("Couldn't compress this image").last,
      );
      expect(cardRect.top, greaterThanOrEqualTo(pillRect.bottom));
      expect(cardRect.bottom, lessThanOrEqualTo(settingsRect.top));
    },
  );

  testWidgets(
    'CompressScreen expands small non-tiled comparison panes to fill HaynComparisonViewer',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      SharedPreferences.setMockInitialValues({});
      final db = MediaIndexDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final thumb = Uint8List.fromList(
        img.encodePng(img.Image(width: 40, height: 30)),
      );
      final asset = _FakeThumbAsset('small-pane-asset', thumb);
      AssetEntityCache.put('small-pane-asset', asset);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [mediaIndexDatabaseProvider.overrideWithValue(db)],
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('en'),
            theme: AppTheme.light,
            home: const CompressScreen(assetIds: ['small-pane-asset']),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final viewerSize = tester.getSize(find.byType(HaynComparisonViewer));
      final paneImages = find.descendant(
        of: find.byType(HaynComparisonViewer),
        matching: find.byType(Image),
      );
      expect(paneImages, findsWidgets);
      expect(tester.getSize(paneImages.first), viewerSize);
    },
  );

  testWidgets('compress shows the thumbnail while the original is read, then '
      'encodes at once (AUD-49)', (tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final current = encodedHeader(DefaultFormat.jpeg);
    final thumb = Uint8List.fromList(
      img.encodePng(img.Image(width: 40, height: 30)),
    );
    final read = Completer<void>();
    // Its own gate: the encode holds it past the end of this test's clock.
    final gate = HeavyWork.instance;
    HeavyWork.instance = HeavyWork();
    addTearDown(() => HeavyWork.instance = gate);
    AssetEntityCache.put(
      'slow',
      _EditedAsset('slow', thumb, current, read: read.future),
    );
    final db = MediaIndexDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final prevAndroid = NativeImageEncoder.onAndroid;
    NativeImageEncoder.onAndroid = false;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('hayn/metadata');
    var encodes = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'encodeImage') return null;
      encodes++;
      return current;
    });
    addTearDown(() {
      NativeImageEncoder.onAndroid = prevAndroid;
      messenger.setMockMethodCallHandler(channel, null);
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [mediaIndexDatabaseProvider.overrideWithValue(db)],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          theme: AppTheme.light,
          home: const CompressScreen(assetIds: ['slow']),
        ),
      ),
    );
    // Real async work, with too little of the test's own time for a debounce.
    Future<void> settle(bool Function() done) async {
      for (var i = 0; i < 40 && !done(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 1));
      }
    }

    final shown = find.byWidgetPredicate(
      (w) =>
          w is Image &&
          w.image is MemoryImage &&
          identical((w.image as MemoryImage).bytes, thumb),
    );
    await settle(() => shown.evaluate().isNotEmpty);
    expect(shown, findsWidgets);
    expect(encodes, 0);
    read.complete();
    await settle(() => encodes > 0);
    expect(encodes, greaterThan(0));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('compress compares with the size the library lists (IMG-51)', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});

    const listed = 7361434; // the original PNG, as the library shows it
    final current = encodedHeader(DefaultFormat.jpeg);
    final thumb = Uint8List.fromList(
      img.encodePng(img.Image(width: 40, height: 30)),
    );
    AssetEntityCache.put('edited', _EditedAsset('edited', thumb, current));
    final db = MediaIndexDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.upsertAll([
      MediaAssetsCompanion.insert(
        id: 'edited',
        type: 1,
        sizeBytes: const Value(listed),
      ),
    ]);

    final prevAndroid = NativeImageEncoder.onAndroid;
    NativeImageEncoder.onAndroid = false;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('hayn/metadata');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'encodeImage') {
        // Larger than [current], so its size cannot stand in for the base.
        return Uint8List.fromList([...current, ...List.filled(4096, 0)]);
      }
      return null;
    });
    addTearDown(() {
      NativeImageEncoder.onAndroid = prevAndroid;
      messenger.setMockMethodCallHandler(channel, null);
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [mediaIndexDatabaseProvider.overrideWithValue(db)],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          theme: AppTheme.light,
          home: const CompressScreen(assetIds: ['edited']),
        ),
      ),
    );
    // Drift and the encode run on real async work.
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 400));
    }

    expect(find.text(formatFileSize(listed)), findsWidgets);
    expect(find.text(formatFileSize(current.length)), findsNothing);
  });
}

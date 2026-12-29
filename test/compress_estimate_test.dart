import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/core/isolates/heavy_work.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/image_ops/data/compress_estimate_controller.dart';
import 'package:hayn/features/image_ops/data/region_image.dart';
import 'package:hayn/features/image_ops/domain/compress_estimator.dart';
import 'package:hayn/features/image_ops/presentation/compress_screen.dart';
import 'package:hayn/features/image_ops/presentation/widgets/compress_estimate_card.dart';
import 'package:hayn/features/library/presentation/providers/asset_entity_cache.dart';
import 'package:hayn/features/library/presentation/providers/thumbnail_cache.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/shared/widgets/advanced_settings_card.dart';
import 'package:hayn/src/rust/engine/estimate/model.dart';
import 'package:hayn/src/rust/frb_generated.dart';
import 'package:image/image.dart' as img;

import 'support/fake_size_batch.dart';

// IMG-89: how the compress screen and the library's chip use DarkLib's size
// estimator. The library itself is not loaded: a photo is 1000 bytes by its
// dimensions and 400 once looked at, whatever the output. The real one runs in
// tool/size_bench/app_test.dart.

const _caps = FormatCapabilities(
  supportsHeic: true,
  supportsHeif: true,
  supportsWebp: true,
);

class _JpegDefault extends DefaultFormatNotifier {
  @override
  DefaultFormat build() => DefaultFormat.jpeg;
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const photos = MethodChannel('com.fluttercandies/photo_manager');
  final api = FakeSizeApi();
  setUpAll(() => DarkLib.initMock(api: api));
  setUp(api.batches.clear);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  /// Runs [body] on a library of [rows]: id, type, bytes in the index. A photo
  /// in [away] is in iCloud alone, and one in [broken] is no image.
  Future<void> library(
    WidgetTester tester,
    List<(String, String, int)> rows,
    Future<void> Function(WidgetRef ref, List<String> read) body, {
    Set<String> away = const {},
    Set<String> broken = const {},
    bool thumbnails = false,
  }) async {
    final dir = Directory.systemTemp.createTempSync('hayn_estimate');
    addTearDown(() => dir.deleteSync(recursive: true));
    final whole = File('${dir.path}/whole.png')
      ..writeAsBytesSync(img.encodePng(img.Image(width: 40, height: 30)));
    final bad = File('${dir.path}/bad.png')..writeAsBytesSync([1, 2, 3]);
    final read = <String>[];
    messenger.setMockMethodCallHandler(photos, (call) async {
      final id = (call.arguments as Map)['id'] as String;
      switch (call.method) {
        case 'fetchEntityProperties':
          return {'id': id, 'type': 1, 'width': 4000, 'height': 3000};
        case 'isLocallyAvailable':
          return !away.contains(id);
        case 'getThumb':
          return thumbnails ? Uint8List(100) : null;
        case 'getFullFile':
          read.add(id);
          return (broken.contains(id) ? bad : whole).path;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(photos, null));
    addTearDown(ThumbnailCache.clear);
    addTearDown(AssetEntityCache.clear);
    final index = MediaIndexDatabase(NativeDatabase.memory());
    late WidgetRef ref;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mediaIndexDatabaseProvider.overrideWithValue(index),
          formatCapabilitiesProvider.overrideWithValue(_caps),
        ],
        child: Consumer(
          builder: (_, r, _) {
            ref = r;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.runAsync(() async {
      await index.upsertAll([
        for (final (id, mime, bytes) in rows)
          MediaAssetsCompanion.insert(
            id: id,
            type: 1,
            width: const Value(4000),
            height: const Value(3000),
            mimeType: Value(mime),
            sizeBytes: Value(bytes),
          ),
      ]);
      await body(ref, read);
      await index.close();
    });
  }

  testWidgets('a number at once, a better one after looking, and another '
      'format without looking again', (tester) async {
    final rows = [for (var i = 0; i < 100; i++) ('$i', 'image/jpeg', 5000)];
    await library(tester, rows, (ref, read) async {
      final done = Completer<void>();
      var calls = 0;
      final estimator = CompressEstimateController(
        ref,
        onLooked: () {
          if (++calls == 2) done.complete();
        },
      );
      Future<EstimateResult> ask(DefaultFormat to, {double scale = 1}) async =>
          (await estimator.estimate(
            ids: [for (final r in rows) r.$1],
            target: to,
            quality: 80,
            scale: scale,
          ))!;
      final first = await ask(DefaultFormat.avif);
      expect(first.refining, isTrue);
      expect(first.size.expected, greaterThan(90 * 1000));
      await done.future;
      final then = await ask(DefaultFormat.avif);
      expect(then.refining, isFalse);
      expect(then.size.expected, 64 * 400 + 36 * 1000);
      await ask(DefaultFormat.webp);
      expect(api.batches.single.outputs.toSet(), {Output.webp});
      expect(read, hasLength(64));

      await ask(DefaultFormat.webp, scale: .5);
      expect(api.batches, hasLength(2));
      expect(api.batches.first.isDisposed, isTrue);
      expect(api.batches.last.images.first.scale, .5);
      estimator.close();
    });
  });

  // They are found a hundred at a time: each find threw away what was read.
  testWidgets('a photo found to move is left out without looking again', (
    tester,
  ) async {
    final rows = [for (var i = 0; i < 20; i++) ('$i', 'image/webp', 5000)];
    await library(tester, rows, (ref, read) async {
      final done = Completer<void>();
      var calls = 0;
      final estimator = CompressEstimateController(
        ref,
        onLooked: () => ++calls == 2 ? done.complete() : null,
      );
      Future<int> ask(Set<String> moving) async => (await estimator.estimate(
        ids: [for (final r in rows) r.$1],
        target: DefaultFormat.avif,
        quality: 80,
        moving: moving,
      ))!.size.expected;
      await ask({});
      await ask({'3'});
      await done.future;
      expect(await ask({'3'}), 19 * 400 + 5000);
      expect(await ask({'3', '4'}), 18 * 400 + 2 * 5000);
      expect(api.batches, hasLength(1));
      expect(read.length, inInclusiveRange(19, 20));
      estimator.close();
    });
  });

  // The photo on screen is encoded at the same time, and takes its turn.
  testWidgets('waiting for memory does not use up the time to look', (
    tester,
  ) async {
    final before = HeavyWork.instance;
    addTearDown(() => HeavyWork.instance = before);
    HeavyWork.instance = HeavyWork(maxConcurrent: 1);
    final rows = [for (var i = 0; i < 20; i++) ('$i', 'image/jpeg', 5000)];
    await library(tester, rows, (ref, read) async {
      final encode = Completer<void>();
      unawaited(
        HeavyWork.instance.run(estimateBytes: 0, body: () => encode.future),
      );
      final done = Completer<void>();
      var calls = 0;
      final estimator = CompressEstimateController(
        ref,
        onLooked: () => ++calls == 2 ? done.complete() : null,
        patience: const Duration(milliseconds: 500),
      );
      await estimator.estimate(
        ids: [for (final r in rows) r.$1],
        target: DefaultFormat.avif,
        quality: 80,
      );
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(read, isEmpty);
      encode.complete();
      await done.future.timeout(const Duration(seconds: 5), onTimeout: () {});
      expect(read, hasLength(20));
      estimator.close();
    });
  });

  // A progressive JPEG of 12 megapixels takes 118 MB to read, and the gate was
  // told of its file alone.
  testWidgets('a photo that memory does not hold is not read', (tester) async {
    final before = HeavyWork.instance;
    addTearDown(() => HeavyWork.instance = before);
    HeavyWork.instance = HeavyWork(
      memory: () async =>
          const DeviceMemory(available: 100 << 20, reserve: 20 << 20),
    );
    const types = ['image/jpeg', 'image/webp', 'image/avif'];
    await library(tester, [for (final t in types) (t, t, 5000)], (
      ref,
      read,
    ) async {
      final done = Completer<void>();
      final estimator = CompressEstimateController(
        ref,
        onLooked: done.complete,
      );
      await estimator.estimate(
        ids: types,
        target: DefaultFormat.avif,
        quality: 80,
      );
      await done.future;
      expect(read, isEmpty);
      estimator.close();
    });
  });

  testWidgets('leaving stops the looking', (tester) async {
    final rows = [for (var i = 0; i < 60; i++) ('$i', 'image/jpeg', 5000)];
    await library(tester, rows, (ref, read) async {
      var calls = 0;
      final estimator = CompressEstimateController(
        ref,
        onLooked: () => calls++,
      );
      await estimator.estimate(
        ids: [for (final r in rows) r.$1],
        target: DefaultFormat.avif,
        quality: 80,
      );
      estimator.close();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(read.length, lessThan(10));
      expect(calls, lessThan(2));
      expect(api.batches.single.isDisposed, isTrue);
    });
  });

  testWidgets(
    'nothing is fetched from iCloud, and an unreadable photo stops nothing',
    (tester) async {
      await library(
        tester,
        away: {'b'},
        broken: {'a'},
        [
          for (final id in ['a', 'b', 'c']) (id, 'image/jpeg', 5000),
        ],
        (ref, read) async {
          final done = Completer<void>();
          final estimator = CompressEstimateController(
            ref,
            onLooked: done.complete,
          );
          Future<int> ask() async => (await estimator.estimate(
            ids: ['a', 'b', 'c'],
            target: DefaultFormat.avif,
            quality: 80,
          ))!.size.expected;
          await ask();
          await done.future;
          expect(read, unorderedEquals(['a', 'c']));
          expect(await ask(), 1000 + 1000 + 400);
          estimator.close();
        },
      );
    },
    // photo_manager asks only Apple's library.
    skip: !Platform.isMacOS,
  );

  // iOS may fetch a thumbnail from iCloud, which may take for ever (IMG-92).
  testWidgets('a thumbnail that never comes holds nothing up', (tester) async {
    await library(tester, [('a', 'image/jpeg', 5000)], (ref, _) async {
      messenger.setMockMethodCallHandler(photos, (call) async {
        if (call.method == 'getThumb') return Completer<Uint8List>().future;
        if (call.method != 'fetchEntityProperties') return null;
        return {'id': 'a', 'type': 1, 'width': 4000, 'height': 3000};
      });
      final done = Completer<void>();
      final estimator = CompressEstimateController(
        ref,
        onLooked: done.complete,
        patience: const Duration(milliseconds: 100),
      );
      Future<EstimateResult?> ask() => estimator.estimate(
        ids: ['a'],
        target: DefaultFormat.avif,
        quality: 80,
      );
      await ask();
      await done.future.timeout(const Duration(seconds: 3));
      expect((await ask())!.refining, isFalse);
      estimator.close();
    });
  });

  /// Asks about a selection, and again when its photos are read.
  Future<EstimateResult> settled(
    WidgetRef ref,
    List<List<String>> selections,
  ) async {
    late CompressEstimateController estimator;
    var now = selections.first;
    late Completer<EstimateResult> done;
    Future<void> ask() async {
      final e = await estimator.estimate(
        ids: now,
        target: DefaultFormat.avif,
        quality: 80,
      );
      if (e != null && !e.refining && !done.isCompleted) done.complete(e);
    }

    estimator = CompressEstimateController(
      ref,
      onLooked: () => unawaited(ask()),
    );
    late EstimateResult last;
    for (now in selections) {
      done = Completer();
      await ask();
      last = await done.future.timeout(const Duration(seconds: 5));
    }
    estimator.close();
    return last;
  }

  testWidgets('a selection that changes reads its new photos only (IMG-97)', (
    tester,
  ) async {
    final rows = [
      for (var i = 10; i < 20; i++) ('$i', 'image/jpeg', 5000),
      ('gif', 'image/gif', 40000),
    ];
    await library(tester, rows, (ref, read) async {
      final last = await settled(ref, [
        ['15', '16'],
        ['15', '16', '11'],
        ['16', '11', 'gif'],
        ['16', '15', '11', 'gif'],
      ]);
      // 15 left and came back, so it alone was read again.
      expect(read, unorderedEquals(['15', '16', '11', '15']));
      expect(last.size.expected, 3 * 400 + 40000 ~/ 4);
      expect(last.originalBytes, 3 * 5000 + 40000);
      expect(last.loneGif, isFalse);
      await pumpEventQueue();
      expect(api.batches.where((b) => !b.isDisposed), isEmpty);
      expect(
        (await settled(ref, [
          ['gif'],
        ])).loneGif,
        isTrue,
      );
    });
  });

  testWidgets('a large selection reads some of what is added to it, and none '
      'of the rest again', (tester) async {
    final ids = [for (var i = 100; i < 300; i++) '$i'];
    final rows = [for (final id in ids) (id, 'image/jpeg', 5000)];
    await library(tester, rows, (ref, read) async {
      await settled(ref, [ids.sublist(100)]);
      expect(read, hasLength(64));
      read.clear();
      // The fake reads the first 64 of a batch, and those kept come first.
      await settled(ref, [ids.sublist(100), ids]);
      expect(read, hasLength(64));
      expect(read.toSet(), hasLength(64));
      read.clear();
      await settled(ref, [ids.sublist(0, 40), ids.sublist(0, 50)]);
      expect(read, unorderedEquals(ids.sublist(0, 50)));
    });
  });

  testWidgets('a selection that changes while its photos are read ends with '
      'the last one', (tester) async {
    final ids = [for (var i = 100; i < 160; i++) '$i'];
    final rows = [for (final id in ids) (id, 'image/jpeg', 5000)];
    await library(tester, rows, (ref, read) async {
      final done = Completer<int>();
      late CompressEstimateController estimator;
      var now = <String>[];
      Future<void> ask() async {
        final e = await estimator.estimate(
          ids: [...now],
          target: DefaultFormat.avif,
          quality: 80,
        );
        if (e != null && !e.refining && now.length == 60) {
          if (!done.isCompleted) done.complete(e.size.expected);
        }
      }

      estimator = CompressEstimateController(
        ref,
        onLooked: () => unawaited(ask()),
      );
      for (final id in ids) {
        now = [...now, id];
        unawaited(ask());
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      expect(await done.future.timeout(const Duration(seconds: 5)), 60 * 400);
      // Two at a time are read, so a change drops two at the most.
      expect(read.length, lessThan(60 * 3));
      expect(api.batches.where((b) => !b.isDisposed), hasLength(1));
      estimator.close();
    });
  });

  // The photo on screen is encoded 350 ms after a change, and the total is
  // asked after 250: it took the size of the settings before (IMG-92).
  testWidgets('the size of a photo at other settings is not used', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final photo = Uint8List.fromList(
      img.encodeJpg(img.Image(width: 48, height: 32)),
    );
    final dir = Directory.systemTemp.createTempSync('hayn_estimate');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/photo.jpg')..writeAsBytesSync(photo);
    messenger.setMockMethodCallHandler(photos, (call) async {
      return switch (call.method) {
        'fetchEntityProperties' => {
          'id': (call.arguments as Map)['id'],
          'type': 1,
          'width': 48,
          'height': 32,
        },
        'getTitleAsync' => 'photo.jpg',
        'getOriginBytes' => photo,
        'getFullFile' => file.path,
        'isLocallyAvailable' => true,
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(photos, null));
    const metadata = MethodChannel('hayn/metadata');
    final qualities = <Object?>[];
    messenger.setMockMethodCallHandler(metadata, (call) async {
      if (call.method != 'encodeImage') return null;
      final quality = (call.arguments as Map)['quality'];
      qualities.add(quality);
      // Heavy at 80 alone.
      return quality == 80
          ? Uint8List.fromList([...photo, ...Uint8List(900000)])
          : photo;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(metadata, null));
    addTearDown(ThumbnailCache.clear);
    addTearDown(AssetEntityCache.clear);
    final index = MediaIndexDatabase(NativeDatabase.memory());
    addTearDown(index.close);
    await tester.runAsync(
      () => index.upsertAll([
        for (final id in ['a', 'b'])
          MediaAssetsCompanion.insert(
            id: id,
            type: 1,
            width: const Value(48),
            height: const Value(32),
            mimeType: const Value('image/jpeg'),
            sizeBytes: const Value(5000),
          ),
      ]),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mediaIndexDatabaseProvider.overrideWithValue(index),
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
          home: const CompressScreen(assetIds: ['a', 'b']),
        ),
      ),
    );
    Future<void> wait([int ms = 0]) async {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(Duration(milliseconds: ms));
    }

    int? shown() => tester
        .widget<CompressEstimateCard>(find.byType(CompressEstimateCard))
        .estimate
        ?.size
        .expected;
    for (var i = 0; i < 100 && (shown() ?? 0) < 900000; i++) {
      await wait(100);
    }
    expect(shown(), greaterThan(900000));
    await tester.tap(find.text('Advanced'));
    await wait(400);
    final card = tester.widget<HaynAdvancedSettingsCard>(
      find.byType(HaynAdvancedSettingsCard),
    );
    card.onQualityChanged(40);
    await tester.pump(const Duration(milliseconds: 260));
    for (var i = 0; i < 5; i++) {
      await wait();
    }
    expect(qualities, isNot(contains(40)));
    expect(shown(), lessThan(900000));
    await wait(400);
    await tester.pumpWidget(const SizedBox.shrink());
    await wait(1000);
  });

  testWidgets('thumbnails stand for the photos that cannot be read', (
    tester,
  ) async {
    const rows = [
      ('here', 'image/jpeg', 5000),
      ('away', 'image/jpeg', 5000),
      ('bad', 'image/jpeg', 5000),
      ('moving', 'image/webp', 5000),
    ];
    await library(
      tester,
      rows,
      away: {'away'},
      broken: {'bad'},
      thumbnails: true,
      (ref, _) async {
        final done = Completer<void>();
        var calls = 0;
        final estimator = CompressEstimateController(
          ref,
          // Once for the thumbnails, and at the end.
          onLooked: () => ++calls == 2 ? done.complete() : null,
        );
        await estimator.estimate(
          ids: [for (final r in rows) r.$1],
          target: DefaultFormat.avif,
          quality: 80,
          moving: {'moving'},
        );
        await done.future;
        // In the index's order: away, bad, here, moving.
        expect(api.batches.single.looked, {
          0: 'thumbnail',
          1: 'thumbnail',
          2: 'file',
        });
        estimator.close();
      },
    );
  });

  testWidgets('a HEIC is looked at by bands of its pixels', (tester) async {
    final asked = <Int32List>[];
    messenger.setMockMethodCallHandler(RegionImage.channel, (call) async {
      if (call.method == 'open') {
        expect((call.arguments as Map)['atOnce'], isTrue);
        return {'id': 1, 'width': 300, 'height': 2000};
      }
      if (call.method != 'tiles') return null;
      final [l, t, r, b] = (call.arguments as Map)['rect'] as Int32List;
      asked.add(Int32List.fromList([l, t, r, b]));
      final (w, h) = (r - l, b - t);
      return [
        {'width': w, 'height': h, 'pixels': Uint8List(w * h * 4)},
      ];
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(RegionImage.channel, null),
    );
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final dir = Directory.systemTemp.createTempSync('hayn_estimate');
    addTearDown(() => dir.deleteSync(recursive: true));
    messenger.setMockMethodCallHandler(paths, (_) async => dir.path);
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
      debugDefaultTargetPlatformOverride = platform;
      asked.clear();
      await library(tester, [('a', 'image/heic', 5000)], (ref, _) async {
        final done = Completer<void>();
        final estimator = CompressEstimateController(
          ref,
          onLooked: done.complete,
        );
        await estimator.estimate(
          ids: ['a'],
          target: DefaultFormat.auto,
          quality: 80,
        );
        await done.future;
        expect(api.batches.last.looked, {0: 'pixels'});
        expect(api.batches.last.pixels, (300, 12 * 32));
        expect(asked, hasLength(12));
        expect(asked.first, [0, 64, 300, 96]);
        expect(asked.last, [0, 1888, 300, 1920]);
        estimator.close();
      });
    }
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('the photo on screen counts at its real size, and moving images '
      'apart from photos', (tester) async {
    const gif = 4 << 20;
    await library(
      tester,
      [
        ('gif', 'image/gif', gif),
        ('photo', 'image/jpeg', 5000),
        ('webp', 'image/webp', 3000000),
      ],
      (ref, _) async {
        Future<EstimateResult> ask({
          Set<String> moving = const {},
          String? on,
          int? real,
        }) async {
          final estimator = CompressEstimateController(ref);
          final result = await estimator.estimate(
            ids: ['gif', 'photo', 'webp'],
            target: DefaultFormat.avif,
            quality: 80,
            moving: moving,
            anchorId: on,
            anchorRealBytes: real,
            anchorMs: real == null ? null : 500,
          );
          estimator.close();
          return result!;
        }

        final all = (await ask()).size.expected;
        expect(all, 2000 + gif ~/ 4);
        final moving = await ask(moving: {'webp'});
        expect(moving.size.expected, 1000 + gif ~/ 4 + 3000000);
        final photo = await ask(on: 'photo', real: 700);
        expect(photo.size.expected, all - 300);
        expect(photo.etaSeconds, 1); // two photos as large, half a second each
        final real = await ask(on: 'gif', real: 900000);
        expect(real.size.expected, 2000 + 900000);
        expect(real.size.low, greaterThanOrEqualTo(900000));
      },
    );
  });

  test('each photo is counted as the encoder that will write it', () {
    Output of(
      SourceFamily family,
      DefaultFormat choice, {
      int width = 4000,
      int bitDepth = 0,
    }) => CompressEstimator.outputFor(
      family,
      choice,
      width: width,
      height: 3000,
      caps: _caps,
      bitDepth: bitDepth,
    );
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    // An iPhone's HEIC stays HEIC on Auto, to keep its gain map (AUD-48).
    expect(of(SourceFamily.heif, DefaultFormat.auto), Output.heicImageIo);
    expect(of(SourceFamily.jpeg, DefaultFormat.auto), Output.avif8);
    expect(of(SourceFamily.jpeg, DefaultFormat.jpeg), Output.jpegImageIo);
    // A giant photo gets no software AVIF (RUN-01).
    expect(
      of(SourceFamily.jpeg, DefaultFormat.avif, width: 40000),
      Output.heicImageIo,
    );
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(of(SourceFamily.heif, DefaultFormat.auto), Output.avif8);
    expect(of(SourceFamily.jpeg, DefaultFormat.jpeg), Output.jpeg);
    expect(
      of(SourceFamily.png, DefaultFormat.avif, bitDepth: 10),
      Output.avif10,
    );
    expect(of(SourceFamily.png, DefaultFormat.png), Output.png);
    expect(of(SourceFamily.jpeg, DefaultFormat.heic), Output.heicAndroid);
  });

  test('a format is known by its type, or else its name', () {
    for (final (mime, title, family) in [
      ('image/jpeg', null, SourceFamily.jpeg),
      ('image/png', null, SourceFamily.png),
      ('image/heic', 'a.jpg', SourceFamily.heif),
      ('image/avif', null, SourceFamily.avif),
      (null, 'a.b.webp', SourceFamily.webp),
      (null, 'IMG_1.GIF', SourceFamily.gif),
      (null, 'IMG_1', SourceFamily.other),
      (null, null, SourceFamily.other),
    ]) {
      expect(SourceFamilyFromMime.ofRow(mime, title), family);
    }
  });
}

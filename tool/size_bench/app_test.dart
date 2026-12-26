// The app's estimate of a selection, by its own code on the real DarkLib, held
// to the sizes the encoders really gave (truth.csv), with the times a screen
// would wait. Not part of the suite: it needs `cargo build --release` in
// native/darklib and the bench's images. From the project root:
//   flutter test --no-pub tool/size_bench/app_test.dart
// Under `taskpolicy -b` it runs on the Mac's slow cores. The model learnt from
// these images: `size_bench cv` says how good it is on others.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/batch/batch_savings_estimator.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/image_ops/data/compress_estimate_controller.dart';
import 'package:hayn/features/image_ops/data/region_image.dart';
import 'package:hayn/features/library/presentation/providers/thumbnail_cache.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/src/rust/frb_generated.dart';

const _tool = 'tool/size_bench';
const _images = 'test-data/size-bench/src';
const _qualities = [50, 80, 95];
const _caps = FormatCapabilities(
  supportsHeic: true,
  supportsHeif: true,
  supportsWebp: true,
);

/// The truth's name of each target, on the platform that writes it.
const _targets = [
  ('avif8', DefaultFormat.avif, TargetPlatform.android),
  ('webp', DefaultFormat.webp, TargetPlatform.android),
  ('jpeg', DefaultFormat.jpeg, TargetPlatform.android),
  ('png', DefaultFormat.png, TargetPlatform.android),
  ('jpeg_ios', DefaultFormat.jpeg, TargetPlatform.iOS),
  ('heic', DefaultFormat.heic, TargetPlatform.iOS),
];

/// What the grid holds of an image, made by `size_bench cv`.
Future<Uint8List?> _thumbnail(String id) async {
  final file = File('test-data/size-bench/thumbnails/360/$id.jpg');
  return file.existsSync() ? file.readAsBytes() : null;
}

typedef _Image = ({int width, int height, int bytes, String path});

Iterable<List<String>> _rows(String name) => File(
  '$_tool/$name',
).readAsLinesSync().skip(1).map((line) => line.split(','));

double _median(List<double> of) => (of..sort())[of.length ~/ 2];

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  final images = <String, _Image>{
    for (final [id, _, _, _, _, format, width, height, bytes, ...] in _rows(
      'manifest.csv',
    ))
      id: (
        width: int.parse(width),
        height: int.parse(height),
        bytes: int.parse(bytes),
        path: '$_images/$id.$format',
      ),
  };
  final batches = {
    for (final [id, _, _, items] in _rows('batches.csv'))
      id: items.trim().split(' '),
  };
  final truth = {
    for (final [id, target, quality, bytes] in _rows('truth.csv'))
      (id, target, int.parse(quality)): int.parse(bytes),
  };
  setUpAll(
    () => DarkLib.init(
      externalLibrary: ExternalLibrary.open(
        'native/darklib/target/release/libdarklib.dylib',
      ),
    ),
  );

  // The phone's reader of HEIC regions, by the Mac's own decoder.
  final open = <int, ({int width, ByteData pixels})>{};
  final cache = Directory.systemTemp.createTempSync('hayn_size_bench');
  tearDownAll(() => cache.deleteSync(recursive: true));
  messenger.setMockMethodCallHandler(
    const MethodChannel('plugins.flutter.io/path_provider'),
    (_) async => cache.path,
  );
  messenger.setMockMethodCallHandler(RegionImage.channel, (call) async {
    final args = call.arguments as Map;
    switch (call.method) {
      case 'open':
        final file = File(args['path'] as String);
        final codec = await ui.instantiateImageCodec(file.readAsBytesSync());
        file.deleteSync();
        final image = (await codec.getNextFrame()).image;
        codec.dispose();
        final id = open.length + 1;
        open[id] = (width: image.width, pixels: (await image.toByteData())!);
        final size = (image.width, image.height);
        image.dispose();
        return {'id': id, 'width': size.$1, 'height': size.$2};
      case 'tiles':
        final (:width, :pixels) = open[args['id']]!;
        final [left, top, right, bottom] = args['rect'] as Int32List;
        expect((left, right), (0, width), reason: 'whole rows');
        return [
          {
            'width': width,
            'height': bottom - top,
            'pixels': pixels.buffer.asUint8List(
              top * width * 4,
              (bottom - top) * width * 4,
            ),
          },
        ];
    }
    return null;
  });

  /// A library of [ids], each asset named by its place among them.
  Future<void> library(
    WidgetTester tester,
    List<String> ids,
    Future<void> Function(WidgetRef ref, List<String> assets) body,
  ) async {
    ThumbnailCache.clear(); // of the last library's names
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.fluttercandies/photo_manager'),
      (call) async {
        final id = (call.arguments as Map)['id'] as String;
        final image = images[ids[int.parse(id)]]!;
        return switch (call.method) {
          'fetchEntityProperties' => {
            'id': id,
            'type': 1,
            'width': image.width,
            'height': image.height,
          },
          'isLocallyAvailable' => true,
          'getFullFile' => image.path,
          'getThumb' => await _thumbnail(ids[int.parse(id)]),
          _ => null,
        };
      },
    );
    final index = MediaIndexDatabase(NativeDatabase.memory());
    late WidgetRef ref;
    await tester.pumpWidget(
      ProviderScope(
        key: UniqueKey(),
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
        for (final (n, id) in ids.indexed)
          MediaAssetsCompanion.insert(
            id: '$n',
            type: 1,
            width: Value(images[id]!.width),
            height: Value(images[id]!.height),
            title: Value(images[id]!.path.split('/').last),
            sizeBytes: Value(images[id]!.bytes),
          ),
      ]);
      await body(ref, [for (var n = 0; n < ids.length; n++) '$n']);
      await index.close();
    });
  }

  testWidgets('batches of 50, before and after looking', (tester) async {
    final blind = <String, List<double>>{};
    final seen = <String, List<double>>{};
    var held = 0;
    var asked = 0;
    for (final MapEntry(key: name, value: ids) in batches.entries) {
      if (!name.contains('-50-') || !name.startsWith('d')) continue;
      for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
        debugDefaultTargetPlatformOverride = platform;
        await library(tester, ids, (ref, assets) async {
          final done = Completer<void>();
          var calls = 0;
          final estimator = CompressEstimateController(
            ref,
            onLooked: () => ++calls == 3 ? done.complete() : null,
          );
          Future<void> note(Map<String, List<double>> into) async {
            for (final (target, format, on) in _targets) {
              if (on != platform) continue;
              for (final q in _qualities) {
                final e = (await estimator.estimate(
                  ids: assets,
                  target: format,
                  quality: q,
                ))!.size;
                final real = ids.fold(0, (s, i) => s + truth[(i, target, q)]!);
                (into[target] ??= []).add((e.expected / real - 1).abs() * 100);
                if (identical(into, seen)) {
                  asked++;
                  if (e.low <= real && real <= e.high) held++;
                }
              }
            }
          }

          await note(blind);
          await done.future;
          await note(seen);
          estimator.close();
        });
      }
    }
    debugDefaultTargetPlatformOverride = null;
    for (final target in blind.keys) {
      debugPrintSynchronously(
        '$target: median error ${_median(blind[target]!).toStringAsFixed(1)}% '
        'from the index, ${_median(seen[target]!).toStringAsFixed(1)}% looked at',
      );
      expect(_median(seen[target]!), lessThan(15), reason: target);
    }
    debugPrintSynchronously('the range held the real total in $held of $asked');
  });

  testWidgets("the chip's number of batches of 50", (tester) async {
    final off = <double>[];
    for (final MapEntry(key: name, value: ids) in batches.entries) {
      if (!name.contains('-50-') || !name.startsWith('d')) continue;
      final chip = await tester.runAsync(
        () => BatchSavingsEstimator.estimate(
          facts: [
            for (final id in ids)
              BatchSavingsEstimator.factsFrom(
                // Large enough that no output is held to it.
                sizeBytes: 1 << 40,
                width: images[id]!.width,
                height: images[id]!.height,
                title: images[id]!.path.split('/').last,
              ),
          ],
          format: DefaultFormat.webp,
          quality: 80,
          caps: _caps,
          thumbnail: (i) => _thumbnail(ids[i]),
        ),
      );
      final real = ids.fold(0, (s, i) => s + truth[(i, 'webp', 80)]!);
      off.add((chip!.estimatedNewBytes / real - 1).abs() * 100);
    }
    debugPrintSynchronously(
      'the chip, webp: median error ${_median(off).toStringAsFixed(1)}%',
    );
    expect(_median(off), lessThan(15));
  });

  testWidgets('times a selection of 10000', (tester) async {
    final thousand = batches['dev-even-1000-00']!;
    final ids = [for (var i = 0; i < 10; i++) ...thousand];
    await library(tester, ids, (ref, assets) async {
      Future<void> timed(String what, Future<void> Function() body) async {
        // The longest the UI thread is held: a timer meant to fire each ms.
        var worst = 0, last = 0;
        final watch = Stopwatch()..start();
        final beat = Timer.periodic(const Duration(milliseconds: 1), (_) {
          final now = watch.elapsedMicroseconds;
          worst = now - last > worst ? now - last : worst;
          last = now;
        });
        await body();
        final whole = watch.elapsedMicroseconds;
        worst = whole - last > worst ? whole - last : worst;
        beat.cancel();
        debugPrintSynchronously(
          '$what: ${whole / 1000} ms, UI held ${worst / 1000} ms',
        );
      }

      final index = ref.read(mediaIndexDatabaseProvider);
      late List<AssetSizeFacts> facts;
      await timed('the index', () async {
        facts = [
          for (final r in await index.estimateFactsFor(assets))
            BatchSavingsEstimator.factsFrom(
              sizeBytes: r.sizeBytes,
              width: r.width,
              height: r.height,
              mimeType: r.mimeType,
              title: r.title,
            ),
        ];
      });
      for (var i = 0; i < 3; i++) {
        await timed(
          'the chip, on a tap',
          () => BatchSavingsEstimator.estimate(
            facts: facts,
            format: DefaultFormat.avif,
            quality: 80,
            caps: _caps,
            thumbnail: (i) => _thumbnail(ids[i]),
          ),
        );
      }
      final done = Completer<void>();
      var calls = 0;
      final estimator = CompressEstimateController(
        ref,
        onLooked: () => ++calls == 3 ? done.complete() : null,
      );
      Future<void> ask(int quality) => estimator.estimate(
        ids: assets,
        target: DefaultFormat.avif,
        quality: quality,
      );
      await timed('the screen\'s first number', () => ask(80));
      await timed('its looks', () => done.future);
      await timed('another quality', () => ask(60));
      await timed('another quality', () => ask(70));
      estimator.close();
    });
  });

  testWidgets('times a batch of 1000', (tester) async {
    final ids = batches['dev-even-1000-00']!;
    await library(tester, ids, (ref, assets) async {
      final done = Completer<void>();
      final watch = Stopwatch()..start();
      void lap(String what) => debugPrintSynchronously(
        '$what: ${watch.elapsedMicroseconds / 1000} ms, '
        'peak ${ProcessInfo.maxRss >> 20} MB',
      );
      var calls = 0;
      final estimator = CompressEstimateController(
        ref,
        onLooked: () {
          lap(['8 or the thumbnails', 'both', 'all it looks at'][calls]);
          if (++calls == 3) done.complete();
        },
      );
      Future<void> ask(int quality) => estimator.estimate(
        ids: assets,
        target: DefaultFormat.avif,
        quality: quality,
      );
      await ask(80);
      lap('the first number');
      await done.future;
      watch.reset();
      await ask(60);
      lap('another quality');
      estimator.close();
    });
  });
}

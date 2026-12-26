import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/batch/batch_savings_estimator.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/image_ops/data/compress_estimate_controller.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/region_image.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/library/presentation/providers/thumbnail_cache.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:photo_manager/photo_manager.dart';

// IMG-89: the size of a selection before and after the app looks at it, on the
// device's own gallery and decoders, held to real encodes. A HEIC is read by
// the platform, which no host test covers. It adds photos of its own to
// the gallery: for a simulator or an emulator.

/// A picture with soft and busy parts, and some noise.
img.Image _picture(int seed) {
  final random = Random(seed);
  final image = img.Image(width: 1600, height: 1200);
  for (final p in image) {
    final busy = p.x > 800 ? sin(p.x / 3 + seed) * cos(p.y / 4) * 40 : 0;
    final v = 120 + 80 * sin(p.x / 300 + seed) * cos(p.y / 200) + busy;
    final n = random.nextInt(9) - 4;
    p.setRgb(
      (v + n).clamp(0, 255),
      (v * .8 + 30 + n).clamp(0, 255),
      (220 - v + n).clamp(0, 255),
    );
  }
  return image;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the estimate of photos in the gallery', (tester) async {
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    final index = MediaIndexDatabase(NativeDatabase.memory());
    late WidgetRef ref;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [mediaIndexDatabaseProvider.overrideWithValue(index)],
        child: Consumer(
          builder: (_, r, _) {
            ref = r;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.runAsync(() async {
      Future<int> encoded(Uint8List bytes, DefaultFormat to) async =>
          (await ImageEncoder.encode(
            source: bytes,
            target: to,
            quality: 80,
            facts: await SourceInspector.inspect(bytes),
            keepMetadata: false,
          )).bytes.length;

      for (final source in [DefaultFormat.jpeg, DefaultFormat.heic]) {
        final ids = <String>[];
        final files = <Uint8List>[];
        for (var i = 0; i < 4; i++) {
          final png = img.encodePng(_picture(i));
          final file = (await ImageEncoder.encode(
            source: png,
            target: source,
            quality: 92,
            facts: await SourceInspector.inspect(png),
            keepMetadata: false,
          )).bytes;
          final asset = await GallerySaver.saveImage(
            file,
            filename:
                'hayn-img89-${DateTime.now().microsecondsSinceEpoch}'
                '.${source == DefaultFormat.heic ? 'heic' : 'jpg'}',
            creationDate: DateTime(2021, 3, 4, 5, 6),
          );
          ids.add(asset!.id);
          files.add(file);
        }
        await index.upsertAll([
          for (final (i, id) in ids.indexed)
            MediaAssetsCompanion.insert(
              id: id,
              type: 1,
              width: const Value(1600),
              height: const Value(1200),
              mimeType: Value('image/${source.name}'),
              sizeBytes: Value(files[i].length),
            ),
        ]);

        final looked = Completer<void>();
        final watch = Stopwatch()..start();
        var calls = 0;
        final estimator = CompressEstimateController(
          ref,
          // Once for the thumbnails, and at the end.
          onLooked: () => ++calls == 2 ? looked.complete() : null,
        );
        Future<EstimateResult> ask(DefaultFormat to) async =>
            (await estimator.estimate(ids: ids, target: to, quality: 80))!;
        final first = await ask(DefaultFormat.avif);
        final blindMs = watch.elapsedMilliseconds;
        await looked.future;
        final lookMs = watch.elapsedMilliseconds;
        for (final to in [
          DefaultFormat.avif,
          DefaultFormat.webp,
          DefaultFormat.heic,
        ]) {
          final real = [for (final f in files) await encoded(f, to)];
          final sum = real.fold(0, (a, b) => a + b);
          final e = (await ask(to)).size;
          debugPrint(
            '${source.name} to ${to.name}: real $sum, looked at '
            '${e.low}-${e.expected}-${e.high}, first ${first.size.expected}; '
            '$blindMs ms, $lookMs ms',
          );
          expect(e.expected / sum, inInclusiveRange(.6, 1.6));
          expect(e.high / e.low, lessThan(first.size.high / first.size.low));
        }
        estimator.close();

        if (source == DefaultFormat.heic) {
          // Decoded at once or band by band, it is the same picture.
          final read = <List<int>>[];
          for (final atOnce in [false, true]) {
            final region = (await RegionImage.open(
              files.first,
              atOnce: atOnce,
            ))!;
            final clock = Stopwatch()..start();
            read.add([
              for (var top = 40; top < 1200; top += 100)
                ...(await region.pixels(
                  Rect.fromLTWH(0, top.toDouble(), 1600, 32),
                  const [],
                  1,
                ))!.single.pixels,
            ]);
            debugPrint('12 bands, at once $atOnce: ${clock.elapsed}');
            await region.close();
          }
          var off = 0;
          for (var i = 0; i < read[0].length; i++) {
            off += (read[0][i] - read[1][i]).abs();
          }
          expect(read[1], hasLength(read[0].length));
          expect(off / read[0].length, lessThan(.5));
        }

        // The library's chip, by the thumbnails the platform makes.
        final chipWatch = Stopwatch()..start();
        final chip = await BatchSavingsEstimator.estimate(
          facts: [
            for (final file in files)
              BatchSavingsEstimator.factsFrom(
                sizeBytes: file.length,
                width: 1600,
                height: 1200,
                mimeType: 'image/${source.name}',
              ),
          ],
          format: DefaultFormat.avif,
          quality: 80,
          caps: ref.read(formatCapabilitiesProvider),
          thumbnail: (i) async =>
              ThumbnailCache.load((await AssetEntity.fromId(ids[i]))!),
        );
        chipWatch.stop();
        var real = 0;
        for (final f in files) {
          real += await encoded(f, DefaultFormat.avif);
        }
        final size = img.decodeJpg(ThumbnailCache.get(ids.first)!)!;
        debugPrint(
          '${source.name} chip to avif: real $real, by thumbnails of '
          '${size.width}x${size.height} ${chip.estimatedNewBytes}; '
          '${chipWatch.elapsedMilliseconds} ms',
        );
        expect(chip.estimatedNewBytes / real, inInclusiveRange(.4, 2.5));
      }
      await index.close();
    });
  });
}

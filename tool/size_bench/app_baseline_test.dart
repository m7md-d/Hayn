// The app's own estimate on the bench's images and batches, for `size_bench
// score`. Not part of the suite; from the project root:
//   flutter test --no-pub tool/size_bench/app_baseline_test.dart
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/image_ops/data/compress_estimate_controller.dart';
import 'package:hayn/features/image_ops/domain/compress_estimator.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';

const _tool = 'tool/size_bench';
const _out = 'test-data/size-bench';
const _qualities = [30, 50, 65, 80, 95];

// What the app calls each target; it has no lossless WebP.
const _targets = {
  'jpeg': DefaultFormat.jpeg,
  'jpeg_ios': DefaultFormat.jpeg,
  'webp': DefaultFormat.webp,
  'avif8': DefaultFormat.avif,
  'avif10': DefaultFormat.avif,
  'heic': DefaultFormat.heic,
  'png': DefaultFormat.png,
};

Iterable<List<String>> _rows(String name) => File(
  '$_tool/$name',
).readAsLinesSync().skip(1).map((line) => line.split(','));

typedef _Image = ({String id, String split, String format, EstimateItem item});

void main() {
  final images = <String, _Image>{
    for (final [id, _, _, _, split, format, width, height, bytes, ...] in _rows(
      'manifest.csv',
    ))
      id: (
        id: id,
        split: split,
        format: format,
        // As the app builds it: the index knows no alpha.
        item: EstimateItem(
          pixels: int.parse(width) * int.parse(height),
          sourceBytes: int.parse(bytes),
          family: SourceFamilyFromMime.of(null, ext: format),
        ),
      ),
  };
  final batches = {
    for (final [id, _, _, items] in _rows('batches.csv')) id: items.split(' '),
  };

  test('writes the predictions', () {
    final truth = {
      for (final [id, target, quality, bytes] in _rows('truth.csv'))
        (id, target, int.parse(quality)): int.parse(bytes),
    };
    const header = 'scope,id,target,quality,bytes\n';
    final prior = StringBuffer(header);
    final anchored = StringBuffer(header);
    final sampled = StringBuffer(header);
    for (final MapEntry(key: name, value: target) in _targets.entries) {
      for (final q in _qualities) {
        int predict(String id) =>
            CompressEstimator.predictItemBytes(images[id]!.item, target, q);
        BppSample sample(String id) => BppSample(
          item: images[id]!.item,
          predicted: predict(id),
          actual: truth[(id, name, q)]!,
        );
        for (final i in images.values) {
          final scope = i.split == 'dev' ? 'cv' : i.split;
          prior.writeln('$scope,${i.id},$name,$q,${predict(i.id)}');
        }
        for (final MapEntry(key: id, value: ids) in batches.entries) {
          final items = [for (final i in ids) images[i]!.item];
          final one = CompressEstimator.calibrateWithAnchor(
            items,
            target,
            q,
            sample(ids.first),
          );
          anchored.writeln('batch,$id,$name,$q,${one.expected}');
          final eight = CompressEstimator.calibrate(items, target, q, [
            for (final i in ids.take(8)) sample(i),
          ]);
          sampled.writeln('batch,$id,$name,$q,${eight.expected}');
        }
      }
    }
    File('$_out/app_prior.csv').writeAsStringSync('$prior');
    File('$_out/app_anchor.csv').writeAsStringSync('$anchored');
    File('$_out/app_sampled8.csv').writeAsStringSync('$sampled');
  });

  testWidgets('times a batch of 1000 through the index', (tester) async {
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
      final batch = batches['dev-even-1000-00']!;
      await index.upsertAll([
        for (final (n, id) in batch.indexed)
          MediaAssetsCompanion.insert(
            id: '$n',
            type: 1,
            width: Value(images[id]!.item.pixels),
            height: const Value(1),
            title: Value('$n.${images[id]!.format}'),
            sizeBytes: Value(images[id]!.item.sourceBytes),
          ),
      ]);
      final before = ProcessInfo.maxRss;
      final times = <double>[];
      for (var run = 0; run < 21; run++) {
        final watch = Stopwatch()..start();
        final result = await CompressEstimateController(ref).estimate(
          ids: [for (var n = 0; n < batch.length; n++) '$n'],
          target: DefaultFormat.avif,
          quality: 80,
          anchorId: '0',
          anchorRealBytes: 100000,
        );
        times.add(watch.elapsedMicroseconds / 1000);
        expect(result.size.expected, greaterThan(0));
      }
      times.sort();
      // ignore: avoid_print
      print(
        'estimate of 1000 images: ${times[10]} ms (median of 21), '
        'peak +${(ProcessInfo.maxRss - before) ~/ (1 << 20)} MB',
      );
      await index.close();
    });
  });
}

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/batch/batch_savings_estimator.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/image_ops/data/compress_estimate_controller.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';

// AUD-56: the estimates read a GIF as a single photo of its frame size: 4.7 MB
// of them were promised as 4.7 KB. Its bytes are what tells its size.

void main() {
  const gif = 4 << 20;
  const photo = 5000000;

  AssetSizeFacts facts(String title, int bytes) =>
      BatchSavingsEstimator.factsFrom(
        sizeBytes: bytes,
        width: 4032,
        height: 3024,
        title: title,
      );
  BatchSavingsEstimate chip(List<AssetSizeFacts> facts) =>
      BatchSavingsEstimator.estimate(
        facts: facts,
        format: DefaultFormat.avif,
        quality: 80,
      );

  test('a GIF is predicted from its bytes, and one alone not at all', () {
    final alone = chip([facts('a.jpg', photo)]);
    final both = chip([facts('a.jpg', photo), facts('b.GIF', gif)]);
    expect(both.totalOriginalBytes, photo + gif);
    final part = both.estimatedNewBytes - alone.estimatedNewBytes;
    expect(part / gif, inInclusiveRange(.05, .78)); // what real ones measured
    expect(chip([facts('b.gif', gif)]).totalOriginalBytes, 0);
  });

  testWidgets('the batch screen predicts moving images apart from photos', (
    tester,
  ) async {
    final index = MediaIndexDatabase(NativeDatabase.memory());
    late WidgetRef ref;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [mediaIndexDatabaseProvider.overrideWithValue(index)],
        child: Consumer(
          builder: (_, r, __) {
            ref = r;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.runAsync(() async {
      await index.upsertAll([
        for (final (id, mime, bytes) in [
          ('gif', 'image/gif', gif),
          ('photo', 'image/jpeg', photo),
        ])
          MediaAssetsCompanion.insert(
            id: id,
            type: 1,
            width: const Value(4032),
            height: const Value(3024),
            mimeType: Value(mime),
            sizeBytes: Value(bytes),
          ),
      ]);
      await index.upsertAll([
        MediaAssetsCompanion.insert(
          id: 'webp',
          type: 1,
          width: const Value(400),
          height: const Value(400),
          mimeType: const Value('image/webp'),
          sizeBytes: const Value(3000000),
        ),
      ]);
      Future<int> estimate(
        List<String> ids, {
        String? anchorId,
        int? anchor,
        Set<String> moving = const {},
      }) async => (await CompressEstimateController(ref).estimate(
        ids: ids,
        target: DefaultFormat.avif,
        quality: 80,
        moving: moving,
        anchorId: anchorId,
        anchorRealBytes: anchor,
      )).size.expected;

      // A photo's real encode says nothing of a GIF, nor a GIF's of a photo.
      final gifAlone = await estimate(['gif']);
      final photoAlone = await estimate(['photo']);
      final photoReal = await estimate(
        ['photo'],
        anchorId: 'photo',
        anchor: 90000,
      );
      expect(photoReal, lessThan(photoAlone));
      expect(
        await estimate(['gif', 'photo'], anchorId: 'photo', anchor: 90000),
        closeTo(photoReal + gifAlone, 2),
      );
      final gifReal = await estimate(['gif'], anchorId: 'gif', anchor: 400000);
      expect(gifReal, lessThan(gifAlone));
      expect(
        await estimate(['gif', 'photo'], anchorId: 'gif', anchor: 400000),
        closeTo(gifReal + photoAlone, 2),
      );
      // A moving WebP known to move is counted at its size, not as a still.
      expect(await estimate(['webp']), lessThan(300000));
      expect(await estimate(['webp'], moving: {'webp'}), 3000000);
      await index.close();
    });
  });
}

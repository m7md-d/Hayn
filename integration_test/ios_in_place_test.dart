import 'dart:io';
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/features/image_ops/data/current_asset_bytes.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/image_ops/data/image_compress_task.dart';
import 'package:hayn/features/image_ops/data/image_crop_task.dart';
import 'package:hayn/features/image_ops/data/in_place_replacer.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/data/native_in_place_editor.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/src/rust/api/metadata.dart' as meta;

// iOS in-place crop against real PhotoKit (docs/25, EDIT-06..09). Each run
// saves its own copy of meta_rich.jpg and edits it; Photos keeps the original
// (Revert to Original). Runners: tool/test_ios_preservation.sh (simulator)
// and tool/test_ios_device.sh (iPhone); the photos are left in the library.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late Uint8List source;
  setUpAll(() async {
    expect(Platform.isIOS, isTrue);
    expect(await DarkLibCore.ensureReady(), isTrue);
    expect((await PhotoManager.requestPermissionExtend()).isAuth, isTrue);
    final documents = await getApplicationDocumentsDirectory();
    source = await File(
      '${documents.path}/preservation-fixtures/meta_rich.jpg',
    ).readAsBytes();
  });

  Future<(int, int)> shown(AssetEntity a) async =>
      (await InPlaceReplacer.uprightSize((await CurrentAssetBytes.read(a))!))!;

  ImageCropTask crop(String id) => ImageCropTask(
    assetId: id,
    rotationQuarters: 0,
    flipH: false,
    flipV: false,
    cropFraction: const Rect.fromLTWH(0, 0, 0.5, 0.5),
    format: DefaultFormat.jpeg,
    replaceOriginal: true,
  );

  testWidgets('an ordinary photo can be edited in place (EDIT-06/07)', (
    _,
  ) async {
    final asset = (await GallerySaver.saveImage(
      source,
      filename: 'hayn-test-ios-inplace-support.jpg',
    ))!;
    final support = await NativeInPlaceEditor.support(asset.id);
    expect(support.ok, isTrue, reason: support.reason);
    // HEIC in place from iOS 17 (renderedContentURL(for:)).
    expect(support.heic, isTrue);
  });

  testWidgets('every reader sees the edit, and a second crop starts from it '
      '(EDIT-08/09)', (_) async {
    final asset = (await GallerySaver.saveImage(
      source,
      filename: 'hayn-test-ios-inplace.jpg',
    ))!;
    final (w0, h0) = await shown(asset);

    final first = await crop(asset.id).run().toList();
    expect(first.last, isA<TaskSucceeded>());
    final edited = (await AssetEntity.fromId(asset.id))!;
    // The edit is a rendition of the same asset: readCurrentBytes has it, and
    // the file share/compress/strip read (CurrentAssetBytes) is the edit.
    expect(await NativeInPlaceEditor.readCurrentBytes(asset.id), isNotNull);
    final (w1, h1) = await shown(edited);
    expect((w1 - (w0 / 2).round()).abs(), lessThanOrEqualTo(2));
    expect((h1 - (h0 / 2).round()).abs(), lessThanOrEqualTo(2));
    final file = (await CurrentAssetBytes.file(edited))!;
    final shared = (await InPlaceReplacer.uprightSize(
      await file.readAsBytes(),
    ))!;
    expect(shared, (w1, h1), reason: 'share hands over the cropped picture');
    // What photo_manager's originBytes gives after the edit, recorded rather
    // than assumed: on the iOS 27.2 simulator and on iOS 18.7.2 (iPhone 13 Pro)
    // it is already the edited rendition (the review
    // took it for the unedited original, EDIT-08).
    final origin = (await InPlaceReplacer.uprightSize(
      (await edited.originBytes)!,
    ))!;
    debugPrint(
      'originBytes after an in-place edit: $origin (before ${w0}x$h0)',
    );

    final second = await crop(asset.id).run().toList();
    expect(second.last, isA<TaskSucceeded>());
    final (w2, h2) = await shown((await AssetEntity.fromId(asset.id))!);
    expect((w2 - (w1 / 2).round()).abs(), lessThanOrEqualTo(2));
    expect((h2 - (h1 / 2).round()).abs(), lessThanOrEqualTo(2));
  });

  testWidgets('an edit made elsewhere during the work stays; a favourite is no '
      'edit (AUD-74)', (_) async {
    final asset = (await GallerySaver.saveImage(
      source,
      filename: 'hayn-test-ios-inplace-meanwhile.jpg',
    ))!;
    final read = (await CurrentAssetBytes.read(asset))!;
    final result = (await ImageCropTask.crop(
      read,
      rotationQuarters: 0,
      flipH: false,
      flipV: false,
      cropFraction: const Rect.fromLTWH(0, 0, 0.5, 0.5),
      format: DefaultFormat.jpeg,
      quality: 80,
      caps: FormatCapabilities.detect(),
    ))!;
    Future<bool> replace() => InPlaceReplacer().replace(
      original: InPlaceOriginal(
        assetId: asset.id,
        filename: 'x.jpg',
        modifiedDateMs: asset.modifiedDateTime.millisecondsSinceEpoch,
      ),
      originalBytes: read,
      encoded: result,
      expectedSize: null,
      cancelled: () => false,
    );
    // The date is kept in seconds.
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    await PhotoManager.editor.darwin.favoriteAsset(
      entity: asset,
      favorite: true,
    );
    final liked = (await AssetEntity.fromId(asset.id))!;
    debugPrint(
      'date moved by the favourite: '
      '${liked.modifiedDateTime != asset.modifiedDateTime}',
    );
    expect(await replace(), isTrue);

    final theirs = (await CurrentAssetBytes.read(liked))!;
    expect(theirs, isNot(read), reason: 'edited since it was read');
    await expectLater(replace(), throwsA(isA<InPlaceFailure>()));
    expect(await CurrentAssetBytes.read(liked), theirs);
  });

  testWidgets('a Live Photo is cropped to a new photo, the original untouched '
      '(EDIT-06)', (_) async {
    // A real iPhone Live Photo still and the paired video made for it by
    // tool/make_live_video.swift; not in the repository.
    final documents = await getApplicationDocumentsDirectory();
    final dir = Directory('${documents.path}/live-photo');
    final stills = dir.existsSync()
        ? dir.listSync().whereType<File>().where(
            (f) => f.path.toUpperCase().endsWith('.HEIC'),
          )
        : const <File>[];
    if (stills.isEmpty) {
      markTestSkipped('no Live Photo in test-data/live-photo');
      return;
    }
    final still = stills.first.path;
    final video = '${still.substring(0, still.length - 5)}.MOV';
    final channel = NativeImageEncoder.channel;
    final made = Map<String, Object?>.from(
      (await channel.invokeMethod<Map>('debugSaveLivePhoto', {
        'photo': still,
        'video': video,
      }))!,
    );
    expect(made['live'], isTrue, reason: 'Photos paired the video');
    final id = made['id']! as String;
    Future<Map<String, Object?>> state() async => Map<String, Object?>.from(
      (await channel.invokeMethod<Map>('debugAssetState', {'id': id}))!,
    );
    final before = await state();

    final support = await NativeInPlaceEditor.support(id);
    expect(support.ok, isFalse);
    expect(support.reason, 'live photo');

    final asset = (await AssetEntity.fromId(id))!;
    final (w0, h0) = await shown(asset);
    final task = ImageCropTask(
      assetId: id,
      rotationQuarters: 0,
      flipH: false,
      flipV: false,
      cropFraction: const Rect.fromLTWH(0, 0, 0.5, 0.5),
      format: DefaultFormat.heic,
      replaceOriginal: true,
    );
    final events = await task.run().toList();
    expect(events.last, isA<TaskSucceeded>());

    // Saved as a copy: a new still photo, half each way.
    expect(task.outputAssetIds, hasLength(1));
    final copyId = task.outputAssetIds.single;
    expect(copyId, isNot(id));
    final copy = (await AssetEntity.fromId(copyId))!;
    final (w1, h1) = await shown(copy);
    expect((w1 - (w0 / 2).round()).abs(), lessThanOrEqualTo(2));
    expect((h1 - (h0 / 2).round()).abs(), lessThanOrEqualTo(2));

    // The Live Photo itself: still live, no edit, same resources.
    final after = await state();
    expect(after['live'], isTrue);
    expect(after['edited'], isFalse);
    expect(after['resources'], before['resources']);
    expect(await NativeInPlaceEditor.readCurrentBytes(id), isNull);

    // "Replace original" leaves a Live Photo as it is: no copy, no prompt
    // (EDIT-15).
    final compress = ImageCompressTask(
      assetIds: [id],
      format: DefaultFormat.jpeg,
      quality: 50,
      keepMetadata: true,
      replaceOriginal: true,
    );
    expect((await compress.run().toList()).last, isA<TaskSucceeded>());
    expect(compress.outputAssetIds, isEmpty);
    expect(await state(), after);
  });

  testWidgets('compress "replace original": a smaller copy takes the '
      "original's place (EDIT-15)", (_) async {
    final channel = NativeImageEncoder.channel;
    // A real 12 MP camera JPEG (tool/test_performance.sh fetches it): HEIC
    // at quality 50 is smaller for certain, unlike a 64×48 sample.
    final documents = await getApplicationDocumentsDirectory();
    final photo = File(
      '${documents.path}/preservation-fixtures/photo-12mp.jpg',
    );
    expect(photo.existsSync(), isTrue, reason: 'test-data/perf-fixtures');
    final camera = await photo.readAsBytes();
    final ids = <String>[];
    for (final n in ['a', 'b', 'c']) {
      ids.add(
        (await GallerySaver.saveImage(
          camera,
          filename: 'hayn-test-ios-replace-$n.jpg',
        ))!.id,
      );
    }
    final target = ids[1];
    expect(
      await channel.invokeMethod<bool>('debugSetFavorite', {'id': target}),
      isTrue,
    );
    final album = (await channel.invokeMethod<String>('debugMakeAlbum', {
      'title': 'Hayn Replace ${DateTime.now().millisecondsSinceEpoch}',
      'ids': ids,
    }))!;
    Future<Map<String, Object?>?> state(String id) async {
      final m = await channel.invokeMethod<Map>('debugAssetState', {'id': id});
      return m == null ? null : Map<String, Object?>.from(m);
    }

    final before = (await state(target))!;
    expect(before['favorite'], isTrue);
    final size = await shown((await AssetEntity.fromId(target))!);

    final task = ImageCompressTask(
      assetIds: [target],
      format: DefaultFormat.heic,
      quality: 50,
      keepMetadata: true,
      replaceOriginal: true,
    );
    // Photos asks once to delete the original, and only a person (or, on the
    // simulator, the runner) can answer it: a limit, so an unanswered prompt
    // fails the test instead of leaving it waiting.
    debugPrint('EDIT-15: answer the delete prompt (Delete) within 2 minutes');
    final events = await task.run().toList();
    expect(events.last, isA<TaskSucceeded>());
    // The runner cleans up after every run; the deletion is there (REV-19).
    await task.cleanup().timeout(
      const Duration(minutes: 2),
      onTimeout: () => fail('the delete prompt was not answered'),
    );

    final copyId = task.outputAssetIds.single;
    expect(copyId, isNot(target));
    expect(await state(target), isNull, reason: 'original deleted');
    final copy = (await state(copyId))!;
    expect(copy['favorite'], isTrue);
    expect(copy['created'], before['created']);
    expect(await channel.invokeMethod<List>('debugAlbumOrder', {'id': album}), [
      ids[0],
      copyId,
      ids[2],
    ], reason: 'same place in the album');
    final copyAsset = (await AssetEntity.fromId(copyId))!;
    final bytes = (await copyAsset.originBytes)!;
    expect(bytes.length, lessThan(camera.length));
    expect(await InPlaceReplacer.uprightSize(bytes), size);
    final summary = meta.readMetadataSummary(bytes: bytes);
    expect(summary.hasDate, isTrue);
    expect(summary.hasCamera, isTrue);
  });

  testWidgets('a declined deletion is asked for once (REV-19)', (_) async {
    final documents = await getApplicationDocumentsDirectory();
    final camera = await File(
      '${documents.path}/preservation-fixtures/photo-12mp.jpg',
    ).readAsBytes();
    final original = (await GallerySaver.saveImage(
      camera,
      filename: 'hayn-test-ios-declined.jpg',
    ))!;
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final task = ImageCompressTask(
      assetIds: [original.id],
      format: DefaultFormat.heic,
      quality: 50,
      keepMetadata: true,
      replaceOriginal: true,
    );
    debugPrint("REV-19: answer the one prompt (Don't Allow) within 2 minutes");
    await container.read(taskRunnerProvider.notifier).enqueue(task);
    TaskState state() => container.read(taskRunnerProvider).single;
    // A second prompt would hold the task here until the limit.
    for (var i = 0; i < 1200 && state().status == TaskStatus.running; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(state().status, TaskStatus.completed);
    expect(await AssetEntity.fromId(original.id), isNotNull);
    expect(
      await AssetEntity.fromId(task.outputAssetIds.single),
      isNotNull,
      reason: 'declined, both stay',
    );
  });
}

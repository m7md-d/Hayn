import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/image_ops/data/heif_exif_form.dart';
import 'package:hayn/features/image_ops/data/image_compress_task.dart';
import 'package:hayn/features/image_ops/data/image_crop_task.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/in_place_replacer.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/data/native_in_place_editor.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/features/trash/data/trash_repository.dart';
import 'package:hayn/features/trash/providers/trash_provider.dart';
import 'package:hayn/src/rust/api/metadata.dart' as meta;

// Android in-place crop against the real MediaStore (docs/25, EDIT-01..14).
// Each case saves its own copy of meta_rich.jpg (EXIF date, GPS, camera,
// orientation 6) to the gallery and edits that copy; the runner also pushes
// one copy over adb, which the app does not own (EDIT-14), and answers the
// system's modify prompt. Run via tool/test_android_device.sh with
// HAYN_TEST_TARGET=integration_test/in_place_test.dart. The test photos are
// left in the gallery (`hayn-test-inplace-*`), like the crop tests'.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('hayn/metadata');

  late Uint8List source;
  late SourceFacts sourceFacts;
  late MediaIndexDatabase db;
  late TrashRepository trash;
  final stamp = DateTime.now().millisecondsSinceEpoch;
  var serial = 0;

  setUpAll(() async {
    expect(Platform.isAndroid, isTrue, reason: 'Android MediaStore test');
    expect(await DarkLibCore.ensureReady(), isTrue);
    // Its own photos need no more than limited access; EDIT-14, which edits
    // one it does not own, asks for full access itself.
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    source = await _fixture('meta_rich.jpg');
    sourceFacts = await SourceInspector.inspect(source);
    db = MediaIndexDatabase(NativeDatabase.memory());
    trash = TrashRepository(db);
  });
  tearDownAll(() => db.close());

  Future<Map<String, Object?>> row(String id) async =>
      Map<String, Object?>.from(
        (await channel.invokeMethod<Map>('debugMediaRow', {'id': id}))!,
      );

  Future<AssetEntity> saved() async {
    final asset = await GallerySaver.saveImage(
      source,
      filename: 'hayn-test-inplace-$stamp-${serial++}.jpg',
    );
    expect(asset, isNotNull);
    return asset!;
  }

  ImageCropTask crop(
    String id, {
    DefaultFormat format = DefaultFormat.jpeg,
    bool keepMetadata = false,
  }) => ImageCropTask(
    assetId: id,
    rotationQuarters: 0,
    flipH: false,
    flipV: false,
    cropFraction: const Rect.fromLTWH(0, 0, 0.5, 0.5),
    format: format,
    keepMetadata: keepMetadata,
    replaceOriginal: true,
    trash: trash,
  );

  Future<List<TaskEvent>> run(ImageCropTask task) => task.run().toList();

  (int, int) expected() => InPlaceReplacer.expectedCrop(
    sourceFacts,
    rotationQuarters: 0,
    fw: 0.5,
    fh: 0.5,
  )!;

  void expectCropped(Map<String, Object?> r) {
    final (w, h) = expected();
    expect((int.parse('${r['width']}') - w).abs(), lessThanOrEqualTo(2));
    expect((int.parse('${r['height']}') - h).abs(), lessThanOrEqualTo(2));
  }

  Future<Uint8List> bytesOf(String id) async =>
      (await (await AssetEntity.fromId(id))!.originBytes)!;

  testWidgets('owned JPEG: replaced in place, date kept, GPS gone', (_) async {
    final asset = await saved();
    final before = await row(asset.id);
    expect(int.parse('${before['datetaken']}'), greaterThan(0));

    final events = await run(crop(asset.id));
    expect(events.last, isA<TaskSucceeded>());

    final after = await row(asset.id);
    expect(after['is_pending'], '0', reason: 'never left pending (EDIT-03)');
    expect(after['_display_name'], before['_display_name']);
    expectCropped(after);
    expect(
      after['datetaken'],
      before['datetaken'],
      reason: 'DATE_TAKEN kept with keep-info off (EDIT-11)',
    );
    final bytes = await bytesOf(asset.id);
    expect('${after['_size']}', '${bytes.length}');
    final summary = meta.readMetadataSummary(bytes: bytes);
    expect(summary.hasGps, isFalse);
    expect(summary.hasCamera, isFalse);
    expect(summary.hasDate, isTrue);

    final kept = (await trash.listCommitted())
        .where((e) => e.originalAssetId == asset.id)
        .single;
    expect(await File(kept.backupPath).readAsBytes(), source);
  });

  testWidgets('format change: one row, renamed with the write (EDIT-04)', (
    _,
  ) async {
    final asset = await saved();
    final events = await run(crop(asset.id, format: DefaultFormat.png));
    expect(events.last, isA<TaskSucceeded>());
    final after = await row(asset.id);
    expect(after['mime_type'], 'image/png');
    expect('${after['_display_name']}', endsWith('.png'));
    expectCropped(after);
    // One photo, not the edited one plus a stale or rescanned twin (the
    // first order, rename after write, left two rows on Android 17).
    final base = '${after['_display_name']}'.split('.').first;
    expect(await _titled(base), 1);
  });

  // Four times: the rename back once raced MediaProvider's own scan and left
  // the row on the old path next to a second row (emulator, 2026-12-01).
  for (var round = 1; round <= 4; round++) {
    testWidgets('a write that fails after truncation is restored (EDIT-01, '
        'round $round)', (_) async {
      final asset = await saved();
      final before = await row(asset.id);
      await channel.invokeMethod('debugInjectInPlaceFailure', {
        'mode': 'write',
      });
      await expectLater(
        run(crop(asset.id, format: DefaultFormat.png)),
        throwsA(
          isA<InPlaceFailure>()
              .having((f) => f.status, 'status', InPlaceStatus.restored)
              .having((f) => f.backupKept, 'backupKept', false),
        ),
      );
      expect(await bytesOf(asset.id), source, reason: 'original bytes back');
      final after = await row(asset.id);
      expect(after['_display_name'], before['_display_name']);
      expect(after['mime_type'], before['mime_type']);
      expect(await _titled('${before['_display_name']}'.split('.').first), 1);
      expect(
        (await trash.listCommitted()).where(
          (e) => e.originalAssetId == asset.id,
        ),
        isEmpty,
      );
    });
  }

  // EDIT-17: the restore streams the backup instead of reading it whole into
  // the heap; a 50 MiB original comes back byte for byte (the JPEG ignores
  // what follows its end marker).
  testWidgets('a large original is restored byte for byte (EDIT-01, EDIT-17)', (
    _,
  ) async {
    final large = Uint8List(source.length + (50 << 20))..setAll(0, source);
    for (var i = source.length; i < large.length; i++) {
      large[i] = i * 131 % 251;
    }
    final asset = (await GallerySaver.saveImage(
      large,
      filename: 'hayn-test-inplace-$stamp-large.jpg',
    ))!;
    await channel.invokeMethod('debugInjectInPlaceFailure', {'mode': 'write'});
    await expectLater(
      run(crop(asset.id, format: DefaultFormat.png)),
      throwsA(
        isA<InPlaceFailure>().having(
          (f) => f.status,
          'status',
          InPlaceStatus.restored,
        ),
      ),
    );
    final back = await bytesOf(asset.id);
    expect(back.length, large.length);
    expect(listEquals(back, large), isTrue, reason: 'original bytes back');
  }, timeout: const Timeout(Duration(minutes: 5)));

  testWidgets('a failed restore keeps the backup in the trash (EDIT-01)', (
    _,
  ) async {
    final asset = await saved();
    await channel.invokeMethod('debugInjectInPlaceFailure', {
      'mode': 'write+restore',
    });
    await expectLater(
      run(crop(asset.id)),
      throwsA(
        isA<InPlaceFailure>()
            .having((f) => f.status, 'status', InPlaceStatus.damaged)
            .having((f) => f.backupKept, 'backupKept', true),
      ),
    );
    final kept = (await trash.listCommitted())
        .where((e) => e.originalAssetId == asset.id)
        .single;
    expect(await File(kept.backupPath).readAsBytes(), source);

    // And the trash puts it back into the same asset (EDIT-12).
    final c = ProviderContainer(
      overrides: [
        mediaIndexDatabaseProvider.overrideWithValue(db),
        trashRepositoryProvider.overrideWithValue(trash),
      ],
    );
    addTearDown(c.dispose);
    expect(await c.read(trashProvider.notifier).restore(kept.id), isTrue);
    expect(await bytesOf(asset.id), source);
    expect(await trash.byId(kept.id), isNull);
  });

  // AUD-74: the backup's type was called JPEG, and the photo came back as
  // `.jpg`.
  testWidgets('a replaced GIF, BMP or TIFF comes back as it was', (_) async {
    final picture = img.Image(width: 640, height: 480);
    for (final p in picture) {
      p.setRgb(p.x % 256, p.y % 256, (p.x * p.y) % 256);
    }
    final c = ProviderContainer(
      overrides: [
        mediaIndexDatabaseProvider.overrideWithValue(db),
        trashRepositoryProvider.overrideWithValue(trash),
      ],
    );
    addTearDown(c.dispose);
    for (final (ext, bytes) in [
      ('gif', img.encodeGif(picture)),
      ('bmp', img.encodeBmp(picture)),
      ('tif', img.encodeTiff(picture)),
    ]) {
      final asset = await GallerySaver.saveImage(
        bytes,
        filename: 'hayn-test-inplace-$stamp-${serial++}.$ext',
      );
      expect(asset, isNotNull, reason: ext);
      final id = asset!.id;
      final before = await row(id);
      final edit = await InPlaceReplacer(trash: trash).replace(
        original: InPlaceOriginal(
          assetId: id,
          filename: '${before['_display_name']}',
          createdDateMs: asset.createDateTime.millisecondsSinceEpoch,
          modifiedDateMs: asset.modifiedDateTime.millisecondsSinceEpoch,
        ),
        originalBytes: bytes,
        encoded: EncodedImage(source, DefaultFormat.jpeg),
        expectedSize: await InPlaceReplacer.uprightSize(source),
        cancelled: () => false,
      );
      expect(edit, isTrue, reason: ext);
      expect((await row(id))['mime_type'], 'image/jpeg', reason: ext);

      final kept = (await trash.listCommitted())
          .where((e) => e.originalAssetId == id)
          .single;
      expect(await c.read(trashProvider.notifier).restore(kept.id), isTrue);
      final after = await row(id);
      debugPrint('$ext: ${before['mime_type']} -> ${after['mime_type']}');
      expect(after['_display_name'], before['_display_name'], reason: ext);
      expect(after['mime_type'], before['mime_type'], reason: ext);
      expect(await bytesOf(id), bytes, reason: ext);
      final base = '${before['_display_name']}'.split('.').first;
      expect(await _titled(base), 1, reason: ext);
    }
  });

  testWidgets('an edit made elsewhere during the work stays (AUD-74)', (
    _,
  ) async {
    final asset = await saved();
    // The date is kept in seconds.
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    final theirs = await _fixture('exiftool_le.jpg');
    final task = ImageCompressTask(
      assetIds: [asset.id],
      format: DefaultFormat.jpeg,
      quality: 50,
      keepMetadata: false,
      replaceOriginal: true,
      trash: trash,
      encode: (bytes) async {
        final edit = await NativeInPlaceEditor.editInPlace(
          assetId: asset.id,
          bytes: theirs,
          format: 'jpeg',
        );
        expect(edit.status, InPlaceStatus.ok);
        return EncodedImage(
          Uint8List.sublistView(bytes, 0, bytes.length - 1),
          DefaultFormat.jpeg,
        );
      },
    );
    // The batch's only photo failed, so the batch did.
    await expectLater(task.run().toList(), throwsStateError);
    expect(await bytesOf(asset.id), theirs);
    expect(
      (await trash.listCommitted()).where((e) => e.originalAssetId == asset.id),
      isEmpty,
    );
  });

  testWidgets('a photo the app does not own (EDIT-14)', (_) async {
    expect((await PhotoManager.requestPermissionExtend()).isAuth, isTrue);
    // Pushed by the runner and scanned: MediaStore has no owner for it.
    final hits = await PhotoManager.getAssetListPaged(
      page: 0,
      pageCount: 2000,
      type: RequestType.image,
    );
    final foreign = <AssetEntity>[];
    for (final a in hits) {
      if ((await a.titleAsync).startsWith('hayn-inplace-foreign-')) {
        foreign.add(a);
      }
    }
    expect(foreign, isNotEmpty, reason: 'the runner pushes one');
    final asset = foreign.first;
    final before = await row(asset.id);
    // adb's shell owns a pushed file: anything but this app needs the prompt.
    expect(before['owner_package_name'], isNot('app.naqaa.hayn'));

    final events = await run(crop(asset.id));
    expect(events.last, isA<TaskSucceeded>());
    final after = await row(asset.id);
    expect(after['is_pending'], '0');
    expect(after['datetaken'], before['datetaken']);
    expectCropped(after);
  });

  testWidgets('an Ultra HDR crop writes the SDR base, no stale map (RUN-06)', (
    _,
  ) async {
    final ultra = await _fixture('seine_sdr_gainmap_srgb.jpg');
    final facts = await SourceInspector.inspect(ultra);
    expect((facts.directHdr, facts.gainMap), (false, true));
    for (final format in [DefaultFormat.jpeg, DefaultFormat.heic]) {
      final out = await ImageCropTask.crop(
        ultra,
        rotationQuarters: 1,
        flipH: false,
        flipV: false,
        cropFraction: const Rect.fromLTWH(0.1, 0.1, 0.5, 0.5),
        format: format,
        quality: 90,
        keepMetadata: true,
        caps: FormatCapabilities.detect(),
      );
      expect(out, isNotNull, reason: format.name);
      expect(out!.format, format);
      final got = (await DarkLibCore.inspect(out.bytes))!;
      expect(got.gainMap, isNot(Presence.present), reason: format.name);
      final (w, h) = InPlaceReplacer.expectedCrop(
        facts,
        rotationQuarters: 1,
        fw: 0.5,
        fh: 0.5,
      )!;
      final size = (await InPlaceReplacer.uprightSize(out.bytes))!;
      expect((size.$1 - w).abs(), lessThanOrEqualTo(2), reason: format.name);
      expect((size.$2 - h).abs(), lessThanOrEqualTo(2), reason: format.name);
    }
  });

  // ── "Replace original" in the compress screen (EDIT-15) ──────────────────
  ImageCompressTask replaceTask(
    List<String> ids, {
    bool keep = false,
    double scale = 1,
  }) => ImageCompressTask(
    assetIds: ids,
    scale: scale,
    format: DefaultFormat.heic,
    quality: 50,
    keepMetadata: keep,
    replaceOriginal: true,
    trash: trash,
  );

  Future<AssetEntity> foreignTitled(String prefix) async {
    final hits = await PhotoManager.getAssetListPaged(
      page: 0,
      pageCount: 2000,
      type: RequestType.image,
    );
    for (final a in hits) {
      if ((await a.titleAsync).startsWith(prefix)) return a;
    }
    fail('the runner pushes $prefix*');
  }

  testWidgets('replace original: a batch in place, one prompt for a photo '
      'the app does not own, backups in the trash (EDIT-15)', (_) async {
    final camera = await _fixture('photo-12mp.jpg');
    final owned = (await GallerySaver.saveImage(
      camera,
      filename: 'hayn-test-replace-$stamp.jpg',
    ))!;
    final foreign = await foreignTitled('hayn-replace-foreign-');
    final ids = [owned.id, foreign.id];
    final before = {for (final id in ids) id: await row(id)};
    expect(before[foreign.id]!['owner_package_name'], isNot('app.naqaa.hayn'));
    final originals = {for (final id in ids) id: await bytesOf(id)};

    final task = replaceTask(ids);
    final events = await task.run().toList();
    expect(events.last, isA<TaskSucceeded>());
    expect(task.outputAssetIds, ids, reason: 'the same photos, no copies');

    final committed = await trash.listCommitted();
    for (final id in ids) {
      final after = await row(id);
      expect(after['mime_type'], 'image/heic');
      expect(after['is_pending'], '0');
      expect(after['datetaken'], before[id]!['datetaken']);
      expect(after['date_added'], before[id]!['date_added']);
      expect(after['width'], before[id]!['width']);
      expect(after['height'], before[id]!['height']);
      expect(
        int.parse('${after['_size']}'),
        lessThan(originals[id]!.length),
        reason: 'space saved',
      );
      final base = '${after['_display_name']}'.split('.').first;
      expect(await _titled(base), 1, reason: 'one photo, no twin');
      final kept = committed.where((e) => e.originalAssetId == id).single;
      expect(await File(kept.backupPath).readAsBytes(), originals[id]);
    }
  });

  testWidgets('replace original with "keep info": the camera EXIF reaches '
      'MediaStore, date and size right (EDIT-15/16)', (_) async {
    // An iPhone JPEG: its EXIF is big-endian, as Android reads it in HEIF.
    final camera = await _fixture('photo-12mp.jpg');
    final asset = (await GallerySaver.saveImage(
      camera,
      filename: 'hayn-test-replace-keep-$stamp.jpg',
    ))!;
    final before = await row(asset.id);
    final task = replaceTask([asset.id], keep: true);
    expect((await task.run().toList()).last, isA<TaskSucceeded>());
    final after = await row(asset.id);
    expect(after['mime_type'], 'image/heic');
    expect(after['datetaken'], before['datetaken']);
    expect(after['width'], before['width']);
    expect(after['height'], before['height']);
    final summary = meta.readMetadataSummary(bytes: await bytesOf(asset.id));
    expect(
      (summary.hasDate, summary.hasCamera, summary.hasGps),
      (true, true, true), // all kept, location too
    );
  });

  testWidgets('replace original at half the size (IMG-78)', (_) async {
    final asset = (await GallerySaver.saveImage(
      await _fixture('photo-12mp.jpg'),
      filename: 'hayn-test-replace-half-$stamp.jpg',
    ))!;
    final before = await row(asset.id);
    final task = replaceTask([asset.id], keep: true, scale: .5);
    expect((await task.run().toList()).last, isA<TaskSucceeded>());
    expect(task.outputAssetIds, [asset.id]);
    final after = await row(asset.id);
    expect(after['mime_type'], 'image/heic');
    for (final side in ['width', 'height']) {
      expect(int.parse('${after[side]}') * 2, int.parse('${before[side]}'));
    }
    expect(after['datetaken'], before['datetaken']);
  });

  testWidgets('replace original leaves a Motion Photo as it is (EDIT-15)', (
    _,
  ) async {
    final motion = await _fixture('exiftool_motion_photo.jpg');
    final asset = (await GallerySaver.saveImage(
      motion,
      filename: 'hayn-test-replace-motion-$stamp.jpg',
    ))!;
    final original = await bytesOf(asset.id);
    final task = replaceTask([asset.id]);
    expect((await task.run().toList()).last, isA<TaskSucceeded>());
    expect(task.outputAssetIds, isEmpty);
    expect(await bytesOf(asset.id), original);
    expect(
      (await trash.listCommitted()).where((e) => e.originalAssetId == asset.id),
      isEmpty,
    );
  });

  testWidgets('a HEIF with little-endian EXIF: the device decides, and the '
      'gallery gets the right size either way (EDIT-16)', (_) async {
    // Decided afresh on this run.
    await (await SharedPreferences.getInstance()).remove('heif_exif_verdict');
    HeifExifForm.instance = HeifExifForm();

    // ExifTool's little-endian EXIF, as many Android cameras write it.
    final le = await _fixture('exiftool_le.jpg');
    final source = (await GallerySaver.saveImage(
      le,
      filename: 'hayn-test-exifform-$stamp.jpg',
    ))!;
    final task = ImageCompressTask(
      assetIds: [source.id],
      format: DefaultFormat.heic,
      quality: 90,
      keepMetadata: true,
      keepOriginalTime: true,
    );
    expect((await task.run().toList()).last, isA<TaskSucceeded>());
    final copy = task.outputAssetIds.single;

    final verdict = await HeifExifForm.instance.verdict();
    debugPrint('EDIT-16: this device is ${verdict.name}');
    expect(verdict, isNot(HeifExifVerdict.unknown));

    final r = await row(copy);
    final bytes = await bytesOf(copy);
    final facts = await SourceInspector.inspect(bytes);
    expect(
      {int.parse('${r['width']}'), int.parse('${r['height']}')},
      {facts.width, facts.height},
      reason: 'the gallery size is the picture\'s',
    );
    final prefixed = _contains(bytes, 'Exif\u0000\u0000II'.codeUnits);
    if (verdict == HeifExifVerdict.sound) {
      expect(prefixed, isTrue);
      expect(r['datetaken'], (await row(source.id))['datetaken']);
    } else {
      expect(prefixed, isFalse, reason: 'rewritten at offset 0');
      expect(meta.readMetadataSummary(bytes: bytes).hasCamera, isTrue);
    }
  });

  testWidgets('NativeImageEncoder.decodesFully rejects a truncated JPEG', (
    _,
  ) async {
    expect(await NativeImageEncoder.decodesFully(source), isTrue);
    final cut = Uint8List.sublistView(source, 0, source.length * 2 ~/ 3);
    expect(await NativeImageEncoder.decodesFully(cut), isFalse);
  });
}

/// How many gallery images have a title starting with [base].
Future<int> _titled(String base) async {
  final all = await PhotoManager.getAssetListPaged(
    page: 0,
    pageCount: 5000,
    type: RequestType.image,
  );
  var n = 0;
  for (final a in all) {
    if ((await a.titleAsync).startsWith('$base.')) n++;
  }
  return n;
}

const _served = String.fromEnvironment('HAYN_FIXTURES');

Future<Uint8List> _fixture(String name) async {
  expect(_served, isNotEmpty, reason: 'Run via tool/test_android_device.sh');
  final client = HttpClient();
  try {
    final response = await (await client.getUrl(
      Uri.parse('$_served/$name'),
    )).close();
    expect(response.statusCode, HttpStatus.ok, reason: name);
    return await consolidateHttpClientResponseBytes(response);
  } finally {
    client.close();
  }
}

bool _contains(List<int> haystack, List<int> needle) {
  outer:
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) continue outer;
    }
    return true;
  }
  return false;
}

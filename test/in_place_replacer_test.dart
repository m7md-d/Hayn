import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/in_place_replacer.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/data/native_in_place_editor.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/features/trash/data/trash_repository.dart';
import 'package:hayn/features/trash/providers/trash_provider.dart';

// The destructive step of "edit original" (docs/25), EDIT-01/02/03/05/12.
// The native writer is faked by what it answers: what happened to the
// original. The trash is a real repository on an in-memory DB and a temp dir.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MediaIndexDatabase db;
  late Directory root;
  late TrashRepository trash;

  setUp(() async {
    db = MediaIndexDatabase(NativeDatabase.memory());
    root = await Directory.systemTemp.createTemp('hayn-trash-');
    trash = TrashRepository(db, backupRoot: root);
  });
  tearDown(() async {
    await db.close();
    await root.delete(recursive: true);
  });

  final original = Uint8List.fromList(List.filled(64, 7));
  final encoded = EncodedImage(
    Uint8List.fromList(List.filled(32, 9)),
    DefaultFormat.jpeg,
  );
  const asset = InPlaceOriginal(assetId: '42', filename: 'IMG_1.heic');

  final calls = <Map<String, Object?>>[];
  InPlaceWrite answering(InPlaceStatus status) =>
      ({required assetId, required bytes, required format, backupPath}) async {
        calls.add({
          'id': assetId,
          'format': format,
          'backup': backupPath,
          'backupExists': backupPath != null && File(backupPath).existsSync(),
        });
        return InPlaceResult(status, status.name);
      };
  setUp(calls.clear);

  InPlaceReplacer replacer(
    InPlaceStatus status, {
    bool android = true,
    (int, int)? size = (100, 50),
    bool decodes = true,
  }) => InPlaceReplacer(
    trash: trash,
    write: answering(status),
    outputSize: (_) async => size,
    decodes: (_) async => decodes,
    android: android,
  );

  Future<bool> run(InPlaceReplacer r, {bool Function()? cancelled}) =>
      r.replace(
        original: asset,
        originalBytes: original,
        encoded: encoded,
        expectedSize: (100, 50),
        cancelled: cancelled ?? () => false,
      );

  Future<List<File>> backups() async => [
    for (final e in root.listSync(recursive: true))
      if (e is File) e,
  ];

  test('ok: the backup is written before the write and committed', () async {
    expect(await run(replacer(InPlaceStatus.ok)), isTrue);
    expect(calls.single['backupExists'], isTrue);
    expect(calls.single['format'], 'jpeg');
    final committed = await trash.listCommitted();
    expect(committed.single.newAssetId, '42');
    expect(await backups(), hasLength(1));
    expect(await (await backups()).single.readAsBytes(), original);
  });

  test('damaged: the backup stays in the trash (EDIT-01)', () async {
    await expectLater(
      run(replacer(InPlaceStatus.damaged)),
      throwsA(
        isA<InPlaceFailure>().having((f) => f.backupKept, 'backupKept', true),
      ),
    );
    expect(await trash.listPending(), isEmpty);
    expect((await trash.listCommitted()).single.originalAssetId, '42');
    expect(await (await backups()).single.readAsBytes(), original);
  });

  for (final status in [InPlaceStatus.restored, InPlaceStatus.refused]) {
    test('${status.name}: the original is intact, the backup goes', () async {
      await expectLater(run(replacer(status)), throwsA(isA<InPlaceFailure>()));
      expect(await trash.listCommitted(), isEmpty);
      expect(await trash.listPending(), isEmpty);
      expect(await backups(), isEmpty);
    });
  }

  test('denied: not touched, reads as cancelled', () async {
    expect(await run(replacer(InPlaceStatus.denied)), isFalse);
    expect(await backups(), isEmpty);
  });

  test(
    'an output of the wrong size is refused before anything (EDIT-02)',
    () async {
      await expectLater(
        run(replacer(InPlaceStatus.ok, size: (100, 49 - 3))),
        throwsA(isA<InPlaceFailure>()),
      );
      expect(calls, isEmpty);
      expect(await backups(), isEmpty);
    },
  );

  test('an unreadable output is refused before anything (EDIT-02)', () async {
    await expectLater(
      run(replacer(InPlaceStatus.ok, size: null)),
      throwsA(isA<InPlaceFailure>()),
    );
    await expectLater(
      run(replacer(InPlaceStatus.ok, decodes: false)),
      throwsA(isA<InPlaceFailure>()),
    );
    expect(calls, isEmpty);
  });

  test('rounding of a crop edge by one or two pixels is accepted', () async {
    expect(await run(replacer(InPlaceStatus.ok, size: (101, 48))), isTrue);
  });

  test(
    'a cancel before the write leaves the original alone (EDIT-05)',
    () async {
      var checks = 0;
      // First check (after verify) passes, the second (after backup) cancels.
      expect(
        await run(replacer(InPlaceStatus.ok), cancelled: () => ++checks > 1),
        isFalse,
      );
      expect(calls, isEmpty);
      expect(await backups(), isEmpty);
      expect(await trash.listPending(), isEmpty);
    },
  );

  for (final android in [true, false]) {
    final name = android ? 'Android' : 'iOS';
    test('$name: an edit made meanwhile elsewhere stays (AUD-74)', () async {
      const photos = MethodChannel('com.fluttercandies/photo_manager');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final file = File('${root.path}-gallery')..writeAsBytesSync(original);
      addTearDown(file.deleteSync);
      var modified = 0;
      messenger.setMockMethodCallHandler(
        photos,
        (call) async => switch (call.method) {
          'fetchEntityProperties' => {
            'id': '42',
            'type': 1,
            'width': 100,
            'height': 50,
            'modifiedDt': modified,
          },
          'getFullFile' => file.path,
          _ => null,
        },
      );
      addTearDown(() => messenger.setMockMethodCallHandler(photos, null));
      final r = replacer(InPlaceStatus.ok, android: android);

      modified = 5;
      file.writeAsBytesSync(List.filled(64, 8));
      await expectLater(run(r), throwsA(isA<InPlaceFailure>()));
      expect(calls, isEmpty);
      expect(await backups(), isEmpty);

      // Only its date moved: the same photo.
      file.writeAsBytesSync(original);
      expect(await run(r), isTrue);
      expect(calls, hasLength(1));
    });
  }

  test('iOS: Photos keeps the original, no trash backup', () async {
    expect(await run(replacer(InPlaceStatus.ok, android: false)), isTrue);
    expect(calls.single['backup'], isNull);
    expect(await backups(), isEmpty);
  });

  test('expected crop size follows orientation and rotation', () {
    const facts = SourceFacts(
      alpha: false,
      directHdr: false,
      gainMap: false,
      width: 4000,
      height: 3000,
    );
    expect(
      InPlaceReplacer.expectedCrop(facts, rotationQuarters: 0, fw: .5, fh: .5),
      (2000, 1500),
    );
    expect(
      InPlaceReplacer.expectedCrop(facts, rotationQuarters: 1, fw: .5, fh: 1),
      (1500, 4000),
    );
    const turned = SourceFacts(
      alpha: false,
      directHdr: false,
      gainMap: false,
      width: 4000,
      height: 3000,
      orientation: 6,
    );
    expect(
      InPlaceReplacer.expectedCrop(turned, rotationQuarters: 0, fw: 1, fh: .5),
      (3000, 2000),
    );
    expect(
      InPlaceReplacer.expectedCrop(turned, rotationQuarters: 1, fw: 1, fh: 1),
      (4000, 3000),
    );
  });

  test('channel answers map to what happened to the original', () {
    expect(InPlaceResult.fromChannel(true).status, InPlaceStatus.ok);
    expect(InPlaceResult.fromChannel(false).status, InPlaceStatus.refused);
    expect(
      InPlaceResult.fromChannel({'status': 'damaged', 'reason': 'x'}).status,
      InPlaceStatus.damaged,
    );
    expect(
      InPlaceResult.fromChannel({'status': 'nonsense'}).status,
      InPlaceStatus.refused,
    );
  });

  group('recoverPending (EDIT-03)', () {
    test('an interrupted replace keeps its backup in the trash', () async {
      final path = await trash.writeBackup('t1', original, ext: 'heic');
      await trash.insertPending(
        TrashDraft(
          id: 't1',
          originalAssetId: '42',
          filename: 'a',
          backupPath: path,
        ),
      );
      await trash.insertPending(
        const TrashDraft(
          id: 't2',
          originalAssetId: '43',
          filename: 'b',
          backupPath: '/nowhere/b.heic',
        ),
      );
      expect(await trash.recoverPending(), 1);
      expect(await trash.listPending(), isEmpty);
      final kept = (await trash.listCommitted()).single;
      expect(kept.id, 't1');
      expect(kept.newAssetId, '42');
      expect(kept.deletedAtMs, greaterThan(0));
      expect(File(path).existsSync(), isTrue);
    });
  });

  group('restore of an in-place entry (EDIT-12)', () {
    late ProviderContainer c;
    final restoreCalls = <String>[];
    const photos = MethodChannel('com.fluttercandies/photo_manager');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    // The gallery's photo 42 now: the edit of a.jpg, saved as HEIC.
    late String title;
    late int createDt;
    final saved = <String>[];
    setUp(() {
      title = 'a.heic';
      createDt = 1000;
      saved.clear();
      messenger.setMockMethodCallHandler(photos, (call) async {
        final args = call.arguments as Map?;
        Map<String, Object?> photo(String id) => {
          'id': id,
          'type': 1,
          'width': 10,
          'height': 10,
          'title': title,
          'createDt': createDt,
        };
        switch (call.method) {
          case 'fetchEntityProperties':
            return photo(args!['id'] as String);
          case 'saveImage':
            saved.add('${args!['title']}');
            return photo('99');
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(photos, null));
      restoreCalls.clear();
      NativeImageEncoder.onAndroid = true;
      c = ProviderContainer(
        overrides: [
          mediaIndexDatabaseProvider.overrideWithValue(db),
          trashRepositoryProvider.overrideWithValue(trash),
        ],
      );
    });
    tearDown(() {
      c.dispose();
      NativeImageEncoder.onAndroid = Platform.isAndroid;
      TrashNotifier.writeBack = NativeInPlaceEditor.editInPlace;
    });

    Future<String> entry() async {
      // JPEG magic so the writer is told the backup's own format.
      final jpeg = Uint8List.fromList([
        0xFF,
        0xD8,
        0xFF,
        ...List.filled(20, 1),
      ]);
      final path = await trash.writeBackup('t1', jpeg, ext: 'jpg');
      await trash.insertPending(
        TrashDraft(
          id: 't1',
          originalAssetId: '42',
          filename: 'a.jpg',
          backupPath: path,
          createdDateMs: 1000 * 1000,
        ),
      );
      await trash.markCommitted('t1', newAssetId: '42');
      return path;
    }

    test('is written back into the same asset, not added as a copy', () async {
      final path = await entry();
      TrashNotifier.writeBack =
          ({
            required assetId,
            required bytes,
            required format,
            backupPath,
          }) async {
            restoreCalls.add('$assetId $format');
            return const InPlaceResult(InPlaceStatus.ok);
          };
      expect(await c.read(trashProvider.notifier).restore('t1'), isTrue);
      expect(restoreCalls, ['42 jpeg']);
      expect(await trash.byId('t1'), isNull);
      expect(File(path).existsSync(), isFalse);
    });

    void writes(InPlaceStatus status) => TrashNotifier.writeBack =
        ({
          required assetId,
          required bytes,
          required format,
          backupPath,
        }) async {
          restoreCalls.add('$assetId $format');
          return InPlaceResult(status);
        };

    test('a renamed or re-dated edit is still the photo', () async {
      writes(InPlaceStatus.ok);
      await entry();
      title = 'beach.heic';
      expect(await c.read(trashProvider.notifier).restore('t1'), isTrue);
      await entry();
      title = 'a.heic';
      createDt = 5;
      expect(await c.read(trashProvider.notifier).restore('t1'), isTrue);
      expect(restoreCalls, ['42 jpeg', '42 jpeg']);
      expect(saved, isEmpty);
    });

    test('another photo under its id is left alone (AUD-36)', () async {
      writes(InPlaceStatus.ok);
      final path = await entry();
      title = 'holiday.jpg';
      createDt = 5;
      expect(await c.read(trashProvider.notifier).restore('t1'), isTrue);
      expect(restoreCalls, isEmpty, reason: 'the write would destroy it');
      expect(saved, ['a.jpg'], reason: 'brought back as a photo of its own');
      expect(await trash.byId('t1'), isNull);
      expect(File(path).existsSync(), isFalse);
    });

    test('the list follows the trash; Empty takes what it shows', () async {
      expect(c.read(trashProvider), isEmpty);
      await pumpEventQueue();
      final path = await entry(); // a batch replaced a photo meanwhile
      final notifier = c.read(trashProvider.notifier);
      // Not on the screen yet: it is not emptied (AUD-24).
      await notifier.emptyAll();
      expect(File(path).existsSync(), isTrue);
      await pumpEventQueue();
      expect(c.read(trashProvider).single.id, 't1');
      await notifier.emptyAll();
      await pumpEventQueue();
      expect(c.read(trashProvider), isEmpty);
      expect(File(path).existsSync(), isFalse);
    });

    test('a second tap waits for the first (AUD-74)', () async {
      writes(InPlaceStatus.ok);
      final path = await entry();
      title = 'holiday.jpg';
      createDt = 5;
      final notifier = c.read(trashProvider.notifier);
      expect(
        await Future.wait([notifier.restore('t1'), notifier.restore('t1')]),
        [true, true],
      );
      expect(saved, ['a.jpg'], reason: 'one photo, not two');
      // And the entry can be restored again once it is back.
      expect(File(path).existsSync(), isFalse);
      await entry();
      expect(await notifier.restore('t1'), isTrue);
      expect(saved, hasLength(2));
    });

    for (final (name, magic, format) in [
      ('a.gif', 'GIF89a'.codeUnits, 'gif'),
      ('a.bmp', 'BM'.codeUnits, 'bmp'),
      ('a.TIF', [0x49, 0x49, 42, 0], 'tif'),
      ('a.dng', [0x49, 0x49, 42, 0], 'dng'),
    ]) {
      test('$name comes back under its own type (AUD-74)', () async {
        writes(InPlaceStatus.ok);
        final path = await trash.writeBackup(
          't1',
          Uint8List.fromList([...magic, ...List.filled(40, 0)]),
          ext: format,
        );
        await trash.insertPending(
          TrashDraft(
            id: 't1',
            originalAssetId: '42',
            filename: name,
            backupPath: path,
            createdDateMs: 1000 * 1000,
          ),
        );
        await trash.markCommitted('t1', newAssetId: '42');
        expect(await c.read(trashProvider.notifier).restore('t1'), isTrue);
        expect(restoreCalls, ['42 $format']);
      });
    }

    test('a declined write keeps the entry', () async {
      await entry();
      TrashNotifier.writeBack =
          ({
            required assetId,
            required bytes,
            required format,
            backupPath,
          }) async => const InPlaceResult(InPlaceStatus.denied);
      expect(await c.read(trashProvider.notifier).restore('t1'), isFalse);
      expect(await trash.byId('t1'), isNotNull);
    });
  });
}

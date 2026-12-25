import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/diagnostics/media_diagnostics.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/in_place_replacer.dart';
import 'package:hayn/features/image_ops/data/native_in_place_editor.dart';
import 'package:hayn/features/image_ops/data/original_replacement.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/features/trash/data/trash_repository.dart';

// "Replace original" in the compress screen (EDIT-15). The platform calls are
// faked by what they answer; Android's destructive step is the real
// InPlaceReplacer over a real trash (in-memory DB, temp dir).
void main() {
  late MediaIndexDatabase db;
  late Directory root;
  late TrashRepository trash;

  setUp(() async {
    db = MediaIndexDatabase(NativeDatabase.memory());
    root = await Directory.systemTemp.createTemp('hayn-replace-');
    trash = TrashRepository(db, backupRoot: root);
  });
  tearDown(() async {
    await db.close();
    await root.delete(recursive: true);
  });

  final source = Uint8List.fromList(List.filled(64, 7));
  EncodedImage encodedOf(int length) => EncodedImage(
    Uint8List.fromList(List.filled(length, 9)),
    DefaultFormat.jpeg,
  );
  const asset = InPlaceOriginal(assetId: '42', filename: 'IMG_1.heic');

  final writes = <Uint8List>[];
  final copies = <Map<String, Object?>>[];
  final deletes = <List<String>>[];
  setUp(() {
    writes.clear();
    copies.clear();
    deletes.clear();
  });

  OriginalReplacement replacement({
    required bool android,
    bool motion = false,
    bool live = false,
    bool access = true,
    Uint8List? dated,
    (int, int)? outSize = (100, 50),
    InPlaceStatus write = InPlaceStatus.ok,
    CopyReplacement copy = const CopyReplacement(
      InPlaceStatus.ok,
      newId: 'copy-1',
    ),
    InPlaceStatus delete = InPlaceStatus.ok,
    bool reduced = false,
    bool changed = false,
  }) => OriginalReplacement(
    android: android,
    replacer: InPlaceReplacer(
      trash: trash,
      android: android,
      changed: (_, _, _) async => changed,
      outputSize: (_) async => outSize,
      decodes: (_) async => true,
      write:
          ({
            required assetId,
            required bytes,
            required format,
            backupPath,
          }) async {
            writes.add(bytes);
            return InPlaceResult(write, write.name);
          },
    ),
    hasMotionVideo: (_) async => motion,
    isLivePhoto: (_) async => live,
    requestWriteAccess: (_) async => access,
    carryDate: (_, target) async => dated ?? target,
    uprightSize: (_) async => (100, 50),
    isReduced: (_, _, _) async => reduced,
    replaceWithCopy:
        ({
          required assetId,
          required bytes,
          required filename,
          required keepLocation,
        }) async {
          copies.add({
            'id': assetId,
            'filename': filename,
            'keepLocation': keepLocation,
          });
          return copy;
        },
    deleteAssets: (ids) async {
      deletes.add(ids);
      return delete;
    },
  );

  Future<(ReplaceOutcome, String?)> replace(
    OriginalReplacement r, {
    int encodedLength = 32,
    bool keepMetadata = true,
    bool Function()? cancelled,
  }) => r.replace(
    original: asset,
    source: source,
    encoded: encodedOf(encodedLength),
    filename: 'IMG_1.jpg',
    keepMetadata: keepMetadata,
    cancelled: cancelled ?? () => false,
  );

  // Counted from the end of the bounded history, against each test's start.
  late int seen;
  setUp(() => seen = MediaDiagnostics.recent.length);
  int diagnostics(MediaDiagnosticCode code) =>
      MediaDiagnostics.recent.skip(seen).where((d) => d.code == code).length;

  test(
    'iOS: a source smaller than the photo replaces nothing (AUD-11)',
    () async {
      final r = replacement(android: false, reduced: true);
      await expectLater(replace(r), throwsA(isA<InPlaceFailure>()));
      expect(copies, isEmpty);
      expect(await r.finish(), InPlaceStatus.ok);
      expect(deletes, isEmpty, reason: 'the original stays');
      // Android's listed size can be wrong (EDIT-16): not asked there.
      expect(
        (await replace(replacement(android: true, reduced: true))).$1,
        ReplaceOutcome.replaced,
      );
    },
  );

  group('both platforms', () {
    for (final android in [true, false]) {
      final name = android ? 'Android' : 'iOS';

      test(
        '$name: a photo edited meanwhile is not replaced (AUD-74)',
        () async {
          final r = replacement(android: android, changed: true);
          await expectLater(replace(r), throwsA(isA<InPlaceFailure>()));
          expect(writes, isEmpty);
          expect(copies, isEmpty);
          await r.finish();
          expect(deletes, isEmpty);
        },
      );

      test(
        '$name: an encode that is not smaller leaves the original',
        () async {
          final r = replacement(android: android);
          expect(await replace(r, encodedLength: 64), (
            ReplaceOutcome.notSmaller,
            null,
          ));
          expect(writes, isEmpty);
          expect(copies, isEmpty);
          expect(await trash.listCommitted(), isEmpty);
          expect(diagnostics(MediaDiagnosticCode.notSmaller), 1);
        },
      );

      test('$name: a Motion Photo is not eligible (its video)', () async {
        final r = replacement(android: android, motion: true);
        expect(await r.eligible('42', source), isFalse);
        expect(diagnostics(MediaDiagnosticCode.replaceSkipped), 1);
      });

      test('$name: an output at the wrong size touches nothing', () async {
        final r = replacement(android: android, outSize: (50, 50));
        await expectLater(replace(r), throwsA(isA<InPlaceFailure>()));
        expect(writes, isEmpty);
        expect(copies, isEmpty);
        expect(await r.finish(), InPlaceStatus.ok);
        expect(deletes, isEmpty);
      });
    }
  });

  group('Android', () {
    test('asks once for the batch; declined touches nothing', () async {
      expect(await replacement(android: true).prepare(['1', '2']), isTrue);
      expect(
        await replacement(android: true, access: false).prepare(['1']),
        isFalse,
      );
    });

    test('a Live Photo check is iOS only', () async {
      final r = replacement(android: true, live: true);
      expect(await r.eligible('42', source), isTrue);
    });

    test('replaced in place with the backup in the trash', () async {
      final r = replacement(android: true);
      expect(await replace(r), (ReplaceOutcome.replaced, '42'));
      expect(writes.single, encodedOf(32).bytes);
      final kept = (await trash.listCommitted()).single;
      expect(kept.originalAssetId, '42');
      expect(await File(kept.backupPath).readAsBytes(), source);
      expect(r.replaced, 1);
      expect(deletes, isEmpty, reason: 'nothing to delete on Android');
    });

    test('keep-info off writes the bytes with the capture date', () async {
      final dated = Uint8List.fromList(List.filled(33, 5));
      final r = replacement(android: true, dated: dated);
      await replace(r, keepMetadata: false);
      expect(writes.single, dated);
    });

    test('a declined prompt leaves the original and no backup', () async {
      final r = replacement(android: true, write: InPlaceStatus.denied);
      expect(await replace(r), (ReplaceOutcome.declined, null));
      expect(await trash.listCommitted(), isEmpty);
      expect(r.replaced, 0);
    });

    test('a damaged original keeps its backup in the trash', () async {
      final r = replacement(android: true, write: InPlaceStatus.damaged);
      await expectLater(
        replace(r),
        throwsA(
          isA<InPlaceFailure>().having((f) => f.backupKept, 'kept', true),
        ),
      );
      expect(await trash.listCommitted(), hasLength(1));
    });
  });

  group('iOS', () {
    test('a Live Photo is not eligible', () async {
      final r = replacement(android: false, live: true);
      expect(await r.eligible('42', source), isFalse);
    });

    test('a copy stands in; the originals go in one deletion', () async {
      final r = replacement(android: false);
      expect(await replace(r), (ReplaceOutcome.replaced, 'copy-1'));
      expect(await replace(r), (ReplaceOutcome.replaced, 'copy-1'));
      expect(copies.first, {
        'id': '42',
        'filename': 'IMG_1.jpg',
        'keepLocation': true,
      });
      expect(deletes, isEmpty, reason: 'not before the batch ends');
      expect(await r.finish(), InPlaceStatus.ok);
      expect(deletes, [
        ['42', '42'],
      ]);
      expect(await trash.listCommitted(), isEmpty, reason: 'Photos keeps it');
      expect(await r.finish(), InPlaceStatus.ok);
      expect(deletes, hasLength(1), reason: 'once');
    });

    test('keep-info off: the copy gets no location', () async {
      final r = replacement(android: false);
      await replace(r, keepMetadata: false);
      expect(copies.single['keepLocation'], isFalse);
    });

    test('a copy that could not take the original\'s place is removed, '
        'the original kept', () async {
      final r = replacement(
        android: false,
        copy: const CopyReplacement(
          InPlaceStatus.refused,
          newId: 'stray',
          reason: 'albums not updated',
        ),
      );
      await expectLater(replace(r), throwsA(isA<InPlaceFailure>()));
      await r.finish();
      expect(deletes, [
        ['stray'],
      ]);
    });

    test('a declined save is not a failure', () async {
      final r = replacement(
        android: false,
        copy: const CopyReplacement(InPlaceStatus.denied),
      );
      expect(await replace(r), (ReplaceOutcome.declined, null));
      await r.finish();
      expect(deletes, isEmpty);
    });

    test('a declined deletion is reported, both photos stay', () async {
      final r = replacement(android: false, delete: InPlaceStatus.denied);
      await replace(r);
      expect(await r.finish(), InPlaceStatus.denied);
    });

    test('cancelled after the check: no copy', () async {
      final r = replacement(android: false);
      expect(await replace(r, cancelled: () => true), (
        ReplaceOutcome.declined,
        null,
      ));
      expect(copies, isEmpty);
    });
  });

  test('CopyReplacement reads the channel answer', () {
    final ok = CopyReplacement.fromChannel({'status': 'ok', 'newId': 'n'});
    expect((ok.status, ok.newId), (InPlaceStatus.ok, 'n'));
    final odd = CopyReplacement.fromChannel({'status': 'what'});
    expect(odd.status, InPlaceStatus.refused);
    expect(odd.newId, isNull);
  });
}

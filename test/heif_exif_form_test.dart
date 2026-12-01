import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/image_ops/data/heif_exif_form.dart';
import 'package:hayn/features/image_ops/data/native_in_place_editor.dart';

// EDIT-16: the device decides, from what its own gallery recorded, which
// form of a HEIF's little-endian EXIF it gets. DarkLib and the gallery are
// faked by what they answer; the rewrite's backup is a real temp file.
void main() {
  final prefixed = Uint8List.fromList([1, 2, 3]);
  final offsetZero = Uint8List.fromList([9, 9]);

  late HeifExifVerdict stored;
  late List<Map<String, Object?>> rewrites;
  setUp(() {
    stored = HeifExifVerdict.unknown;
    rewrites = [];
  });

  HeifExifForm form({
    bool android = true,
    HeifExifVerdict start = HeifExifVerdict.unknown,
    bool littleEndian = true,
    (int, int)? file = (4032, 3024),
    (int, int)? recorded = (4032, 3024),
  }) {
    stored = start;
    return HeifExifForm(
      android: android,
      load: () async => stored,
      store: (v) async => stored = v,
      littleEndian: (_) async => littleEndian,
      offsetZero: (_) async => offsetZero,
      fileSize: (_) async => file,
      recordedSize: (_) async => recorded,
      rewrite:
          ({
            required assetId,
            required bytes,
            required format,
            backupPath,
          }) async {
            rewrites.add({
              'id': assetId,
              'bytes': bytes,
              'backup': backupPath == null
                  ? null
                  : await File(backupPath).readAsBytes(),
            });
            return const InPlaceResult(InPlaceStatus.ok);
          },
    );
  }

  test('unknown: writes the prefixed form', () async {
    expect(await form().prepare(prefixed), prefixed);
  });

  test('a right size makes the device sound, checked once', () async {
    final f = form();
    await f.afterSave('7', prefixed);
    expect(stored, HeifExifVerdict.sound);
    expect(rewrites, isEmpty);
    expect(await f.prepare(prefixed), prefixed);
  });

  test('a turned size counts as right (rotated HEIF)', () async {
    await form(recorded: (3024, 4032)).afterSave('7', prefixed);
    expect(stored, HeifExifVerdict.sound);
  });

  test('a wrong size makes it faulty and rewrites that photo at offset 0, '
      'its saved bytes as the backup', () async {
    final f = form(recorded: (49167, 53259));
    await f.afterSave('7', prefixed);
    expect(stored, HeifExifVerdict.faulty);
    expect(rewrites.single, {
      'id': '7',
      'bytes': offsetZero,
      'backup': prefixed,
    });
    expect(await f.prepare(prefixed), offsetZero, reason: 'later saves');
  });

  test('a faulty device remembered from before writes offset 0', () async {
    final f = form(start: HeifExifVerdict.faulty);
    expect(await f.prepare(prefixed), offsetZero);
    await f.afterSave('7', offsetZero);
    expect(rewrites, isEmpty, reason: 'no check once known');
  });

  test('big-endian EXIF is never touched or used to decide', () async {
    final f = form(littleEndian: false, recorded: (1, 1));
    await f.afterSave('7', prefixed);
    expect(stored, HeifExifVerdict.unknown);
    expect(rewrites, isEmpty);
    final g = form(start: HeifExifVerdict.faulty, littleEndian: false);
    expect(await g.prepare(prefixed), prefixed);
  });

  test('no recorded size decides nothing', () async {
    await form(recorded: null).afterSave('7', prefixed);
    expect(stored, HeifExifVerdict.unknown);
  });

  test('not Android: nothing', () async {
    final f = form(android: false, start: HeifExifVerdict.faulty);
    expect(await f.prepare(prefixed), prefixed);
    await form(android: false, recorded: (1, 1)).afterSave('7', prefixed);
    expect(rewrites, isEmpty);
  });
}

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../src/rust/api/metadata.dart' as meta;
import 'image_probe.dart';
import 'native_image_encoder.dart';
import 'native_in_place_editor.dart';
import 'in_place_replacer.dart' show InPlaceWrite;
import 'source_facts.dart';

// ─────────────────────────────────────────────────────────────────────────────
// HeifExifForm — how this Android device's gallery reads the EXIF of a HEIF
// or AVIF Hayn writes (EDIT-16), found out on the device itself.
//
// DarkLib writes the Exif item with `Exif\0\0` first, the form MediaStore
// takes DATE_TAKEN from. On the Android 15 emulator MediaProvider then read
// the picture's size in the EXIF's byte order, so a little-endian (`II`) EXIF
// gave 49167×53259 for 4032×3024; Android 17 (Galaxy S25 Edge) read the same
// file right. Which a phone does depends on its MediaProvider module, so it
// is measured, not guessed from a version:
//
//   • unknown: after the first such save, the size MediaStore recorded is
//     compared with the file's. Right → sound, never checked again. Wrong →
//     faulty, and that photo is rewritten with its Exif item at offset 0
//     (Android skips it: no date, right size).
//   • faulty: such a file is written at offset 0 from the start.
//
// Big-endian (`MM`) EXIF, and every other platform, are left as they are.
// ─────────────────────────────────────────────────────────────────────────────

enum HeifExifVerdict { unknown, sound, faulty }

class HeifExifForm {
  HeifExifForm({
    bool? android,
    Future<HeifExifVerdict> Function()? load,
    Future<void> Function(HeifExifVerdict verdict)? store,
    Future<bool> Function(Uint8List bytes)? littleEndian,
    Future<Uint8List?> Function(Uint8List bytes)? offsetZero,
    Future<(int, int)?> Function(Uint8List bytes)? fileSize,
    Future<(int, int)?> Function(String assetId)? recordedSize,
    InPlaceWrite? rewrite,
  }) : _android = android ?? Platform.isAndroid,
       _load = load ?? _loadPref,
       _store = store ?? _storePref,
       _littleEndian = littleEndian ?? _isLittleEndian,
       _offsetZero = offsetZero ?? _toOffsetZero,
       _fileSize = fileSize ?? _sizeOf,
       _recordedSize = recordedSize ?? _recorded,
       _rewrite = rewrite ?? NativeInPlaceEditor.editInPlace;

  /// The app's one instance: the verdict is the device's.
  static HeifExifForm instance = HeifExifForm();

  final bool _android;
  final Future<HeifExifVerdict> Function() _load;
  final Future<void> Function(HeifExifVerdict) _store;
  final Future<bool> Function(Uint8List) _littleEndian;
  final Future<Uint8List?> Function(Uint8List) _offsetZero;
  final Future<(int, int)?> Function(Uint8List) _fileSize;
  final Future<(int, int)?> Function(String) _recordedSize;
  final InPlaceWrite _rewrite;

  HeifExifVerdict? _verdict;

  Future<HeifExifVerdict> verdict() async => _verdict ??= await _load();

  /// [bytes] as this device should get them before they are saved.
  Future<Uint8List> prepare(Uint8List bytes) async {
    if (!_android || await verdict() != HeifExifVerdict.faulty) return bytes;
    if (!await _littleEndian(bytes)) return bytes;
    return await _offsetZero(bytes) ?? bytes;
  }

  /// After [bytes] were saved as gallery asset [assetId]: while the device
  /// is unknown, a HEIF/AVIF with little-endian EXIF tells which it is (see
  /// above). Never throws: a check that cannot be made decides nothing.
  Future<void> afterSave(String assetId, Uint8List bytes) async {
    try {
      if (!_android || await verdict() != HeifExifVerdict.unknown) return;
      if (!await _littleEndian(bytes)) return;
      final actual = await _fileSize(bytes);
      final recorded = await _recordedSize(assetId);
      if (actual == null || recorded == null) return;
      if (recorded == actual || recorded == (actual.$2, actual.$1)) {
        await _set(HeifExifVerdict.sound);
        return;
      }
      await _set(HeifExifVerdict.faulty);
      _record(MediaDiagnosticCode.exifFormAdjusted);
      final fixed = await _offsetZero(bytes);
      if (fixed == null) return;
      // The photo now holds [bytes]: they are the backup of this rewrite.
      final backup = File(
        '${Directory.systemTemp.path}/hayn-exif-form-${DateTime.now().microsecondsSinceEpoch}',
      );
      await backup.writeAsBytes(bytes, flush: true);
      try {
        final result = await _rewrite(
          assetId: assetId,
          bytes: fixed,
          // HEIF or AVIF: [littleEndian] answered for one of them.
          format: ImageProbe.sniff(bytes) == SniffedFormat.avif
              ? 'avif'
              : 'heic',
          backupPath: backup.path,
        );
        if (result.status != InPlaceStatus.ok) {
          _record(MediaDiagnosticCode.exception);
        }
      } finally {
        if (backup.existsSync()) await backup.delete();
      }
    } catch (_) {
      _record(MediaDiagnosticCode.exception);
    }
  }

  Future<void> _set(HeifExifVerdict v) async {
    _verdict = v;
    await _store(v);
  }

  static void _record(MediaDiagnosticCode code) =>
      MediaDiagnostics.record(MediaBackend.gallery, MediaOperation.save, code);

  static const _key = 'heif_exif_verdict';

  static Future<HeifExifVerdict> _loadPref() async {
    final name = (await SharedPreferences.getInstance()).getString(_key);
    return HeifExifVerdict.values.where((v) => v.name == name).firstOrNull ??
        HeifExifVerdict.unknown;
  }

  static Future<void> _storePref(HeifExifVerdict v) async =>
      (await SharedPreferences.getInstance()).setString(_key, v.name);

  static Future<bool> _isLittleEndian(Uint8List bytes) async {
    if (!await DarkLibCore.ensureReady()) return false;
    try {
      return await meta.heifExifLittleEndian(bytes: bytes);
    } catch (_) {
      return false;
    }
  }

  static Future<Uint8List?> _toOffsetZero(Uint8List bytes) async {
    if (!await DarkLibCore.ensureReady()) return null;
    try {
      return await meta.heifExifOffsetZero(bytes: bytes);
    } catch (_) {
      return null;
    }
  }

  /// The picture's stored size from its header (no orientation applied).
  static Future<(int, int)?> _sizeOf(Uint8List bytes) async {
    final facts = await SourceInspector.inspect(bytes);
    final w = facts.width, h = facts.height;
    return w == null || h == null ? null : (w, h);
  }

  static Future<(int, int)?> _recorded(String assetId) async {
    try {
      final size = await NativeImageEncoder.channel.invokeListMethod<int>(
        'recordedSize',
        {'id': assetId},
      );
      return size == null || size.length != 2 ? null : (size[0], size[1]);
    } on MissingPluginException {
      return null;
    }
  }
}

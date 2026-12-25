import 'dart:io' show Platform;
import 'dart:typed_data';

import '../../../core/diagnostics/media_diagnostics.dart';
import '../../trash/data/trash_repository.dart';
import 'current_asset_bytes.dart';
import 'heif_exif_form.dart';
import 'image_encoder.dart';
import 'native_image_encoder.dart';
import 'native_in_place_editor.dart';
import 'source_facts.dart';

// ─────────────────────────────────────────────────────────────────────────────
// InPlaceReplacer — the destructive step of "edit original" (docs/25), shared
// by every task that replaces a gallery photo in place.
//
//   1. The output must read back at the expected size and, on Android, decode
//      at both corners before anything is touched (EDIT-02), and the photo
//      must still be the one that was read (AUD-74).
//   2. Android only: the original is backed up byte for byte and journalled
//      `pending` in the trash before the write.
//   3. The native write answers with what happened to the original (EDIT-01):
//      untouched (refused / denied), touched and restored from the backup, or
//      touched and not restored. The backup is dropped only when the original
//      is intact; when it is damaged the backup is committed to the trash,
//      where the user can restore it.
//   4. A cancel is honoured up to the write; after the write the work is done
//      and the caller reports success (EDIT-05, MediaTask.irreversibleDone).
// ─────────────────────────────────────────────────────────────────────────────

/// What the gallery asset looked like before the replace (journalled).
class InPlaceOriginal {
  const InPlaceOriginal({
    required this.assetId,
    required this.filename,
    this.createdDateMs = 0,
    this.modifiedDateMs = 0,
    this.latitude,
    this.longitude,
    this.mimeType,
    this.width = 0,
    this.height = 0,
  });

  final String assetId;
  final String filename;
  final int createdDateMs;
  final int modifiedDateMs;
  final double? latitude;
  final double? longitude;
  final String? mimeType;
  final int width;
  final int height;
}

/// The in-place edit failed. [backupKept] says the original's backup is in
/// the trash because the gallery file may be damaged.
class InPlaceFailure implements Exception {
  const InPlaceFailure(this.status, this.reason, {this.backupKept = false});
  final InPlaceStatus? status;
  final String reason;
  final bool backupKept;

  @override
  String toString() =>
      'In-place edit failed (${status?.name ?? 'verify'}): $reason'
      '${backupKept ? '; the original is kept in the trash' : ''}';
}

typedef InPlaceWrite =
    Future<InPlaceResult> Function({
      required String assetId,
      required Uint8List bytes,
      required String format,
      String? backupPath,
    });

/// Upright (width, height) of an encoded image, or null when unreadable.
typedef OutputSize = Future<(int, int)?> Function(Uint8List bytes);

/// Whether the platform decoder reads the whole encoded image (Android).
typedef OutputDecodes = Future<bool> Function(Uint8List bytes);

class InPlaceReplacer {
  InPlaceReplacer({
    this._trash,
    InPlaceWrite? write,
    OutputSize? outputSize,
    OutputDecodes? decodes,
    bool? android,
    HeifExifForm? exifForm,
    this._changed = CurrentAssetBytes.changedSince,
  }) : _exifForm = exifForm ?? HeifExifForm.instance,
       _write = write ?? NativeInPlaceEditor.editInPlace,
       _outputSize = outputSize ?? uprightSize,
       _decodes = decodes ?? NativeImageEncoder.decodesFully,
       _android = android ?? Platform.isAndroid;

  final TrashRepository? _trash;
  final InPlaceWrite _write;
  final OutputSize _outputSize;
  final OutputDecodes _decodes;
  final bool _android;
  final HeifExifForm _exifForm;
  final Future<bool> Function(String id, int modifiedMs, Uint8List bytes)
  _changed;

  /// Replaces [original] with [encoded]. Returns false when [cancelled] turned
  /// true before the original was touched (nothing changed), true once it is
  /// replaced. Throws [InPlaceFailure] otherwise.
  Future<bool> replace({
    required InPlaceOriginal original,
    required Uint8List originalBytes,
    required EncodedImage encoded,
    required (int, int)? expectedSize,
    required bool Function() cancelled,
  }) async {
    await verify(encoded.bytes, expectedSize);
    await checkUnchanged(original, originalBytes);
    if (cancelled()) return false;

    String? entryId;
    String? backupPath;
    final trash = _trash;
    if (_android) {
      if (trash == null) {
        throw const InPlaceFailure(null, 'no trash to back the original up');
      }
      entryId = TrashRepository.newId();
      final ext = original.filename.contains('.')
          ? original.filename.split('.').last
          : 'bin';
      backupPath = await trash.writeBackup(entryId, originalBytes, ext: ext);
      await trash.insertPending(
        TrashDraft(
          id: entryId,
          originalAssetId: original.assetId,
          filename: original.filename,
          backupPath: backupPath,
          createdDateMs: original.createdDateMs,
          modifiedDateMs: original.modifiedDateMs,
          latitude: original.latitude,
          longitude: original.longitude,
          mimeType: original.mimeType,
          width: original.width,
          height: original.height,
          originalBytes: originalBytes.length,
          newBytes: encoded.bytes.length,
        ),
      );
      if (cancelled()) {
        await trash.drop(entryId);
        return false;
      }
    }

    // A HEIF's EXIF in the form this device reads right (EDIT-16).
    final bytes = _android
        ? await _exifForm.prepare(encoded.bytes)
        : encoded.bytes;
    final result = await _write(
      assetId: original.assetId,
      bytes: bytes,
      format: encoded.format.name,
      backupPath: backupPath,
    );
    switch (result.status) {
      case InPlaceStatus.ok:
        if (_android) await _exifForm.afterSave(original.assetId, bytes);
        if (entryId != null) {
          await trash!.markCommitted(
            entryId,
            newAssetId: original.assetId,
            newBytes: encoded.bytes.length,
          );
        }
        return true;
      case InPlaceStatus.damaged:
        if (entryId != null) {
          await trash!.markCommitted(entryId, newAssetId: original.assetId);
        }
        _record(MediaDiagnosticCode.exception);
        throw InPlaceFailure(
          result.status,
          result.reason,
          backupKept: entryId != null,
        );
      case InPlaceStatus.refused:
      case InPlaceStatus.denied:
      case InPlaceStatus.restored:
        if (entryId != null) await trash!.drop(entryId);
        if (result.status == InPlaceStatus.denied) return false;
        _record(MediaDiagnosticCode.exception);
        throw InPlaceFailure(result.status, result.reason);
    }
  }

  /// Throws [InPlaceFailure] when the gallery's photo is no longer [bytes]:
  /// another app's edit is neither in the result nor in the backup (AUD-74).
  Future<void> checkUnchanged(InPlaceOriginal original, Uint8List bytes) async {
    if (!await _changed(original.assetId, original.modifiedDateMs, bytes)) {
      return;
    }
    _record(MediaDiagnosticCode.verificationFailed);
    throw const InPlaceFailure(null, 'the photo changed since it was read');
  }

  /// Step 1 alone: throws [InPlaceFailure] unless [bytes] read back at
  /// [expected] (±2) and, on Android, decode whole. Also the check before an
  /// iOS copy stands in for its original (EDIT-15).
  Future<void> verify(Uint8List bytes, (int, int)? expected) async {
    final size = await _outputSize(bytes);
    if (size == null) {
      _record(MediaDiagnosticCode.verificationFailed);
      throw const InPlaceFailure(null, 'output size unreadable');
    }
    if (expected != null &&
        ((size.$1 - expected.$1).abs() > 2 ||
            (size.$2 - expected.$2).abs() > 2)) {
      _record(MediaDiagnosticCode.verificationFailed);
      throw InPlaceFailure(
        null,
        'output is ${size.$1}×${size.$2}, expected '
        '${expected.$1}×${expected.$2}',
      );
    }
    if (_android && !await _decodes(bytes)) {
      _record(MediaDiagnosticCode.verificationFailed);
      throw const InPlaceFailure(null, 'output does not decode');
    }
  }

  static void _record(MediaDiagnosticCode code) =>
      MediaDiagnostics.record(MediaBackend.gallery, MediaOperation.save, code);

  /// Upright size from the container header (DarkLib), orientation applied.
  static Future<(int, int)?> uprightSize(Uint8List bytes) async {
    final facts = await SourceInspector.inspect(bytes);
    final w = facts.width, h = facts.height;
    if (w == null || h == null || w <= 0 || h <= 0) return null;
    return facts.orientation >= 5 ? (h, w) : (w, h);
  }

  /// Upright size of [facts] after [rotationQuarters] and the crop fraction.
  static (int, int)? expectedCrop(
    SourceFacts facts, {
    required int rotationQuarters,
    required double fw,
    required double fh,
  }) {
    final sw = facts.width, sh = facts.height;
    if (sw == null || sh == null) return null;
    final swap = (facts.orientation >= 5) != rotationQuarters.isOdd;
    final dw = swap ? sh : sw, dh = swap ? sw : sh;
    return ((dw * fw).round().clamp(1, dw), (dh * fh).round().clamp(1, dh));
  }
}

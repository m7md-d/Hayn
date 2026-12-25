import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../core/darklib/darklib.dart';
import 'native_in_place_editor.dart';

// ─────────────────────────────────────────────────────────────────────────────
// CurrentAssetBytes — the bytes of the photo as the gallery shows it now.
//
// photo_manager's `originBytes` / `originFile` are the unedited original on
// iOS. After Hayn (or Photos) edits a photo in place, the edit lives in the
// asset's `.fullSizePhoto` rendition (docs/25 §2.2), so anything that reads
// the photo — share, duplicate, compress, strip, the zoomed viewer, crop —
// must read that rendition, or it works on (and may share) what the user
// cropped away (EDIT-08). An edited rendition that cannot be read is an error,
// never a silent fall back to the original (EDIT-09). Android edits in place
// by overwriting the file, so its original is already the current photo.
// ─────────────────────────────────────────────────────────────────────────────

abstract final class CurrentAssetBytes {
  /// The current photo's bytes; null when the gallery has none.
  static Future<Uint8List?> read(AssetEntity entity) async {
    if (entity.type != AssetType.image) return entity.originBytes;
    final bytes =
        await NativeInPlaceEditor.readCurrentBytes(entity.id) ??
        await entity.originBytes;
    return bytes == null ? null : _whole(entity, bytes);
  }

  /// As [read], with null too for a photo that cannot be had whole.
  static Future<Uint8List?> tryRead(AssetEntity entity) async {
    try {
      return await read(entity);
    } on StateError {
      return null; // Recorded where it failed.
    }
  }

  /// Whether the photo [id] is no longer [bytes], read when the gallery gave
  /// it [modifiedMs]: another app edited it since (AUD-74). The date moves for
  /// less than an edit, so the bytes decide.
  static Future<bool> changedSince(
    String id,
    int modifiedMs,
    Uint8List bytes,
  ) async {
    final now = await AssetEntity.fromId(id);
    if (now == null ||
        now.modifiedDateTime.millisecondsSinceEpoch == modifiedMs) {
      return false;
    }
    return !listEquals(await tryRead(now), bytes);
  }

  /// Whether a preview made of [now] when it was [previewed] may show another
  /// picture than the gallery does: it must not replace it (AUD-74).
  static bool outdated(AssetEntity now, DateTime? previewed) =>
      previewed != null && now.modifiedDateTime != previewed;

  /// With "Optimize iPhone Storage", photo_manager can answer with the small
  /// copy left on the phone (fixed in its 3.10.0): the photo is then read
  /// again, from iCloud, rather than worked on at a fraction of its size
  /// (AUD-11).
  static Future<Uint8List> _whole(AssetEntity entity, Uint8List bytes) async =>
      Platform.isIOS && await isReduced(bytes, entity.width, entity.height)
      ? await readFullAssetBytes(entity.id)
      : bytes;

  /// Whether [bytes] are a smaller rendition of a photo the gallery lists as
  /// [width]×[height]. Unknown sizes are not.
  static Future<bool> isReduced(Uint8List bytes, int width, int height) async {
    final facts = await DarkLibCore.inspect(bytes);
    if (facts == null || facts.width <= 0 || facts.height <= 0) return false;
    // The long side, whatever the orientation; a rounded size is not reduced.
    return math.max(facts.width, facts.height) < math.max(width, height) * 0.9;
  }

  /// A file holding the current photo: [AssetEntity.originFile] for an
  /// unedited photo, else the edited rendition copied to the temp directory
  /// (keeping the original's name, extension per the rendition's format).
  /// Null when it cannot be had whole.
  static Future<File?> file(AssetEntity entity) async {
    try {
      return await _file(entity);
    } on StateError {
      return null; // Recorded where it failed.
    }
  }

  static Future<File?> _file(AssetEntity entity) async {
    if (entity.type != AssetType.image) return entity.originFile;
    var edited = await NativeInPlaceEditor.readCurrentBytes(entity.id);
    if (edited == null) {
      final origin = await entity.originFile;
      if (origin == null || !Platform.isIOS) return origin;
      final bytes = await origin.readAsBytes();
      final whole = await _whole(entity, bytes);
      if (identical(whole, bytes)) return origin;
      edited = whole;
    } else {
      edited = await _whole(entity, edited);
    }
    final dir = Directory(
      p.join((await getTemporaryDirectory()).path, 'current'),
    );
    await dir.create(recursive: true);
    final title = await entity.titleAsync;
    final base = title.contains('.')
        ? title.substring(0, title.lastIndexOf('.'))
        : title;
    final ext = _isHeif(edited) ? 'heic' : 'jpg';
    final file = File(
      p.join(dir.path, '${entity.id.hashCode.toRadixString(16)}-$base.$ext'),
    );
    await _pruneStaleFiles(dir, keepPath: file.path);
    await file.writeAsBytes(edited, flush: true);
    return file;
  }

  static Future<void> _pruneStaleFiles(
    Directory dir, {
    required String keepPath,
    Duration maxAge = const Duration(hours: 1),
  }) async {
    final cutoff = DateTime.now().subtract(maxAge);
    final keep = p.normalize(keepPath);
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        if (p.normalize(entity.path) == keep) continue;
        try {
          if ((await entity.lastModified()).isBefore(cutoff)) {
            await entity.delete();
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// Photos renders edits as JPEG or HEIC (`ftyp` at offset 4).
  static bool _isHeif(Uint8List b) =>
      b.length > 12 &&
      b[4] == 0x66 &&
      b[5] == 0x74 &&
      b[6] == 0x79 &&
      b[7] == 0x70;
}

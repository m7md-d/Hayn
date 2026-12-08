import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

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
    return await NativeInPlaceEditor.readCurrentBytes(entity.id) ??
        await entity.originBytes;
  }

  /// A file holding the current photo: [AssetEntity.originFile] for an
  /// unedited photo, else the edited rendition copied to the temp directory
  /// (keeping the original's name, extension per the rendition's format).
  static Future<File?> file(AssetEntity entity) async {
    if (entity.type != AssetType.image) return entity.originFile;
    final edited = await NativeInPlaceEditor.readCurrentBytes(entity.id);
    if (edited == null) return entity.originFile;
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

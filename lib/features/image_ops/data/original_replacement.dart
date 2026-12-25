import 'dart:io' show Platform;
import 'dart:typed_data';

import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../trash/data/trash_repository.dart';
import 'current_asset_bytes.dart';
import 'image_encoder.dart';
import '../domain/image_scale.dart';
import 'in_place_replacer.dart';
import 'native_in_place_editor.dart';

// ─────────────────────────────────────────────────────────────────────────────
// OriginalReplacement — "replace original" in the compress screen: the
// smaller encode takes the original's place to save space (EDIT-15, docs/16
// §1–2, docs/25 §6).
//
//   • Android: the original is rewritten in place through InPlaceReplacer
//     (same row, favourite, album, timeline; the backup goes to Hayn's
//     trash). Photos the app does not own are asked for in one prompt.
//   • iOS: Photos keeps an edited original next to its edit, so an in-place
//     edit saves nothing. The encode is saved as a new photo that takes the
//     original's date, favourite, hidden state and place in every album, and
//     the originals are deleted together at the end (one prompt; they stay
//     in Recently Deleted for 30 days).
//
// An encode that is not smaller leaves the original alone. A Live Photo or a
// Motion Photo is left alone: the still would drop its video.
// ─────────────────────────────────────────────────────────────────────────────

/// What "replace original" did with one photo.
enum ReplaceOutcome {
  /// The smaller encode took the original's place (on iOS once [finish]
  /// deletes the original).
  replaced,

  /// The encode was not smaller: the original stays.
  notSmaller,

  /// A Live Photo or Motion Photo: the original stays.
  skipped,

  /// Not touched: the user declined, or the task was cancelled first.
  declined,
}

typedef CopyReplace =
    Future<CopyReplacement> Function({
      required String assetId,
      required Uint8List bytes,
      required String filename,
      required bool keepLocation,
    });

class OriginalReplacement {
  OriginalReplacement({
    TrashRepository? trash,
    InPlaceReplacer? replacer,
    bool? android,
    Future<bool> Function(Uint8List bytes)? hasMotionVideo,
    Future<bool> Function(String assetId)? isLivePhoto,
    Future<bool> Function(List<String> ids)? requestWriteAccess,
    Future<Uint8List?> Function(Uint8List source, Uint8List target)? carryDate,
    Future<(int, int)?> Function(Uint8List bytes)? uprightSize,
    Future<bool> Function(Uint8List bytes, int width, int height)? isReduced,
    CopyReplace? replaceWithCopy,
    Future<InPlaceStatus> Function(List<String> ids)? deleteAssets,
  }) : _android = android ?? Platform.isAndroid,
       _replacer = replacer ?? InPlaceReplacer(trash: trash),
       _hasMotionVideo = hasMotionVideo ?? DarkLibCore.hasMotionVideo,
       _isLivePhoto = isLivePhoto ?? _livePhoto,
       _requestWriteAccess =
           requestWriteAccess ?? NativeInPlaceEditor.requestWriteAccess,
       _carryDate = carryDate ?? _carry,
       _uprightSize = uprightSize ?? InPlaceReplacer.uprightSize,
       _isReduced = isReduced ?? CurrentAssetBytes.isReduced,
       _replaceWithCopy =
           replaceWithCopy ?? NativeInPlaceEditor.replaceWithCopy,
       _deleteAssets = deleteAssets ?? NativeInPlaceEditor.deleteAssets;

  final bool _android;
  final InPlaceReplacer _replacer;
  final Future<bool> Function(Uint8List) _hasMotionVideo;
  final Future<bool> Function(String) _isLivePhoto;
  final Future<bool> Function(List<String>) _requestWriteAccess;
  final Future<Uint8List?> Function(Uint8List, Uint8List) _carryDate;
  final Future<(int, int)?> Function(Uint8List) _uprightSize;
  final Future<bool> Function(Uint8List, int, int) _isReduced;
  final CopyReplace _replaceWithCopy;
  final Future<InPlaceStatus> Function(List<String>) _deleteAssets;

  /// iOS originals whose copy is in place, and copies whose original could
  /// not be stood in for (they would be duplicates): deleted by [finish].
  final List<String> _toDelete = [];
  int _replaced = 0;

  /// iOS: each original's copy, once in place.
  final Map<String, String?> _copies = {};

  /// iOS: what [finish] deleted, with the copy in its place (null for a stray
  /// copy, or an original of a run before the app was closed).
  final Map<String, String?> deleted = {};

  static Future<bool> _livePhoto(String id) async =>
      (await NativeInPlaceEditor.support(id)).reason == 'live photo';

  static Future<Uint8List?> _carry(Uint8List source, Uint8List target) =>
      DarkLibCore.carryCaptureDate(source: source, target: target);

  /// Before the batch: Android asks once for the photos the app does not
  /// own. False when the user declined (nothing was touched).
  Future<bool> prepare(List<String> assetIds) =>
      _android ? _requestWriteAccess(assetIds) : Future.value(true);

  /// Before encoding [source]: false for a photo whose video a still would
  /// drop, which is left as it is (no copy either).
  Future<bool> eligible(String assetId, Uint8List source) async {
    if (await _hasMotionVideo(source) ||
        (!_android && await _isLivePhoto(assetId))) {
      _record(MediaDiagnosticCode.replaceSkipped);
      return false;
    }
    return true;
  }

  /// Puts [encoded] in [original]'s place. Throws [InPlaceFailure] when it
  /// could not; the original is then intact (or, on Android, its backup is
  /// in the trash: [InPlaceFailure.backupKept]).
  /// [encoded] is checked to be [source]'s size, reduced to [scale] of its
  /// sides, unless [expectedSize] gives another.
  /// The outcome, and the photo that now holds the picture: the same asset
  /// on Android, the new copy on iOS.
  Future<(ReplaceOutcome, String?)> replace({
    required InPlaceOriginal original,
    required Uint8List source,
    required EncodedImage encoded,
    required String filename,
    required bool keepMetadata,
    required bool Function() cancelled,
    bool requireSmaller = true,
    (int, int)? expectedSize,
    double scale = 1,
    bool forceCarryDate = false,
  }) async {
    if (requireSmaller && encoded.bytes.length >= source.length) {
      _record(MediaDiagnosticCode.notSmaller);
      return (ReplaceOutcome.notSmaller, null);
    }
    // iOS deletes the original after this, so a copy made from anything smaller
    // must not stand in for it (AUD-11). Android's listed size can be wrong
    // (EDIT-16), and its files are always whole.
    if (!_android &&
        await _isReduced(source, original.width, original.height)) {
      _record(MediaDiagnosticCode.verificationFailed);
      throw const InPlaceFailure(null, 'source is smaller than the original');
    }
    final expected =
        expectedSize ??
        switch (await _uprightSize(source)) {
          (final w, final h) => switch (scaledSize(w, h, scale)) {
            (:final width, :final height) => (width, height),
          },
          null => null,
        };
    if (_android) {
      var output = encoded;
      // MediaStore re-derives DATE_TAKEN from the written file (EDIT-11).
      if (!keepMetadata || forceCarryDate) {
        final dated = await _carryDate(source, encoded.bytes);
        if (dated == null) {
          throw const InPlaceFailure(null, 'capture date could not be kept');
        }
        output = EncodedImage(
          dated,
          encoded.format,
          backend: encoded.backend,
          requestedFormat: encoded.requestedFormat,
          diagnostics: encoded.diagnostics,
          hdr: encoded.hdr,
        );
      }
      final done = await _replacer.replace(
        original: original,
        originalBytes: source,
        encoded: output,
        expectedSize: expected,
        cancelled: cancelled,
      );
      if (!done) return (ReplaceOutcome.declined, null);
      _replaced++;
      return (ReplaceOutcome.replaced, original.assetId);
    }

    await _replacer.verify(encoded.bytes, expected);
    await _replacer.checkUnchanged(original, source);
    if (cancelled()) return (ReplaceOutcome.declined, null);
    final copy = await _replaceWithCopy(
      assetId: original.assetId,
      bytes: encoded.bytes,
      filename: filename,
      keepLocation: keepMetadata,
    );
    switch (copy.status) {
      case InPlaceStatus.ok:
        _toDelete.add(original.assetId);
        _copies[original.assetId] = copy.newId;
        _replaced++;
        return (ReplaceOutcome.replaced, copy.newId);
      case InPlaceStatus.denied:
        return (ReplaceOutcome.declined, null);
      case InPlaceStatus.refused:
      case InPlaceStatus.restored:
      case InPlaceStatus.damaged:
        // The copy could not take the original's place (its albums): it is
        // removed with the batch's originals, the original stays.
        if (copy.newId != null) _toDelete.add(copy.newId!);
        _record(MediaDiagnosticCode.exception);
        throw InPlaceFailure(copy.status, copy.reason);
    }
  }

  /// How many originals were replaced (on iOS: whose copy is in place).
  int get replaced => _replaced;

  /// iOS: what [finish] will delete, kept by a paused batch (docs/36).
  List<String> get pendingDeletes => List.unmodifiable(_toDelete);

  /// A resumed batch hands back what it had left to delete.
  void restorePending(Iterable<String> ids) => _toDelete.addAll(ids);

  /// iOS: deletes the replaced originals (and stray copies) in one change.
  /// ok when nothing is left to delete; denied when the user kept them,
  /// which leaves both copy and original, and keeps them listed for a later
  /// [finish].
  Future<InPlaceStatus> finish() async {
    if (_toDelete.isEmpty) return InPlaceStatus.ok;
    final ids = List<String>.of(_toDelete);
    final status = await _deleteAssets(ids);
    if (status == InPlaceStatus.ok) {
      _toDelete.removeWhere(ids.contains);
      deleted.addAll({for (final id in ids) id: _copies[id]});
    } else {
      _record(MediaDiagnosticCode.exception);
    }
    return status;
  }

  static void _record(MediaDiagnosticCode code) =>
      MediaDiagnostics.record(MediaBackend.gallery, MediaOperation.save, code);
}

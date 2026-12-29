import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/services.dart';

import '../../../core/diagnostics/media_diagnostics.dart';
import '../../settings/providers/preferences_providers.dart';
import 'native_image_encoder.dart';

// ─────────────────────────────────────────────────────────────────────────────
// NativeInPlaceEditor — edits an existing gallery image IN PLACE without
// creating a duplicate asset (docs/25-IN-PLACE-EDITING.md):
//   • iOS: PHContentEditingOutput (non-destructive, reversible in Photos;
//     supports JPEG and HEIC on iOS 17+; rejects PNG/WebP/AVIF and Live Photos).
//   • Android: MediaStore.createWriteRequest + openOutputStream("wt") wrapped
//     in IS_PENDING = 1 → 0 (supports all gallery formats; caller backs up
//     original to TrashRepository before calling).
// ─────────────────────────────────────────────────────────────────────────────

/// What happened to the original in an in-place edit (EDIT-01).
enum InPlaceStatus {
  /// Replaced with the new bytes.
  ok,

  /// Not touched: the platform refused (unsupported, not found, …).
  refused,

  /// Not touched: the user declined the system's modify prompt.
  denied,

  /// Touched, then the backup was written back: the original is intact.
  restored,

  /// Touched and possibly not intact: the backup is the only good copy.
  damaged,
}

class InPlaceResult {
  const InPlaceResult(this.status, [this.reason = '']);
  final InPlaceStatus status;
  final String reason;

  /// `{status, reason}` from Kotlin/Swift; an older bool answer maps to
  /// ok/refused.
  factory InPlaceResult.fromChannel(Object? answer) {
    if (answer == true) return const InPlaceResult(InPlaceStatus.ok);
    if (answer is Map) {
      final status = InPlaceStatus.values
          .where((s) => s.name == answer['status'])
          .firstOrNull;
      if (status != null) {
        return InPlaceResult(status, '${answer['reason'] ?? ''}');
      }
    }
    return InPlaceResult(InPlaceStatus.refused, 'unexpected answer $answer');
  }
}

abstract final class NativeInPlaceEditor {
  static MethodChannel get _channel => NativeImageEncoder.channel;

  /// Whether [format] can be saved in-place on the current platform.
  /// On iOS, PHContentEditingOutput strictly accepts JPEG and HEIC (iOS 17+).
  /// On Android, MediaStore accepts any gallery image format.
  static bool supportsFormat(DefaultFormat format, {bool? isAndroid}) {
    final android = isAndroid ?? NativeImageEncoder.android;
    if (android) return true;
    return format == DefaultFormat.auto ||
        format == DefaultFormat.jpeg ||
        format == DefaultFormat.heic;
  }

  /// Overwrites/updates the gallery asset [assetId] in place with [bytes] in
  /// [format] ('jpeg' | 'heic' | 'png' | 'webp' | 'avif'). Android writes the
  /// original's backup at [backupPath] back if the write fails after the
  /// original was truncated. Never throws: every failure is classified by what
  /// happened to the original (EDIT-01).
  static Future<InPlaceResult> editInPlace({
    required String assetId,
    required Uint8List bytes,
    required String format,
    String? backupPath,
  }) async {
    try {
      final answer = await _channel.invokeMethod<Object?>('editAssetInPlace', {
        'id': assetId,
        'bytes': bytes,
        'format': format,
        'backupPath': ?backupPath,
      });
      return InPlaceResult.fromChannel(answer);
    } on MissingPluginException {
      return const InPlaceResult(InPlaceStatus.refused, 'no native editor');
    } catch (e) {
      MediaDiagnostics.record(
        MediaBackend.gallery,
        MediaOperation.save,
        MediaDiagnosticCode.exception,
      );
      // A channel error after the call reached native: the original's state
      // is unknown, so treat it as touched.
      return InPlaceResult(InPlaceStatus.damaged, 'channel error: $e');
    }
  }

  /// iOS: whether [assetId] can be edited in place, and whether HEIC output
  /// can be (iOS 17+), asked before encoding (EDIT-06/07). Android answers
  /// supported: MediaStore takes every gallery format.
  static Future<InPlaceSupport> support(String assetId) async {
    if (NativeImageEncoder.android) {
      return const InPlaceSupport(ok: true, heic: true);
    }
    try {
      final answer = await _channel.invokeMapMethod<String, Object?>(
        'inPlaceSupport',
        {'id': assetId},
      );
      return InPlaceSupport(
        ok: answer?['ok'] == true,
        heic: answer?['heic'] == true,
        reason: '${answer?['reason'] ?? ''}',
      );
    } on MissingPluginException {
      return const InPlaceSupport(ok: false, heic: false, reason: 'no editor');
    }
  }

  /// Android 11+: one system prompt to modify all of [assetIds] the app does
  /// not own, before a batch replaces them in place (EDIT-15), instead of a
  /// prompt per photo. True when granted or not needed; false when the user
  /// declined. Elsewhere true: the per-photo path handles it.
  static Future<bool> requestWriteAccess(List<String> assetIds) async {
    if (!NativeImageEncoder.android || assetIds.isEmpty) return true;
    // The prompt's intent carries every URI through Binder (1 MB): chunks.
    const chunk = 500;
    try {
      for (var i = 0; i < assetIds.length; i += chunk) {
        final ids = assetIds.sublist(
          i,
          i + chunk < assetIds.length ? i + chunk : assetIds.length,
        );
        final granted = await _channel.invokeMethod<bool>(
          'requestWriteAccess',
          {'ids': ids},
        );
        if (granted != true) return false;
      }
      return true;
    } on MissingPluginException {
      return true;
    } on PlatformException {
      return false;
    }
  }

  /// iOS "replace original" (docs/16 §1): [bytes] saved as a new photo that
  /// stands in for [assetId] (capture date, favourite, hidden, and its place
  /// in every album; the location when [keepLocation]). The original is not
  /// deleted here: [deleteAssets] does that once for the batch.
  static Future<CopyReplacement> replaceWithCopy({
    required String assetId,
    required Uint8List bytes,
    required String filename,
    required bool keepLocation,
  }) async {
    try {
      final answer = await _channel
          .invokeMapMethod<String, Object?>('replaceWithCopy', {
            'id': assetId,
            'bytes': bytes,
            'filename': filename,
            'keepLocation': keepLocation,
          });
      return CopyReplacement.fromChannel(answer);
    } on MissingPluginException {
      return const CopyReplacement(InPlaceStatus.refused, reason: 'no editor');
    } on PlatformException catch (e) {
      return CopyReplacement(InPlaceStatus.refused, reason: '${e.message}');
    }
  }

  /// Deletes [assetIds] in one change, so the system asks once for the batch;
  /// they go to Recently Deleted on iOS and to the trash on Android 11 and
  /// later (refused before). ok, denied (the user kept them) or refused.
  static Future<InPlaceStatus> deleteAssets(List<String> assetIds) async {
    if (assetIds.isEmpty) return InPlaceStatus.ok;
    asking.value = true;
    try {
      final answer = await _channel.invokeMethod<String>('deleteAssets', {
        'ids': assetIds,
      });
      return InPlaceStatus.values.where((s) => s.name == answer).firstOrNull ??
          InPlaceStatus.refused;
    } on MissingPluginException {
      return InPlaceStatus.refused;
    } on PlatformException {
      return InPlaceStatus.refused;
    } finally {
      asking.value = false;
    }
  }

  /// Whether the system is asking the user about a delete: iOS's prompt does
  /// not show in the app's own lifecycle.
  static final asking = ValueNotifier(false);

  /// iOS: the current edited rendition (`.fullSizePhoto`) when the asset has
  /// non-destructive adjustments, so every reader starts from what Photos
  /// shows rather than `photo_manager.originBytes` (the unedited original,
  /// EDIT-08). Null off iOS or when the asset has no adjustments. Throws
  /// [StateError] when an edited rendition exists but cannot be read: the
  /// unedited original is never a silent stand-in (EDIT-09).
  static Future<Uint8List?> readCurrentBytes(String assetId) async {
    if (!Platform.isIOS) return null;
    try {
      final res = await _channel.invokeMethod<Uint8List>(
        'readCurrentAssetBytes',
        {'id': assetId},
      );
      if (res == null || res.isEmpty) return null;
      return res;
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      MediaDiagnostics.record(
        MediaBackend.gallery,
        MediaOperation.read,
        MediaDiagnosticCode.unavailable,
      );
      throw StateError('Edited photo unavailable: ${e.message}');
    }
  }
}

/// iOS: the photo's full-size bytes from PhotoKit's image manager, downloaded
/// from iCloud when the phone holds only a small copy (AUD-11). Throws
/// [StateError] when they cannot be had.
Future<Uint8List> readFullAssetBytes(String assetId) async {
  try {
    final bytes = await NativeImageEncoder.channel.invokeMethod<Uint8List>(
      'readFullAssetBytes',
      {'id': assetId},
    );
    if (bytes != null && bytes.isNotEmpty) return bytes;
  } on PlatformException catch (_) {
    // Reported below.
  }
  MediaDiagnostics.record(
    MediaBackend.gallery,
    MediaOperation.read,
    MediaDiagnosticCode.unavailable,
  );
  throw StateError('Full-size photo unavailable');
}

class InPlaceSupport {
  const InPlaceSupport({
    required this.ok,
    required this.heic,
    this.reason = '',
  });
  final bool ok;
  final bool heic;
  final String reason;
}

/// The iOS copy that stands in for an original (EDIT-15). [newId] is set
/// whenever a copy was created, also when a later step failed: the caller
/// then removes that copy instead of the original.
class CopyReplacement {
  const CopyReplacement(this.status, {this.newId, this.reason = ''});
  final InPlaceStatus status;
  final String? newId;
  final String reason;

  factory CopyReplacement.fromChannel(Map<String, Object?>? answer) {
    final status = InPlaceStatus.values
        .where((s) => s.name == answer?['status'])
        .firstOrNull;
    final id = answer?['newId'];
    return CopyReplacement(
      status ?? InPlaceStatus.refused,
      newId: id is String && id.isNotEmpty ? id : null,
      reason: status == null
          ? 'unexpected answer $answer'
          : '${answer?['reason'] ?? ''}',
    );
  }
}

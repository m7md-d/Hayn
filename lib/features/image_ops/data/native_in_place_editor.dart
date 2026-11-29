import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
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

  /// Overwrites/updates the gallery asset [assetId] in-place with [bytes] in
  /// [format] ('jpeg' | 'heic' | 'png' | 'webp' | 'avif'). Returns true on
  /// success; false if unsupported, denied by user, or failed. Never throws.
  static Future<bool> editInPlace({
    required String assetId,
    required Uint8List bytes,
    required String format,
  }) async {
    try {
      final ok = await _channel.invokeMethod<bool>('editAssetInPlace', {
        'id': assetId,
        'bytes': bytes,
        'format': format,
      });
      return ok == true;
    } on MissingPluginException {
      return false;
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.gallery,
        MediaOperation.save,
        MediaDiagnosticCode.exception,
      );
      return false;
    }
  }

  /// On iOS, reads the current edited rendition (`.fullSizePhoto`) directly
  /// when an asset has non-destructive adjustments, so re-editing starts from
  /// the edited image instead of `photo_manager.originBytes` (the unedited
  /// original). Returns null off-iOS or when the asset has no adjustments.
  static Future<Uint8List?> readCurrentBytes(String assetId) async {
    if (!Platform.isIOS) return null;
    try {
      final res = await _channel.invokeMethod<Uint8List>(
        'readCurrentAssetBytes',
        {'id': assetId},
      );
      if (res == null || res.isEmpty) return null;
      return res;
    } catch (_) {
      return null;
    }
  }
}

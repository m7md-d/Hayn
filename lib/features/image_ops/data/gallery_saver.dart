import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../core/diagnostics/media_diagnostics.dart';
import '../../animated/data/image_sequence.dart' show isAnimationContainer;
import 'heif_exif_form.dart';
import 'image_probe.dart';

// ─────────────────────────────────────────────────────────────────────────────
// GallerySaver — writes a processed image as a NEW asset in the device gallery
// (photo_manager's editor; GalleryWriter.kt on Android 10 and later, where a
// save cut short leaves nothing in the gallery, AUD-23). The original is never touched; these ops are
// non-destructive; replacement of the original is outside this service.
//
// The save can carry the source's capture date + GPS so the new copy keeps its
// place in the timeline and its location (EXIF inside the bytes is handled by
// the encoder for the formats that support it).
// ─────────────────────────────────────────────────────────────────────────────

abstract final class GallerySaver {
  static const _gallery = MethodChannel('hayn/gallery');

  /// Whether Hayn's own Android writer saves here: a pending row needs
  /// Android 10, and older Android keeps the plugin's save.
  static Future<bool> _pending() async =>
      Platform.isAndroid &&
      (int.tryParse(await PhotoManager.systemVersion()) ?? 0) >= 29;

  static Future<AssetEntity> _write({
    required String title,
    DateTime? creationDate,
    Uint8List? bytes,
    String? path,
    bool video = false,
  }) async {
    final id = await _gallery.invokeMethod<String>('save', {
      'title': title,
      'takenMs': creationDate?.millisecondsSinceEpoch,
      'bytes': bytes,
      'path': path,
      'video': video,
    });
    return (await AssetEntity.fromId(id!))!;
  }

  /// The source's location to stamp, or null when it has none. photo_manager
  /// reports none as (0, 0) on iOS (`PHAsset.location` nil) and null on
  /// Android 10+, and stamps a location only from both values. A zero on one
  /// axis is a real place, the equator or Greenwich (RV-06).
  static ({double latitude, double longitude})? location(
    double? latitude,
    double? longitude,
  ) {
    if (latitude == null || longitude == null) return null;
    if (latitude == 0 && longitude == 0) return null;
    if (!(latitude.abs() <= 90 && longitude.abs() <= 180)) return null; // NaN
    return (latitude: latitude, longitude: longitude);
  }

  /// Returns the new asset, or null if the platform refused the write (e.g.
  /// permission). Never throws.
  static Future<AssetEntity?> saveImage(
    Uint8List bytes, {
    required String filename,
    DateTime? creationDate,
    double? latitude,
    double? longitude,
  }) async {
    final at = location(latitude, longitude);
    // A HEIF's EXIF in the form this device reads right (EDIT-16).
    bytes = await HeifExifForm.instance.prepare(bytes);
    try {
      if (Platform.isIOS &&
          ImageProbe.sniff(bytes) == SniffedFormat.avif &&
          isAnimationContainer(bytes)) {
        return await _saveSequence(bytes, filename, creationDate, at);
      }
      final asset = await _pending()
          ? await _write(
              title: filename,
              creationDate: creationDate,
              bytes: bytes,
            )
          : await PhotoManager.editor.saveImage(
              bytes,
              filename: filename,
              title: filename,
              creationDate: creationDate,
              latitude: at?.latitude,
              longitude: at?.longitude,
            );
      await HeifExifForm.instance.afterSave(asset.id, bytes);
      return asset;
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.gallery,
        MediaOperation.save,
        MediaDiagnosticCode.exception,
      );
      return null;
    }
  }

  /// PhotoKit refuses a moving AVIF given as data (3302) and takes the same
  /// bytes from a file (ANIM-02).
  static Future<AssetEntity> _saveSequence(
    Uint8List bytes,
    String filename,
    DateTime? creationDate,
    ({double latitude, double longitude})? at,
  ) async {
    final dir = await (await getTemporaryDirectory()).createTemp(
      'photo-animation-',
    );
    try {
      final file = File('${dir.path}/sequence.avif');
      await file.writeAsBytes(bytes);
      return await PhotoManager.editor.saveImageWithPath(
        file.path,
        title: filename,
        creationDate: creationDate,
        latitude: at?.latitude,
        longitude: at?.longitude,
      );
    } finally {
      await dir.delete(recursive: true);
    }
  }

  /// Imports a verified image file as a new asset without rewriting it.
  static Future<AssetEntity?> saveImageFile(
    File file, {
    required String filename,
    DateTime? creationDate,
  }) async {
    try {
      if (await _pending()) {
        return await _write(
          title: filename,
          creationDate: creationDate,
          path: file.path,
        );
      }
      return await PhotoManager.editor.saveImageWithPath(
        file.path,
        title: filename,
        creationDate: creationDate,
      );
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.gallery,
        MediaOperation.save,
        MediaDiagnosticCode.exception,
      );
      return null;
    }
  }

  /// Save a video [file] as a NEW gallery asset (used by Duplicate). Returns the
  /// new asset or null. Never throws.
  static Future<AssetEntity?> saveVideo(
    File file, {
    required String filename,
    DateTime? creationDate,
    double? latitude,
    double? longitude,
  }) async {
    final at = location(latitude, longitude);
    try {
      if (await _pending()) {
        return await _write(
          title: filename,
          creationDate: creationDate,
          path: file.path,
          video: true,
        );
      }
      return await PhotoManager.editor.saveVideo(
        file,
        title: filename,
        creationDate: creationDate,
        latitude: at?.latitude,
        longitude: at?.longitude,
      );
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.gallery,
        MediaOperation.save,
        MediaDiagnosticCode.exception,
      );
      return null;
    }
  }
}

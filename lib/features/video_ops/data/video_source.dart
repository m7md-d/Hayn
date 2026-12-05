import 'dart:io';

import 'package:flutter/services.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../core/diagnostics/media_diagnostics.dart';
import 'video_failure.dart';

/// Fetches the displayed version without asking the gallery to export it.
abstract final class VideoSource {
  static const _channel = MethodChannel('hayn/video');

  static Future<File> current(
    AssetEntity asset, {
    int? revision,
    bool allowDownload = false,
  }) async {
    if (!Platform.isIOS) await verifyRevision(asset, revision);
    final file = Platform.isIOS
        ? await _channel.invokeMethod<String>('currentFile', {
            'id': asset.id,
            'revision': revision,
            'allowDownload': allowDownload,
          })
        : (await asset.file)?.path;
    if (file == null) throw VideoFailure.fileRead;
    return File(file);
  }

  static Future<void> verifyRevision(AssetEntity asset, int? expected) async {
    if (expected != null && await revision(asset) != expected) {
      throw VideoFailure.changed;
    }
  }

  /// iOS creates a private temporary directory for each opened source.
  static Future<void> release(File? source) async {
    if (!Platform.isIOS || source == null) return;
    final directory = source.parent;
    if (!directory.uri.pathSegments.any(
      (p) => p.startsWith('hayn-video-source-'),
    )) {
      return;
    }
    try {
      if (await directory.exists()) await directory.delete(recursive: true);
    } on FileSystemException {
      MediaDiagnostics.record(
        MediaBackend.gallery,
        MediaOperation.cleanup,
        MediaDiagnosticCode.exception,
      );
    }
  }

  static Future<bool> canSave(AssetEntity asset) async =>
      Platform.isIOS &&
      (await _channel.invokeMethod<bool>('canSaveEdit', {'id': asset.id}) ??
          false);

  static Future<Uint8List?> previewFrame(
    AssetEntity asset, {
    required String path,
    required int width,
    required int height,
  }) {
    if (Platform.isIOS) {
      return _channel.invokeMethod<Uint8List>('editorFrame', {'path': path});
    }
    final maxSide = width > height ? width : height;
    final scale = maxSide > 1080 ? 1080 / maxSide : 1.0;
    return asset.thumbnailDataWithSize(
      ThumbnailSize(
        (width * scale).round().clamp(1, 1080),
        (height * scale).round().clamp(1, 1080),
      ),
    );
  }

  static Future<int?> revision(AssetEntity asset) async => Platform.isIOS
      ? _channel.invokeMethod<int>('revision', {'id': asset.id})
      : asset.modifiedDateTime.millisecondsSinceEpoch;

  static Future<void> saveEdit(
    AssetEntity asset,
    File output, {
    required int revision,
    required Map<String, Object?> adjustment,
  }) => _channel.invokeMethod<void>('saveEdit', {
    'id': asset.id,
    'path': output.path,
    'revision': revision,
    'adjustment': adjustment,
  });
}

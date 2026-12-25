import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

/// Best-effort cleanup of Hayn-owned temporary files and caches.
///
/// Only touches entries matching explicit Hayn prefixes so unrelated plugin
/// caches (such as Android's `litert_gpu_cache`) are preserved.
abstract final class AppTempCleanup {
  static const List<String> _ownedDirectoryNames = ['current'];

  static const List<String> _ownedDirectoryPrefixes = [
    'hayn-video-source-',
    // A fragmented source remuxed before compressing; left behind when the
    // process is killed mid-way (V4).
    'hayn-video-normalize-',
    'photo-animation-',
    'still-frame-',
  ];

  static const List<String> _ownedFilePrefixes = [
    'vedit_',
    'vcomp_',
    'noaudio_',
    'gif_',
    'hayn-region-',
    'darklib-region-',
    'hayn-alpha-',
    'hayn-exif-form-',
    'hayn-heic-',
    'hayn-bake-',
    'hayn-crop-',
    // An enlarged photo above the upscale's limit (IMG-75).
    'hayn-upscale-',
    'hayn_audio_',
    'hayn_clean_audio_',
    'hayn_nomusic_',
    'hayn_fallback_pcm_',
  ];

  static Future<Directory> Function() _tempDirProvider = getTemporaryDirectory;

  /// Returns the temporary directory (configurable in tests).
  static Future<Directory> temporaryDirectory() => _tempDirProvider();

  /// Overrides [temporaryDirectory] during tests; pass `null` to restore.
  @visibleForTesting
  static void setTempDirProviderForTest(
    Future<Directory> Function()? provider,
  ) {
    _tempDirProvider = provider ?? getTemporaryDirectory;
  }

  /// Sweeps leftover Hayn temporary entries and photo_manager's file cache.
  static Future<void> sweepOnLaunch({
    Future<Directory> Function()? tempDirProvider,
    Future<void> Function()? clearPhotoManagerCache,
    @visibleForTesting bool? ios,
  }) async {
    try {
      final dir = await (tempDirProvider ?? temporaryDirectory)();
      await sweepTempDirectory(dir);
    } catch (_) {}

    // The iOS side writes in tmp, which is not the directory above (AUD-19).
    if (ios ?? Platform.isIOS) {
      try {
        await sweepTempDirectory(Directory.systemTemp);
      } catch (_) {}
    }

    try {
      await (clearPhotoManagerCache ??
          (Platform.isIOS
              ? PhotoManager.clearFileCache
              : clearPhotoManagerFiles))();
    } catch (_) {}
  }

  /// Deletes the originals photo_manager exported to read them. On Android not
  /// with its own call, which also empties the thumbnails' disk cache: every
  /// launch then decoded them from the photos again (AUD-04).
  static Future<void> clearPhotoManagerFiles({
    @visibleForTesting bool? android,
  }) async {
    if (!(android ?? Platform.isAndroid)) {
      // The photos' folder alone, not with its own call: that deletes the
      // videos too, one a running task reads among them (AUD-20).
      final images = Directory(p.join(Directory.systemTemp.path, '.image'));
      if (await images.exists()) await images.delete(recursive: true);
      return;
    }
    final dir = await temporaryDirectory();
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File && p.basename(entity.path).startsWith('pm_')) {
        await deleteFileIfExists(entity.path);
      }
    }
  }

  /// Deletes Hayn-owned files and directories directly inside [dir]. One
  /// changed since [since] (the sweep's start) belongs to a job already
  /// running, not to a run that ended (V4): it stays.
  static Future<int> sweepTempDirectory(
    Directory dir, {
    DateTime? since,
  }) async {
    if (!await dir.exists()) return 0;
    final started = since ?? DateTime.now();
    var deleted = 0;
    await for (final entity in dir.list(followLinks: false)) {
      final name = p.basename(entity.path);
      try {
        final owned =
            (entity is Directory && _isOwnedDirectory(name)) ||
            (entity is File && _isOwnedFile(name));
        if (owned && !(await entity.stat()).modified.isBefore(started)) {
          continue;
        }
        if (entity is Directory && _isOwnedDirectory(name)) {
          await entity.delete(recursive: true);
          deleted++;
        } else if (entity is File && _isOwnedFile(name)) {
          await entity.delete();
          deleted++;
        }
      } catch (_) {}
    }
    return deleted;
  }

  /// Whether [path] is a Hayn-copied audio file inside [tempDir].
  static bool isHaynTempAudioFile(String path, Directory tempDir) {
    if (!p.basename(path).startsWith('hayn_audio_')) return false;
    final normDir = p.normalize(p.absolute(tempDir.path));
    final normPath = p.normalize(p.absolute(path));
    if (p.isWithin(normDir, normPath)) return true;
    try {
      final resolvedDir = tempDir.existsSync()
          ? tempDir.resolveSymbolicLinksSync()
          : normDir;
      final parent = File(normPath).parent;
      final resolvedParent = parent.existsSync()
          ? parent.resolveSymbolicLinksSync()
          : normPath;
      return p.equals(resolvedDir, resolvedParent) ||
          p.isWithin(resolvedDir, resolvedParent);
    } catch (_) {
      return false;
    }
  }

  /// Deletes the file at [path] if it exists, ignoring I/O errors.
  static Future<void> deleteFileIfExists(String path) async {
    if (path.isEmpty) return;
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  static bool _isOwnedDirectory(String name) =>
      _ownedDirectoryNames.contains(name) ||
      // The iOS file picker's copies: tmp/<bundle id>-Inbox.
      name.endsWith('-Inbox') ||
      _ownedDirectoryPrefixes.any(name.startsWith);

  static bool _isOwnedFile(String name) =>
      _ownedFilePrefixes.any(name.startsWith);
}

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:photo_manager/photo_manager.dart' show AssetEntity;

import '../../../data/index/media_index_database.dart';
import '../../image_ops/data/gallery_saver.dart';
import '../../image_ops/data/image_probe.dart';
import '../../image_ops/data/in_place_replacer.dart';
import '../../image_ops/data/native_image_encoder.dart';
import '../../image_ops/data/native_in_place_editor.dart';
import '../../library/presentation/providers/asset_entity_cache.dart';
import '../../library/presentation/providers/thumbnail_cache.dart';
import '../data/trash_repository.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Trash — originals kept restorable for a retention window. Local-only; nothing
// leaves the device. Backed by the drift TrashEntries table + byte-for-byte
// backup files (TrashRepository). Reusable infrastructure: the upcoming compress
// option "delete the original after compressing" moves originals here, and
// restore re-creates them in the gallery from the backup.
// ─────────────────────────────────────────────────────────────────────────────

class TrashItem {
  const TrashItem({
    required this.id,
    required this.filename,
    required this.deletedAt,
    required this.originalBytes,
    required this.backupPath,
    this.width = 0,
    this.height = 0,
    this.mimeType,
    this.assetType = TrashAssetType.image,
  });

  final String id;
  final String filename;
  final DateTime deletedAt;
  final int originalBytes;

  /// Absolute path to the backed-up bytes — drives the thumbnail + preview.
  final String backupPath;
  final int width;
  final int height;
  final String? mimeType;
  final TrashAssetType assetType;

  /// Days remaining until permanent deletion at the given retention setting.
  int daysRemaining(int retentionDays) {
    final cutoff = deletedAt.add(Duration(days: retentionDays));
    return cutoff.difference(DateTime.now()).inDays.clamp(0, retentionDays);
  }
}

enum TrashAssetType { image, video }

class TrashNotifier extends Notifier<List<TrashItem>> {
  @override
  List<TrashItem> build() {
    final sub = ref
        .read(trashRepositoryProvider)
        .watchCommitted()
        .listen((entries) => state = [for (final e in entries) _toItem(e)]);
    ref.onDispose(sub.cancel);
    return const [];
  }

  /// Bring the trashed original back from its byte-for-byte backup, then drop
  /// the entry. An original replaced in place (`newAssetId` is the original's
  /// own id) is written back into that same asset, keeping its id, album and
  /// favourite, instead of adding a second photo next to the edited one
  /// (EDIT-12); if that asset is gone it is re-created. Returns false when the
  /// backup was gone or the gallery refused (the entry stays so it isn't lost).
  /// A second tap gets the first one's answer, not a second photo (AUD-74).
  Future<bool> restore(String id) =>
      _restoring[id] ??= _restore(id).whenComplete(() {
        _restoring.remove(id);
      });
  final _restoring = <String, Future<bool>>{};

  Future<bool> _restore(String id) async {
    final repo = ref.read(trashRepositoryProvider);
    final entry = await repo.byId(id);
    if (entry == null) return false;
    final bytes = await repo.readBackup(entry.backupPath);
    var ok = false;
    if (bytes != null) {
      final inPlace =
          NativeImageEncoder.android &&
          entry.newAssetId != null &&
          entry.newAssetId == entry.originalAssetId;
      var restored = false;
      var gone = !inPlace || !await _holdsOriginal(entry);
      if (!gone) {
        final result = await _writeBack(
          assetId: entry.originalAssetId,
          bytes: bytes,
          format: _formatOf(bytes, entry.filename),
          backupPath: entry.backupPath,
        );
        restored = result.status == InPlaceStatus.ok;
        if (restored) {
          // Same id, the old pixels back: drop what was cached of the edit.
          AssetEntityCache.evict(entry.originalAssetId);
          ThumbnailCache.evict(entry.originalAssetId);
        }
        gone =
            result.status == InPlaceStatus.refused &&
            result.reason == 'asset not found';
      }
      if (!restored && gone) {
        final asset = await GallerySaver.saveImage(
          bytes,
          filename: entry.filename.isEmpty ? 'restored' : entry.filename,
          creationDate: entry.createdDateMs > 0
              ? DateTime.fromMillisecondsSinceEpoch(entry.createdDateMs)
              : null,
          latitude: entry.latitude,
          longitude: entry.longitude,
        );
        restored = asset != null;
      }
      if (restored) {
        await repo.drop(id);
        ok = true;
      }
    }
    return ok;
  }

  /// Whether the photo [entry] names is still the one it replaced. On another
  /// phone, or once the media store is rebuilt, the id can be another photo's,
  /// which the write would destroy (AUD-36). The edit keeps the capture date
  /// and the name but for its extension; either tells.
  static Future<bool> _holdsOriginal(TrashEntry entry) async {
    final asset = await AssetEntity.fromId(entry.originalAssetId);
    if (asset == null) return false;
    return p.basenameWithoutExtension(asset.title ?? '') ==
            p.basenameWithoutExtension(entry.filename) ||
        asset.createDateTime.millisecondsSinceEpoch == entry.createdDateMs;
  }

  /// The in-place writer; tests replace it.
  @visibleForTesting
  static InPlaceWrite writeBack = NativeInPlaceEditor.editInPlace;
  InPlaceWrite get _writeBack => writeBack;

  /// The format name the in-place writer takes, from the backup's bytes; for
  /// what Hayn does not write (GIF, BMP, TIFF, RAW) the original's extension.
  static String _formatOf(Uint8List b, String filename) =>
      switch (ImageProbe.sniff(b)) {
        SniffedFormat.jpeg => 'jpeg',
        SniffedFormat.png => 'png',
        SniffedFormat.webp => 'webp',
        SniffedFormat.avif => 'avif',
        SniffedFormat.heic => 'heic',
        _ => switch (p.extension(filename)) {
          '' => 'jpeg',
          final ext => ext.substring(1).toLowerCase(),
        },
      };

  /// Purge the entry + its backup file permanently.
  Future<void> deleteForever(String id) async {
    await ref.read(trashRepositoryProvider).drop(id);
  }

  Future<void> emptyAll() async {
    final repo = ref.read(trashRepositoryProvider);
    // What the screen showed, not what a batch added since (AUD-24).
    for (final item in state) {
      await repo.drop(item.id);
    }
  }

  static TrashItem _toItem(TrashEntry e) => TrashItem(
    id: e.id,
    filename: e.filename.isEmpty ? 'IMG' : e.filename,
    deletedAt: DateTime.fromMillisecondsSinceEpoch(
      e.deletedAtMs == 0
          ? DateTime.now().millisecondsSinceEpoch
          : e.deletedAtMs,
    ),
    originalBytes: e.originalBytes,
    backupPath: e.backupPath,
    width: e.width,
    height: e.height,
    mimeType: e.mimeType,
    assetType: e.assetType == 2 ? TrashAssetType.video : TrashAssetType.image,
  );
}

final trashProvider = NotifierProvider<TrashNotifier, List<TrashItem>>(
  TrashNotifier.new,
);

import 'dart:io' show Platform;
import 'dart:math' show min;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:photo_manager/photo_manager.dart';

import '../../image_ops/data/native_in_place_editor.dart';

/// Deletes [ids] from the gallery after the system's own prompt; the ids that
/// went, none when the user declined. They go to the system's trash: Recently
/// Deleted on iOS, and on Android 11 and later, where the plugin's delete is
/// for good (AUD-06). Older Android has no trash.
Future<List<String>> deleteFromGallery(List<String> ids) async {
  // Not the plugin's call on iOS: it waits at background priority, before the
  // prompt and after the answer (AUD-21).
  if (!Platform.isAndroid) {
    final answer = await NativeInPlaceEditor.deleteAssets(ids);
    return answer == InPlaceStatus.ok ? ids : const [];
  }
  final trash = hasTrash(await PhotoManager.systemVersion());
  return deletePresent(
    ids,
    exists: PhotoManager.plugin.assetExistsWithId,
    delete: trash
        ? (part) => PhotoManager.editor.android.moveToTrash([
            for (final id in part)
              AssetEntity(id: id, typeInt: 0, width: 0, height: 0),
          ])
        : PhotoManager.editor.deleteWithIds,
  );
}

/// Android refuses a whole request over one photo that is already gone, and
/// Android 16 one of more than 2000 (AUD-22): the gone are left out, and the
/// rest go in parts, each with its own prompt, until one is declined. The gone
/// count as deleted unless the user declined.
@visibleForTesting
Future<List<String>> deletePresent(
  List<String> ids, {
  required Future<bool> Function(String id) exists,
  required Future<List<String>> Function(List<String> ids) delete,
}) async {
  const most = 2000;
  final here = await Future.wait(ids.map(exists));
  final present = [
    for (final (i, id) in ids.indexed)
      if (here[i]) id,
  ];
  final deleted = <String>[];
  for (var i = 0; i < present.length; i += most) {
    final part = await delete(
      present.sublist(i, min(i + most, present.length)),
    );
    if (part.isEmpty) break;
    deleted.addAll(part);
  }
  if (deleted.isEmpty && present.isNotEmpty) return const [];
  return [
    for (final (i, id) in ids.indexed)
      if (!here[i]) id,
    ...deleted,
  ];
}

/// Whether this Android ([sdk] as the plugin gives it) has a trash.
@visibleForTesting
bool hasTrash(String sdk) => (int.tryParse(sdk) ?? 0) >= 30;

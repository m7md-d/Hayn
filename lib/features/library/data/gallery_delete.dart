import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:photo_manager/photo_manager.dart';

/// Deletes [ids] from the gallery after the system's own prompt; the ids that
/// went, none when the user declined. They go to the system's trash: Recently
/// Deleted on iOS, and on Android 11 and later, where the plugin's delete is
/// for good (AUD-06). Older Android has no trash.
Future<List<String>> deleteFromGallery(List<String> ids) async {
  if (Platform.isAndroid && hasTrash(await PhotoManager.systemVersion())) {
    return PhotoManager.editor.android.moveToTrash([
      for (final id in ids)
        AssetEntity(id: id, typeInt: 0, width: 0, height: 0),
    ]);
  }
  return PhotoManager.editor.deleteWithIds(ids);
}

/// Whether this Android ([sdk] as the plugin gives it) has a trash.
@visibleForTesting
bool hasTrash(String sdk) => (int.tryParse(sdk) ?? 0) >= 30;

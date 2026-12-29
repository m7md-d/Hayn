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
  // A second tap before the prompt shows (AUD-69).
  if (NativeInPlaceEditor.asking.value) return const [];
  // Not the plugin's call on iOS: it waits at background priority, before the
  // prompt and after the answer (AUD-21).
  if (!Platform.isAndroid) {
    final answer = await NativeInPlaceEditor.deleteAssets(ids);
    return answer == InPlaceStatus.ok ? ids : const [];
  }
  return hasTrash(await PhotoManager.systemVersion())
      ? trashInParts(ids, NativeInPlaceEditor.deleteAssets)
      : _deletePresent(ids);
}

/// Android 16 refuses a request of more than 2000 (AUD-22): [ids] go in parts,
/// each with its own prompt, until one is declined. Those already gone count
/// as deleted.
@visibleForTesting
Future<List<String>> trashInParts(
  List<String> ids,
  Future<InPlaceStatus> Function(List<String> ids) trash,
) async {
  const most = 2000;
  final gone = <String>[];
  for (var i = 0; i < ids.length; i += most) {
    final part = ids.sublist(i, min(i + most, ids.length));
    final answer = await trash(part);
    if (answer == InPlaceStatus.ok) {
      gone.addAll(part);
    } else if (answer == InPlaceStatus.denied || gone.isNotEmpty) {
      break;
    } else {
      throw StateError('the system refused the request');
    }
  }
  return gone;
}

/// Before Android 11, where one photo already gone stops the rest (AUD-22).
Future<List<String>> _deletePresent(List<String> ids) async {
  final here = await Future.wait(
    ids.map(PhotoManager.plugin.assetExistsWithId),
  );
  List<String> where(bool present) => [
    for (final (i, id) in ids.indexed)
      if (here[i] == present) id,
  ];
  final present = where(true);
  if (present.isEmpty) return ids;
  final deleted = await PhotoManager.editor.deleteWithIds(present);
  return deleted.isEmpty ? const [] : [...where(false), ...deleted];
}

/// Whether this Android ([sdk] as the plugin gives it) has a trash.
@visibleForTesting
bool hasTrash(String sdk) => (int.tryParse(sdk) ?? 0) >= 30;

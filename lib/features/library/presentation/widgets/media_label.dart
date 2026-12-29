import 'package:intl/intl.dart';

import '../../../../app/l10n/app_localizations.dart';

final _dates = <String, DateFormat>{};

/// What a screen reader says for a photo or a video in a list, as Photos does:
/// its kind and when it was taken (AUD-29).
String mediaLabel(
  AppLocalizations l, {
  required bool video,
  DateTime? created,
}) {
  final kind = video ? l.toolbarKindVideo : l.toolbarKindPhoto;
  if (created == null) return kind;
  // Kept: a grid builds dozens of these in one frame.
  final date = _dates[l.localeName] ??= DateFormat.yMMMd(l.localeName).add_jm();
  return '$kind\n${date.format(created)}';
}

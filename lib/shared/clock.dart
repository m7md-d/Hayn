import '../app/l10n/app_localizations.dart';

/// "m:ss" of a time left; zero for a negative one.
String formatClock(Duration time) {
  final seconds = time.isNegative ? 0 : time.inSeconds;
  return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}

/// "2.4s", "1m 04s", "1h 04m" in the app's language. Hours are the last unit:
/// a longer time stays in them. [tenths] shows them under a minute.
String formatElapsed(Duration time, AppLocalizations l, {bool tenths = false}) {
  String two(int value) => value.toString().padLeft(2, '0');
  final seconds = time.inSeconds;
  if (seconds < 60) {
    // Cut, not rounded: 59.97 is not "60.0".
    return l.elapsedSeconds(
      tenths ? '${time.inMilliseconds ~/ 100 / 10}' : '$seconds',
    );
  }
  if (seconds < 3600) {
    return l.elapsedMinutes('${time.inMinutes}', two(seconds % 60));
  }
  return l.elapsedHours('${time.inHours}', two(time.inMinutes % 60));
}

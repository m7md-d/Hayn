/// "m:ss" of a time left; zero for a negative one.
String formatClock(Duration time) {
  final seconds = time.isNegative ? 0 : time.inSeconds;
  return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}

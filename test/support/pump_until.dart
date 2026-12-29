import 'package:flutter_test/flutter_test.dart';

/// Lets real work (files, decoding) go on until [done], up to ten seconds: a
/// fixed number of short waits is too few on a slow CI machine.
Future<void> pumpUntil(WidgetTester tester, bool Function() done) async {
  final clock = Stopwatch()..start();
  while (!done()) {
    if (clock.elapsed > const Duration(seconds: 10)) {
      fail('still waiting after ten seconds');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 100));
  }
}

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/library/presentation/widgets/bar_slots.dart';

void main() {
  group('a bar of four cells (UI-45)', () {
    test('tools that fit sit on the bar, with no "more"', () {
      for (final n in [3, 4]) {
        final tools = List.generate(n, (i) => i);
        final (:bar, :more) = splitBarTools(tools, slots: 4);
        expect(bar, tools);
        expect(more, isEmpty);
      }
    });

    test('"more" opens the rest, and never a lone tool', () {
      for (final n in [5, 7, 8]) {
        final tools = List.generate(n, (i) => i);
        final (:bar, :more) = splitBarTools(tools, slots: 4);
        expect(bar, [0, 1, 2]);
        expect(more, tools.sublist(3));
        expect(more.length, greaterThanOrEqualTo(2));
      }
    });

    test('the tray holds five a row, the last one short', () {
      expect(trayRows([1, 2, 3, 4, 5], columns: 5), [
        [1, 2, 3, 4, 5],
      ]);
      expect(trayRows([1, 2, 3, 4, 5, 6], columns: 5), [
        [1, 2, 3, 4, 5],
        [6],
      ]);
    });
  });
}

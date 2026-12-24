import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/library/data/gallery_delete.dart';

// Which Android a delete can be undone on (AUD-06). The plugin's Android calls
// refuse to run on the host; the delete itself is checked on a device.
void main() {
  test('Android 11 and later have a trash', () {
    expect(hasTrash('35'), isTrue);
    expect(hasTrash('30'), isTrue);
    expect(hasTrash('29'), isFalse);
    expect(hasTrash(''), isFalse);
  });

  group('AUD-22', () {
    late List<List<String>> asked;
    Future<List<String>> run(
      List<String> ids, {
      Set<String> gone = const {},
      int accepts = 99,
    }) {
      asked = [];
      return deletePresent(
        ids,
        exists: (id) async => !gone.contains(id),
        delete: (part) async {
          asked.add(part);
          return asked.length <= accepts ? part : const [];
        },
      );
    }

    test('a photo already gone does not stop the others', () async {
      expect(
        await run(['a', 'b', 'c'], gone: {'b'}),
        unorderedEquals('abc'.split('')),
      );
      expect(asked, [
        ['a', 'c'],
      ]);
      expect(await run(['a', 'b'], gone: {'b'}, accepts: 0), isEmpty);
      expect(await run(['b'], gone: {'b'}), ['b']);
      expect(asked, isEmpty, reason: 'nothing left to ask about');
    });

    test('more than 2000 go in parts, until one is declined', () async {
      final ids = [for (var i = 0; i < 4500; i++) '$i'];
      expect(await run(ids), ids);
      expect(asked.map((p) => p.length), [2000, 2000, 500]);
      expect(await run(ids, accepts: 1), ids.take(2000));
      expect(asked, hasLength(2));
    });
  });
}

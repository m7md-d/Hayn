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
}

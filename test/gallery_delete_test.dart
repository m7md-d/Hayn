import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/data/native_in_place_editor.dart';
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

  test('a second delete before the prompt is answered asks nothing', () async {
    final channel = NativeImageEncoder.channel;
    final messenger =
        TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
    final answer = Completer<String>();
    var asked = 0;
    messenger.setMockMethodCallHandler(channel, (_) {
      asked++;
      return answer.future;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final first = deleteFromGallery(['a']);
    expect(await deleteFromGallery(['a']), isEmpty);
    answer.complete('ok');
    expect(await first, ['a']);
    expect(asked, 1);
  });

  group('AUD-22', () {
    final ids = [for (var i = 0; i < 4500; i++) '$i'];
    late List<int> asked;
    Future<List<String>> run(List<InPlaceStatus> answers) {
      asked = [];
      return trashInParts(ids, (part) async {
        asked.add(part.length);
        return answers[asked.length - 1];
      });
    }

    const ok = InPlaceStatus.ok;
    test('more than 2000 go in parts, until one is declined', () async {
      expect(await run([ok, ok, ok]), ids);
      expect(asked, [2000, 2000, 500]);
      expect(await run([ok, InPlaceStatus.denied]), ids.take(2000));
      expect(asked, hasLength(2));
      expect(await run([InPlaceStatus.denied]), isEmpty);
    });

    test('a refused request is an error, not a deletion', () async {
      await expectLater(run([InPlaceStatus.refused]), throwsStateError);
      expect(
        await run([ok, InPlaceStatus.refused]),
        ids.take(2000),
        reason: 'what went is still reported',
      );
    });
  });
}

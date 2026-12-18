import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/image_ops/data/strip_metadata_task.dart';
import 'package:hayn/src/rust/frb_generated.dart';

// F2 (docs/perf-audit-handoff.md): the stripped bytes reach the save as the
// stripper gave them. A view into a larger buffer keeps its own bounds.

class _Api extends Fake implements DarkLibApi {
  Uint8List? stripped;

  @override
  Future<Uint8List> crateApiMetadataStripMetadata({
    required List<int> bytes,
    required bool stripIcc,
  }) async => stripped ?? Uint8List(0);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const photos = MethodChannel('com.fluttercandies/photo_manager');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final api = _Api();
  final jpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, ...List.filled(29, 7)]);
  late List<Uint8List> saved;

  late String original;
  setUpAll(() async {
    DarkLib.initMock(api: api);
    final dir = await Directory.systemTemp.createTemp('strip-save-');
    original = '${dir.path}/a.jpg';
    await File(original).writeAsBytes(jpeg);
  });
  setUp(() {
    saved = [];
    messenger.setMockMethodCallHandler(photos, (call) async {
      final args = call.arguments is Map ? call.arguments as Map : const {};
      switch (call.method) {
        case 'fetchEntityProperties':
          return {'id': 'a', 'type': 1, 'width': 4, 'height': 4};
        case 'getTitleAsync':
          return 'a.jpg';
        case 'getOriginBytes':
          return jpeg;
        case 'getFullFile':
          return original; // the host reads the original from a file
        case 'systemVersion':
          return '35';
        case 'saveImage':
          saved.add(args['image'] as Uint8List);
          return {'id': 'clean', 'type': 1, 'width': 4, 'height': 4};
        default:
          return null;
      }
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(photos, null));

  Future<List<TaskEvent>> run() =>
      StripMetadataTask(assetIds: ['a']).run().toList();

  test('a view the stripper returns is saved within its bounds', () async {
    final buffer = Uint8List.fromList(List.generate(64, (i) => i));
    // Offset 5, length 20: not the start of its buffer, not its end.
    api.stripped = Uint8List.sublistView(buffer, 5, 25);
    final events = await run();
    expect(events.last, isA<TaskSucceeded>());
    expect(saved.single, List.generate(20, (i) => i + 5));
  });

  test('nothing stripped, nothing saved', () async {
    api.stripped = Uint8List(0); // DarkLib bails; JPEG has no native path
    final events = await run().catchError((Object e) => <TaskEvent>[]);
    expect(saved, isEmpty);
    expect(events.whereType<TaskSucceeded>(), isEmpty);
  });
}

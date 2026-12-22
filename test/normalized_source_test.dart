import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';

// V3 (user decision 2026-12-20): the editor's re-wrapped copy of a fragmented
// video is made once for its previews and exports, and deleted when the
// editor has closed and no encode reads it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  late Directory temp;
  setUp(() {
    temp = Directory.systemTemp.createTempSync('normalized-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(paths, (_) async => temp.path);
  });
  tearDown(() => temp.deleteSync(recursive: true));

  var made = 0;
  Future<String> make(Directory into) async {
    made++;
    return (File('${into.path}/source.mp4')..writeAsStringSync('movie')).path;
  }

  test('two previews and an export re-wrap it once', () async {
    made = 0;
    final copy = NormalizedSource();
    final paths = <String>[];
    for (var i = 0; i < 3; i++) {
      copy.retain();
      paths.add(await copy.path(make));
      await copy.release();
    }
    expect(made, 1);
    expect(paths.toSet(), hasLength(1));
    expect(File(paths.first).existsSync(), isTrue, reason: 'editor open');
    await copy.release(); // the editor closes
    expect(File(paths.first).existsSync(), isFalse);
  });

  test('an encode still reading it keeps it past the editor', () async {
    made = 0;
    final copy = NormalizedSource()..retain();
    final path = await copy.path(make);
    await copy.release(); // the editor closes during the export
    expect(File(path).existsSync(), isTrue);
    await copy.release(); // the export is done
    expect(File(path).existsSync(), isFalse);
    // A task queued before the editor closed makes it again, then deletes it.
    copy.retain();
    final again = await copy.path(make);
    expect((made, File(again).existsSync()), (2, true));
    await copy.release();
    expect(File(again).existsSync(), isFalse);
  });

  test('a failed or cancelled attempt is not kept', () async {
    made = 0;
    final copy = NormalizedSource()..retain();
    await expectLater(
      copy.path((_) async => throw const FileSystemException('cut')),
      throwsA(isA<FileSystemException>()),
    );
    expect(await copy.path(make), endsWith('source.mp4'));
    expect(made, 1);
    await copy.release();
    await copy.release();
    expect(temp.listSync(), isEmpty, reason: 'nothing left behind');
  });
}

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;

// C1 (docs/perf-audit-handoff.md) on a phone, through the real bridge and
// DarkVid, no gallery: long-run.mp4 is one 93 MB H.264 track, so its samples
// are one run. The fixture comes from Documents/batch-fixtures (iPhone, put
// there by devicectl) or from HAYN_FIXTURES over HTTP.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late String source;
  const startUs = 1000000, endUs = 19000000;

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    dir = await (await getTemporaryDirectory()).createTemp('vedit-cancel-');
    source = '${dir.path}/long-run.mp4';
    await File(source).writeAsBytes(await _fixture('long-run.mp4'));
  });
  tearDownAll(() async {
    await dir.delete(recursive: true);
    await _dropFixtures(['long-run.mp4']);
  });

  String job(String name) =>
      'c1-$name-${DateTime.now().microsecondsSinceEpoch}';
  bool cancelled(Object? e) => e != null && '$e'.contains('cancelled');

  testWidgets('a cancel before the call arrives starts nothing', (_) async {
    final id = job('early');
    final out = '${dir.path}/early.mp4';
    rust.videoEditRegister(job: id);
    rust.videoEditCancel(job: id);
    Object? error;
    try {
      await rust.videoEdit(
        job: id,
        input: source,
        output: out,
        startUs: startUs,
        endUs: endUs,
      );
    } catch (e) {
      error = e;
    }
    expect(cancelled(error), isTrue, reason: '$error');
    expect(File(out).existsSync(), isFalse);
    expect(rust.videoEditProgress(job: id), 0, reason: 'job left behind');
  });

  testWidgets('a cancel after the first buffer stops the copy', (_) async {
    final id = job('mid');
    final out = '${dir.path}/mid.mp4';
    rust.videoEditRegister(job: id);
    final edit = rust
        .videoEdit(
          job: id,
          input: source,
          output: out,
          startUs: startUs,
          endUs: endUs,
        )
        .then<Object?>((r) => r, onError: (Object e) => e);
    // Synchronous calls: the copy runs on the FRB pool meanwhile. Before C1
    // progress came after the whole run, so it went from 0 to the end.
    final wait = Stopwatch()..start();
    var seen = 0.0;
    while (seen == 0 && wait.elapsed < const Duration(seconds: 30)) {
      seen = rust.videoEditProgress(job: id);
    }
    rust.videoEditCancel(job: id);
    final stop = Stopwatch()..start();
    final result = await edit;
    debugPrint(
      'C1 device: progress at cancel $seen, returned in '
      '${stop.elapsedMilliseconds} ms',
    );
    expect(seen, inExclusiveRange(0, 0.05));
    expect(cancelled(result), isTrue, reason: '$result');
    expect(File(out).existsSync(), isFalse, reason: 'partial output kept');
    expect(rust.videoEditProgress(job: id), 0, reason: 'job left behind');
  });

  testWidgets('retried at once under a new id it completes', (_) async {
    final id = job('retry');
    final out = '${dir.path}/retry.mp4';
    rust.videoEditRegister(job: id);
    final r = await rust.videoEdit(
      job: id,
      input: source,
      output: out,
      startUs: startUs,
      endUs: endUs,
    );
    final facts = await rust.videoFacts(path: out);
    debugPrint(
      'C1 device: retry ${r.startUs}..${r.endUs}, read back '
      '${facts.durationUs} us, ${facts.width}x${facts.height}',
    );
    expect((r.endUs - r.startUs - (endUs - startUs)).abs(), lessThan(34000));
    expect((facts.durationUs - (endUs - startUs)).abs(), lessThan(34000));
    expect((facts.width, facts.height), (1920, 1080));
    expect(rust.videoEditProgress(job: id), 0, reason: 'job left behind');
  });
}

const _served = String.fromEnvironment('HAYN_FIXTURES');

/// What devicectl put in Documents does not stay after the test.
Future<void> _dropFixtures(List<String> names) async {
  final dir = (await getApplicationDocumentsDirectory()).path;
  for (final name in names) {
    final f = File('$dir/batch-fixtures/$name');
    if (f.existsSync()) await f.delete();
  }
}

Future<Uint8List> _fixture(String name) async {
  final docs = File(
    '${(await getApplicationDocumentsDirectory()).path}/batch-fixtures/$name',
  );
  if (docs.existsSync()) return docs.readAsBytes();
  expect(_served, isNotEmpty, reason: 'no $name in Documents/batch-fixtures');
  final client = HttpClient();
  try {
    final response = await (await client.getUrl(
      Uri.parse('$_served/$name'),
    )).close();
    expect(response.statusCode, HttpStatus.ok, reason: name);
    return await consolidateHttpClientResponseBytes(response);
  } finally {
    client.close();
  }
}

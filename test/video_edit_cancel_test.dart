import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show PlatformInt64;
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/video_ops/data/video_edit_task.dart';
import 'package:hayn/src/rust/api/video.dart';
import 'package:hayn/src/rust/frb_generated.dart';

// C1 (docs/perf-audit-handoff.md): a cancel reaches the DarkVid job whenever
// it comes, and the output is not deleted while the writer still runs. The
// fake keeps the job table the way native/darklib/src/api/video.rs does.

class _Api extends Fake implements DarkLibApi {
  final jobs = <String, bool>{};
  Completer<VideoFacts> facts = Completer();
  Completer<void> copy = Completer();
  var edits = 0;
  var factsAsked = false;
  String? output;

  @override
  Future<VideoFacts> crateApiVideoVideoFacts({required String path}) {
    factsAsked = true;
    return facts.future;
  }

  @override
  void crateApiVideoVideoEditRegister({required String job}) =>
      jobs[job] = false;

  @override
  void crateApiVideoVideoEditCancel({required String job}) {
    if (jobs.containsKey(job)) jobs[job] = true;
  }

  @override
  double crateApiVideoVideoEditProgress({required String job}) => 0.5;

  @override
  Future<VideoEditResult> crateApiVideoVideoEdit({
    required String job,
    required String input,
    required String output,
    required PlatformInt64 startUs,
    required PlatformInt64 endUs,
  }) async {
    edits++;
    this.output = output;
    jobs.putIfAbsent(job, () => false);
    await File(output).writeAsBytes([1, 2, 3]);
    await copy.future;
    final cancelled = jobs.remove(job)!;
    if (cancelled) {
      await File(output).delete();
      throw 'cancelled';
    }
    return VideoEditResult(
      startUs: startUs,
      endUs: endUs,
      width: 64,
      height: 64,
      bytes: BigInt.from(3),
    );
  }
}

VideoFacts _facts() => VideoFacts(
  fragmented: false,
  durationUs: 10000000,
  width: 64,
  height: 64,
  rotation: 0,
  codec: 'avc1',
  tracks: 1,
  hasAudio: false,
  cropStep: 2,
  frameUs: 33333,
  fps: 30,
  videoBitrate: BigInt.zero,
  audioBitrate: BigInt.zero,
  transfer: 1,
  dolbyVision: false,
  tenBit: false,
  losslessEdit: true,
  losslessTooLong: false,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const photos = MethodChannel('com.fluttercandies/photo_manager');
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final api = _Api();
  late Directory dir;
  late File input;

  setUpAll(() async {
    DarkLib.initMock(api: api);
    dir = await Directory.systemTemp.createTemp('video-edit-cancel-');
    input = File('${dir.path}/in.mp4')..writeAsBytesSync([0]);
  });
  tearDownAll(() => dir.delete(recursive: true));
  setUp(() {
    api
      ..jobs.clear()
      ..facts = Completer()
      ..copy = Completer()
      ..edits = 0
      ..factsAsked = false
      ..output = null;
    messenger.setMockMethodCallHandler(photos, (call) async {
      if (call.method == 'fetchEntityProperties') {
        return {'id': 'v', 'type': 2, 'width': 64, 'height': 64};
      }
      return null;
    });
    messenger.setMockMethodCallHandler(paths, (_) async => dir.path);
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(photos, null);
    messenger.setMockMethodCallHandler(paths, null);
  });

  VideoEditTask task() => VideoEditTask(
    assetId: 'v',
    trim: (start: Duration.zero, end: const Duration(seconds: 1)),
    sourceRevision: 0,
    stagedInput: input,
  );

  Future<void> until(bool Function() ready) async {
    for (var i = 0; i < 200 && !ready(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(ready(), isTrue);
  }

  test('a cancel during the preparation starts no edit', () async {
    final t = task();
    final events = t.run().toList();
    await until(() => api.factsAsked);
    await t.cancel();
    api.facts.complete(_facts());
    // Before C1 the edit ran to its end: let it, so the old code fails here
    // rather than hanging.
    api.copy.complete();
    expect((await events).whereType<TaskSucceeded>(), isEmpty);
    expect(api.edits, 0, reason: 'DarkVid started after the cancel');
    expect(api.jobs, isEmpty);
    await t.cleanup();
  });

  test('a cancel while the call is in flight reaches its job', () async {
    final t = task();
    final events = <TaskEvent>[];
    final done = t.run().forEach(events.add);
    api.facts.complete(_facts());
    await until(() => api.jobs.isNotEmpty);
    await t.cancel();
    expect(api.jobs.values.single, isTrue);
    api.copy.complete();
    await done;
    expect(events.whereType<TaskSucceeded>(), isEmpty);
    await t.cleanup();
    expect(api.jobs, isEmpty);
  });

  test('cleanup waits for the writer before deleting its output', () async {
    // The task runner's order: cancel, end the stream, clean up.
    final t = task();
    final sub = t.run().listen(null);
    api.facts.complete(_facts());
    await until(() => api.output != null);
    await t.cancel();
    await sub.cancel();
    var cleaned = false;
    final cleanup = t.cleanup().then((_) => cleaned = true);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(cleaned, isFalse, reason: 'cleaned while DarkVid was writing');
    expect(File(api.output!).existsSync(), isTrue);
    api.copy.complete();
    await cleanup;
    expect(File(api.output!).existsSync(), isFalse);
    expect(api.jobs, isEmpty);
  });
}

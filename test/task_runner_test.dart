import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/isolates/batch_journal.dart';
import 'package:hayn/core/isolates/media_task.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/core/screen/screen_channel.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/image_ops/data/image_compress_task.dart';
import 'package:hayn/features/image_ops/data/image_crop_task.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/image_upscale_task.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';

// A task whose run() yields progress then THROWS — exercising the case where a
// Dart async* generator emits an error event followed by a done event.
class _FailTask extends MediaTask {
  _FailTask(this.id);
  @override
  final String id;
  @override
  TaskType get type => TaskType.dummy;
  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: 0.3, phase: 'working');
    throw StateError('boom');
  }

  @override
  Future<void> cancel() async {}
  @override
  Future<void> cleanup() async {}
}

class _OkTask extends MediaTask {
  _OkTask(this.id);
  @override
  final String id;
  @override
  TaskType get type => TaskType.dummy;
  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: 0.5, phase: 'half');
    yield const TaskProgress(progress: 1, phase: 'done');
    yield const TaskSucceeded();
  }

  @override
  Future<void> cancel() async {}
  @override
  Future<void> cleanup() async {}
}

// EDIT-05: replaces an original between two yields; the cancel lands while
// the write is in flight.
class _ReplaceTask extends MediaTask {
  _ReplaceTask(this.id, this.write, {this.checkFirst = false});
  @override
  final String id;
  final Completer<void> write;
  final bool checkFirst;
  final started = Completer<void>();
  bool _cancelled = false;
  @override
  TaskType get type => TaskType.crop;
  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: 0, phase: '0/1');
    started.complete();
    await write.future;
    if (checkFirst && _cancelled) return; // not touched yet: honour it
    irreversibleDone = true; // the destructive step ran
    yield const TaskSucceeded();
  }

  @override
  Future<void> cancel() async => _cancelled = true;
  @override
  Future<void> cleanup() async {}
}

Future<TaskState> _settle(ProviderContainer c, String id) async {
  for (var i = 0; i < 200; i++) {
    final s = c.read(taskRunnerProvider).where((t) => t.task.id == id).first;
    if (s.status != TaskStatus.running && s.status != TaskStatus.pending) {
      return s;
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('task $id never reached a terminal status');
}

void main() {
  test(
    'a throwing task ends FAILED — done must not overwrite the error',
    () async {
      final c = ProviderContainer();
      addTearDown(c.dispose);

      await c.read(taskRunnerProvider.notifier).enqueue(_FailTask('f1'));
      final s = await _settle(c, 'f1');

      expect(s.status, TaskStatus.failed);
      expect(s.error, isA<StateError>());
    },
  );

  test('a normal task ends completed', () async {
    final c = ProviderContainer();
    addTearDown(c.dispose);

    await c.read(taskRunnerProvider.notifier).enqueue(_OkTask('ok1'));
    final s = await _settle(c, 'ok1');

    expect(s.status, TaskStatus.completed);
    expect(s.error, isNull);
  });

  test('the screen stays on until the last task ends (AUD-33)', () async {
    const channel = MethodChannel('hayn/screen');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final on = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      on.add(call.arguments);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final c = ProviderContainer();
    addTearDown(c.dispose);
    c.listen(screenWhileTasksRunProvider, (_, _) {});
    final runner = c.read(taskRunnerProvider.notifier);
    final write = Completer<void>();
    final long = _ReplaceTask('long', write);
    await runner.enqueue(long);
    await runner.enqueue(_FailTask('fail'));
    await runner.enqueue(_OkTask('ok'));
    await pumpEventQueue();
    expect(on, [true], reason: 'one task still runs');
    write.complete();
    await pumpEventQueue();
    expect(on, [true, false]);
  });

  test(
    'clearFinished removes completed + failed, keeps the list tidy',
    () async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      final runner = c.read(taskRunnerProvider.notifier);

      await runner.enqueue(_OkTask('ok'));
      await runner.enqueue(_FailTask('fail'));
      await _settle(c, 'ok');
      await _settle(c, 'fail');
      expect(c.read(taskRunnerProvider).length, 2);

      runner.clearFinished();
      expect(c.read(taskRunnerProvider), isEmpty);
    },
  );

  test('remove drops a single finished task', () async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final runner = c.read(taskRunnerProvider.notifier);

    await runner.enqueue(_OkTask('ok'));
    await _settle(c, 'ok');
    runner.remove('ok');

    expect(c.read(taskRunnerProvider), isEmpty);
  });

  test(
    'a cancel during an irreversible step reports completed (EDIT-05)',
    () async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      final write = Completer<void>();
      final task = _ReplaceTask('r1', write);
      final runner = c.read(taskRunnerProvider.notifier);
      await runner.enqueue(task);
      await task.started.future;
      final cancelling = runner.cancel('r1');
      write.complete();
      await cancelling;
      final s = await _settle(c, 'r1');
      expect(s.status, TaskStatus.completed);
    },
  );

  test('a cancel before the irreversible step still cancels', () async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final write = Completer<void>();
    final task = _ReplaceTask('r2', write, checkFirst: true);
    final runner = c.read(taskRunnerProvider.notifier);
    await runner.enqueue(task);
    await task.started.future;
    final cancelling = runner.cancel('r2');
    write.complete();
    await cancelling;
    final s = await _settle(c, 'r2');
    expect(s.status, TaskStatus.cancelled);
  });

  // L1: the preview's encode and upscaled pixels were released only where the
  // run reached them, so a task that failed or was cancelled before held them
  // in the queue history until it was cleared.
  group('a finished task holds no preview payload', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const photos = MethodChannel('com.fluttercandies/photo_manager');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final preview = EncodedImage(Uint8List(1 << 20), DefaultFormat.jpeg);
    setUp(() {
      // No photo can be read: every source read fails.
      messenger.setMockMethodCallHandler(photos, (_) async => null);
    });
    tearDown(() => messenger.setMockMethodCallHandler(photos, null));

    ProviderContainer container() {
      final db = MediaIndexDatabase(NativeDatabase.memory());
      final c = ProviderContainer(
        overrides: [batchJournalProvider.overrideWithValue(BatchJournal(db))],
      );
      addTearDown(() async {
        c.dispose();
        await db.close();
      });
      return c;
    }

    Future<TaskState> settle(ProviderContainer c) async {
      for (var i = 0; i < 400; i++) {
        final s = c.read(taskRunnerProvider).single;
        if (s.status != TaskStatus.running) return s;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      fail('the task did not stop');
    }

    test('an upscale whose source does not read', () async {
      final task = ImageUpscaleTask(
        sourceAssetId: 'a',
        precomputed: preview,
        upscaledBytes: Uint8List(1 << 20),
      );
      final c = container();
      await c.read(taskRunnerProvider.notifier).enqueue(task);
      expect((await settle(c)).status, TaskStatus.failed);
      expect(task.holdsPayload, isFalse);
      // Retry reads the source again, with nothing carried over.
      expect((task.retryTask() as ImageUpscaleTask).holdsPayload, isFalse);
    });

    test('a crop whose source does not read', () async {
      final task = ImageCropTask(
        assetId: 'a',
        rotationQuarters: 0,
        flipH: false,
        flipV: false,
        cropFraction: const Rect.fromLTRB(0, 0, 1, 1),
        precomputed: preview,
      );
      final c = container();
      await c.read(taskRunnerProvider.notifier).enqueue(task);
      expect((await settle(c)).status, TaskStatus.failed);
      expect(task.holdsPayload, isFalse);
    });

    test('a batch cancelled before its preview item', () async {
      final task = ImageCompressTask(
        assetIds: ['a', 'b'],
        format: DefaultFormat.jpeg,
        quality: 80,
        keepMetadata: false,
        precomputedId: 'b',
        precomputed: preview,
      );
      final c = container();
      final runner = c.read(taskRunnerProvider.notifier);
      await runner.enqueue(task);
      await runner.cancel(task.id);
      expect(c.read(taskRunnerProvider).single.status, TaskStatus.cancelled);
      expect(task.holdsPayload, isFalse);
    });
  });
}

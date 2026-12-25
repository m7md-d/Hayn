import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/diagnostics/media_diagnostics.dart';
import 'package:hayn/core/isolates/batch_journal.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/audio/data/music_removal_task.dart';
import 'package:hayn/features/image_ops/data/image_compress_task.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/in_place_replacer.dart';
import 'package:hayn/features/image_ops/data/native_in_place_editor.dart';
import 'package:hayn/features/image_ops/data/original_replacement.dart';
import 'package:hayn/features/image_ops/data/strip_metadata_task.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/features/video_ops/data/video_batch.dart';
import 'package:hayn/core/isolates/media_task.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;
import 'package:image/image.dart' as img;

// docs/36: a batch pauses after the file in hand and goes on from the next
// one, also after the app was closed; a full device pauses it, and on iOS
// first deletes the originals whose copies are already in place; files gone
// before their turn are listed and skipped; Retry redoes what is left.

const _photos = MethodChannel('com.fluttercandies/photo_manager');
const _sizes = MethodChannel('hayn/media_size');
const _metadata = MethodChannel('hayn/metadata');

/// A noisy JPEG at full quality: a quality-40 encode of it is smaller.
final Uint8List _jpeg = () {
  final random = Random(7);
  final image = img.Image(width: 48, height: 32);
  for (final p in image) {
    p.setRgb(random.nextInt(256), random.nextInt(256), random.nextInt(256));
  }
  return Uint8List.fromList(img.encodeJpg(image, quality: 100));
}();

/// DarkLib does not load in host tests: a smaller JPEG stands in.
Future<EncodedImage?> _encode(Uint8List _) async => EncodedImage(
  Uint8List.fromList(_jpeg.sublist(0, _jpeg.length ~/ 2)),
  DefaultFormat.jpeg,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Set<String> present;
  late List<String> saved;
  late int free;
  void Function(String id)? onSave;

  late String original;
  setUpAll(() async {
    final dir = await Directory.systemTemp.createTemp('batch-resume-');
    original = '${dir.path}/original.jpg';
    await File(original).writeAsBytes(_jpeg);
  });

  setUp(() {
    present = {'a', 'b', 'c'};
    saved = [];
    free = 1 << 40;
    onSave = null;
    var next = 0;
    messenger.setMockMethodCallHandler(_photos, (call) async {
      final args = call.arguments is Map ? call.arguments as Map : const {};
      final id = args['id'] is String ? args['id'] as String : null;
      switch (call.method) {
        case 'fetchEntityProperties':
          return present.contains(id)
              ? {
                  'id': id,
                  'type': 1,
                  'width': 48,
                  'height': 32,
                  'title': '$id.jpg',
                }
              : null;
        case 'getTitleAsync':
          return '$id.jpg';
        case 'systemVersion':
          return '35'; // Android asks before reading the original
        case 'getOriginBytes':
          return _jpeg;
        case 'getFullFile':
          return original;
        case 'saveImage':
          final title = '${args['filename'] ?? args['title'] ?? ''}';
          saved.add(title);
          onSave?.call(title);
          return {'id': 'saved${next++}', 'type': 1, 'width': 48, 'height': 32};
        default:
          return null;
      }
    });
    // iOS reads a photo's current bytes here first; it throws for one that
    // is gone. Nothing else on this channel is reached with the fake encoder.
    messenger.setMockMethodCallHandler(_metadata, (call) async {
      final id = (call.arguments as Map?)?['id'];
      if (call.method == 'readCurrentAssetBytes' && !present.contains(id)) {
        throw PlatformException(code: 'missing', message: 'asset not found');
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_sizes, (call) async {
      if (call.method == 'freeBytes') return free;
      final ids = ((call.arguments as Map)['ids'] as List).cast<String>();
      return {for (final id in ids) id: _jpeg.length};
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(_photos, null);
    messenger.setMockMethodCallHandler(_sizes, null);
    messenger.setMockMethodCallHandler(_metadata, null);
  });

  late MediaIndexDatabase db;
  ProviderContainer container() {
    final own = db = MediaIndexDatabase(NativeDatabase.memory());
    final c = ProviderContainer(
      overrides: [
        batchJournalProvider.overrideWithValue(BatchJournal(own)),
        batchRestorersProvider.overrideWithValue({
          'compress': (id, data, ref) =>
              ImageCompressTask.fromJournal(id, data, encode: _encode),
        }),
      ],
    );
    addTearDown(() async {
      c.dispose();
      await own.close();
    });
    return c;
  }

  ImageCompressTask batch({
    List<String> ids = const ['a', 'b', 'c'],
    OriginalReplacement? replacement,
    double scale = 1,
  }) => ImageCompressTask(
    assetIds: ids,
    format: DefaultFormat.jpeg,
    quality: 40,
    keepMetadata: false,
    scale: scale,
    replaceOriginal: replacement != null,
    replacement: replacement,
    encode: _encode,
  );

  Future<TaskState> settle(ProviderContainer c) async {
    for (var i = 0; i < 400; i++) {
      final s = c.read(taskRunnerProvider).single;
      if (s.status == TaskStatus.failed) {
        // Says why on a device run, where only the log is seen.
        debugPrint(
          'BATCH_FAILED ${s.error} '
          '${MediaDiagnostics.recent.map((d) => '${d.backend.name}.${d.operation.name}.${d.code.name}').join(' ')}',
        );
      }
      if (s.status != TaskStatus.running) return s;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('the batch did not stop');
  }

  test('the chosen size survives a restart; older journals had none', () {
    final task = ImageCompressTask(
      assetIds: const ['a'],
      format: DefaultFormat.jpeg,
      quality: 40,
      keepMetadata: false,
      scale: 720 / 1080,
    );
    task.startBatch();
    final saved = jsonDecode(jsonEncode(task.toJournal())) as Map;
    final data = saved.cast<String, Object?>();
    expect(ImageCompressTask.fromJournal('x', data).scale, 720 / 1080);
    data.remove('scale');
    expect(ImageCompressTask.fromJournal('x', data).scale, 1);
  });

  test('pauses after the file in hand and resumes from the next', () async {
    final c = container();
    final runner = c.read(taskRunnerProvider.notifier);
    final task = batch();
    onSave = (_) => runner.pause(task.id);
    await runner.enqueue(task);

    final paused = await settle(c);
    expect(paused.status, TaskStatus.paused);
    expect(paused.pauseReason, PauseReason.user);
    expect(saved, hasLength(1));
    final row = (await BatchJournal(db).all()).single;
    expect(row.data, contains('"next":1'));

    onSave = null;
    runner.resume(task.id);
    final done = await settle(c);
    expect(done.status, TaskStatus.completed);
    expect(saved, hasLength(3), reason: 'each file once');
    expect(await BatchJournal(db).all(), isEmpty);
  });

  test('comes back paused after the app was closed, and goes on', () async {
    final first = container();
    final runner = first.read(taskRunnerProvider.notifier);
    final task = batch();
    onSave = (_) => runner.pause(task.id);
    await runner.enqueue(task);
    expect((await settle(first)).status, TaskStatus.paused);
    final data = (await BatchJournal(db).all()).single;

    // A new launch, with the same journal.
    final again = MediaIndexDatabase(NativeDatabase.memory());
    addTearDown(again.close);
    await BatchJournal(again).save(task, task, DateTime(2026));
    final c = ProviderContainer(
      overrides: [
        batchJournalProvider.overrideWithValue(BatchJournal(again)),
        batchRestorersProvider.overrideWithValue({
          'compress': (id, data, ref) =>
              ImageCompressTask.fromJournal(id, data, encode: _encode),
        }),
      ],
    );
    addTearDown(c.dispose);
    await c.read(taskRunnerProvider.notifier).restoreJournal();
    final restored = c.read(taskRunnerProvider).single;
    expect(restored.status, TaskStatus.paused);
    expect(restored.task.id, data.id);

    onSave = null;
    saved.clear();
    c.read(taskRunnerProvider.notifier).resume(restored.task.id);
    expect((await settle(c)).status, TaskStatus.completed);
    expect(saved, hasLength(2), reason: 'only the files not yet done');
  });

  test('a full device pauses it; Resume checks again', () async {
    final c = container();
    final runner = c.read(taskRunnerProvider.notifier);
    final task = batch();
    free = 0;
    await runner.enqueue(task);
    final paused = await settle(c);
    expect(paused.status, TaskStatus.paused);
    expect(paused.pauseReason, PauseReason.noSpace);
    expect(saved, isEmpty);

    runner.resume(task.id);
    expect((await settle(c)).pauseReason, PauseReason.noSpace);

    free = 1 << 40;
    runner.resume(task.id);
    expect((await settle(c)).status, TaskStatus.completed);
    expect(saved, hasLength(3));
  });

  test('a file gone before its turn is listed, the rest go on', () async {
    final c = container();
    present.remove('b');
    final task = batch();
    await c.read(taskRunnerProvider.notifier).enqueue(task);
    expect((await settle(c)).status, TaskStatus.completed);
    expect(task.notFound, 1);
    expect(saved, hasLength(2));
  });

  // UI-69: a batch none of whose files are found has nothing left to do: it
  // ends succeeded, the files listed as not found, like the video batch.
  test('a batch whose files are all gone succeeds with them listed', () async {
    final c = container();
    present.clear();
    final task = batch();
    await c.read(taskRunnerProvider.notifier).enqueue(task);
    expect((await settle(c)).status, TaskStatus.completed);
    expect(task.notFound, 3);
    expect(saved, isEmpty);
  });

  test('a strip batch whose files are all gone succeeds too (UI-69)', () async {
    final c = container();
    present.clear();
    final task = StripMetadataTask(assetIds: const ['a', 'b']);
    await c.read(taskRunnerProvider.notifier).enqueue(task);
    expect((await settle(c)).status, TaskStatus.completed);
    expect(task.notFound, 2);
  });

  // L1 (user decision 2026-12-20): a paused batch keeps the preview's encode
  // for its resume up to 10 MB, and lets a larger one go.
  for (final (size, kept) in [
    (10 * 1000 * 1000, true),
    (10 * 1000 * 1000 + 1, false),
  ]) {
    test(
      'a paused batch ${kept ? 'keeps' : 'drops'} a $size-byte preview',
      () async {
        final c = container();
        final runner = c.read(taskRunnerProvider.notifier);
        var encoded = 0;
        final task = ImageCompressTask(
          assetIds: const ['a', 'b'],
          format: DefaultFormat.jpeg,
          quality: 40,
          keepMetadata: false,
          precomputedId: 'b',
          precomputed: EncodedImage(Uint8List(size), DefaultFormat.jpeg),
          encode: (source) {
            encoded++;
            return _encode(source);
          },
        );
        onSave = (_) => runner.pause(task.id);
        await runner.enqueue(task);
        expect((await settle(c)).status, TaskStatus.paused);
        expect(task.holdsPayload, kept);

        onSave = null;
        runner.resume(task.id);
        expect((await settle(c)).status, TaskStatus.completed);
        expect(saved, hasLength(2));
        expect(encoded, kept ? 1 : 2, reason: 'the preview used, or b encoded');
        expect(task.holdsPayload, isFalse);
      },
    );
  }

  // UI-68: one file is a task of its own (docs/36): no journal row to come
  // back from, and leaving the app does not pause it.
  test('a single file is neither journaled nor paused', () async {
    final c = container();
    final runner = c.read(taskRunnerProvider.notifier);
    final task = batch(ids: const ['a']);
    await runner.enqueue(task);
    expect(await BatchJournal(db).all(), isEmpty);
    runner.pauseAll();
    expect((await settle(c)).status, TaskStatus.completed);
    expect(saved, hasLength(1));
  });

  test('a file deleted after it was listed is listed as not found', () async {
    final c = container();
    final task = batch();
    // 'b' is still listed, but gone by the time it is read.
    onSave = (title) {
      if (title.startsWith('a')) present.remove('b');
    };
    await c.read(taskRunnerProvider.notifier).enqueue(task);
    expect((await settle(c)).status, TaskStatus.completed);
    expect(task.notFound, 1);
    expect(saved, hasLength(2));
  });

  test('Retry redoes the files that failed and the ones not reached', () {
    final task = ImageCompressTask.fromJournal('x', {
      ...batch().toJournal(),
      'next': 2,
      'saved': 1,
      'failed': ['a'],
    });
    final again = task.retryTask()! as ImageCompressTask;
    expect(again.assetIds, ['a', 'c']);
    expect(task.canRetry, isTrue);
  });

  test('the strip batch keeps its place and what is left', () {
    final task = StripMetadataTask.fromJournal('s', {
      ...StripMetadataTask(assetIds: ['a', 'b', 'c']).toJournal(),
      'next': 2,
      'saved': 1,
      'failed': ['a'],
    });
    expect(task.toJournal()['next'], 2);
    final again = task.retryTask()! as StripMetadataTask;
    expect(again.assetIds, ['a', 'c']);
  });

  group('video batch', () {
    final request = videoBatchRequest(
      rust.VideoCodec.hevc,
      rust.VideoQuality.medium,
    );
    late List<String> ran;
    late Set<String> failing;
    void Function(String id)? onVideo;
    MediaTask? fake(VideoBatchChoice c) => _FakeVideo(c.assetId, () {
      ran.add(c.assetId);
      onVideo?.call(c.assetId);
      return !failing.contains(c.assetId);
    });
    List<VideoBatchChoice> choices() => [
      for (final id in ['a', 'b', 'c'])
        (assetId: id, compress: request, sound: VideoSoundEdit.removeMusic),
    ];
    setUp(() {
      ran = [];
      failing = {};
      onVideo = null;
    });

    // AUD-40: iOS stops the encoder of an app the user left; the video it cut
    // off was counted as failed, and Resume went on from the next one.
    test('Resume redoes the video cut off by leaving the app', () async {
      final c = container();
      final runner = c.read(taskRunnerProvider.notifier);
      final task = VideoBatchTask(choices: choices(), taskFor: fake);
      failing = {'b'};
      onVideo = (id) {
        if (id == 'b') runner.pauseAll();
      };
      await runner.enqueue(task);
      expect((await settle(c)).status, TaskStatus.paused);
      expect(ran, ['a', 'b']);

      onVideo = null;
      failing = {};
      runner.resume(task.id);
      expect((await settle(c)).status, TaskStatus.completed);
      expect(ran, ['a', 'b', 'b', 'c']);

      // One that fails by itself is still passed over.
      runner.clearFinished();
      ran.clear();
      failing = {'b'};
      await runner.enqueue(VideoBatchTask(choices: choices(), taskFor: fake));
      expect((await settle(c)).status, TaskStatus.failed);
      expect(ran, ['a', 'b', 'c']);
    });

    test(
      'pauses between videos; after a restart goes on from the next',
      () async {
        final c = container();
        final runner = c.read(taskRunnerProvider.notifier);
        final task = VideoBatchTask(choices: choices(), taskFor: fake);
        onVideo = (_) => runner.pause(task.id);
        await runner.enqueue(task);
        expect((await settle(c)).status, TaskStatus.paused);
        expect(ran, ['a'], reason: 'the video in hand runs whole');

        // A new launch rebuilds it from its journal, choices included.
        final row = (await BatchJournal(db).all()).single;
        final again = VideoBatchTask.fromJournal(
          row.id,
          jsonDecode(row.data) as Map<String, Object?>,
          taskFor: fake,
        );
        expect(again.choices, choices());
        onVideo = null;
        final c2 = container();
        await c2.read(taskRunnerProvider.notifier).enqueue(again);
        expect((await settle(c2)).status, TaskStatus.completed);
        expect(ran, ['a', 'b', 'c']);
        expect(again.outputAssetIds, ['out-a', 'out-b', 'out-c']);
      },
    );

    test('a missing video is listed; Retry redoes the failed one', () async {
      final c = container();
      present.remove('b');
      failing = {'c'};
      final task = VideoBatchTask(choices: choices(), taskFor: fake);
      await c.read(taskRunnerProvider.notifier).enqueue(task);
      final state = await settle(c);
      expect(state.status, TaskStatus.failed);
      expect(task.notFound, 1);
      expect(ran, ['a', 'c']);
      final retry = task.retryTask();
      expect(retry, isNot(isA<VideoBatchTask>()), reason: 'one video left');
      expect(retry!.sourceAssetId, 'c');
    });

    test('a silent video has no music to remove: nothing failed', () async {
      final c = container();
      onVideo = (id) => id == 'b' ? throw const NoSoundToEdit() : null;
      final task = VideoBatchTask(choices: choices(), taskFor: fake);
      await c.read(taskRunnerProvider.notifier).enqueue(task);
      expect((await settle(c)).status, TaskStatus.completed);
      expect(task.outputAssetIds, ['out-a', 'out-c']);
    });

    test('a cancel during a save counts that copy (AUD-40)', () async {
      final c = container();
      final runner = c.read(taskRunnerProvider.notifier);
      final saving = Completer<void>();
      final saved = Completer<void>();
      final task = VideoBatchTask(
        choices: choices(),
        taskFor: (v) => _FakeVideo(v.assetId, () => true, () {
          saving.complete();
          return saved.future;
        }),
      );
      await runner.enqueue(task);
      await saving.future;
      final cancelled = runner.cancel(task.id);
      saved.complete();
      await cancelled;
      final state = c.read(taskRunnerProvider).single;
      expect(state.status, TaskStatus.cancelled);
      expect(state.savedAssetIds, ['out-a']);
      expect((task.retryTask()! as VideoBatchTask).batchIds, ['b', 'c']);
    });

    test('a full device pauses before the next video', () async {
      final c = container();
      free = 0;
      final task = VideoBatchTask(choices: choices(), taskFor: fake);
      await c.read(taskRunnerProvider.notifier).enqueue(task);
      expect((await settle(c)).pauseReason, PauseReason.noSpace);
      expect(ran, isEmpty);
    });
  });

  group('iOS replace', () {
    late List<List<String>> deletions;
    late InPlaceStatus deleteAnswer;
    var copies = 0;
    void Function()? afterCopy;

    OriginalReplacement replacement([(int, int) output = (48, 32)]) =>
        OriginalReplacement(
          android: false,
          replacer: InPlaceReplacer(
            android: false,
            outputSize: (_) async => output,
          ),
          hasMotionVideo: (_) async => false,
          isLivePhoto: (_) async => false,
          uprightSize: (_) async => (48, 32),
          replaceWithCopy:
              ({
                required assetId,
                required bytes,
                required filename,
                required keepLocation,
              }) async {
                final copy = CopyReplacement(
                  InPlaceStatus.ok,
                  newId: 'copy${copies++}',
                );
                afterCopy?.call();
                return copy;
              },
          deleteAssets: (ids) async {
            deletions.add(ids);
            return deleteAnswer;
          },
        );

    setUp(() {
      deletions = [];
      deleteAnswer = InPlaceStatus.ok;
      copies = 0;
      afterCopy = null;
    });

    test(
      'a smaller size replaces the original, another size does not',
      () async {
        for (final (output, status) in [
          ((24, 16), TaskStatus.completed),
          ((48, 32), TaskStatus.failed),
        ]) {
          final c = container();
          final task = batch(
            ids: const ['a'],
            scale: .5,
            replacement: replacement(output),
          );
          await c.read(taskRunnerProvider.notifier).enqueue(task);
          expect((await settle(c)).status, status, reason: '$output');
        }
        expect(copies, 1);
      },
    );

    test('a full device first deletes the originals already replaced, '
        'then pauses', () async {
      final c = container();
      final runner = c.read(taskRunnerProvider.notifier);
      final task = batch(replacement: replacement());
      // After the first copy is in place, the device fills up.
      afterCopy = () => free = 0;
      await runner.enqueue(task);
      final paused = await settle(c);
      expect(paused.pauseReason, PauseReason.noSpace);
      expect(deletions, [
        ['a'],
      ]);
      expect(task.deletedBytes, _jpeg.length);

      free = 1 << 40;
      afterCopy = null;
      runner.resume(task.id);
      expect((await settle(c)).status, TaskStatus.completed);
      // The rest go in one deletion at the end.
      expect(deletions.last, ['b', 'c']);
      // The library is told what went, and the copy in each one's place (UI-72).
      expect(paused.deletedAssets, {'a': 'copy0'});
      expect(c.read(taskRunnerProvider).single.deletedAssets, {
        'a': 'copy0',
        'b': 'copy1',
        'c': 'copy2',
      });
    });

    test('cancelling a paused batch deletes what it replaced', () async {
      final c = container();
      final runner = c.read(taskRunnerProvider.notifier);
      final task = batch(replacement: replacement());
      afterCopy = () => runner.pause(task.id);
      await runner.enqueue(task);
      expect((await settle(c)).status, TaskStatus.paused);
      expect(deletions, isEmpty, reason: 'a pause keeps them for later');

      await runner.cancel(task.id);
      expect(c.read(taskRunnerProvider).single.status, TaskStatus.cancelled);
      expect(deletions.single, isNotEmpty);
      expect(await BatchJournal(db).all(), isEmpty);
    });
  });
}

/// A video's task: runs [body] whole, succeeds when it says so.
class _FakeVideo extends MediaTask {
  _FakeVideo(this.assetId, this.body, [this.save]);
  final String assetId;
  final bool Function() body;
  final Future<void> Function()? save;
  bool _cancelled = false;

  @override
  String get id => 'fake-$assetId';
  @override
  TaskType get type => TaskType.compress;
  @override
  String? get sourceAssetId => assetId;

  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: 0.5, phase: '');
    if (!body()) throw StateError('encode failed');
    await save?.call();
    outputAssetIds.add('out-$assetId');
    if (_cancelled) return; // as the real tasks end
    yield const TaskSucceeded();
  }

  @override
  Future<void> cancel() async => _cancelled = true;
  @override
  Future<void> cleanup() async {}
}

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data' show Endian;
import 'dart:ui' as ui;

import 'package:drift/native.dart';
import 'package:ffmpeg_kit_flutter_new_min/abstract_session.dart';
import 'package:ffmpeg_kit_flutter_new_min/src/ffmpeg_kit_factory.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/batch_cursor.dart';
import 'package:hayn/core/isolates/heavy_work.dart';
import 'package:hayn/core/isolates/media_task.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/core/storage/app_temp_cleanup.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:hayn/features/animated/data/still_frame_source.dart';
import 'package:hayn/features/animated/presentation/animation_comparison_player.dart';
import 'package:hayn/features/audio/data/music_removal_task.dart';
import 'package:hayn/features/audio/data/native_music_remover.dart';
import 'package:hayn/features/audio/presentation/separate_audio_screen.dart';
import 'package:hayn/features/image_ops/data/image_compress_task.dart';
import 'package:hayn/features/image_ops/data/image_crop_task.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/image_upscale_task.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/data/native_in_place_editor.dart';
import 'package:hayn/features/image_ops/data/original_replacement.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/image_ops/domain/image_format_policy.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/features/tasks/presentation/task_detail_screen.dart';
import 'package:hayn/features/tasks/presentation/tasks_screen.dart';
import 'package:hayn/features/tasks/presentation/widgets/tasks_tab_icon.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:hayn/features/video_ops/data/frame_times.dart';
import 'package:hayn/features/video_ops/data/video_edit_task.dart';
import 'package:hayn/src/rust/api/avif_sequence.dart' show AvifSequenceProgress;
import 'package:hayn/src/rust/api/codec.dart' show CodecFormat;
import 'package:hayn/src/rust/api/video.dart';
import 'package:hayn/src/rust/frb_generated.dart';
import 'package:image/image.dart' as img;
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Failing (RED) tests for pre-existing / incomplete-fix Flutter/Dart defects
// documented in `docs/37-DEV-AUDIT-REVIEW.md` (18 tests).
//
// True `57c0385 (GREEN) -> HEAD (RED)` regressions (`REV-02a`, `REV-08`,
// `REV-17b`) live separately in `test/dev_audit_regressions_test.dart`.

final Uint8List _tinyPng = Uint8List.fromList(
  img.encodePng(img.Image(width: 8, height: 6)),
);

final Uint8List _noisyJpeg = () {
  final random = Random(11);
  final image = img.Image(width: 48, height: 32);
  for (final p in image) {
    p.setRgb(random.nextInt(256), random.nextInt(256), random.nextInt(256));
  }
  return Uint8List.fromList(img.encodeJpg(image, quality: 100));
}();

class _AuditDarkLib extends Fake implements DarkLibApi {
  Facts Function(List<int> bytes)? onInspect;
  Future<Int64List?> Function(String path)? onFrameTimes;
  VideoFacts Function(String path)? onVideoFacts;
  Future<void> Function(List<String> framePaths, String outPath)? onMuxWebp;
  Stream<AvifSequenceProgress> Function(String colorIvf, String alphaIvf)?
  onEncodeAvif;
  int videoEditCancelCalls = 0;
  int transcodeCalls = 0;
  void Function(String job)? onVideoEditCancel;

  @override
  Future<Facts> crateApiInspectInspectImage({required List<int> bytes}) async =>
      onInspect?.call(bytes) ??
      const Facts(
        transfer: Transfer.noHdrSignal,
        gainMap: Presence.absent,
        alpha: Presence.absent,
        width: 8,
        height: 6,
        orientation: 1,
        bitDepth: 8,
      );

  @override
  Future<bool> crateApiMetadataHasMotionVideo({
    required List<int> bytes,
  }) async => false;

  @override
  Future<Int64List?> crateApiVideoVideoFrameTimes({required String path}) =>
      onFrameTimes?.call(path) ??
      Future.value(Int64List.fromList([0, 33333, 66667]));

  @override
  Future<VideoFacts> crateApiVideoVideoFacts({required String path}) async =>
      onVideoFacts?.call(path) ??
      VideoFacts(
        fragmented: false,
        durationUs: 1000000,
        width: 64,
        height: 64,
        rotation: 0,
        codec: 'hvc1',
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

  @override
  Future<Transcoded> crateApiCodecTranscode({
    required List<int> bytes,
    required CodecFormat format,
    required int quality,
    required int maxEdge,
    required bool keepMetadata,
    required int bitDepth,
  }) async {
    transcodeCalls++;
    return Transcoded(
      bytes: Uint8List.fromList([
        0x52, 0x49, 0x46, 0x46, // RIFF
        0x04, 0x00, 0x00, 0x00,
        0x57, 0x45, 0x42, 0x50, // WEBP
      ]),
      hdr: HdrOutcome.none,
      dropped: const [],
    );
  }

  @override
  void crateApiVideoVideoEditCancel({required String job}) {
    videoEditCancelCalls++;
    onVideoEditCancel?.call(job);
  }

  @override
  Future<void> crateApiAnimationMuxPhotoWebp({
    required List<String> framePaths,
    required List<int> delaysMs,
    required int loopCount,
    required String outPath,
  }) async {
    if (onMuxWebp != null) {
      await onMuxWebp!(framePaths, outPath);
    } else {
      await File(outPath).writeAsBytes([1, 2, 3]);
    }
  }

  @override
  Stream<AvifSequenceProgress> crateApiAvifSequenceEncodeAvifSequence({
    required List<String> frames,
    required int width,
    required int height,
    required List<int> delaysMs,
    required int speed,
    required int threads,
    required int minQuantizer,
    required int maxQuantizer,
    required String colorIvf,
    required String alphaIvf,
  }) =>
      onEncodeAvif?.call(colorIvf, alphaIvf) ??
      Stream.value(
        const AvifSequenceProgress(done: 1, total: 1, finished: true),
      );
}

class _FakeAsset extends AssetEntity {
  _FakeAsset({
    required super.id,
    super.typeInt = 1,
    super.width = 48,
    super.height = 32,
  });

  @override
  Future<Uint8List?> thumbnailDataWithSize(
    ThumbnailSize size, {
    ThumbnailFormat format = ThumbnailFormat.jpeg,
    int quality = 95,
    PMProgressHandler? progressHandler,
    int frame = 0,
    PMCancelToken? cancelToken,
  }) async => _tinyPng;

  @override
  Future<Uint8List?> get originBytes async => _noisyJpeg;
}

class _PausedBatchTask extends MediaTask with BatchCursor {
  _PausedBatchTask({required this.id, this.onCancelCompleter});

  @override
  final String id;
  final Completer<void>? onCancelCompleter;
  final started = Completer<void>();
  StreamController<TaskEvent>? _controller;

  @override
  TaskType get type => TaskType.compress;
  @override
  List<String> get batchIds => const ['a', 'b', 'c'];
  @override
  String get journalKind => 'audit_pause';
  @override
  Map<String, Object?> toJournal() => cursorJournal();

  @override
  void requestPause() {
    super.requestPause();
    final c = _controller;
    if (c != null && !c.isClosed) c.add(const TaskPaused());
  }

  @override
  Stream<TaskEvent> run() {
    final controller = _controller = StreamController<TaskEvent>();
    controller.onListen = () {
      controller.add(const TaskProgress(progress: 0.1, phase: '0/3'));
      if (!started.isCompleted) started.complete();
    };
    controller.onCancel = () async {
      await onCancelCompleter?.future;
    };
    return controller.stream;
  }

  @override
  Future<void> cancel() async {}
  @override
  Future<void> cleanup() async {}
}

class _FixedRunner extends TaskRunner {
  _FixedRunner(this._initial);
  final List<TaskState> _initial;

  @override
  List<TaskState> build() => _initial;
}

class _FrameInfo implements ui.FrameInfo {
  _FrameInfo(this.image);
  @override
  final ui.Image image;
  @override
  Duration get duration => const Duration(milliseconds: 100);
}

class _Codec implements ui.Codec {
  _Codec({
    required this.frameAt,
    this.repetitionCount = 0,
    this.holdIndex,
    this.hold,
  });

  final Future<ui.FrameInfo> Function(int index) frameAt;
  final int? holdIndex;
  final Completer<void>? hold;
  int _next = 0;

  @override
  int get frameCount => 4;
  @override
  final int repetitionCount;

  @override
  Future<ui.FrameInfo> getNextFrame() async {
    final idx = _next++;
    if (holdIndex == idx && hold != null) {
      await hold!.future;
    }
    return frameAt(idx);
  }

  @override
  void dispose() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const photos = MethodChannel('com.fluttercandies/photo_manager');
  const sizes = MethodChannel('hayn/media_size');
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  const metadata = MethodChannel('hayn/metadata');
  const ffmpeg = MethodChannel('flutter.arthenica.com/ffmpeg_kit');
  const ffmpegEvents = MethodChannel('flutter.arthenica.com/ffmpeg_kit_event');
  const musicChannel = MethodChannel('hayn/music_removal');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  final api = _AuditDarkLib();
  late Directory tempDir;

  setUpAll(() async {
    DarkLib.initMock(api: api);
    await DarkLibCore.ensureReady();
    tempDir = await Directory.systemTemp.createTemp('hayn-dev-audit-');
  });

  tearDownAll(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  setUp(() {
    api
      ..onInspect = null
      ..onFrameTimes = null
      ..onVideoFacts = null
      ..onMuxWebp = null
      ..onEncodeAvif = null
      ..videoEditCancelCalls = 0
      ..transcodeCalls = 0
      ..onVideoEditCancel = null;
    HeavyWork.instance = HeavyWork(memory: () async => null);
    SharedPreferences.setMockInitialValues({});
    AppTempCleanup.setTempDirProviderForTest(() async => tempDir);
    messenger.setMockMethodCallHandler(paths, (_) async => tempDir.path);
    messenger.setMockMethodCallHandler(sizes, (call) async {
      if (call.method == 'freeBytes') return 1 << 40;
      if (call.method == 'getSizes') {
        final ids = (call.arguments as Map)['ids'] as List<Object?>;
        return {for (final id in ids) '$id': _noisyJpeg.length};
      }
      return null;
    });
  });

  tearDown(() {
    NativeImageEncoder.onAndroid = false;
    AppTempCleanup.setTempDirProviderForTest(null);
    messenger.setMockMethodCallHandler(photos, null);
    messenger.setMockMethodCallHandler(sizes, null);
    messenger.setMockMethodCallHandler(paths, null);
    messenger.setMockMethodCallHandler(metadata, null);
    messenger.setMockMethodCallHandler(ffmpeg, null);
    messenger.setMockMethodCallHandler(ffmpegEvents, null);
    messenger.setMockMethodCallHandler(musicChannel, null);
  });

  test(
    'REV-01 (G1): unknown-size WebP crop must be refused by HeavyWork instead of entering transcode',
    () async {
      // 1 GiB budget: admits buggy giant HEIC estimate (~512 MiB) but must
      // reject full-path WebP estimate (~5.25 GiB on plannedPixels).
      HeavyWork.instance = HeavyWork(
        memory: () async => const DeviceMemory(available: 1 << 30, reserve: 0),
      );
      const caps = FormatCapabilities(
        supportsHeic: true,
        supportsHeif: false,
        supportsWebp: true,
        heicTenBit: true,
      );
      // 16-byte JPEG-sniffed stub whose header dimensions cannot be parsed.
      final jpegStub = Uint8List(16)
        ..[0] = 0xFF
        ..[1] = 0xD8
        ..[2] = 0xFF
        ..[3] = 0xE0;
      api.onInspect = (bytes) => bytes.length == 16
          ? const Facts(
              transfer: Transfer.noHdrSignal,
              gainMap: Presence.absent,
              alpha: Presence.absent,
              width: 0,
              height: 0,
              orientation: 1,
              bitDepth: 8,
            )
          : const Facts(
              transfer: Transfer.noHdrSignal,
              gainMap: Presence.absent,
              alpha: Presence.absent,
              width: 8,
              height: 6,
              orientation: 1,
              bitDepth: 8,
            );
      messenger.setMockMethodCallHandler(metadata, (call) async {
        if (call.method == 'cropImage') return _tinyPng;
        return null;
      });

      await expectLater(
        ImageCropTask.crop(
          jpegStub,
          rotationQuarters: 0,
          flipH: false,
          flipV: false,
          cropFraction: const Rect.fromLTWH(0, 0, 1, 1),
          format: DefaultFormat.webp,
          quality: 80,
          keepMetadata: false,
          caps: caps,
        ),
        throwsA(isA<InsufficientMemory>()),
      );
      expect(api.transcodeCalls, 0);
    },
  );

  test(
    'REV-02b (G1): SourceInspector must not hang on a cyclic TIFF IFD',
    () async {
      // Build a real 1x1 TIFF using package:image so TiffImage.isValid == true,
      // then patch its first IFD's next_ifd_offset back to firstIfdOffset (cycle!).
      final cyclicTiff = Uint8List.fromList(
        img.encodeTiff(img.Image(width: 1, height: 1)),
      );
      final bd = ByteData.sublistView(cyclicTiff);
      final littleEndian = cyclicTiff[0] == 0x49;
      final endian = littleEndian ? Endian.little : Endian.big;
      final ifdOffset = bd.getUint32(4, endian);
      final entryCount = bd.getUint16(ifdOffset, endian);
      final nextIfdField = ifdOffset + 2 + entryCount * 12;
      bd.setUint32(nextIfdField, ifdOffset, endian);
      final done = Completer<void>();
      final receive = ReceivePort();
      final exit = ReceivePort();
      final isolate = await Isolate.spawn(_inspectInIsolate, (
        cyclicTiff,
        receive.sendPort,
      ), onExit: exit.sendPort);
      receive.listen((_) {
        if (!done.isCompleted) done.complete();
      });
      var timedOut = false;
      try {
        await done.future.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        timedOut = true;
        isolate.kill(priority: Isolate.immediate);
      } finally {
        receive.close();
        exit.close();
      }
      expect(timedOut, isFalse, reason: 'cyclic TIFF hung SourceInspector');
    },
  );

  test(
    'REV-27: overflowed dimensions in SourceFacts must still route WebP to HEIC via giant policy',
    () {
      const caps = FormatCapabilities(
        supportsHeic: true,
        supportsHeif: false,
        supportsWebp: true,
        heicTenBit: true,
      );
      const facts = SourceFacts(
        alpha: false,
        directHdr: false,
        gainMap: false,
        width: 0xFFFFFFFF,
        height: 0xFFFFFFFF,
      );
      final resolved = ImageFormatPolicy.resolve(
        choice: DefaultFormat.webp,
        hasAlpha: facts.alpha,
        caps: caps,
        giant: facts.giant,
      );
      expect(resolved.format, DefaultFormat.heic);
    },
  );

  test(
    'REV-12 (G2): 10-bit direct HDR HEIC to 10-bit HEIC must be refused before fullFrame redraw under 200 MiB',
    () async {
      NativeImageEncoder.onAndroid = false;
      // 200 MiB budget: admits buggy 1 B/px (~69 MiB) estimate, cannot fit
      // 48 MP 16-bit full-frame redraw (768 MiB).
      HeavyWork.instance = HeavyWork(
        memory: () async =>
            const DeviceMemory(available: 200 << 20, reserve: 0),
      );
      final heicStub = Uint8List.fromList([
        0, 0, 0, 20, // box size
        0x66, 0x74, 0x79, 0x70, // ftyp
        0x68, 0x65, 0x69, 0x63, // heic
        0, 0, 0, 0, // minor version
        0x6d, 0x69, 0x66, 0x31, // mif1
      ]);
      var encodeCalled = false;
      var fullFrameRequested = false;
      messenger.setMockMethodCallHandler(metadata, (call) async {
        if (call.method == 'bakeUpright') return _tinyPng;
        if (call.method == 'encodeImage') {
          encodeCalled = true;
          fullFrameRequested = (call.arguments as Map?)?['fullFrame'] != false;
          return _tinyPng;
        }
        return null;
      });

      ImageEncodingFailure? failure;
      try {
        await ImageEncoder.encode(
          source: heicStub,
          target: DefaultFormat.heic,
          quality: 85,
          facts: const SourceFacts(
            alpha: false,
            directHdr: true,
            gainMap: false,
            width: 8000,
            height: 6000,
            bitDepth: 10,
          ),
          keepMetadata: true,
          bitDepth: 10,
        );
      } on ImageEncodingFailure catch (e) {
        failure = e;
      }
      expect(
        encodeCalled && fullFrameRequested,
        isFalse,
        reason:
            'fullFrame 16-bit redraw started under a 200 MiB budget without 16 B/px reservation',
      );
      expect(failure, isNotNull);
    },
  );

  test(
    'REV-03 (T1): fromTables(allowHdr: false) must defer on transfer=0 non-hvc1 and Dolby Vision',
    () async {
      api.onVideoFacts = (_) => VideoFacts(
        fragmented: false,
        durationUs: 1000000,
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
        transfer: 0,
        dolbyVision: false,
        tenBit: false,
        losslessEdit: true,
        losslessTooLong: false,
      );
      expect(
        await VideoFrameTimes.fromTables('/v.mp4', allowHdr: false),
        isNull,
        reason: 'transfer=0 on avc1 must defer to FFprobe',
      );

      api.onVideoFacts = (_) => VideoFacts(
        fragmented: false,
        durationUs: 1000000,
        width: 64,
        height: 64,
        rotation: 0,
        codec: 'hvc1',
        tracks: 1,
        hasAudio: false,
        cropStep: 2,
        frameUs: 33333,
        fps: 30,
        videoBitrate: BigInt.zero,
        audioBitrate: BigInt.zero,
        transfer: 0,
        dolbyVision: true,
        tenBit: true,
        losslessEdit: true,
        losslessTooLong: false,
      );
      Object? outcome;
      try {
        outcome = await VideoFrameTimes.fromTables('/v.mp4', allowHdr: false);
      } on UnsupportedError {
        outcome = null;
      }
      expect(
        outcome,
        isNull,
        reason: 'Dolby Vision must not pass as SDR still-frame source',
      );
    },
  );

  test(
    'REV-05 (T1): StillFrameSource.close waits for in-flight indexVideo before returning',
    () async {
      final clip = File('${tempDir.path}/rev05.mp4')..writeAsBytesSync([0]);
      messenger.setMockMethodCallHandler(photos, (call) async {
        if (call.method == 'getFullFile') return clip.path;
        return null;
      });
      final hold = Completer<Int64List?>();
      addTearDown(() {
        if (!hold.isCompleted) hold.complete(Int64List.fromList([0]));
      });
      api.onFrameTimes = (_) => hold.future;

      final source = await StillFrameSource.open(
        _FakeAsset(id: 'v1', typeInt: 2, width: 64, height: 64),
        deferVideoIndex: true,
      );
      final indexing = source.indexVideo();
      await Future<void>.delayed(Duration.zero);

      var closed = false;
      final closing = source.close().then((_) => closed = true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final closedEarly = closed;

      hold.complete(Int64List.fromList([0, 33333]));
      await Future.wait([indexing, closing]);
      expect(
        closedEarly,
        isFalse,
        reason: 'close() must wait for active indexVideo() before releasing',
      );
    },
  );

  test(
    'REV-14 (C1): TaskRunner.cancel before registration must end cancelled, not failed',
    () async {
      final fetchStarted = Completer<void>();
      final fetchRelease = Completer<void>();
      addTearDown(() {
        if (!fetchRelease.isCompleted) fetchRelease.complete();
      });
      messenger.setMockMethodCallHandler(photos, (call) async {
        if (call.method == 'fetchEntityProperties') {
          if (!fetchStarted.isCompleted) fetchStarted.complete();
          await fetchRelease.future;
          return {'id': 'v', 'type': 2, 'width': 64, 'height': 64};
        }
        return null;
      });
      api.onVideoEditCancel = (_) =>
          throw StateError('flutter_rust_bridge has not been initialized');

      final container = ProviderContainer(
        overrides: [
          mediaIndexDatabaseProvider.overrideWithValue(
            MediaIndexDatabase(NativeDatabase.memory()),
          ),
        ],
      );
      addTearDown(container.dispose);

      final task = VideoEditTask(
        assetId: 'v',
        trim: (start: Duration.zero, end: const Duration(seconds: 2)),
      );
      final runner = container.read(taskRunnerProvider.notifier);
      await runner.enqueue(task);
      await fetchStarted.future.timeout(const Duration(seconds: 5));

      final cancelling = runner.cancel(task.id);
      fetchRelease.complete();
      await cancelling;

      final state = container
          .read(taskRunnerProvider)
          .where((t) => t.task.id == task.id)
          .first;
      expect(
        state.status,
        TaskStatus.cancelled,
        reason: 'error=${state.error}',
      );
      expect(state.error, isNull);
    },
  );

  test(
    'REV-15 (C3): stillFrameTimes cancel must not emit unhandled error if getReturnCode throws',
    () async {
      var nextId = 900;
      messenger.setMockMethodCallHandler(ffmpegEvents, (_) async => null);
      messenger.setMockMethodCallHandler(ffmpeg, (call) async {
        switch (call.method) {
          case 'ffprobeSession':
            return {'sessionId': ++nextId, 'createTime': 0};
          case 'abstractSessionGetReturnCode':
            throw PlatformException(code: 'broken');
          case 'getPlatform' || 'getArch':
            return 'test';
          case 'isLTSBuild':
            return false;
          case 'getExternalLibraries':
            return <String>[];
          default:
            return null;
        }
      });

      final unhandled = <Object>[];
      final done = Completer<void>();
      runZonedGuarded(() async {
        try {
          FfmpegRun? run;
          final timesFuture = FfmpegRunner.stillFrameTimes(
            '/v.mp4',
            onStarted: (r) => run = r,
          ).then<Object>((v) => v, onError: (Object e) => e);
          await Future<void>.delayed(const Duration(milliseconds: 10));
          final cancelFuture = run!.cancel();
          final cb = FFmpegKitFactory.getFFprobeSessionCompleteCallback(
            nextId,
          )!;
          cb(
            AbstractSession.createFFprobeSessionFromMap({
              'sessionId': nextId,
              'command': '-probe',
            }),
          );
          try {
            await cancelFuture;
          } catch (_) {}
          await timesFuture;
          await Future<void>.delayed(const Duration(milliseconds: 60));
        } finally {
          if (!done.isCompleted) done.complete();
        }
      }, (error, _) => unhandled.add(error));
      await done.future.timeout(const Duration(seconds: 5));
      expect(unhandled, isEmpty);
    },
  );

  test(
    'REV-07 (M2): PhotoAnimationTask.cancel must cancel active encodeAvifSequence stream immediately',
    () async {
      final encodeStarted = Completer<void>();
      final encodeRelease = Completer<void>();
      addTearDown(() {
        if (!encodeRelease.isCompleted) encodeRelease.complete();
      });
      var streamCancelled = false;
      final origFile = File('${tempDir.path}/rev07.png')
        ..writeAsBytesSync(_tinyPng);
      messenger.setMockMethodCallHandler(photos, (call) async {
        final id = (call.arguments as Map?)?['id'];
        if (call.method == 'fetchEntityProperties') {
          return {'id': id, 'type': 1, 'width': 8, 'height': 6};
        }
        if (call.method == 'getFullFile') return origFile.path;
        if (call.method == 'getTitleAsync') return '$id.png';
        if (call.method == 'systemVersion') return '35';
        if (call.method == 'getOriginBytes') return _tinyPng;
        return null;
      });
      messenger.setMockMethodCallHandler(metadata, (call) async {
        if (call.method == 'bakeUpright') return _tinyPng;
        return null;
      });
      api.onEncodeAvif = (colorIvf, alphaIvf) {
        final controller = StreamController<AvifSequenceProgress>();
        controller.onListen = () {
          controller.add(
            const AvifSequenceProgress(done: 1, total: 4, finished: false),
          );
          if (!encodeStarted.isCompleted) encodeStarted.complete();
          encodeRelease.future.then((_) {
            if (!controller.isClosed) controller.close();
          });
        };
        controller.onCancel = () {
          streamCancelled = true;
        };
        return controller.stream;
      };

      final container = ProviderContainer(
        overrides: [
          mediaIndexDatabaseProvider.overrideWithValue(
            MediaIndexDatabase(NativeDatabase.memory()),
          ),
        ],
      );
      addTearDown(container.dispose);

      final task = PhotoAnimationTask(
        PhotoAnimation(
          frames: const [PhotoFrame('p1'), PhotoFrame('p2')],
          format: PhotoFormat.avif,
          width: 8,
          height: 6,
        ),
      );
      await container.read(taskRunnerProvider.notifier).enqueue(task);
      await encodeStarted.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          final st = container.read(taskRunnerProvider).firstOrNull;
          fail(
            'encodeAvifSequence never started (status=${st?.status}, error=${st?.error})',
          );
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final cancelling = container
          .read(taskRunnerProvider.notifier)
          .cancel(task.id);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final cancelledPromptly = streamCancelled;
      encodeRelease.complete();
      await cancelling.timeout(const Duration(seconds: 5));
      expect(
        cancelledPromptly,
        isTrue,
        reason:
            'PhotoAnimationTask.cancel() did not cancel the active encodeAvifSequence stream',
      );
    },
  );

  test(
    'retrying an animated AVIF keeps the smaller-file setting (ANIM-20)',
    () {
      for (final small in [0, 1, 2]) {
        for (final task in [
          PhotoAnimationTask.recompress(
            sourceAssetId: 'a',
            format: PhotoFormat.avif,
            maxEdge: null,
            quality: 75,
            smallAvif: small,
          ),
          PhotoAnimationTask(
            PhotoAnimation(frames: const [PhotoFrame('a'), PhotoFrame('b')]),
            smallAvif: small,
          ),
        ]) {
          expect((task.retryTask()! as PhotoAnimationTask).smallAvif, small);
        }
      }
    },
  );

  testWidgets(
    'REV-13 (B1): finite stream comparison shows final frame when last decode ends past loop',
    (tester) async {
      final hold = Completer<void>();
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      final images = <ui.Image>[];
      Future<ui.Image> makeImage() async {
        final recorder = ui.PictureRecorder();
        ui.Canvas(recorder).drawRect(
          const Rect.fromLTWH(0, 0, 16, 16),
          ui.Paint()..color = const Color(0xFFFF0000),
        );
        final pic = recorder.endRecording();
        final imgOut = await pic.toImage(16, 16);
        pic.dispose();
        images.add(imgOut);
        return imgOut;
      }

      var openCount = 0;
      final player = (await tester.runAsync(
        () => AnimationComparisonPlayer.prepare(
          Uint8List(0),
          Uint8List(0),
          room: () async => 1,
          open: (_, {maxEdge}) async {
            final isPlay = openCount++ >= 2;
            return _Codec(
              repetitionCount: 0,
              holdIndex: isPlay ? 1 : null,
              hold: isPlay ? hold : null,
              frameAt: (_) async => _FrameInfo(await makeImage()),
            );
          },
        ),
      ))!;
      addTearDown(player.dispose);

      expect(player.frames, ComparisonFrames.stream);
      player.play(const TestVSync());
      await tester.pump(const Duration(milliseconds: 50));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      // Reach frame 1 so _load(1) starts and blocks on `hold` (_decoding == 1).
      await tester.pump(const Duration(milliseconds: 110));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      // Advance past total duration (400ms) while frame 1 is still held.
      await tester.pump(const Duration(milliseconds: 400));
      hold.complete();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 20));
      expect(player.index, 3);
    },
  );

  test(
    'REV-19: declining iOS deleteAssets must prompt only once (not twice in finally + cleanup)',
    () async {
      api.onInspect = (_) => const Facts(
        transfer: Transfer.noHdrSignal,
        gainMap: Presence.absent,
        alpha: Presence.absent,
        width: 48,
        height: 32,
        orientation: 1,
        bitDepth: 8,
      );
      var deleteCalls = 0;
      final origFile = File('${tempDir.path}/rev19.jpg')
        ..writeAsBytesSync(_noisyJpeg);
      messenger.setMockMethodCallHandler(photos, (call) async {
        if (call.method == 'fetchEntityProperties') {
          return {'id': 'a', 'type': 1, 'width': 48, 'height': 32};
        }
        if (call.method == 'getTitleAsync') return 'a.jpg';
        if (call.method == 'systemVersion') return '35';
        if (call.method == 'getFullFile') return origFile.path;
        if (call.method == 'getOriginBytes') return _noisyJpeg;
        return null;
      });
      final replacement = OriginalReplacement(
        android: false,
        hasMotionVideo: (_) async => false,
        isLivePhoto: (_) async => false,
        uprightSize: (_) async => (48, 32),
        carryDate: (_, target) async => target,
        replaceWithCopy:
            ({
              required assetId,
              required bytes,
              required filename,
              required keepLocation,
            }) async => const CopyReplacement(InPlaceStatus.ok, newId: 'new-a'),
        deleteAssets: (_) async {
          deleteCalls++;
          return InPlaceStatus.denied;
        },
      );

      final container = ProviderContainer(
        overrides: [
          mediaIndexDatabaseProvider.overrideWithValue(
            MediaIndexDatabase(NativeDatabase.memory()),
          ),
        ],
      );
      addTearDown(container.dispose);

      final task = ImageCompressTask(
        assetIds: const ['a'],
        format: DefaultFormat.jpeg,
        quality: 40,
        keepMetadata: true,
        replaceOriginal: true,
        replacement: replacement,
        encode: (_) async => EncodedImage(
          Uint8List.fromList(_noisyJpeg.sublist(0, _noisyJpeg.length ~/ 2)),
          DefaultFormat.jpeg,
        ),
      );
      await container.read(taskRunnerProvider.notifier).enqueue(task);
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        final st = container
            .read(taskRunnerProvider)
            .where((t) => t.task.id == task.id)
            .first
            .status;
        if (st != TaskStatus.running && st != TaskStatus.pending) break;
      }
      expect(deleteCalls, 1);
    },
  );

  for (final answer in ['denied', 'ok']) {
    test(
      'REV-19: an upscale asks to delete once when the answer is $answer',
      () async {
        api.onInspect = (_) => const Facts(
          transfer: Transfer.noHdrSignal,
          gainMap: Presence.absent,
          alpha: Presence.absent,
          width: 48,
          height: 32,
          orientation: 1,
          bitDepth: 8,
        );
        const metadata = MethodChannel('hayn/metadata');
        final origFile = File('${tempDir.path}/rev19u.jpg')
          ..writeAsBytesSync(_noisyJpeg);
        var deleteCalls = 0;
        messenger.setMockMethodCallHandler(
          photos,
          (call) async => switch (call.method) {
            'fetchEntityProperties' => {
              'id': 'a',
              'type': 1,
              'width': 48,
              'height': 32,
            },
            'getTitleAsync' => 'a.jpg',
            'systemVersion' => '35',
            'getFullFile' => origFile.path,
            'getOriginBytes' => _noisyJpeg,
            _ => null,
          },
        );
        messenger.setMockMethodCallHandler(metadata, (call) async {
          switch (call.method) {
            case 'replaceWithCopy':
              return {'status': 'ok', 'newId': 'new-a'};
            case 'deleteAssets':
              deleteCalls++;
              return answer;
            default:
              return null;
          }
        });
        addTearDown(() => messenger.setMockMethodCallHandler(metadata, null));

        final task = ImageUpscaleTask(
          sourceAssetId: 'a',
          replaceOriginal: true,
          precomputed: EncodedImage(_noisyJpeg, DefaultFormat.jpeg),
        );
        final events = await task.run().toList();
        await task.cleanup();
        expect(events.last, isA<TaskSucceeded>());
        expect(task.outputAssetIds, ['new-a']);
        expect(deleteCalls, 1);
      },
    );
  }

  // The photo was edited in another app while the compress screen was open: the
  // preview's result shows the old picture and must not take its place.
  for (final kind in ['compress', 'crop', 'upscale']) {
    for (final edited in [true, false]) {
      test('AUD-74: $kind ${edited ? 'drops' : 'uses'} the preview of '
          '${edited ? 'an edited' : 'the same'} photo', () async {
        api.onInspect = (_) => const Facts(
          transfer: Transfer.noHdrSignal,
          gainMap: Presence.absent,
          alpha: Presence.absent,
          width: 48,
          height: 32,
          orientation: 1,
          bitDepth: 8,
        );
        final file = File('${tempDir.path}/aud74.jpg')
          ..writeAsBytesSync(_noisyJpeg);
        messenger.setMockMethodCallHandler(
          photos,
          (call) async => switch (call.method) {
            'fetchEntityProperties' => {
              'id': 'a',
              'type': 1,
              'width': 48,
              'height': 32,
              'modifiedDt': edited ? 200 : 100,
            },
            'getTitleAsync' => 'a.jpg',
            'systemVersion' => '35',
            'getFullFile' => file.path,
            _ => null,
          },
        );
        const metadata = MethodChannel('hayn/metadata');
        final written = <Uint8List>[];
        messenger.setMockMethodCallHandler(metadata, (call) async {
          switch (call.method) {
            case 'inPlaceSupport':
              return {'ok': true, 'heic': true, 'reason': ''};
            case 'replaceWithCopy':
              written.add((call.arguments as Map)['bytes'] as Uint8List);
              return {'status': 'ok', 'newId': 'new-a'};
            case 'editAssetInPlace':
              written.add((call.arguments as Map)['bytes'] as Uint8List);
              return {'status': 'ok'};
            case 'deleteAssets':
              return 'ok';
            default:
              return null;
          }
        });
        addTearDown(() => messenger.setMockMethodCallHandler(metadata, null));

        final preview = EncodedImage(
          Uint8List.sublistView(_noisyJpeg, 0, _noisyJpeg.length - 1),
          DefaultFormat.jpeg,
        );
        final read = DateTime.fromMillisecondsSinceEpoch(100 * 1000);
        final task = switch (kind) {
          'compress' => ImageCompressTask(
            assetIds: const ['a'],
            format: DefaultFormat.jpeg,
            quality: 40,
            keepMetadata: true,
            replaceOriginal: true,
            precomputedId: 'a',
            precomputed: preview,
            previewModified: read,
            encode: (source) async => EncodedImage(
              Uint8List.sublistView(source, 0, source.length - 2),
              DefaultFormat.jpeg,
            ),
          ),
          'crop' => ImageCropTask(
            assetId: 'a',
            rotationQuarters: 0,
            flipH: false,
            flipV: false,
            cropFraction: const Rect.fromLTRB(0, 0, 1, 1),
            format: DefaultFormat.jpeg,
            replaceOriginal: true,
            precomputed: preview,
            previewModified: read,
          ),
          _ => ImageUpscaleTask(
            sourceAssetId: 'a',
            replaceOriginal: true,
            precomputed: preview,
            upscaledBytes: _noisyJpeg,
            previewModified: read,
          ),
        };
        Object? failure;
        try {
          await task.run().toList();
        } catch (e) {
          failure = e; // The host has no engine to make the result anew with.
        }
        if (edited) {
          expect(written, everyElement(isNot(equals(preview.bytes))));
          if (kind == 'compress') {
            expect(written.single.length, preview.bytes.length - 1);
          }
          if (kind == 'upscale') expect(failure, isNotNull);
        } else {
          expect(failure, isNull);
          expect(written.single, preview.bytes);
        }
        await task.cleanup();
      });
    }
  }

  test(
    'REV-20: cancelling a multi-photo replaceOriginal batch after photo 1 reports cancelled',
    () async {
      api.onInspect = (_) => const Facts(
        transfer: Transfer.noHdrSignal,
        gainMap: Presence.absent,
        alpha: Presence.absent,
        width: 48,
        height: 32,
        orientation: 1,
        bitDepth: 8,
      );
      final secondStarted = Completer<void>();
      final secondRelease = Completer<void>();
      addTearDown(() {
        if (!secondRelease.isCompleted) secondRelease.complete();
      });
      final origFile = File('${tempDir.path}/rev20.jpg')
        ..writeAsBytesSync(_noisyJpeg);
      messenger.setMockMethodCallHandler(photos, (call) async {
        final id = (call.arguments as Map?)?['id'];
        if (call.method == 'fetchEntityProperties') {
          return {'id': id, 'type': 1, 'width': 48, 'height': 32};
        }
        if (call.method == 'getTitleAsync') return '$id.jpg';
        if (call.method == 'systemVersion') return '35';
        if (call.method == 'getFullFile') return origFile.path;
        if (call.method == 'getOriginBytes') return _noisyJpeg;
        return null;
      });
      final replacement = OriginalReplacement(
        android: false,
        hasMotionVideo: (_) async => false,
        isLivePhoto: (_) async => false,
        uprightSize: (_) async => (48, 32),
        carryDate: (_, target) async => target,
        replaceWithCopy:
            ({
              required assetId,
              required bytes,
              required filename,
              required keepLocation,
            }) async =>
                CopyReplacement(InPlaceStatus.ok, newId: 'new-$assetId'),
        deleteAssets: (_) async => InPlaceStatus.ok,
      );
      var encodes = 0;
      final container = ProviderContainer(
        overrides: [
          mediaIndexDatabaseProvider.overrideWithValue(
            MediaIndexDatabase(NativeDatabase.memory()),
          ),
        ],
      );
      addTearDown(container.dispose);

      final task = ImageCompressTask(
        assetIds: const ['a', 'b', 'c'],
        format: DefaultFormat.jpeg,
        quality: 40,
        keepMetadata: true,
        replaceOriginal: true,
        replacement: replacement,
        encode: (_) async {
          encodes++;
          if (encodes == 2) {
            secondStarted.complete();
            await secondRelease.future;
          }
          return EncodedImage(
            Uint8List.fromList(_noisyJpeg.sublist(0, _noisyJpeg.length ~/ 2)),
            DefaultFormat.jpeg,
          );
        },
      );
      final runner = container.read(taskRunnerProvider.notifier);
      await runner.enqueue(task);
      await secondStarted.future.timeout(const Duration(seconds: 5));
      final cancelling = runner.cancel(task.id);
      secondRelease.complete();
      await cancelling;

      final state = container
          .read(taskRunnerProvider)
          .where((t) => t.task.id == task.id)
          .first;
      expect(
        state.status,
        TaskStatus.cancelled,
        reason: 'error=${state.error}',
      );
    },
  );

  test(
    'REV-21: cancelling a batch while _pause awaits subscription.cancel finishes cancelled',
    () async {
      final cancelGate = Completer<void>();
      addTearDown(() {
        if (!cancelGate.isCompleted) cancelGate.complete();
      });
      final task = _PausedBatchTask(id: 'rev21', onCancelCompleter: cancelGate);
      final container = ProviderContainer(
        overrides: [
          mediaIndexDatabaseProvider.overrideWithValue(
            MediaIndexDatabase(NativeDatabase.memory()),
          ),
        ],
      );
      addTearDown(container.dispose);
      final runner = container.read(taskRunnerProvider.notifier);
      await runner.enqueue(task);
      await task.started.future;

      runner.pause(task.id);
      await Future<void>.delayed(Duration.zero);
      final cancelling = runner.cancel(task.id);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      cancelGate.complete();
      await cancelling;

      final state = container
          .read(taskRunnerProvider)
          .where((t) => t.task.id == task.id)
          .first;
      expect(
        state.status,
        TaskStatus.cancelled,
        reason: 'error=${state.error}',
      );
    },
  );

  testWidgets(
    'REV-22a: TaskDetailScreen shows no dead Remove button for a paused batch',
    (tester) async {
      final task = _PausedBatchTask(id: 'rev22a');
      final pausedState = TaskState(
        task: task,
        status: TaskStatus.paused,
        enqueuedAt: DateTime(2026, 12, 20),
        progress: const TaskProgress(progress: 0, phase: '0/3'),
        startedAt: DateTime(2026, 12, 20),
        pauseReason: PauseReason.noSpace,
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            taskRunnerProvider.overrideWith(() => _FixedRunner([pausedState])),
          ],
          child: MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const TaskDetailScreen(taskId: 'rev22a'),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Remove'), findsNothing);
      expect(find.text('Resume'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
      expect(find.text('Paused: not enough space'), findsOneWidget);
    },
  );

  for (final (status, shown, hidden) in [
    (TaskStatus.running, ['Pause', 'Cancel'], ['Resume', 'Retry', 'Remove']),
    (TaskStatus.failed, ['Retry', 'Remove'], ['Resume', 'Pause', 'Cancel']),
    (TaskStatus.cancelled, ['Retry', 'Remove'], ['Resume', 'Pause', 'Cancel']),
    (TaskStatus.completed, ['Remove'], ['Resume', 'Pause', 'Cancel', 'Retry']),
  ]) {
    testWidgets('REV-22a: a ${status.name} batch has its card actions', (
      tester,
    ) async {
      final task = ImageCompressTask(
        id: 'rev22a-${status.name}',
        assetIds: const ['a', 'b'],
        format: DefaultFormat.jpeg,
        quality: 80,
        keepMetadata: true,
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            taskRunnerProvider.overrideWith(
              () => _FixedRunner([
                TaskState(
                  task: task,
                  status: status,
                  enqueuedAt: DateTime(2026, 12, 20),
                ),
              ]),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: TaskDetailScreen(taskId: task.id),
          ),
        ),
      );
      await tester.pump();
      for (final label in shown) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
      for (final label in hidden) {
        expect(find.text(label), findsNothing, reason: label);
      }
    });
  }

  testWidgets('REV-22b: TasksTabIcon indicates a paused batch', (tester) async {
    final task = _PausedBatchTask(id: 'rev22b');
    final pausedState = TaskState(
      task: task,
      status: TaskStatus.paused,
      enqueuedAt: DateTime(2026, 12, 20),
      progress: const TaskProgress(progress: 0.3, phase: '1/3'),
      startedAt: DateTime(2026, 12, 20),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          taskRunnerProvider.overrideWith(() => _FixedRunner([pausedState])),
        ],
        child: MaterialApp(
          theme: AppTheme.light,
          home: const Scaffold(
            body: TasksTabIcon(icon: Icons.list_rounded, color: Colors.grey),
          ),
        ),
      ),
    );
    await tester.pump();
    final icon = tester.widget<Icon>(find.byIcon(Icons.list_rounded));
    final hasBadge = find.text('1').evaluate().isNotEmpty;
    expect(hasBadge || icon.color != Colors.grey, isTrue);
  });

  testWidgets(
    'REV-22c: 1-photo ImageCompressTask shows no Pause button in TasksScreen',
    (tester) async {
      final task = ImageCompressTask(
        id: 'rev22c',
        assetIds: const ['single'],
        format: DefaultFormat.jpeg,
        quality: 75,
        keepMetadata: true,
      );
      final runningState = TaskState(
        task: task,
        status: TaskStatus.running,
        enqueuedAt: DateTime(2026, 12, 20),
        progress: const TaskProgress(progress: 0.4, phase: '0/1'),
        startedAt: DateTime(2026, 12, 20),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            taskRunnerProvider.overrideWith(() => _FixedRunner([runningState])),
          ],
          child: MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const TasksScreen(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Pause'), findsNothing);
    },
  );

  testWidgets(
    'REV-25: SeparateAudioScreen.dispose must not delete temp audio while native engine is active',
    (tester) async {
      final audioFile = File('${tempDir.path}/hayn_audio_rev25.m4a')
        ..writeAsBytesSync([1, 2, 3, 4]);
      final started = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      messenger.setMockMethodCallHandler(musicChannel, (call) async {
        if (call.method == 'capabilities') {
          return {
            'available': true,
            'model': 'test',
            'accelerator': 'test',
            'sampleRate': 44100,
            'chunkSamples': 130560,
            'hopSamples': 65536,
          };
        }
        if (call.method == 'process') {
          started.complete();
          await release.future;
          throw PlatformException(code: 'cancelled', message: 'cancelled');
        }
        return null;
      });

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: SeparateAudioScreen(
              audioFile: PickedAudioFile(
                path: audioFile.path,
                name: 'rev25.m4a',
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final startBtn = find.byIcon(Icons.music_off_rounded);
      await tester.tap(startBtn);
      await tester.pump();
      for (var i = 0; i < 20 && !started.isCompleted; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(
        started.isCompleted,
        isTrue,
        reason: 'native process never started',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      for (var i = 0; i < 5 && audioFile.existsSync(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      final existsWhileRunning = audioFile.existsSync();
      release.complete();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      expect(
        existsWhileRunning,
        isTrue,
        reason: 'dispose deleted picked audio while process was still running',
      );
      for (var i = 0; i < 50 && audioFile.existsSync(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(
        audioFile.existsSync(),
        isFalse,
        reason: 'the picked audio stayed after the engine closed it',
      );
    },
  );

  test(
    'REV-28b: MusicRemovalTask cancelled during saveVideo records saved id and irreversibleDone',
    () async {
      final saveStarted = Completer<void>();
      final saveRelease = Completer<void>();
      addTearDown(() {
        if (!saveRelease.isCompleted) saveRelease.complete();
      });
      var nextId = 800;
      Map? saveArgs;
      List<Object?>? muxArgs;
      final videoFile = File('${tempDir.path}/rev28.mp4')
        ..writeAsBytesSync([1, 2, 3, 4]);
      messenger.setMockMethodCallHandler(photos, (call) async {
        switch (call.method) {
          case 'fetchEntityProperties':
            return {
              'id': 'v28',
              'type': 2,
              'width': 64,
              'height': 64,
              'createDt': 1620208800,
            };
          case 'getLatLngAndroidQ' || 'getLatLng':
            return {'lat': 24.5, 'lng': 46.5};
          case 'getTitleAsync':
            return 'rev28.mp4';
          case 'getFullFile':
            return videoFile.path;
          case 'saveVideo':
            saveArgs = call.arguments as Map;
            saveStarted.complete();
            await saveRelease.future;
            return {'id': 'saved-v28', 'type': 2, 'width': 64, 'height': 64};
          default:
            return null;
        }
      });
      messenger.setMockMethodCallHandler(musicChannel, (call) async {
        if (call.method == 'process') {
          final outPath = (call.arguments as Map)['outputAudioPath'] as String;
          await File(outPath).writeAsBytes([1, 2, 3]);
          return {
            'outputPath': outPath,
            'sampleRate': 44100,
            'samples': 44100,
            'chunks': 1,
            'elapsedMs': 5,
            'accelerator': 'test',
          };
        }
        return null;
      });
      messenger.setMockMethodCallHandler(ffmpegEvents, (_) async => null);
      messenger.setMockMethodCallHandler(ffmpeg, (call) async {
        switch (call.method) {
          case 'ffmpegSession':
            final id = ++nextId;
            final args =
                (call.arguments as Map)['arguments'] as List<Object?>? ??
                const [];
            final outPath = args.isNotEmpty ? '${args.last}' : '';
            if (outPath.endsWith('.mp4')) muxArgs = args;
            scheduleMicrotask(() async {
              if (outPath.endsWith('.m4a') || outPath.endsWith('.mp4')) {
                await File(outPath).writeAsBytes([1, 2, 3]);
              }
              FFmpegKitFactory.getFFmpegSessionCompleteCallback(id)?.call(
                AbstractSession.createFFmpegSessionFromMap({
                  'sessionId': id,
                  'command': '-mux',
                }),
              );
            });
            return {'sessionId': id, 'createTime': 0};
          case 'abstractSessionGetReturnCode':
            return 0;
          case 'getPlatform' || 'getArch':
            return 'test';
          case 'isLTSBuild':
            return false;
          case 'getExternalLibraries':
            return <String>[];
          default:
            return null;
        }
      });

      final task = MusicRemovalTask(
        input: const MusicRemovalInput.video(assetId: 'v28'),
        saveToGallery: true,
      );
      final streamDone = task.run().toList();
      await saveStarted.future.timeout(const Duration(seconds: 5));
      await task.cancel();
      saveRelease.complete();
      await streamDone;
      await task.cleanup();

      expect(task.irreversibleDone, isTrue);
      expect(task.outputAssetIds, contains('saved-v28'));
      // The copy keeps the source's date (AUD-37): Android reads it from the
      // file, iOS from the save.
      expect(muxArgs, contains('creation_time=2021-05-05T10:00:00.000Z'));
      expect(saveArgs!['creationDate'], 1620208800000);
    },
  );
}

Future<void> _inspectInIsolate((Uint8List, SendPort) message) async {
  final (bytes, reply) = message;
  // The app's own inspection, in an isolate the test can kill if a header
  // reader loops; without DarkLib here, whatever Dart reads is exercised.
  try {
    await SourceInspector.inspect(bytes);
  } finally {
    reply.send(true);
  }
}

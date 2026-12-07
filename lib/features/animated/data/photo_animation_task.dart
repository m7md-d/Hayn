import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_avif_platform_interface/flutter_avif_platform_interface.dart'
    as avif;
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../core/darklib/darklib.dart';
import '../../../core/isolates/heavy_work.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
import '../../../src/rust/api/animation.dart';
import '../../image_ops/data/current_asset_bytes.dart';
import '../../image_ops/data/avif_codec.dart';
import 'photo_frame_render.dart';
import '../../image_ops/data/gallery_saver.dart';
import '../../image_ops/data/native_image_encoder.dart';
import '../../video_ops/data/ffmpeg_runner.dart';
import 'photo_animation.dart';
import 'image_sequence.dart';

enum PhotoExportStage { source, encode, verify, save }

class PhotoExportFailure implements Exception {
  const PhotoExportFailure(this.stage, [this.frame]);
  final PhotoExportStage stage;
  final int? frame;
}

class PhotoAnimationTask extends MediaTask {
  PhotoAnimationTask(PhotoAnimation plan)
    : _plan = plan,
      sourceAssetId = plan.frames.first.id,
      format = plan.format,
      maxEdge = null,
      _recompress = false,
      quality = plan.quality;

  PhotoAnimationTask.recompress({
    required this.sourceAssetId,
    required this.format,
    required this.maxEdge,
    required this.quality,
  }) : _recompress = true;

  final bool _recompress;
  PhotoAnimation? _plan;
  PhotoAnimation get plan => _plan!;
  final PhotoFormat format;
  final int? maxEdge;
  final int quality;
  @override
  final String id = 'photos-${DateTime.now().microsecondsSinceEpoch}';
  @override
  int get itemCount => _recompress ? 1 : plan.frames.length;
  @override
  final String sourceAssetId;
  @override
  TaskType get type => _recompress
      ? TaskType.compress
      : switch (format) {
          PhotoFormat.webp => TaskType.animatedWebp,
          PhotoFormat.avif => TaskType.animatedAvif,
          PhotoFormat.gif => TaskType.gifify,
        };
  Directory? _dir;
  final _ticket = HeavyWorkTicket();
  bool _cancelled = false;
  FfmpegRun? _run;

  @override
  Stream<TaskEvent> run() async* {
    if (!_recompress && itemCount < 2) {
      throw const PhotoExportFailure(PhotoExportStage.source);
    }
    yield const TaskProgress(progress: 0, phase: 'prepare');
    try {
      final dir = _dir = await (await getTemporaryDirectory()).createTemp(
        'photo-animation-',
      );
      final frames = _recompress ? await _readSourceSequence(dir) : <File>[];
      for (var i = 0; !_recompress && i < itemCount; i++) {
        if (_cancelled) return;
        final asset = await AssetEntity.fromId(plan.frames[i].id);
        if (asset == null || asset.type != AssetType.image) {
          throw PhotoExportFailure(PhotoExportStage.source, i + 1);
        }
        final frame = File('${dir.path}/$i.${_frameExtension(plan.format)}');
        await HeavyWork.instance.run(
          ticket: _ticket.child(),
          estimateBytes:
              asset.width * asset.height * 12 + plan.width * plan.height * 16,
          body: () async {
            final source = await CurrentAssetBytes.read(asset);
            if (_cancelled) throw HeavyWorkWithdrawn();
            if (source == null) {
              throw PhotoExportFailure(PhotoExportStage.source, i + 1);
            }
            final upright = await NativeImageEncoder.bakeUpright(
              source: source,
              keepMetadata: false,
              keepOriginalTime: false,
              toSdr: true,
              maxEdge:
                  (math.max(plan.width, plan.height) /
                          math.min(
                            plan.frames[i].framing.crop.width,
                            plan.frames[i].framing.crop.height,
                          ))
                      .ceil(),
              colours: BakeColours.srgb,
            );
            if (upright == null) {
              throw PhotoExportFailure(PhotoExportStage.source, i + 1);
            }
            final pixels = await renderPhotoFrame(
              upright,
              plan.frames[i],
              plan.width,
              plan.height,
              rawRgba: plan.format == PhotoFormat.avif,
            );
            await _writeFrame(frame, pixels);
          },
        );
        frames.add(frame);
        yield TaskProgress(
          progress: .7 * (i + 1) / itemCount,
          phase: 'process',
        );
      }
      if (_cancelled) return;
      final filename = '$id.${plan.format.name}';
      final output = File('${dir.path}/$filename');
      final result = await _encodeFrames(frames, dir, output);
      if (_cancelled) return;
      yield const TaskProgress(progress: .95, phase: 'save');
      if (_cancelled) return;
      final creationDate = DateTime.now();
      // PhotoKit identifies AVIF sequences as public.avis when passed Data
      // and rejects them (3302). Importing the .avif file stores it unchanged.
      final saved = Platform.isIOS && plan.format == PhotoFormat.avif
          ? await GallerySaver.saveImageFile(
              output,
              filename: filename,
              creationDate: creationDate,
            )
          : await GallerySaver.saveImage(
              result,
              filename: filename,
              creationDate: creationDate,
            );
      if (saved == null) throw const PhotoExportFailure(PhotoExportStage.save);
      outputAssetIds.add(saved.id);
      irreversibleDone = true;
      yield const TaskSucceeded();
    } on HeavyWorkWithdrawn {
      if (!_cancelled) rethrow;
    }
  }

  /// Uses the export encoder and verifier with the current settings, but
  /// keeps the result in memory and removes all temporary files.
  Future<Uint8List> preview(Uint8List source, ui.Size sourceSize) async {
    final dir = _dir = await (await getTemporaryDirectory()).createTemp(
      'photo-animation-',
    );
    try {
      final frames = await _prepareSequence(
        dir,
        sourceSize,
        () async => source,
      );
      if (_cancelled) throw HeavyWorkWithdrawn();
      return await _encodeFrames(
        frames,
        dir,
        File('${dir.path}/preview.${format.name}'),
      );
    } finally {
      await cleanup();
    }
  }

  Future<Uint8List> _encodeFrames(
    List<File> frames,
    Directory dir,
    File output,
  ) async {
    var frameBytes = 0;
    for (final f in frames) {
      frameBytes += await f.length();
    }
    // AVIF's existing plugin serializes RGBA frames as one protobuf; budget
    // the request, FFI copy and encoder alongside the frames before loading.
    return HeavyWork.instance.run(
      ticket: _ticket.child(),
      estimateBytes:
          frameBytes * (plan.format == PhotoFormat.avif ? 6 : 4) +
          plan.width * plan.height * 24,
      body: () => _assemble(frames, dir, output),
    );
  }

  Future<List<File>> _readSourceSequence(Directory dir) async {
    final entity = await AssetEntity.fromId(sourceAssetId);
    if (entity == null || entity.type != AssetType.image) {
      throw const PhotoExportFailure(PhotoExportStage.source);
    }
    return _prepareSequence(
      dir,
      entity.orientatedSize,
      () => CurrentAssetBytes.read(entity),
    );
  }

  Future<List<File>> _prepareSequence(
    Directory dir,
    ui.Size sourceSize,
    Future<Uint8List?> Function() read,
  ) async {
    final edge = maxEdge;
    if (edge != null && edge < 1) {
      throw const PhotoExportFailure(PhotoExportStage.source);
    }
    final outputSize = fitAnimationSize(sourceSize, edge);
    return HeavyWork.instance.run(
      ticket: _ticket.child(),
      estimateBytes:
          sourceSize.width.ceil() * sourceSize.height.ceil() * 16 +
          outputSize.width.round() * outputSize.height.round() * 24,
      body: () async {
        final source = await read();
        if (source == null || !isAnimationContainer(source)) {
          throw const PhotoExportFailure(PhotoExportStage.source);
        }
        await requireSdrSequence(source);
        final codec = await openImageSequence(source, maxEdge: maxEdge);
        try {
          if (codec.frameCount < 2) {
            throw const PhotoExportFailure(PhotoExportStage.source);
          }
          final timeline = <PhotoFrame>[];
          final files = <File>[];
          var width = 0;
          var height = 0;
          for (var index = 0; index < codec.frameCount; index++) {
            if (_cancelled) return files;
            final frame = await codec.getNextFrame();
            try {
              width = frame.image.width;
              height = frame.image.height;
              timeline.add(
                PhotoFrame(sourceAssetId, frame.duration.inMilliseconds),
              );
              final data = await frame.image.toByteData(
                format: format == PhotoFormat.avif
                    ? ui.ImageByteFormat.rawStraightRgba
                    : ui.ImageByteFormat.png,
              );
              if (data == null)
                throw const PhotoExportFailure(PhotoExportStage.encode);
              final file = File(
                '${dir.path}/$index.${_frameExtension(format)}',
              );
              await _writeFrame(
                file,
                data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
              );
              files.add(file);
            } finally {
              frame.image.dispose();
            }
          }
          _plan = PhotoAnimation(
            frames: timeline,
            format: format,
            width: width,
            height: height,
            repetitions: codec.repetitionCount,
            creatingFromPhotos: false,
            quality: quality,
          );
          return files;
        } finally {
          codec.dispose();
        }
      },
    );
  }

  Future<void> _writeFrame(File file, Uint8List pixels) async {
    final encoded = format == PhotoFormat.webp
        ? (await DarkLibCore.transcode(
            pixels,
            format: DarkLibFormat.webp,
            quality: quality,
            keepMetadata: false,
          ))?.bytes
        : pixels;
    if (encoded == null)
      throw const PhotoExportFailure(PhotoExportStage.encode);
    await file.writeAsBytes(encoded);
  }

  Future<Uint8List> _assemble(
    List<File> frames,
    Directory dir,
    File out,
  ) async {
    final timeline = plan;
    Uint8List bytes;
    switch (timeline.format) {
      case PhotoFormat.gif:
        final list = File('${dir.path}/frames.ffconcat');
        final entries = ['ffconcat version 1.0'];
        for (var i = 0; i < frames.length; i++) {
          entries.addAll([
            "file '$i.png'",
            'option framerate 1000',
            'duration ${(timeline.delays[i] / 1000).toStringAsFixed(3)}',
          ]);
        }
        await list.writeAsString('${entries.join('\n')}\n');
        await _ffmpeg([
          '-f',
          'concat',
          '-safe',
          '0',
          '-i',
          list.path,
          '-filter_complex',
          'split[a][b];[a]palettegen=stats_mode=single[p];[b][p]paletteuse=new=1',
          '-fps_mode',
          'vfr',
          '-enc_time_base',
          '1/100',
          '-loop',
          timeline.repetitions == 0
              ? '-1'
              : '${timeline.looping ? 0 : timeline.repetitions}',
          '-final_delay',
          '${timeline.delays.last ~/ 10}',
          out.path,
        ]);
        bytes = await out.readAsBytes();
      case PhotoFormat.webp:
        final stills = <Uint8List>[];
        for (final file in frames) {
          stills.add(await file.readAsBytes());
        }
        bytes = await muxPhotoWebp(
          frames: stills,
          delaysMs: timeline.delays,
          loopCount: timeline.totalPlays,
        );
      case PhotoFormat.avif:
        final intermediate = File('${dir.path}/sequence.avif');
        final isCompression = _recompress;
        await Isolate.run(
          () => _encodeAvif(frames, timeline, intermediate, isCompression),
        );
        final tracks = await FfmpegRunner.animationTracks(
          intermediate.path,
          frames.length,
        );
        if (tracks.isEmpty || tracks.length > 2) {
          throw const PhotoExportFailure(PhotoExportStage.encode);
        }
        // The primary still and its alpha are also exposed as streams. Mux
        // only the sequence tracks and write an explicit repetition count.
        await _ffmpeg([
          '-i',
          intermediate.path,
          for (final index in tracks) ...['-map', '0:$index'],
          '-c',
          'copy',
          '-loop',
          '${timeline.totalPlays}',
          out.path,
        ]);
        final timing = await FfmpegRunner.animationTiming(
          out.path,
          frames.length,
        );
        if (timing == null ||
            timing.width != timeline.width ||
            timing.height != timeline.height ||
            !listEquals(timing.delays, timeline.delays)) {
          throw const PhotoExportFailure(PhotoExportStage.verify);
        }
        return out.readAsBytes();
    }
    if (!await Isolate.run(() => _verifyFrames(bytes, timeline))) {
      throw const PhotoExportFailure(PhotoExportStage.verify);
    }
    return bytes;
  }

  Future<void> _ffmpeg(List<String> args) async {
    if (_cancelled) throw HeavyWorkWithdrawn();
    final run = _run = await FfmpegRunner.run(args);
    if (_cancelled) await run.cancel();
    final succeeded = await run.success;
    if (_cancelled) throw HeavyWorkWithdrawn();
    if (!succeeded) throw const PhotoExportFailure(PhotoExportStage.encode);
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    _ticket.withdraw();
    await _run?.cancel();
  }

  @override
  Future<void> cleanup() async {
    final dir = _dir;
    if (dir != null && await dir.exists()) await dir.delete(recursive: true);
  }
}

String _frameExtension(PhotoFormat format) => switch (format) {
  PhotoFormat.webp => 'webp',
  PhotoFormat.gif => 'png',
  PhotoFormat.avif => 'rgba',
};

Future<void> _encodeAvif(
  List<File> files,
  PhotoAnimation plan,
  File out,
  bool isCompression,
) async {
  final frames = <avif.EncodeFrame>[];
  for (var i = 0; i < files.length; i++) {
    frames.add(
      avif.EncodeFrame(
        data: await files[i].readAsBytes(),
        durationInTimescale: plan.delays[i],
      ),
    );
  }
  final bytes = await animationAvifCodec.encodeAvif(
    width: plan.width,
    height: plan.height,
    speed: 8,
    maxThreads: 2,
    timescale: 1000,
    maxQuantizer: isCompression ? ((100 - plan.quality) * 0.63).round() : 28,
    minQuantizer: isCompression ? 0 : 20,
    maxQuantizerAlpha: 0,
    minQuantizerAlpha: 0,
    imageSequence: frames,
    exifData: Uint8List(0),
  );
  await out.writeAsBytes(bytes);
}

bool _verifyFrames(Uint8List bytes, PhotoAnimation plan) {
  if (plan.format == PhotoFormat.webp) {
    final info = img.WebPDecoder().startDecode(bytes);
    return info != null &&
        info.width == plan.width &&
        info.height == plan.height &&
        info.animLoopCount == plan.totalPlays &&
        listEquals(info.frames.map((f) => f.duration).toList(), plan.delays);
  }
  final info = img.GifDecoder().startDecode(bytes);
  return info != null &&
      info.width == plan.width &&
      info.height == plan.height &&
      listEquals(info.frames.map((f) => f.duration * 10).toList(), plan.delays);
}

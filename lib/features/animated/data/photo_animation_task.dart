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
import '../../../src/rust/api/avif_sequence.dart';
import '../../image_ops/data/current_asset_bytes.dart';
import '../../image_ops/data/avif_codec.dart';
import 'photo_frame_render.dart';
import '../../image_ops/data/gallery_saver.dart';
import '../../image_ops/data/native_image_encoder.dart';
import '../../../src/rust/api/video.dart' as rust;
import '../../video_ops/data/ffmpeg_runner.dart';
import '../../video_ops/data/video_selection.dart';
import '../../video_ops/data/video_source.dart';
import 'photo_animation.dart';
import 'image_sequence.dart';

enum PhotoExportStage { source, hdr, encode, verify, save }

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
      _video = null,
      quality = plan.quality;

  PhotoAnimationTask.recompress({
    required this.sourceAssetId,
    required this.format,
    required this.maxEdge,
    required this.quality,
  }) : _recompress = true,
       _video = null;

  /// A trimmed and cropped stretch of a video, sampled at [fps]. The task
  /// owns [stagedInput] and releases it when done.
  PhotoAnimationTask.fromVideo({
    required this.sourceAssetId,
    required File stagedInput,
    required VideoSelection selection,
    required int fps,
    required this.format,
    required this.maxEdge,
    required this.quality,
  }) : _recompress = false,
       _video = (input: stagedInput, selection: selection, fps: fps);

  final bool _recompress;
  final ({File input, VideoSelection selection, int fps})? _video;
  bool get fromVideo => _video != null;
  PhotoAnimation? _plan;
  PhotoAnimation get plan => _plan!;
  final PhotoFormat format;
  final int? maxEdge;
  final int quality;
  @override
  final String id = 'photos-${DateTime.now().microsecondsSinceEpoch}';
  @override
  int get itemCount => _recompress || fromVideo ? 1 : plan.frames.length;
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
    if (!_recompress && !fromVideo && itemCount < 2) {
      throw const PhotoExportFailure(PhotoExportStage.source);
    }
    yield const TaskProgress(progress: 0, phase: 'prepare');
    try {
      final dir = _dir = await (await getTemporaryDirectory()).createTemp(
        'photo-animation-',
      );
      final frames = _recompress
          ? await _readSourceSequence(dir)
          : fromVideo
          ? await _readVideoSequence(dir)
          : <File>[];
      for (var i = 0; !_recompress && !fromVideo && i < itemCount; i++) {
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
              if (data == null) {
                throw const PhotoExportFailure(PhotoExportStage.encode);
              }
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

  /// Decodes the selected stretch with FFmpeg (crop, frame rate, size), then
  /// converts each frame to what the format's encoder takes.
  Future<List<File>> _readVideoSequence(Directory dir) async {
    final video = _video!;
    final facts = await rust.videoFacts(path: video.input.path);
    // PQ (16), HLG (18) and Dolby Vision need tone mapping that the FFmpeg
    // build lacks; their pixels must not be encoded as sRGB.
    if (facts.transfer == 16 || facts.transfer == 18 || facts.dolbyVision) {
      throw const PhotoExportFailure(PhotoExportStage.hdr);
    }
    String seconds(Duration d) =>
        (d.inMicroseconds / Duration.microsecondsPerSecond).toStringAsFixed(6);
    String fraction(double v) => v.toStringAsFixed(6);
    final trim = video.selection.trim;
    final crop = video.selection.crop;
    final edge = maxEdge;
    final filters = [
      if (crop != null && crop != VideoSelection.fullFrame)
        'crop=trunc(iw*${fraction(crop.width)}/2)*2'
            ':trunc(ih*${fraction(crop.height)}/2)*2'
            ':trunc(iw*${fraction(crop.left)})'
            ':trunc(ih*${fraction(crop.top)})',
      'fps=${video.fps}',
      if (edge != null)
        "scale='min(iw,$edge)':'min(ih,$edge)'"
            ':force_original_aspect_ratio=decrease:force_divisible_by=2',
    ];
    final decoded = await Directory('${dir.path}/decoded').create();
    await _ffmpeg([
      if (trim != null) ...[
        '-ss',
        seconds(trim.start),
        '-t',
        seconds(trim.end - trim.start),
      ],
      '-i',
      video.input.path,
      '-map',
      '0:V:0',
      '-an',
      '-vf',
      filters.join(','),
      '${decoded.path}/%06d.png',
    ]);
    final pngs = (await decoded.list().toList()).whereType<File>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    if (pngs.length < 2) {
      throw const PhotoExportFailure(PhotoExportStage.source);
    }
    final first = await _decodePng(await pngs.first.readAsBytes());
    final width = first.width;
    final height = first.height;
    first.dispose();
    final files = <File>[];
    await HeavyWork.instance.run(
      ticket: _ticket.child(),
      estimateBytes: width * height * 16,
      body: () async {
        for (var i = 0; i < pngs.length; i++) {
          if (_cancelled) throw HeavyWorkWithdrawn();
          final png = await pngs[i].readAsBytes();
          final file = File('${dir.path}/$i.${_frameExtension(format)}');
          switch (format) {
            case PhotoFormat.gif:
              await file.writeAsBytes(png);
            case PhotoFormat.webp:
              await _writeFrame(file, png);
            case PhotoFormat.avif:
              final image = await _decodePng(png);
              try {
                if (image.width != width || image.height != height) {
                  throw PhotoExportFailure(PhotoExportStage.source, i + 1);
                }
                final rgba = await image.toByteData(
                  format: ui.ImageByteFormat.rawStraightRgba,
                );
                if (rgba == null) {
                  throw const PhotoExportFailure(PhotoExportStage.encode);
                }
                await file.writeAsBytes(
                  rgba.buffer.asUint8List(
                    rgba.offsetInBytes,
                    rgba.lengthInBytes,
                  ),
                );
              } finally {
                image.dispose();
              }
          }
          await pngs[i].delete();
          files.add(file);
        }
      },
    );
    await decoded.delete(recursive: true);
    final delayMs = (1000 / video.fps).round();
    _plan = PhotoAnimation(
      frames: [for (final _ in files) PhotoFrame(sourceAssetId, delayMs)],
      format: format,
      width: width,
      height: height,
      creatingFromPhotos: false,
      quality: quality,
    );
    return files;
  }

  static Future<ui.Image> _decodePng(Uint8List png) async {
    final codec = await ui.instantiateImageCodec(png);
    try {
      return (await codec.getNextFrame()).image;
    } finally {
      codec.dispose();
    }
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
    if (encoded == null) {
      throw const PhotoExportFailure(PhotoExportStage.encode);
    }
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
        final useQuality = _recompress || fromVideo;
        final List<String> inputs;
        switch (avifSequenceEncoder) {
          case AvifSequenceEncoder.flutterAvif:
            final intermediate = File('${dir.path}/sequence.avif');
            await Isolate.run(
              () => _encodeAvif(frames, timeline, intermediate, useQuality),
            );
            final tracks = await FfmpegRunner.animationTracks(
              intermediate.path,
              frames.length,
            );
            if (tracks.isEmpty || tracks.length > 2) {
              throw const PhotoExportFailure(PhotoExportStage.encode);
            }
            // The primary still and its alpha are also exposed as streams.
            // Mux only the sequence tracks.
            inputs = [
              '-i',
              intermediate.path,
              for (final index in tracks) ...['-map', '0:$index'],
            ];
          case AvifSequenceEncoder.darklib:
            inputs = await _encodeAvifDarkLib(
              frames,
              timeline,
              dir,
              useQuality,
            );
        }
        // An explicit repetition count.
        await _ffmpeg([
          ...inputs,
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

  /// Receives the share of AVIF frames encoded, 0 to 1, from DarkLib
  /// (ANIM-10). flutter_avif reports nothing.
  void Function(double done)? onEncodeProgress;

  /// DarkLib's encode into IVF files, and FFmpeg's inputs for them.
  Future<List<String>> _encodeAvifDarkLib(
    List<File> frames,
    PhotoAnimation timeline,
    Directory dir,
    bool useQuality,
  ) async {
    if (!await DarkLibCore.ensureReady()) {
      throw const PhotoExportFailure(PhotoExportStage.encode);
    }
    final (minQ, maxQ) = _avifQuantizers(timeline, useQuality);
    final color = '${dir.path}/color.ivf';
    final alpha = '${dir.path}/alpha.ivf';
    var finished = false;
    try {
      await for (final p in encodeAvifSequence(
        frames: [for (final f in frames) f.path],
        width: timeline.width,
        height: timeline.height,
        delaysMs: timeline.delays,
        speed: 8,
        threads: avifDarkLibThreads,
        minQuantizer: minQ,
        maxQuantizer: maxQ,
        colorIvf: color,
        alphaIvf: alpha,
      )) {
        // Leaving the loop closes the stream, which stops the encoder.
        if (_cancelled) throw HeavyWorkWithdrawn();
        onEncodeProgress?.call(p.total == 0 ? 0 : p.done / p.total);
        if (p.finished) finished = true;
      }
    } on HeavyWorkWithdrawn {
      rethrow;
    } catch (_) {
      throw const PhotoExportFailure(PhotoExportStage.encode);
    }
    if (!finished) throw const PhotoExportFailure(PhotoExportStage.encode);
    // At least two frames: animationDimensions refuses one.
    final n = timeline.delays.length;
    return [
      '-i',
      color,
      '-i',
      alpha,
      '-map',
      '0:0',
      '-map',
      '1:0',
      // IVF keeps start times only: the muxer gives each frame the time to
      // the next, and the last one its duration from here, scaled from the
      // one before it (the output time base is the muxer's).
      '-bsf:v',
      "setts=duration='if(eq(N\\,${n - 1})\\,"
          "(PTS-PREV_INPTS)*${timeline.delays[n - 1]}/${timeline.delays[n - 2]}"
          "\\,DURATION)'",
    ];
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
    await VideoSource.release(_video?.input);
  }
}

String _frameExtension(PhotoFormat format) => switch (format) {
  PhotoFormat.webp => 'webp',
  PhotoFormat.gif => 'png',
  PhotoFormat.avif => 'rgba',
};

/// Transitional (ANIM-10): which encoder writes animated AVIF while the two
/// are compared for output, speed and memory. One stays when the user
/// decides; this switch goes with it.
enum AvifSequenceEncoder { flutterAvif, darklib }

@visibleForTesting
AvifSequenceEncoder avifSequenceEncoder = AvifSequenceEncoder.flutterAvif;

/// DarkLib's encoder threads; 2 as flutter_avif had, so they compare.
@visibleForTesting
int avifDarkLibThreads = 2;

/// libavif's 0..=63 quantizers, the same for both encoders.
(int, int) _avifQuantizers(PhotoAnimation plan, bool useQuality) =>
    useQuality ? (0, ((100 - plan.quality) * 0.63).round()) : (20, 28);

Future<void> _encodeAvif(
  List<File> files,
  PhotoAnimation plan,
  File out,
  bool useQuality,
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
  final (minQ, maxQ) = _avifQuantizers(plan, useQuality);
  final bytes = await animationAvifCodec.encodeAvif(
    width: plan.width,
    height: plan.height,
    speed: 8,
    maxThreads: 2,
    timescale: 1000,
    maxQuantizer: maxQ,
    minQuantizer: minQ,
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

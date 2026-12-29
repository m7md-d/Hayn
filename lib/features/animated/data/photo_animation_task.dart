import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:ffmpeg_kit_flutter_new_min/ffmpeg_kit_config.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/heavy_work.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
import '../../../src/rust/api/animation.dart';
import '../../../src/rust/api/avif_sequence.dart';
import '../../image_ops/data/current_asset_bytes.dart';
import 'photo_frame_render.dart';
import '../../image_ops/data/gallery_saver.dart';
import '../../image_ops/data/native_image_encoder.dart';
import '../../../src/rust/api/video.dart' as rust;
import '../../video_ops/data/ffmpeg_runner.dart';
import '../../video_ops/data/video_colours.dart';
import '../../video_ops/data/video_selection.dart';
import '../../video_ops/data/video_source.dart';
import 'animation_files.dart';
import 'photo_animation.dart';
import 'image_sequence.dart';

enum PhotoExportStage { source, hdr, encode, verify, save }

class PhotoExportFailure implements Exception {
  const PhotoExportFailure(this.stage, [this.frame]);
  final PhotoExportStage stage;
  final int? frame;
}

class PhotoAnimationTask extends MediaTask {
  PhotoAnimationTask(PhotoAnimation plan, {this.smallAvif = 0})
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
    this.smallAvif = 0,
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
    this.smallAvif = 0,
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

  /// How much smaller, 0 to 2, an animated AVIF is made for more time
  /// (ANIM-20): the advanced setting.
  final int smallAvif;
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

  /// Ends the AVIF encode at once, as running out of memory does (REV-07).
  void Function()? _stopEncode;
  FfmpegRun? _run;

  @override
  bool get canRetry => !fromVideo; // the staged clip is released when done

  @override
  MediaTask? retryTask() => fromVideo
      ? null
      : _recompress
      ? PhotoAnimationTask.recompress(
          sourceAssetId: sourceAssetId,
          format: format,
          maxEdge: maxEdge,
          quality: quality,
          smallAvif: smallAvif,
        )
      : PhotoAnimationTask(plan, smallAvif: smallAvif);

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
      // AVIF reports its frames as they are coded: the bar goes on from
      // where it is (0 when the frames were read from a file or video, .7
      // after preparing photos) to .95, rather than waiting (ANIM-11).
      yield* trackEncode(
        (report) async {
          final previous = onEncodeProgress;
          onEncodeProgress = (done) {
            previous?.call(done);
            report(done);
          };
          try {
            return await _encodeFrames(frames, dir, output);
          } finally {
            onEncodeProgress = previous;
          }
        },
        from: _recompress || fromVideo ? 0 : .7,
        onDone: (_) {},
      );
      if (_cancelled) return;
      yield const TaskProgress(progress: .95, phase: 'save');
      if (_cancelled) return;
      // Saved from its file, not read whole (M1). PhotoKit identifies AVIF
      // sequences as public.avis when passed Data and rejects them (3302);
      // the file is imported unchanged.
      final saved = await GallerySaver.saveImageFile(
        output,
        filename: filename,
        creationDate: DateTime.now(),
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
      final output = File('${dir.path}/preview.${format.name}');
      await _encodeFrames(frames, dir, output);
      return await output.readAsBytes();
    } finally {
      await cleanup();
    }
  }

  Future<void> _encodeFrames(
    List<File> frames,
    Directory dir,
    File output,
  ) async {
    var frameBytes = 0;
    for (final f in frames) {
      frameBytes += await f.length();
    }
    final ticket = _ticket.child();
    return HeavyWork.instance.run(
      ticket: ticket,
      estimateBytes: animationEncodeEstimate(
        plan.format,
        plan.width,
        plan.height,
        frameBytes,
      ),
      body: () => _assemble(frames, dir, output, ticket),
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
                PhotoFrame(
                  sourceAssetId,
                  shownDuration(frame.duration).inMilliseconds,
                ),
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

  /// What FFmpeg must be told of the video's colours ([VideoColours]).
  List<String> _colours = const [];

  /// FFmpeg's input arguments for the selected stretch, and its filters
  /// (crop, frame rate, size).
  (List<String>, String) _videoGraph() {
    final video = _video!;
    String seconds(Duration d) =>
        (d.inMicroseconds / Duration.microsecondsPerSecond).toStringAsFixed(6);
    String fraction(double v) => v.toStringAsFixed(6);
    final trim = video.selection.trim;
    final crop = video.selection.crop;
    final edge = maxEdge;
    return (
      [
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
      ],
      [
        ..._colours,
        if (crop != null && crop != VideoSelection.fullFrame)
          'crop=trunc(iw*${fraction(crop.width)}/2)*2'
              ':trunc(ih*${fraction(crop.height)}/2)*2'
              ':trunc(iw*${fraction(crop.left)})'
              ':trunc(ih*${fraction(crop.top)})',
        'fps=${video.fps}',
        if (edge != null)
          "scale='min(iw,$edge)':'min(ih,$edge)'"
              ':force_original_aspect_ratio=decrease:force_divisible_by=2',
      ].join(','),
    );
  }

  /// The pixel formats FFmpeg's PNG encoder takes, in its order. Asking for
  /// them gives the conversion the PNGs had before the frames were piped
  /// (M1), so the pixels are the same: rgb24 for an 8-bit video.
  static const _pngFormats =
      'rgb24|rgba|rgb48be|rgba64be|pal8|gray|ya8|gray16be|ya16be|monob';

  /// The stretch's frame size and a plan for about the frames it will give.
  /// GIF and AVIF read the video in [_assemble], one frame at a time; WebP
  /// encodes each frame as FFmpeg pipes it, and the files are its frames
  /// (M1: nothing on disk or in memory grows with the stretch's length but
  /// the output).
  Future<List<File>> _readVideoSequence(Directory dir) async {
    final video = _video!;
    final facts = await rust.videoFacts(path: video.input.path);
    // PQ (16), HLG (18) and Dolby Vision need tone mapping that the FFmpeg
    // build lacks; their pixels must not be encoded as sRGB.
    if (facts.transfer == 16 || facts.transfer == 18 || facts.dolbyVision) {
      throw const PhotoExportFailure(PhotoExportStage.hdr);
    }
    _colours = await VideoColours.filters(video.input.path);
    final (input, filters) = _videoGraph();
    // The first frame alone, for its size: the encoders need it first.
    final first = File('${dir.path}/first.png');
    await _ffmpeg([
      '-y',
      ...input,
      '-vf',
      filters,
      '-frames:v',
      '1',
      first.path,
    ]);
    if (!await first.exists()) {
      throw const PhotoExportFailure(PhotoExportStage.source);
    }
    final raf = await first.open();
    final Uint8List head;
    try {
      head = await raf.read(24);
    } finally {
      await raf.close();
    }
    await first.delete();
    if (head.length < 24) {
      throw const PhotoExportFailure(PhotoExportStage.source);
    }
    final size = ByteData.sublistView(head);
    final width = size.getUint32(16);
    final height = size.getUint32(20);
    final trim = video.selection.trim;
    final us = trim == null
        ? facts.durationUs
        : (trim.end - trim.start).inMicroseconds;
    _setVideoPlan(width, height, math.max(2, (us * video.fps / 1e6).ceil()));
    if (format != PhotoFormat.webp) return [];

    final files = <File>[];
    await HeavyWork.instance.run(
      ticket: _ticket.child(),
      estimateBytes: width * height * 16,
      body: () => _piped(
        (pipe) => [
          '-y',
          ...input,
          '-vf',
          filters,
          '-f',
          'image2pipe',
          '-c:v',
          'png',
          pipe,
        ],
        (pipe) async {
          final splitter = PngStreamSplitter();
          final reader = await File(pipe).open();
          try {
            while (true) {
              if (_cancelled) throw HeavyWorkWithdrawn();
              final chunk = await reader.read(1 << 16);
              if (chunk.isEmpty) break;
              for (final png in splitter.add(chunk)) {
                if (_cancelled) throw HeavyWorkWithdrawn();
                final file = File('${dir.path}/${files.length}.webp');
                await _writeFrame(file, png);
                files.add(file);
              }
            }
            splitter.close();
          } on FormatException {
            throw const PhotoExportFailure(PhotoExportStage.encode);
          } finally {
            await reader.close();
          }
        },
      ),
    );
    if (files.length < 2) {
      throw const PhotoExportFailure(PhotoExportStage.source);
    }
    _setVideoPlan(width, height, files.length);
    return files;
  }

  void _setVideoPlan(int width, int height, int frames) {
    final delays = videoFrameDelays(_video!.fps, frames, format);
    _plan = PhotoAnimation(
      frames: [for (final ms in delays) PhotoFrame(sourceAssetId, ms)],
      format: format,
      width: width,
      height: height,
      creatingFromPhotos: false,
      quality: quality,
    );
  }

  /// Runs FFmpeg writing into a new named pipe while [consume] reads it.
  /// Each side waits for the other: FFmpeg's write until the frame before
  /// was taken, so nothing piles up. A reader that fails or is cancelled
  /// closes its end, and FFmpeg's next write fails.
  Future<void> _piped(
    List<String> Function(String pipe) args,
    Future<void> Function(String pipe) consume,
  ) async {
    if (_cancelled) throw HeavyWorkWithdrawn();
    final pipe = await FFmpegKitConfig.registerNewFFmpegPipe();
    if (pipe == null) throw const PhotoExportFailure(PhotoExportStage.encode);
    // Opening the pipe waits for its other end, which never comes once FFmpeg
    // or the reader has ended or the task was cancelled. Asked again and
    // again, since the side to let go may only start to wait later (ANIM-21).
    var over = false;
    final release = Timer.periodic(const Duration(milliseconds: 50), (_) {
      if (over || _cancelled) unawaited(releasePipe(path: pipe));
    });
    try {
      final run = _run = await FfmpegRunner.run(args(pipe));
      if (_cancelled) {
        await run.cancel();
        throw HeavyWorkWithdrawn();
      }
      unawaited(run.success.whenComplete(() => over = true));
      try {
        await consume(pipe);
      } catch (_) {
        over = true;
        await run.cancel();
        rethrow;
      }
      final succeeded = await run.success;
      if (_cancelled) throw HeavyWorkWithdrawn();
      if (!succeeded) throw const PhotoExportFailure(PhotoExportStage.encode);
    } finally {
      release.cancel();
      // An encoder left behind may still wait to open it.
      await releasePipe(path: pipe);
      await FFmpegKitConfig.closeFFmpegPipe(pipe);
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

  Future<void> _assemble(
    List<File> frames,
    Directory dir,
    File out,
    HeavyWorkTicket ticket,
  ) async {
    var timeline = plan;
    switch (timeline.format) {
      case PhotoFormat.gif when _video != null:
        // One FFmpeg command from the video, as the frames' PNGs gave before
        // (M1): the same conversion (the PNG encoder's formats), the same
        // palette for each frame as it comes, each frame at the plan's time
        // (videoFrameDelays).
        final (input, filters) = _videoGraph();
        final fps = _video.fps;
        await _ffmpeg([
          '-y',
          ...input.where((a) => a != '-map' && a != '0:V:0'),
          '-filter_complex',
          '[0:V:0]$filters,format=$_pngFormats,settb=1/100,setpts=round(N*100/$fps),'
              'split[a][b];[a]palettegen=stats_mode=single[p];'
              '[b][p]paletteuse=new=1',
          '-fps_mode',
          'passthrough',
          '-enc_time_base',
          '1/100',
          '-loop',
          '0',
          '-final_delay',
          '${timeline.delays.first ~/ 10}',
          out.path,
        ]);
        final made = await _factsOf(out.path);
        if (made == null || made.delaysMs.length < 2) {
          throw const PhotoExportFailure(PhotoExportStage.verify);
        }
        _setVideoPlan(timeline.width, timeline.height, made.delaysMs.length);
        timeline = plan;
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
      case PhotoFormat.webp:
        // DarkLib reads the stills from their files (M2).
        await muxPhotoWebp(
          framePaths: [for (final file in frames) file.path],
          delaysMs: timeline.delays,
          loopCount: timeline.totalPlays,
          outPath: out.path,
        );
      case PhotoFormat.avif:
        final useQuality = _recompress || fromVideo;
        final (minQ, maxQ) = _avifQuantizers(timeline, useQuality);
        final speed = 10 - smallAvif;
        final color = '${dir.path}/color.ivf';
        final alpha = '${dir.path}/alpha.ivf';
        if (_video != null) {
          // FFmpeg pipes each frame as RGBA and DarkLib encodes it as it
          // comes (M1). RGBA from the PNG encoder's formats: what the PNGs
          // decoded to before.
          final (input, filters) = _videoGraph();
          late final int coded;
          await _piped(
            (pipe) => [
              '-y',
              ...input,
              '-vf',
              '$filters,format=$_pngFormats,format=rgba',
              '-f',
              'rawvideo',
              '-pix_fmt',
              'rgba',
              pipe,
            ],
            (pipe) async => coded = await _encodeAvifDarkLib(
              ticket,
              () => encodeAvifSequencePipe(
                pipe: pipe,
                width: timeline.width,
                height: timeline.height,
                delayMs: timeline.delays.first,
                expectedFrames: timeline.delays.length,
                speed: speed,
                threads: _avifThreads,
                minQuantizer: minQ,
                maxQuantizer: maxQ,
                colorIvf: color,
                alphaIvf: alpha,
              ),
            ),
          );
          if (coded < 2) {
            throw const PhotoExportFailure(PhotoExportStage.source);
          }
          _setVideoPlan(timeline.width, timeline.height, coded);
          timeline = plan;
        } else {
          await _encodeAvifDarkLib(
            ticket,
            () => encodeAvifSequence(
              frames: [for (final f in frames) f.path],
              width: timeline.width,
              height: timeline.height,
              delaysMs: timeline.delays,
              speed: speed,
              threads: _avifThreads,
              minQuantizer: minQ,
              maxQuantizer: maxQ,
              colorIvf: color,
              alphaIvf: alpha,
            ),
          );
        }
        // An explicit repetition count.
        await _ffmpeg([
          ..._avifMuxInputs(color, alpha, timeline.delays),
          '-c',
          'copy',
          '-loop',
          '${timeline.totalPlays}',
          out.path,
        ]);
        final timing = await FfmpegRunner.animationTiming(
          out.path,
          timeline.delays.length,
        );
        if (timing == null ||
            timing.width != timeline.width ||
            timing.height != timeline.height ||
            !listEquals(timing.delays, timeline.delays)) {
          throw const PhotoExportFailure(PhotoExportStage.verify);
        }
        return;
    }
    // Read from the file's headers, not the whole file (M1).
    final made = await _factsOf(out.path);
    if (made == null || !_matches(made, timeline)) {
      throw const PhotoExportFailure(PhotoExportStage.verify);
    }
  }

  /// [readAnimationFileFacts] off this isolate. Static: the closure sent
  /// holds the path alone, not the task.
  static Future<AnimationFileFacts?> _factsOf(String path) =>
      Isolate.run(() => readAnimationFileFacts(path));

  /// Receives the share of AVIF frames encoded, 0 to 1 (ANIM-11).
  void Function(double done)? onEncodeProgress;

  /// Follows DarkLib's encode into the IVF files: the frames coded.
  Future<int> _encodeAvifDarkLib(
    HeavyWorkTicket ticket,
    Stream<AvifSequenceProgress> Function() start,
  ) async {
    if (!await DarkLibCore.ensureReady()) {
      throw const PhotoExportFailure(PhotoExportStage.encode);
    }
    var coded = 0;
    var shown = 0.0;
    // rav1e's peak follows the content, so the estimate can fall short: the
    // gate follows what the process holds from here, raises the estimate,
    // and stops the encode before the system would kill the app.
    final base = ProcessInfo.currentRss;
    final watch = HeavyWork.instance.watch(
      ticket,
      used: () => ProcessInfo.currentRss - base,
    );
    final done = Completer<void>();
    void fail(Object error) {
      if (!done.isCompleted) done.completeError(error);
    }

    _stopEncode = () => fail(HeavyWorkWithdrawn());
    if (_cancelled) fail(HeavyWorkWithdrawn());

    final encoding = start().listen(
      (p) {
        if (_cancelled) return fail(HeavyWorkWithdrawn());
        // A piped encode's total is an estimate until the end: the bar
        // does not go back when more frames come than expected.
        shown = math.max(shown, p.total == 0 ? 0 : p.done / p.total);
        onEncodeProgress?.call(shown);
        if (p.finished) coded = p.total ~/ 2;
      },
      onError: (Object _) =>
          fail(const PhotoExportFailure(PhotoExportStage.encode)),
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
    );
    unawaited(
      watch.exhausted.then((reason) {
        MediaDiagnostics.record(
          MediaBackend.darklib,
          MediaOperation.encode,
          MediaDiagnosticCode.insufficientMemory,
        );
        fail(reason);
      }),
    );
    try {
      await done.future;
    } finally {
      _stopEncode = null;
      watch.stop();
      // Closing the stream stops the encoder at its next frame.
      await encoding.cancel();
      if (watch.grew) {
        MediaDiagnostics.record(
          MediaBackend.darklib,
          MediaOperation.encode,
          MediaDiagnosticCode.estimateExceeded,
        );
      }
    }
    if (coded == 0) throw const PhotoExportFailure(PhotoExportStage.encode);
    return coded;
  }

  /// FFmpeg's inputs for the IVF files, at least two frames' [delays]
  /// (animationDimensions refuses one).
  static List<String> _avifMuxInputs(
    String color,
    String alpha,
    List<int> delays,
  ) {
    final n = delays.length;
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
          "(PTS-PREV_INPTS)*${delays[n - 1]}/${delays[n - 2]}"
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
    _stopEncode?.call();
    await _run?.cancel();
  }

  @override
  Future<void> cleanup() async {
    final dir = _dir;
    if (dir != null && await dir.exists()) await dir.delete(recursive: true);
    await VideoSource.release(_video?.input);
  }
}

/// Milliseconds each of a video's [frames] is shown at [fps]. GIF counts in
/// centiseconds, so 15 fps alternates 70 and 60 ms: 70 for all ran 5% slow
/// (AUD-46). The last frame has the first's, known before the frames are
/// counted. AVIF's encoder takes one delay for all.
@visibleForTesting
List<int> videoFrameDelays(int fps, int frames, PhotoFormat format) {
  final step = format == PhotoFormat.gif ? 10 : 1;
  int at(int i) => (i * 1000 / (fps * step)).round() * step;
  return [
    for (var i = 0; i < frames; i++)
      format == PhotoFormat.avif || i == frames - 1 ? at(1) : at(i + 1) - at(i),
  ];
}

String _frameExtension(PhotoFormat format) => switch (format) {
  PhotoFormat.webp => 'webp',
  PhotoFormat.gif => 'png',
  PhotoFormat.avif => 'rgba',
};

/// Time left at the rate since the first report: [elapsed] since a report of
/// [from] done, now at [done]. The first frame's time includes the encoder
/// starting up, so the rate is measured from it on. Null until a second
/// report, and at the end.
/// Memory to admit an animation's assembly for. AVIF: DarkLib reads one
/// frame at a time and rav1e's peak follows frame area and content, not frame
/// count; 160 MB + 640 bytes a pixel covers the highest peaks measured on
/// both phones with real video and generated frames, 7% to 53% over
/// (ANIM-12). [HeavyWork.watch] covers content past it. GIF and WebP hold
/// every frame.
@visibleForTesting
int animationEncodeEstimate(
  PhotoFormat format,
  int width,
  int height,
  int frameBytes,
) => format == PhotoFormat.avif
    ? (160 << 20) + width * height * 640
    : frameBytes * 4 + width * height * 24;

Duration? encodeRemaining(Duration elapsed, double from, double done) =>
    done > from && done < 1 ? elapsed * ((1 - done) / (done - from)) : null;

/// Runs [encode] and yields a [TaskProgress] for each share of its work it
/// reports (0–1), placed between [from] and .95, with the time left
/// ([encodeRemaining]), then hands its result to [onDone]. An encoder failure
/// is rethrown after the last progress. [clock] is for tests.
Stream<TaskProgress> trackEncode<T>(
  Future<T> Function(void Function(double done) report) encode, {
  required double from,
  required void Function(T result) onDone,
  Duration Function()? clock,
}) async* {
  final watch = Stopwatch()..start();
  final now = clock ?? () => watch.elapsed;
  final shares = StreamController<(double, Duration)>();
  final encoding = encode((done) => shares.add((done, now())));
  // Close the shares when the encode ends either way; its error is awaited
  // below.
  unawaited(encoding.then((_) {}, onError: (_) {}).whenComplete(shares.close));
  (double, Duration)? first;
  await for (final (done, at) in shares.stream) {
    final (firstDone, firstAt) = first ??= (done, at);
    yield TaskProgress(
      progress: from + (.95 - from) * done,
      phase: 'encode',
      estimatedRemaining: encodeRemaining(at - firstAt, firstDone, done),
    );
  }
  onDone(await encoding);
}

/// Threads for a frame's tiles, and so the number of tiles: the same on every
/// phone, so the output is too (ANIM-20).
const _avifThreads = 6;

/// Quantizers on libavif's 0..=63 scale, as flutter_avif took them (ANIM-11).
(int, int) _avifQuantizers(PhotoAnimation plan, bool useQuality) =>
    useQuality ? (0, ((100 - plan.quality) * 0.63).round()) : (20, 28);

/// Whether a GIF or WebP file's own facts are the plan's: canvas and frame
/// durations, and for WebP the loop count.
bool _matches(AnimationFileFacts made, PhotoAnimation plan) =>
    made.width == plan.width &&
    made.height == plan.height &&
    (plan.format != PhotoFormat.webp || made.loops == plan.totalPlays) &&
    listEquals(made.delaysMs, plan.delays);

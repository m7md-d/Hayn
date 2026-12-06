import 'dart:io';
import 'dart:ffi' show DynamicLibrary;
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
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
import '../../image_ops/data/gallery_saver.dart';
import '../../image_ops/data/native_image_encoder.dart';
import '../../video_ops/data/ffmpeg_runner.dart';
import 'photo_animation.dart';

enum PhotoExportStage { source, encode, verify, save }

class PhotoExportFailure implements Exception {
  const PhotoExportFailure(this.stage, [this.frame]);
  final PhotoExportStage stage;
  final int? frame;
}

class PhotoAnimationTask extends MediaTask {
  PhotoAnimationTask(this.plan);
  final PhotoAnimation plan;
  @override
  final String id = 'photos-${DateTime.now().microsecondsSinceEpoch}';
  @override
  int get itemCount => plan.frames.length;
  @override
  String get sourceAssetId => plan.frames.first.id;
  @override
  TaskType get type => switch (plan.format) {
    PhotoFormat.webp => TaskType.animatedWebp,
    PhotoFormat.avif => TaskType.animatedAvif,
    PhotoFormat.gif => TaskType.gifify,
  };
  Directory? _dir;
  File? shareableFile;
  final _ticket = HeavyWorkTicket();
  bool _cancelled = false;
  FfmpegRun? _run;

  @override
  Stream<TaskEvent> run() async* {
    if (itemCount < 2) throw const PhotoExportFailure(PhotoExportStage.source);
    yield const TaskProgress(progress: 0, phase: 'prepare');
    final dir = _dir = await (await getTemporaryDirectory()).createTemp(
      'photo-animation-',
    );
    final frames = <File>[];
    for (var i = 0; i < itemCount; i++) {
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
          if (source == null || _cancelled) {
            throw PhotoExportFailure(PhotoExportStage.source, i + 1);
          }
          final upright = await NativeImageEncoder.bakeUpright(
            source: source,
            keepMetadata: false,
            keepOriginalTime: false,
            toSdr: true,
            maxEdge: math.max(plan.width, plan.height),
            colours: BakeColours.srgb,
          );
          if (upright == null) {
            throw PhotoExportFailure(PhotoExportStage.source, i + 1);
          }
          final pixels = await _fitFrame(upright, plan);
          final encoded = plan.format == PhotoFormat.webp
              ? (await DarkLibCore.transcode(
                  pixels,
                  format: DarkLibFormat.webp,
                  quality: 85,
                  keepMetadata: false,
                ))?.bytes
              : pixels;
          if (encoded == null) {
            throw PhotoExportFailure(PhotoExportStage.encode, i + 1);
          }
          await frame.writeAsBytes(encoded);
        },
      );
      frames.add(frame);
      yield TaskProgress(progress: .7 * (i + 1) / itemCount, phase: 'process');
    }
    if (_cancelled) return;
    var frameBytes = 0;
    for (final f in frames) {
      frameBytes += await f.length();
    }
    // AVIF's existing plugin serializes RGBA frames as one protobuf; budget
    // the request, FFI copy and encoder alongside the frames before loading.
    final result = await HeavyWork.instance.run(
      ticket: _ticket.child(),
      estimateBytes:
          frameBytes * (plan.format == PhotoFormat.avif ? 6 : 4) +
          plan.width * plan.height * 24,
      body: () => _assemble(frames, dir),
    );
    if (_cancelled) return;
    yield const TaskProgress(progress: .95, phase: 'save');
    if (_cancelled) return;
    final saved = await GallerySaver.saveImage(
      result,
      filename: '$id.${plan.format.name}',
      creationDate: DateTime.now(),
    );
    if (saved != null) {
      outputAssetIds.add(saved.id);
    } else if (Platform.isIOS && plan.format == PhotoFormat.avif) {
      // Photos can refuse a valid AVIF sequence. Keep the verified file
      // available for Save to Files via the completed task's share action.
      final cache = await getTemporaryDirectory();
      shareableFile = await File(
        '${dir.path}/animation.avif',
      ).rename('${cache.path}/$id.avif');
    } else {
      throw const PhotoExportFailure(PhotoExportStage.save);
    }
    irreversibleDone = true;
    yield const TaskSucceeded();
  }

  Future<Uint8List> _assemble(List<File> frames, Directory dir) async {
    final timeline = plan;
    final out = File('${dir.path}/animation.${timeline.format.name}');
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
          timeline.looping ? '0' : '-1',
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
          looping: timeline.looping,
        );
      case PhotoFormat.avif:
        final intermediate = File('${dir.path}/sequence.avif');
        await Isolate.run(() => _encodeAvif(frames, timeline, intermediate));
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
          timeline.looping ? '0' : '1',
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
    if (_cancelled) throw const PhotoExportFailure(PhotoExportStage.encode);
    final run = _run = await FfmpegRunner.run(args);
    if (_cancelled) await run.cancel();
    if (!await run.success) {
      throw const PhotoExportFailure(PhotoExportStage.encode);
    }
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

Future<Uint8List> _fitFrame(Uint8List png, PhotoAnimation plan) async {
  final codec = await ui.instantiateImageCodecWithSize(
    await ui.ImmutableBuffer.fromUint8List(png),
    getTargetSize: (w, h) {
      final scale = math.min(1.0, math.min(plan.width / w, plan.height / h));
      return ui.TargetImageSize(
        width: math.max(1, (w * scale).round()),
        height: math.max(1, (h * scale).round()),
      );
    },
  );
  try {
    final image = (await codec.getNextFrame()).image;
    try {
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      final scale = math.min(
        plan.width / image.width,
        plan.height / image.height,
      );
      final w = image.width * scale, h = image.height * scale;
      canvas.drawImageRect(
        image,
        Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
        Rect.fromLTWH((plan.width - w) / 2, (plan.height - h) / 2, w, h),
        Paint()..filterQuality = FilterQuality.medium,
      );
      final picture = recorder.endRecording();
      try {
        final fitted = await picture.toImage(plan.width, plan.height);
        try {
          final data = await fitted.toByteData(
            format: plan.format == PhotoFormat.avif
                ? ui.ImageByteFormat.rawStraightRgba
                : ui.ImageByteFormat.png,
          );
          if (data == null) {
            throw const PhotoExportFailure(PhotoExportStage.encode);
          }
          return data.buffer.asUint8List(
            data.offsetInBytes,
            data.lengthInBytes,
          );
        } finally {
          fitted.dispose();
        }
      } finally {
        picture.dispose();
      }
    } finally {
      image.dispose();
    }
  } finally {
    codec.dispose();
  }
}

Future<void> _encodeAvif(
  List<File> files,
  PhotoAnimation plan,
  File out,
) async {
  // DarkLib and flutter_avif both export store_dart_post_cobject. Resolve
  // the callback registration and the encoder in the same loaded framework.
  final encoder = avif.FlutterAvifImpl(
    DynamicLibrary.open(
      Platform.isIOS
          ? '@rpath/flutter_avif_ios.framework/flutter_avif_ios'
          : 'libflutter_avif.so',
    ),
  );
  final frames = <avif.EncodeFrame>[];
  for (var i = 0; i < files.length; i++) {
    frames.add(
      avif.EncodeFrame(
        data: await files[i].readAsBytes(),
        durationInTimescale: plan.delays[i],
      ),
    );
  }
  final bytes = await encoder.encodeAvif(
    width: plan.width,
    height: plan.height,
    speed: 8,
    maxThreads: 2,
    timescale: 1000,
    maxQuantizer: 28,
    minQuantizer: 20,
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
        info.animLoopCount == (plan.looping ? 0 : 1) &&
        listEquals(info.frames.map((f) => f.duration).toList(), plan.delays);
  }
  final info = img.GifDecoder().startDecode(bytes);
  return info != null &&
      info.width == plan.width &&
      info.height == plan.height &&
      listEquals(info.frames.map((f) => f.duration * 10).toList(), plan.delays);
}

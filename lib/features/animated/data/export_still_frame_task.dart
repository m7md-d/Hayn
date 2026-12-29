import 'dart:typed_data';

import 'package:photo_manager/photo_manager.dart';

import '../../../core/isolates/heavy_work.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
import '../../image_ops/data/gallery_saver.dart';
import '../../image_ops/data/image_encoder.dart';
import '../../image_ops/data/source_facts.dart';
import '../../settings/providers/preferences_providers.dart';
import 'still_frame_source.dart';

enum StillFrameFailure { source, hdr, encode, save }

class ExportStillFrameTask extends MediaTask {
  ExportStillFrameTask({
    required this.sourceAssetId,
    required this.index,
    this.videoTimestampUs,
    this.videoRevision,
    this.additionalFrames = const [],
    this.format = DefaultFormat.png,
    this.quality = 85,
    this.maxEdge,
  });
  @override
  final String sourceAssetId;
  final int index;
  final int? videoTimestampUs, videoRevision;
  final List<({int index, int? timestampUs})> additionalFrames;
  final DefaultFormat format;
  final int quality;
  final int? maxEdge;
  @override
  final String id = 'still-${DateTime.now().microsecondsSinceEpoch}';
  @override
  TaskType get type => TaskType.extractFrames;
  @override
  int get itemCount => 1 + additionalFrames.length;
  StillFrameSource? _source;
  bool _cancelled = false;
  final _ticket = HeavyWorkTicket();


  @override
  bool get canRetry => outputAssetIds.length < itemCount;

  /// The frames not saved yet: they are saved in order.
  @override
  MediaTask? retryTask() {
    if (!canRetry) return null;
    final left = _frames.sublist(outputAssetIds.length);
    return ExportStillFrameTask(
      sourceAssetId: sourceAssetId,
      index: left.first.index,
      videoTimestampUs: left.first.timestampUs,
      videoRevision: videoRevision,
      additionalFrames: left.sublist(1),
      format: format,
      quality: quality,
      maxEdge: maxEdge,
    );
  }

  List<({int index, int? timestampUs})> get _frames => [
    (index: index, timestampUs: videoTimestampUs),
    ...additionalFrames,
  ];

  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: .1, phase: 'prepare');
    final asset = await AssetEntity.fromId(sourceAssetId);
    if (asset == null) throw StillFrameFailure.source;
    final frames = _frames;
    final timestamps = frames
        .map((frame) => frame.timestampUs)
        .nonNulls
        .toList();
    final indexedVideo = timestamps.length == frames.length;
    try {
      for (var i = 0; i < frames.length; i++) {
        if (_cancelled) return;
        final png = await HeavyWork.instance.run(
          ticket: _ticket.child(),
          estimateBytes:
              asset.width *
              asset.height *
              (asset.type == AssetType.video ? 24 : 16),
          body: () async {
            try {
              final source = _source ??= await StillFrameSource.open(
                asset,
                previewEdge: maxEdge,
                videoTimestampsUs: indexedVideo ? timestamps : null,
                videoRevision: videoRevision,
              );
              if (_cancelled) return null;
              return await source.read(
                indexedVideo ? i : frames[i].index,
                previewEdge: maxEdge,
              );
            } on UnsupportedError {
              throw StillFrameFailure.hdr;
            } catch (_) {
              throw StillFrameFailure.source;
            }
          },
        );
        if (_cancelled || png == null) return;
        yield TaskProgress(
          progress: (i + .6) / frames.length,
          phase: 'process',
        );
        final encoded = await _encode(png);
        if (_cancelled) return;
        yield TaskProgress(progress: (i + .9) / frames.length, phase: 'save');
        if (_cancelled) return;
        final saved = await GallerySaver.saveImage(
          encoded.bytes,
          filename: '$id-${i + 1}.${encoded.extension}',
          creationDate: DateTime.now(),
        );
        if (saved == null) throw StillFrameFailure.save;
        outputAssetIds.add(saved.id);
      }
    } finally {
      final source = _source;
      _source = null;
      await source?.close();
    }
    irreversibleDone = true;
    yield const TaskSucceeded();
  }

  Future<EncodedImage> _encode(Uint8List png) async {
    final EncodedImage encoded;
    if (format == DefaultFormat.png) {
      encoded = EncodedImage(png, format);
    } else {
      try {
        encoded = await ImageEncoder.encode(
          source: png,
          target: format,
          quality: quality,
          facts: await SourceInspector.inspect(png),
          keepMetadata: false,
        );
      } catch (_) {
        throw StillFrameFailure.encode;
      }
    }
    return encoded;
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    _ticket.withdraw();
    await _source?.cancel();
  }

  @override
  Future<void> cleanup() async {
    await _source?.close();
  }
}

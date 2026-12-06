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
    this.format = DefaultFormat.png,
    this.quality = 85,
    this.maxEdge,
  });
  @override
  final String sourceAssetId;
  final int index;
  final int? videoTimestampUs, videoRevision;
  final DefaultFormat format;
  final int quality;
  final int? maxEdge;
  @override
  final String id = 'still-${DateTime.now().microsecondsSinceEpoch}';
  @override
  TaskType get type => TaskType.extractFrames;
  StillFrameSource? _source;
  bool _cancelled = false;
  final _ticket = HeavyWorkTicket();

  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: .1, phase: 'prepare');
    final asset = await AssetEntity.fromId(sourceAssetId);
    if (asset == null) throw StillFrameFailure.source;
    final png = await HeavyWork.instance.run(
      ticket: _ticket,
      estimateBytes:
          asset.width *
          asset.height *
          (asset.type == AssetType.video ? 24 : 16),
      body: () async {
        try {
          final source = _source = await StillFrameSource.open(
            asset,
            previewEdge: maxEdge,
            videoTimestampUs: videoTimestampUs,
            videoRevision: videoRevision,
          );
          if (_cancelled) return null;
          return await source.read(
            videoTimestampUs == null ? index : 0,
            previewEdge: maxEdge,
          );
        } on UnsupportedError {
          throw StillFrameFailure.hdr;
        } catch (_) {
          throw StillFrameFailure.source;
        } finally {
          final source = _source;
          _source = null;
          await source?.close();
        }
      },
    );
    if (_cancelled || png == null) return;
    yield const TaskProgress(progress: .6, phase: 'process');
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
    if (_cancelled) return;
    yield const TaskProgress(progress: .9, phase: 'save');
    if (_cancelled) return;
    final saved = await GallerySaver.saveImage(
      encoded.bytes,
      filename: '$id.${encoded.extension}',
      creationDate: DateTime.now(),
    );
    if (saved == null) throw StillFrameFailure.save;
    outputAssetIds.add(saved.id);
    irreversibleDone = true;
    yield const TaskSucceeded();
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

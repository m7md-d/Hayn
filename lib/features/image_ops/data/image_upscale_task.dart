import 'dart:typed_data';

import 'package:photo_manager/photo_manager.dart';

import '../../../core/darklib/darklib.dart';
import '../../../core/isolates/heavy_work.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_progress.dart';
import '../../../src/rust/api/upscale.dart';
import 'current_asset_bytes.dart';
import 'gallery_saver.dart';
import 'native_image_encoder.dart';

enum ImageUpscaleFailure {
  read,
  unsupported,
  animated,
  hdr,
  tooLarge,
  engine,
  encode,
  save;

  static ImageUpscaleFailure fromNative(String code) => switch (code) {
    'read' => read,
    'unsupported' => unsupported,
    'animated' => animated,
    'hdr' => hdr,
    'too_large' => tooLarge,
    'encode' => encode,
    _ => engine,
  };
}

class ImageUpscaleTask extends MediaTask {
  ImageUpscaleTask({required this.sourceAssetId});

  @override
  final String sourceAssetId;
  @override
  final String id = 'upscale-${DateTime.now().microsecondsSinceEpoch}';
  @override
  TaskType get type => TaskType.upscale;

  final _ticket = HeavyWorkTicket();
  ImageUpscaleJob? _job;
  bool _cancelled = false;

  @override
  Stream<TaskEvent> run() async* {
    yield const TaskProgress(progress: .1, phase: 'prepare');
    final AssetEntity asset;
    final Uint8List source;
    try {
      final current = await AssetEntity.fromId(sourceAssetId);
      if (current == null) throw ImageUpscaleFailure.read;
      if (current.type != AssetType.image || current.isLivePhoto) {
        throw ImageUpscaleFailure.animated;
      }
      asset = current;
      final bytes = await CurrentAssetBytes.read(asset);
      if (bytes == null || bytes.isEmpty) throw ImageUpscaleFailure.read;
      source = bytes;
    } on ImageUpscaleFailure {
      rethrow;
    } catch (_) {
      throw ImageUpscaleFailure.read;
    }
    if (_cancelled) return;
    if (!await DarkLibCore.ensureReady()) throw ImageUpscaleFailure.engine;
    final ImageUpscalePlan plan;
    try {
      plan = await planImageUpscale(source: source);
    } on String catch (code) {
      throw ImageUpscaleFailure.fromNative(code);
    }
    if (_cancelled) return;

    yield const TaskProgress(progress: .2, phase: 'process');
    final bytes = await HeavyWork.instance.run(
      ticket: _ticket,
      estimateBytes: plan.workingBytes + source.lengthInBytes * 2,
      body: () async {
        if (_cancelled) return null;
        final Uint8List? normalized;
        if (plan.platformDecode) {
          normalized = await NativeImageEncoder.bakeUpright(
            source: source,
            keepMetadata: false,
            keepOriginalTime: false,
            colours: BakeColours.srgb,
          );
          if (normalized == null) throw ImageUpscaleFailure.read;
        } else {
          normalized = null;
        }
        if (_cancelled) return null;
        final job = _job = ImageUpscaleJob();
        try {
          return await job.process(source: source, normalized: normalized);
        } on String catch (code) {
          if (_cancelled && code == 'cancelled') return null;
          throw ImageUpscaleFailure.fromNative(code);
        } finally {
          _job = null;
          job.dispose();
        }
      },
    );
    if (_cancelled || bytes == null) return;

    yield const TaskProgress(progress: .9, phase: 'save');
    if (_cancelled) return;
    final saved = await GallerySaver.saveImage(
      bytes,
      filename: '$id.png',
      creationDate: asset.createDateTime,
      latitude: asset.latitude,
      longitude: asset.longitude,
    );
    if (saved == null) throw ImageUpscaleFailure.save;
    outputAssetIds.add(saved.id);
    irreversibleDone = true;
    yield const TaskSucceeded();
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    _ticket.withdraw();
    _job?.cancel();
  }

  @override
  Future<void> cleanup() async {}
}

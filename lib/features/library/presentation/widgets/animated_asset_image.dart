
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../image_ops/data/current_asset_bytes.dart';

import '../../../animated/data/image_sequence.dart';
import '../../../image_ops/data/image_probe.dart';
import '../full_res_image.dart';

final _reading = <String, Future<ImageProvider?>>{};

/// Reads the current resource for animation-capable formats only. Large
/// stills continue to load from their thumbnails until the user zooms.
/// The viewer's bar and its page ask together: one read serves both (AUD-25).
Future<ImageProvider?> loadAnimatedAsset(AssetEntity entity) =>
    _reading[entity.id] ??= _load(entity).whenComplete(() {
      _reading.remove(entity.id);
    });

Future<ImageProvider?> _load(AssetEntity entity) async {
  if (entity.type != AssetType.image) return null;
  const formats = {'gif', 'webp', 'avif'};
  bool namedAnimation(String? title) =>
      formats.contains(title?.toLowerCase().split('.').last);
  bool matchesMime(String? mime) =>
      formats.contains(mime?.toLowerCase().split('/').last);
  if (!namedAnimation(entity.title) &&
      !matchesMime(entity.mimeType) &&
      !namedAnimation(await entity.titleAsync) &&
      !matchesMime(await entity.mimeTypeAsync)) {
    return null;
  }
  final bytes = await CurrentAssetBytes.read(entity);
  return bytes == null ? null : animatedAssetImage(bytes);
}

/// Returns null for stills, which use the viewer's existing tiled path.
ImageProvider? animatedAssetImage(Uint8List bytes) {
  if (!isAnimationContainer(bytes)) return null;
  return ImageProbe.sniff(bytes) == SniffedFormat.avif
      ? _AvifImage(bytes)
      : boundedImage(bytes, 2048);
}

class _AvifImage extends ImageProvider<_AvifImage> {
  const _AvifImage(this.bytes);
  final Uint8List bytes;

  @override
  Future<_AvifImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(_AvifImage key, ImageDecoderCallback decode) =>
      MultiFrameImageStreamCompleter(
        codec: openImageSequence(key.bytes, maxEdge: 2048),
        scale: 1,
      );
}

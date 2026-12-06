import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import '../data/image_sequence.dart';

/// Each comparison gets fresh codecs. Neither image stream can publish its
/// first frame until both files have decoded that frame, so Flutter schedules
/// both starts in the same display frame.
class AnimationComparisonImages {
  AnimationComparisonImages(Uint8List original, Uint8List preview)
    : previewSizeBytes = preview.lengthInBytes {
    final beforeRequested = Completer<void>();
    final afterRequested = Completer<void>();
    late final pair =
        Future.wait([beforeRequested.future, afterRequested.future]).then(
          (_) => Future.wait(
            [_PrimedCodec.open(original), _PrimedCodec.open(preview)],
            eagerError: true,
            cleanUp: (codec) => codec.dispose(),
          ),
        );
    before = _ComparisonImage(() async {
      beforeRequested.complete();
      return (await pair)[0];
    });
    after = _ComparisonImage(() async {
      afterRequested.complete();
      return (await pair)[1];
    });
  }

  late final ImageProvider before;
  late final ImageProvider after;
  final int previewSizeBytes;

  void evict() {
    PaintingBinding.instance.imageCache.evict(before);
    PaintingBinding.instance.imageCache.evict(after);
  }
}

class _ComparisonImage extends ImageProvider<_ComparisonImage> {
  const _ComparisonImage(this.codec);
  final Future<ui.Codec> Function() codec;

  @override
  Future<_ComparisonImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    _ComparisonImage key,
    ImageDecoderCallback decode,
  ) => MultiFrameImageStreamCompleter(codec: key.codec(), scale: 1);
}

class _PrimedCodec implements ui.Codec {
  _PrimedCodec(this._source, this._first);
  final ui.Codec _source;
  ui.FrameInfo? _first;

  static Future<_PrimedCodec> open(Uint8List bytes) async {
    final codec = await openImageSequence(bytes, maxEdge: 2048);
    try {
      return _PrimedCodec(codec, await codec.getNextFrame());
    } catch (_) {
      codec.dispose();
      rethrow;
    }
  }

  @override
  int get frameCount => _source.frameCount;

  @override
  int get repetitionCount => _source.repetitionCount;

  @override
  Future<ui.FrameInfo> getNextFrame() {
    final frame = _first;
    _first = null;
    return frame == null ? _source.getNextFrame() : SynchronousFuture(frame);
  }

  @override
  void dispose() {
    _first?.image.dispose();
    _first = null;
    _source.dispose();
  }
}

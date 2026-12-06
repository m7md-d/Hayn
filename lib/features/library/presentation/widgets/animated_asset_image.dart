import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../image_ops/data/current_asset_bytes.dart';

import '../../../image_ops/data/avif_codec.dart';
import '../../../image_ops/data/image_probe.dart';
import '../full_res_image.dart';

/// Reads the current resource for animation-capable formats only. Large
/// stills continue to load from their thumbnails until the user zooms.
Future<ImageProvider?> loadAnimatedAsset(AssetEntity entity) async {
  if (entity.type != AssetType.image) return null;
  const formats = {'gif', 'webp', 'avif'};
  bool namedAnimation(String? title) =>
      formats.contains(title?.toLowerCase().split('.').last);
  bool matchesMime(String? mime) =>
      formats.contains(mime?.toLowerCase().split('/').last);
  if (!namedAnimation(entity.title) &&
      !matchesMime(entity.mimeType) &&
      !namedAnimation(await entity.titleAsync) &&
      !matchesMime(await entity.mimeTypeAsync))
    return null;
  final bytes = await CurrentAssetBytes.read(entity);
  return bytes == null ? null : animatedAssetImage(bytes);
}

/// Returns null for stills, which use the viewer's existing tiled path.
ImageProvider? animatedAssetImage(Uint8List bytes) {
  final format = ImageProbe.sniff(bytes);
  if (format == SniffedFormat.gif ||
      (format == SniffedFormat.webp &&
          bytes.length >= 30 &&
          String.fromCharCodes(bytes, 12, 16) == 'VP8X' &&
          bytes[20] & 2 != 0)) {
    return boundedImage(bytes, 2048);
  }
  if (format == SniffedFormat.avif && _isAvifSequence(bytes)) {
    return _AvifImage(bytes);
  }
  return null;
}

bool _isAvifSequence(Uint8List bytes) {
  final header = ByteData.sublistView(bytes);
  final end = header.getUint32(0);
  if (end < 16 || end > bytes.length || end > 4096) return false;
  return header.getUint32(8) == 0x61766973 ||
      Iterable<int>.generate(
        (end - 16) ~/ 4,
        (i) => 16 + i * 4,
      ).any((at) => header.getUint32(at) == 0x61766973);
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
        codec: _AvifCodec.open(key.bytes),
        scale: 1,
      );
}

class _AvifCodec implements ui.Codec {
  _AvifCodec(this._key, this.frameCount, this.repetitionCount);
  static int _nextKey = 0;
  final String _key;
  @override
  final int frameCount;
  @override
  final int repetitionCount;
  bool _disposed = false;
  Future<ui.FrameInfo>? _reading;

  static Future<_AvifCodec> open(Uint8List bytes) async {
    final key = 'hayn-animation-${_nextKey++}';
    final info = await animationAvifCodec.initMemoryDecoder(
      key: key,
      avifBytes: bytes,
    );
    return _AvifCodec(key, info.imageCount, _avifRepetitions(bytes));
  }

  @override
  Future<ui.FrameInfo> getNextFrame() async {
    if (_disposed) throw StateError('AVIF decoder already closed');
    final frame = _reading = _readFrame();
    try {
      return await frame;
    } finally {
      _reading = null;
    }
  }

  Future<ui.FrameInfo> _readFrame() async {
    final frame = await animationAvifCodec.getNextFrame(key: _key);
    // libavif returns straight RGBA. Flutter's raw image decoder expects
    // premultiplied pixels.
    final rgba = Uint8List.fromList(frame.data);
    if (frame.width <= 0 ||
        frame.height <= 0 ||
        rgba.length != frame.width * frame.height * 4) {
      throw const FormatException('Invalid AVIF frame');
    }
    for (var i = 0; i < rgba.length; i += 4) {
      final a = rgba[i + 3];
      if (a == 255) continue;
      for (var channel = i; channel < i + 3; channel++) {
        rgba[channel] = (rgba[channel] * a + 127) ~/ 255;
      }
    }
    final image = Completer<ui.Image>();
    final scale = math.min(1.0, 2048 / math.max(frame.width, frame.height));
    ui.decodeImageFromPixels(
      rgba,
      frame.width,
      frame.height,
      ui.PixelFormat.rgba8888,
      image.complete,
      targetWidth: math.max(1, (frame.width * scale).round()),
      targetHeight: math.max(1, (frame.height * scale).round()),
    );
    return _AvifFrame(
      await image.future,
      Duration(microseconds: (frame.duration * 1000000).round()),
    );
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_close());
  }

  Future<void> _close() async {
    final reading = _reading;
    if (reading != null) {
      try {
        await reading;
      } catch (_) {
        // The pending frame error belongs to the image stream.
      }
    }
    await animationAvifCodec.disposeDecoder(key: _key);
  }
}

class _AvifFrame implements ui.FrameInfo {
  const _AvifFrame(this.image, this.duration);
  @override
  final ui.Image image;
  @override
  final Duration duration;
}

// The first sequence track defines playback. A repeating edit describes one
// cycle in movie time; tkhd supplies the total duration (or the infinite
// sentinel). Walk bounded boxes so pixel data cannot be mistaken for an edit.
int _avifRepetitions(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  ({int start, int end})? child(int start, int end, int type) {
    for (var at = start; at <= end - 8;) {
      var size = data.getUint32(at);
      var header = 8;
      if (size == 1 && at <= end - 16) {
        if (data.getUint32(at + 8) != 0) return null;
        size = data.getUint32(at + 12);
        header = 16;
      }
      if (size == 0) size = end - at;
      if (size < header || size > end - at) return null;
      if (data.getUint32(at + 4) == type)
        return (start: at + header, end: at + size);
      at += size;
    }
    return null;
  }

  final movie = child(0, bytes.length, 0x6d6f6f76); // moov
  if (movie == null) return 0;
  final track = child(movie.start, movie.end, 0x7472616b); // trak
  if (track == null) return 0;
  final edits = child(track.start, track.end, 0x65647473); // edts
  if (edits == null) return 0;
  final list = child(edits.start, edits.end, 0x656c7374); // elst
  if (list == null ||
      list.end - list.start < 12 ||
      data.getUint32(list.start) & 1 == 0)
    return 0;
  final header = child(track.start, track.end, 0x746b6864); // tkhd
  if (header == null || header.end == header.start) return 0;
  final longTrack = data.getUint8(header.start) == 1;
  final longEdit = data.getUint8(list.start) == 1;
  final offset = longTrack ? 28 : 20;
  final width = longTrack ? 8 : 4;
  if (header.end - header.start < offset + width ||
      list.end - list.start < (longEdit ? 16 : 12))
    return 0;
  final duration = header.start + offset;
  final high = data.getUint32(duration);
  final low = data.getUint32(duration + (longTrack ? 4 : 0));
  if (high == 0xffffffff ||
      (longTrack && high == 0x7fffffff && low == 0xffffffff))
    return -1;
  final cycle = longEdit
      ? data.getUint64(list.start + 8)
      : data.getUint32(list.start + 8);
  final total = longTrack ? data.getUint64(duration) : low;
  return cycle <= 0 || total <= 0 ? 0 : (total - 1) ~/ cycle;
}

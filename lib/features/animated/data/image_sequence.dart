import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../../core/darklib/darklib.dart';
import '../../image_ops/data/avif_codec.dart';
import '../../image_ops/data/image_probe.dart';

bool isAnimationContainer(Uint8List bytes) {
  final format = ImageProbe.sniff(bytes);
  return format == SniffedFormat.gif ||
      (format == SniffedFormat.webp &&
          bytes.length >= 30 &&
          String.fromCharCodes(bytes, 12, 16) == 'VP8X' &&
          bytes[20] & 2 != 0) ||
      (format == SniffedFormat.avif && _isAvifSequence(bytes));
}

Future<bool> isAnimatedImage(Uint8List bytes) async {
  if (!isAnimationContainer(bytes)) return false;
  if (ImageProbe.sniff(bytes) != SniffedFormat.gif) return true;
  final codec = await openImageSequence(bytes, maxEdge: 1);
  try {
    return codec.frameCount > 1;
  } finally {
    codec.dispose();
  }
}

Future<ui.Size> animationDimensions(Uint8List bytes) async {
  if (ImageProbe.sniff(bytes) == SniffedFormat.avif) {
    final facts = await DarkLibCore.inspect(bytes);
    if (facts != null && facts.width > 0 && facts.height > 0) {
      return ui.Size(facts.width.toDouble(), facts.height.toDouble());
    }
    final codec = await openImageSequence(bytes);
    try {
      final frame = await codec.getNextFrame();
      try {
        return ui.Size(
          frame.image.width.toDouble(),
          frame.image.height.toDouble(),
        );
      } finally {
        frame.image.dispose();
      }
    } finally {
      codec.dispose();
    }
  }
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    try {
      return ui.Size(descriptor.width.toDouble(), descriptor.height.toDouble());
    } finally {
      descriptor.dispose();
    }
  } finally {
    buffer.dispose();
  }
}

Future<void> requireSdrSequence(Uint8List bytes) async {
  if (ImageProbe.sniff(bytes) != SniffedFormat.avif) return;
  final transfer = (await DarkLibCore.inspect(bytes))?.transfer;
  if (transfer == Transfer.pq || transfer == Transfer.hlg) {
    throw UnsupportedError('HDR image sequence requires tone mapping');
  }
}

/// The long side for a moving image written at [scale] of its sides; null
/// keeps its own.
int? scaledEdge(ui.Size size, double scale) =>
    scale == 1 ? null : math.max(1, (size.longestSide * scale).round());

/// How long a frame is shown: one of no duration for 100 ms, as browsers do
/// (AUD-46).
Duration shownDuration(Duration frame) =>
    frame < const Duration(milliseconds: 1)
    ? const Duration(milliseconds: 100)
    : frame;

/// Reads composited display frames, including disposal, transparency and delay.
Future<ui.Codec> openImageSequence(Uint8List bytes, {int? maxEdge}) async {
  if (ImageProbe.sniff(bytes) == SniffedFormat.avif) {
    return _AvifCodec.open(bytes, maxEdge: maxEdge);
  }
  final codec = await ui.instantiateImageCodecWithSize(
    await ui.ImmutableBuffer.fromUint8List(bytes),
    getTargetSize: (w, h) => _targetSize(w, h, maxEdge),
  );
  return maxEdge == null ? codec : _BoundedCodec(codec, maxEdge);
}

// Flutter's decoder can ignore the target size for a multi-frame resource.
class _BoundedCodec implements ui.Codec {
  const _BoundedCodec(this.source, this.maxEdge);
  final ui.Codec source;
  final int maxEdge;

  @override
  int get frameCount => source.frameCount;
  @override
  int get repetitionCount => source.repetitionCount;

  @override
  Future<ui.FrameInfo> getNextFrame() async {
    final frame = await source.getNextFrame();
    final image = frame.image;
    if (math.max(image.width, image.height) <= maxEdge) return frame;
    final target = _targetSize(image.width, image.height, maxEdge);
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawImageRect(
      image,
      ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      ui.Rect.fromLTWH(
        0,
        0,
        target.width!.toDouble(),
        target.height!.toDouble(),
      ),
      ui.Paint()..filterQuality = ui.FilterQuality.medium,
    );
    final picture = recorder.endRecording();
    try {
      return _SequenceFrame(
        await picture.toImage(target.width!, target.height!),
        frame.duration,
      );
    } finally {
      picture.dispose();
      image.dispose();
    }
  }

  @override
  void dispose() => source.dispose();
}

ui.Size fitAnimationSize(ui.Size source, int? maxEdge) {
  final scale = maxEdge == null
      ? 1.0
      : math.min(1.0, maxEdge / source.longestSide);
  return ui.Size(
    math.max(1, (source.width * scale).round()).toDouble(),
    math.max(1, (source.height * scale).round()).toDouble(),
  );
}

ui.TargetImageSize _targetSize(int w, int h, int? maxEdge) {
  final size = fitAnimationSize(ui.Size(w.toDouble(), h.toDouble()), maxEdge);
  return ui.TargetImageSize(
    width: size.width.round(),
    height: size.height.round(),
  );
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

class _AvifCodec implements ui.Codec {
  _AvifCodec(this._key, this.frameCount, this.repetitionCount, this.maxEdge);
  static int _nextKey = 0;
  final String _key;
  @override
  final int frameCount;
  @override
  final int repetitionCount;
  final int? maxEdge;
  bool _disposed = false;
  Future<ui.FrameInfo>? _reading;

  static Future<_AvifCodec> open(Uint8List bytes, {int? maxEdge}) async {
    final key = 'hayn-animation-${_nextKey++}';
    final info = await animationAvifCodec.initMemoryDecoder(
      key: key,
      avifBytes: bytes,
    );
    return _AvifCodec(key, info.imageCount, _avifRepetitions(bytes), maxEdge);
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
    // flutter_avif already returns premultiplied RGBA for Flutter's decoder.
    final rgba = Uint8List.fromList(frame.data);
    if (frame.width <= 0 ||
        frame.height <= 0 ||
        rgba.length != frame.width * frame.height * 4) {
      throw const FormatException('Invalid AVIF frame');
    }
    final image = Completer<ui.Image>();
    final target = _targetSize(frame.width, frame.height, maxEdge);
    ui.decodeImageFromPixels(
      rgba,
      frame.width,
      frame.height,
      ui.PixelFormat.rgba8888,
      image.complete,
      targetWidth: target.width,
      targetHeight: target.height,
    );
    return _SequenceFrame(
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

class _SequenceFrame implements ui.FrameInfo {
  const _SequenceFrame(this.image, this.duration);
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
      if (data.getUint32(at + 4) == type) {
        return (start: at + header, end: at + size);
      }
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
      data.getUint32(list.start) & 1 == 0) {
    return 0;
  }
  final header = child(track.start, track.end, 0x746b6864); // tkhd
  if (header == null || header.end == header.start) return 0;
  final longTrack = data.getUint8(header.start) == 1;
  final longEdit = data.getUint8(list.start) == 1;
  final offset = longTrack ? 28 : 20;
  final width = longTrack ? 8 : 4;
  if (header.end - header.start < offset + width ||
      list.end - list.start < (longEdit ? 16 : 12)) {
    return 0;
  }
  final duration = header.start + offset;
  final high = data.getUint32(duration);
  final low = data.getUint32(duration + (longTrack ? 4 : 0));
  if (high == 0xffffffff ||
      (longTrack && high == 0x7fffffff && low == 0xffffffff)) {
    return -1;
  }
  final cycle = longEdit
      ? data.getUint64(list.start + 8)
      : data.getUint32(list.start + 8);
  final total = longTrack ? data.getUint64(duration) : low;
  return cycle <= 0 || total <= 0 ? 0 : (total - 1) ~/ cycle;
}

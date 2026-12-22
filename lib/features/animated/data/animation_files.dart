import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// Splits the PNGs FFmpeg writes one after another into a pipe
/// (`-f image2pipe -c:v png`): bytes in as they are read, whole PNGs out.
/// Only chunk headers are looked at; the bytes are passed on unchanged.
class PngStreamSplitter {
  static const _signature = [137, 80, 78, 71, 13, 10, 26, 10];

  final _png = BytesBuilder(copy: false);
  final _head = <int>[];
  var _signed = false;
  var _skip = 0; // the current chunk's data and CRC still to pass
  var _ending = false; // that chunk is IEND

  List<Uint8List> add(Uint8List data) {
    final out = <Uint8List>[];
    var i = 0;
    while (i < data.length) {
      if (_skip > 0) {
        final n = math.min(_skip, data.length - i);
        _png.add(Uint8List.sublistView(data, i, i + n));
        i += n;
        _skip -= n;
        if (_skip == 0 && _ending) {
          out.add(_png.takeBytes());
          _signed = false;
          _ending = false;
        }
        continue;
      }
      final n = math.min(8 - _head.length, data.length - i);
      _head.addAll(Uint8List.sublistView(data, i, i + n));
      _png.add(Uint8List.sublistView(data, i, i + n));
      i += n;
      if (_head.length < 8) continue;
      if (!_signed) {
        for (var k = 0; k < 8; k++) {
          if (_head[k] != _signature[k]) {
            throw const FormatException('not a PNG stream');
          }
        }
        _signed = true;
      } else {
        final length =
            _head[0] << 24 | _head[1] << 16 | _head[2] << 8 | _head[3];
        if (length > 0x7fffffff) throw const FormatException('PNG chunk');
        _skip = length + 4;
        _ending = String.fromCharCodes(_head, 4, 8) == 'IEND';
      }
      _head.clear();
    }
    return out;
  }

  /// The stream ended: anything but a whole last PNG is a failure.
  void close() {
    if (_signed || _head.isNotEmpty || _skip > 0) {
      throw const FormatException('PNG stream ended inside a picture');
    }
  }
}

/// What an animated GIF or WebP file says of itself: canvas, loop count
/// (null when the file has none) and frame durations in milliseconds.
typedef AnimationFileFacts = ({
  int width,
  int height,
  int? loops,
  List<int> delaysMs,
});

/// Reads [path]'s headers alone, skipping the picture data, so a large
/// animation is checked without holding it (M1). Null when it is neither an
/// animated GIF nor an animated WebP, or is cut short.
AnimationFileFacts? readAnimationFileFacts(String path) {
  final file = File(path).openSync();
  try {
    final reader = _Reader(file);
    final head = reader.bytes(12);
    if (head == null) return null;
    if (String.fromCharCodes(head, 0, 3) == 'GIF') return _gif(reader, head);
    if (String.fromCharCodes(head, 0, 4) == 'RIFF' &&
        String.fromCharCodes(head, 8, 12) == 'WEBP') {
      return _webp(reader);
    }
    return null;
  } on FormatException {
    return null;
  } finally {
    file.closeSync();
  }
}

AnimationFileFacts? _gif(_Reader r, Uint8List head) {
  final rest = r.bytes(1);
  if (rest == null) return null;
  final width = head[6] | head[7] << 8;
  final height = head[8] | head[9] << 8;
  final packed = head[10];
  if (packed & 0x80 != 0) r.skip(3 << ((packed & 7) + 1));
  int? loops;
  var delay = 0;
  final delays = <int>[];
  while (true) {
    final block = r.byte();
    switch (block) {
      case 0x3B: // trailer
        return (width: width, height: height, loops: loops, delaysMs: delays);
      case 0x21:
        final label = r.byte();
        if (label == 0xF9) {
          final gce = r.subBlock();
          if (gce == null || gce.length < 4) return null;
          delay = (gce[1] | gce[2] << 8) * 10;
          r.skipSubBlocks();
        } else if (label == 0xFF) {
          final app = r.subBlock();
          final data = r.subBlock();
          if (app != null &&
              String.fromCharCodes(app) == 'NETSCAPE2.0' &&
              data != null &&
              data.length >= 3 &&
              data[0] == 1) {
            loops = data[1] | data[2] << 8;
          }
          if (data != null) r.skipSubBlocks();
        } else {
          r.skipSubBlocks();
        }
      case 0x2C:
        final descriptor = r.bytes(9);
        if (descriptor == null) return null;
        if (descriptor[8] & 0x80 != 0) r.skip(3 << ((descriptor[8] & 7) + 1));
        r.byte(); // LZW minimum code size
        r.skipSubBlocks();
        delays.add(delay);
        delay = 0;
      default:
        return null;
    }
  }
}

AnimationFileFacts? _webp(_Reader r) {
  int? width, height, loops;
  final delays = <int>[];
  while (true) {
    final header = r.bytes(8, orEnd: true);
    if (header == null) break;
    final type = String.fromCharCodes(header, 0, 4);
    final size = ByteData.sublistView(header).getUint32(4, Endian.little);
    final padded = size + (size & 1);
    int u24(Uint8List b, int at) => b[at] | b[at + 1] << 8 | b[at + 2] << 16;
    switch (type) {
      case 'VP8X':
        final b = r.bytes(padded);
        if (b == null || size < 10) return null;
        width = u24(b, 4) + 1;
        height = u24(b, 7) + 1;
      case 'ANIM':
        final b = r.bytes(padded);
        if (b == null || size < 6) return null;
        loops = b[4] | b[5] << 8;
      case 'ANMF':
        final b = r.bytes(16);
        if (b == null || size < 16) return null;
        delays.add(u24(b, 12));
        r.skip(padded - 16);
      default:
        r.skip(padded);
    }
  }
  if (width == null || height == null || delays.isEmpty) return null;
  return (width: width, height: height, loops: loops, delaysMs: delays);
}

/// Buffered reads from a file, with skips that seek past what is not needed.
class _Reader {
  _Reader(this._file) : _length = _file.lengthSync();
  final RandomAccessFile _file;
  final int _length;

  int byte() {
    final b = bytes(1);
    if (b == null) throw const FormatException('cut short');
    return b[0];
  }

  /// [n] bytes; null at the end when [orEnd] and nothing is left, else a
  /// failure when short.
  Uint8List? bytes(int n, {bool orEnd = false}) {
    final position = _file.positionSync();
    if (orEnd && position == _length) return null;
    if (position + n > _length) throw const FormatException('cut short');
    return _file.readSync(n);
  }

  void skip(int n) {
    final to = _file.positionSync() + n;
    if (to > _length) throw const FormatException('cut short');
    _file.setPositionSync(to);
  }

  /// One GIF sub-block's data; null at the terminator.
  Uint8List? subBlock() {
    final size = byte();
    return size == 0 ? null : bytes(size);
  }

  void skipSubBlocks() {
    for (var size = byte(); size != 0; size = byte()) {
      skip(size);
    }
  }
}

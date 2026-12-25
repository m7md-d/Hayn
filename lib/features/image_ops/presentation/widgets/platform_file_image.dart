import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../data/platform_pixels.dart';

/// `Image.file` for images Flutter may not decode correctly itself: on Android
/// an AVIF/HEIC file is shown through the platform bridge (IMG-13). Only the
/// header is read to decide; every other file is `Image.file` as before.
class PlatformFileImage extends StatefulWidget {
  const PlatformFileImage(
    this.path, {
    super.key,
    required this.maxEdge,
    this.fit,
    this.cacheWidth,
    this.errorBuilder,
  });

  final String path;

  /// Bound of the bridge decode; match it to the displayed size.
  final int maxEdge;
  final BoxFit? fit;
  final int? cacheWidth;
  final ImageErrorWidgetBuilder? errorBuilder;

  @override
  State<PlatformFileImage> createState() => _PlatformFileImageState();
}

class _PlatformFileImageState extends State<PlatformFileImage> {
  /// The bridge's small pictures: it reads and decodes the whole file for a
  /// row that only scrolled away and back (AUD-75). A backup's file never
  /// changes. At most [_most], about 20 KB each.
  static final _small = <String, Uint8List>{};
  static const _most = 200;
  static const _smallEdge = 256;

  late Future<Uint8List?> _bridged = _load();

  @override
  void didUpdateWidget(PlatformFileImage old) {
    super.didUpdateWidget(old);
    if (old.path != widget.path || old.maxEdge != widget.maxEdge) {
      _bridged = _load();
    }
  }

  /// Bridged bytes, or null when Flutter can decode the file itself.
  Future<Uint8List?> _load() {
    final kept = _small['${widget.maxEdge} ${widget.path}'];
    return kept == null
        ? _read(widget.path, widget.maxEdge)
        : SynchronousFuture(kept);
  }

  static Future<Uint8List?> _read(String path, int maxEdge) async {
    final file = File(path);
    final RandomAccessFile header;
    try {
      header = await file.open();
    } on FileSystemException {
      return null; // Image.file shows the error builder.
    }
    final Uint8List head;
    try {
      head = await header.read(64);
    } finally {
      await header.close();
    }
    if (!PlatformPixels.needsBridge(head)) return null;
    final source = await file.readAsBytes();
    final shown = await PlatformPixels.forDisplay(source, maxEdge: maxEdge);
    // The file itself comes back when the bridge failed: asked again then.
    if (maxEdge <= _smallEdge && !identical(shown, source)) {
      if (_small.length >= _most) _small.remove(_small.keys.first);
      _small['$maxEdge $path'] = shown;
    }
    return shown;
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
    future: _bridged,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return const SizedBox.shrink();
      }
      final bytes = snapshot.data;
      if (bytes == null) {
        return Image.file(
          File(widget.path),
          fit: widget.fit,
          gaplessPlayback: true,
          cacheWidth: widget.cacheWidth,
          errorBuilder: widget.errorBuilder,
        );
      }
      return Image.memory(
        bytes,
        fit: widget.fit,
        gaplessPlayback: true,
        cacheWidth: widget.cacheWidth,
        errorBuilder: widget.errorBuilder,
      );
    },
  );
}

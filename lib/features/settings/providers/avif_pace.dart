import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/darklib/darklib.dart';

/// How long this phone takes to encode AVIF next to the iPhone 13 Pro the
/// example in the advanced settings was timed on: 2 is twice as long (IMG-74).
/// Timed on a generated picture each time the screen opens; null when it cannot
/// be.
final avifPaceProvider = FutureProvider.autoDispose<double?>((ref) async {
  final sample = await _samplePng();
  // The first runs only wake the processor up; the quickest counts, over every
  // opening, so the example settles instead of moving about.
  for (var run = 0; run < 10; run++) {
    final clock = Stopwatch()..start();
    final out = await DarkLibCore.transcode(
      sample,
      format: DarkLibFormat.avif,
      quality: 80,
    );
    if (out == null) return null;
    _quickestMs = math.min(_quickestMs, clock.elapsedMilliseconds.toDouble());
  }
  return _quickestMs / _iPhoneMs;
});

var _quickestMs = double.infinity;

/// The same runs on an iPhone 13 Pro (profile, 2026-12-23). It was 108 there;
/// the encoder now takes 0.35 of that time, measured on a Mac (IMG-80).
const _iPhoneMs = 38;

const _edge = 1024;

Future<Uint8List> _samplePng() async {
  final decoded = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    await compute(_samplePixels, _edge),
    _edge,
    _edge,
    ui.PixelFormat.rgba8888,
    decoded.complete,
  );
  final image = await decoded.future;
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return png!.buffer.asUint8List();
}

/// Edges, gradients and grain, so the encoder has a photo's kind of work.
Uint8List _samplePixels(int edge) {
  final pixels = Uint8List(edge * edge * 4);
  var noise = 1;
  for (var i = 0; i < edge * edge; i++) {
    final x = i % edge, y = i ~/ edge;
    noise = (noise * 1103515245 + 12345) & 0x7fffffff;
    final grain = (noise >> 16) % 24;
    pixels[i * 4] = ((x ^ y) & 127) + grain;
    pixels[i * 4 + 1] = (x * y ~/ edge) % 200 + grain;
    pixels[i * 4 + 2] = (x + y) % 220 + grain;
    pixels[i * 4 + 3] = 255;
  }
  return pixels;
}

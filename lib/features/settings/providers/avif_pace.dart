import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/darklib/darklib.dart';

/// How long this phone takes to encode AVIF next to the iPhone 13 Pro the
/// examples in the advanced settings were timed on: 2 is twice as long
/// (IMG-74). Timed on a generated picture each time the screen opens; null when
/// it cannot be. The strongest setting has its own pace: phones differ more
/// there, and it takes the longest, so only a screen that shows it asks.
final AutoDisposeFutureProviderFamily<double?, ({bool strongest})>
avifPaceProvider = FutureProvider.autoDispose
    .family<double?, ({bool strongest})>((ref, of) async {
      // One at a time: two encodes at once would slow each other.
      if (of.strongest) {
        await ref.watch(avifPaceProvider((strongest: false)).future);
      }
      final sample = await _samplePng();
      // The first runs only wake the processor up; the quickest counts, over
      // every opening, so the examples settle instead of moving about.
      var best = _quickestMs[of.strongest] ?? double.infinity;
      for (var run = 0; run < (of.strongest ? 1 : 10); run++) {
        final clock = Stopwatch()..start();
        final out = await DarkLibCore.transcode(
          sample,
          format: of.strongest
              ? DarkLibFormat.avifStrongest
              : DarkLibFormat.avifFastest,
          quality: 80,
        );
        if (out == null) return null;
        best = math.min(best, clock.elapsedMilliseconds.toDouble());
      }
      _quickestMs[of.strongest] = best;
      return best / (of.strongest ? _iPhoneStrongestMs : _iPhoneFastestMs);
    });

final _quickestMs = <bool, double>{};

/// The same runs on an iPhone 13 Pro (profile, 2026-12-23). The fastest was 108
/// there; the encoder now takes 0.35 of that time, measured on a Mac (IMG-80).
const _iPhoneFastestMs = 38;
const _iPhoneStrongestMs = 1580;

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

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../../core/isolates/heavy_work.dart';
import '../data/image_sequence.dart';

/// How the frames wait between plays.
enum ComparisonFrames {
  /// Decoded images in memory: nothing is decoded while playing.
  ready,

  /// PNG, decoded as each frame comes up: when ready images exceed the
  /// memory the device allows.
  png,
}

/// The source and its preview played on one clock (ANIM-10). Each side used
/// to run its own image stream, which shows a frame only once it decodes and
/// counts the next from then, so a slow decode (AVIF) delayed that side for
/// good. Here the frame on screen follows the time since playing began, from
/// the source's durations (the encoder writes the same ones and verifies
/// them), and both sides always show the same frame.
class AnimationComparisonPlayer extends ChangeNotifier {
  AnimationComparisonPlayer._(
    this.frames,
    this._ready,
    this._png,
    this._durations,
    this._repetitions,
  ) : _ends = _cumulative(_durations) {
    _live++;
  }

  /// Players not yet disposed: their frames are still in memory.
  @visibleForTesting
  static int get live => _live;
  static int _live = 0;

  /// Decodes both files whole before playing. Ready images when their size
  /// fits [room] (the memory the device allows now, from [HeavyWork]; none
  /// reported, as on the simulator: ready), PNG otherwise. Throws when a side
  /// cannot be read or the two do not have the same frames.
  static Future<AnimationComparisonPlayer> prepare(
    Uint8List original,
    Uint8List preview, {
    Future<int?> Function()? room,
    bool Function()? cancelled,
  }) async {
    final codecs = await Future.wait([
      openImageSequence(original, maxEdge: _maxEdge),
      openImageSequence(preview, maxEdge: _maxEdge),
    ]);
    final (source, result) = (codecs[0], codecs[1]);
    final images = <(ui.Image, ui.Image)>[];
    final pngs = <(Uint8List, Uint8List)>[];
    try {
      final count = source.frameCount;
      if (count < 1 || result.frameCount != count) {
        throw StateError('Comparison frames differ');
      }
      final durations = <Duration>[];
      var frames = ComparisonFrames.ready;
      for (var i = 0; i < count; i++) {
        if (cancelled?.call() ?? false) throw const _Cancelled();
        final pair = await Future.wait([
          source.getNextFrame(),
          result.getNextFrame(),
        ]);
        durations.add(pair[0].duration);
        final shown = (pair[0].image, pair[1].image);
        if (i == 0) {
          final bytes =
              count *
              (_pixels(shown.$1) + _pixels(shown.$2)) *
              4; // RGBA, both sides
          final allowed = await (room ?? HeavyWork.instance.room)();
          if (allowed != null && bytes > allowed) {
            frames = ComparisonFrames.png;
          }
        }
        if (frames == ComparisonFrames.ready) {
          images.add(shown);
        } else {
          pngs.add((await _toPng(shown.$1), await _toPng(shown.$2)));
          shown.$1.dispose();
          shown.$2.dispose();
        }
      }
      return AnimationComparisonPlayer._(
        frames,
        images,
        pngs,
        durations,
        source.repetitionCount,
      );
    } catch (_) {
      for (final (a, b) in images) {
        a.dispose();
        b.dispose();
      }
      rethrow;
    } finally {
      source.dispose();
      result.dispose();
    }
  }

  static const _maxEdge = 2048;

  static int _pixels(ui.Image image) => image.width * image.height;

  static Future<Uint8List> _toPng(ui.Image image) async {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) throw StateError('PNG conversion failed');
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  }

  /// When each frame ends within one play. A zero duration still shows its
  /// frame, for a millisecond.
  static List<Duration> _cumulative(List<Duration> durations) {
    var at = Duration.zero;
    return [
      for (final d in durations)
        at += d < const Duration(milliseconds: 1)
            ? const Duration(milliseconds: 1)
            : d,
    ];
  }

  final ComparisonFrames frames;
  final List<(ui.Image, ui.Image)> _ready;
  final List<(Uint8List, Uint8List)> _png;
  final List<Duration> _durations;
  final List<Duration> _ends;

  /// Plays after the first: -1 forever (Flutter's codec convention).
  final int _repetitions;

  Ticker? _ticker;
  int _index = 0;
  (ui.Image, ui.Image)? _decoded; // PNG mode: the pair on screen
  int? _decoding; // PNG mode: the frame being decoded
  bool _disposed = false;

  int get frameCount => _durations.length;

  /// The frame both sides show.
  int get index => _index;

  ui.Image? get before => _pair?.$1;
  ui.Image? get after => _pair?.$2;

  (ui.Image, ui.Image)? get _pair => switch (frames) {
    ComparisonFrames.ready => _ready[_index],
    ComparisonFrames.png => _decoded,
  };

  /// Starts at the first frame.
  void play(TickerProvider vsync) {
    _ticker?.dispose();
    _index = 0;
    _ticker = vsync.createTicker(_tick)..start();
    if (frames == ComparisonFrames.png) _load(0);
    notifyListeners();
  }

  /// The frame for [elapsed] since playing began; the last once the plays
  /// run out.
  @visibleForTesting
  int frameAt(Duration elapsed) {
    final cycle = _ends.last;
    final plays = elapsed.inMicroseconds ~/ cycle.inMicroseconds;
    if (_repetitions >= 0 && plays > _repetitions) return frameCount - 1;
    final within = Duration(
      microseconds: elapsed.inMicroseconds % cycle.inMicroseconds,
    );
    for (var i = 0; i < _ends.length; i++) {
      if (within < _ends[i]) return i;
    }
    return frameCount - 1;
  }

  void _tick(Duration elapsed) {
    final next = frameAt(elapsed);
    if (_repetitions >= 0 &&
        elapsed.inMicroseconds ~/ _ends.last.inMicroseconds > _repetitions) {
      _ticker?.stop();
    }
    if (next == _index) return;
    switch (frames) {
      case ComparisonFrames.ready:
        _index = next;
        notifyListeners();
      case ComparisonFrames.png:
        // The clock runs on: a frame that decodes late is skipped, so the
        // speed stays the real one.
        if (_decoding == null) _load(next);
    }
  }

  Future<void> _load(int i) async {
    _decoding = i;
    try {
      final (a, b) = _png[i];
      final pair = await Future.wait([_decodePng(a), _decodePng(b)]);
      if (_disposed) {
        pair[0].dispose();
        pair[1].dispose();
        return;
      }
      final old = _decoded;
      _decoded = (pair[0], pair[1]);
      _index = i;
      old?.$1.dispose();
      old?.$2.dispose();
      notifyListeners();
    } finally {
      _decoding = null;
    }
  }

  static Future<ui.Image> _decodePng(Uint8List png) async {
    final codec = await ui.instantiateImageCodec(png);
    try {
      return (await codec.getNextFrame()).image;
    } finally {
      codec.dispose();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _live--;
    _ticker?.dispose();
    for (final (a, b) in _ready) {
      a.dispose();
      b.dispose();
    }
    _decoded?.$1.dispose();
    _decoded?.$2.dispose();
    super.dispose();
  }
}

class _Cancelled implements Exception {
  const _Cancelled();
}

/// One side of [AnimationComparisonPlayer], filling its box.
class AnimationComparisonSide extends StatelessWidget {
  const AnimationComparisonSide({
    required this.player,
    required this.after,
    super.key,
  });

  final AnimationComparisonPlayer player;
  final bool after;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: player,
    builder: (context, _) => SizedBox.expand(
      child: RawImage(
        // RawImage owns and disposes what it is given: a handle of its own.
        image: (after ? player.after : player.before)?.clone(),
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
      ),
    ),
  );
}

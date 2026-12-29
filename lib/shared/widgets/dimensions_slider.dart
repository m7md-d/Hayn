import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/l10n/app_localizations.dart';
import '../../features/image_ops/domain/image_scale.dart';
import 'controls.dart';

/// Where the dimensions slider's thumb goes for where the finger is, over one
/// drag. In pixels of the image's short side.
///
/// A known size (1080, 720…) catches a thumb that comes near it, holds it a
/// moment, then leaves it alone until the finger has gone and a short time has
/// passed, so the sizes beside it can be picked. A slow finger moves the thumb
/// less than itself: a point of the track is several pixels of a large photo,
/// and 721 would lie between two of them.
class SizeMagnet {
  SizeMagnet({
    required this.value,
    required this.min,
    required this.max,
    required this.known,
    required this.perPoint,
  }) : _free = known.contains(value) ? value : null;

  final double min;
  final double max;
  final List<double> known;

  /// Image pixels in one logical pixel of the track.
  final double perPoint;

  /// The thumb.
  double value;

  double? _finger;
  Duration _at = Duration.zero;

  /// Of the finger, in logical pixels a second.
  double _speed = 0;

  double? _held;
  Duration _heldAt = Duration.zero;
  double _heldFinger = 0;

  /// The size left alone, and since when.
  double? _free;
  Duration _freeAt = Duration.zero;

  static const hold = Duration(milliseconds: 350);
  static const cooldown = Duration(milliseconds: 1200);

  /// A finger this near the thumb takes hold of it instead of moving it.
  static const _grab = 24.0;
  static const _slow = 15.0, _fast = 60.0;

  /// Past this the finger is on its way elsewhere.
  static const _passing = 700.0;

  /// How far [size] reaches: six points, less where another is close.
  double _reach(double size) {
    var reach = 6 * perPoint;
    for (final other in [...known, max]) {
      if (other != size) {
        reach = math.min(reach, (other - size).abs() * .3);
      }
    }
    return reach;
  }

  /// The finger is at [finger]; true when a known size just caught the thumb.
  bool move(double finger, Duration now) {
    final last = _finger;
    final seconds = math.max((now - _at).inMicroseconds, 1000) / 1e6;
    _finger = finger;
    _at = now;
    if (last == null) {
      _freeAt = now;
      if ((finger - value).abs() <= _grab * perPoint) return false;
      value = finger;
      return _catch(now);
    }
    final moved = finger - last;
    // Over the last 40 ms or so: a rest is no speed.
    final kept = math.exp(-seconds / .04);
    _speed = _speed * kept + moved.abs() / perPoint / seconds * (1 - kept);
    if (_held case final held?) {
      if (now - _heldAt < hold &&
          (finger - _heldFinger).abs() < 2 * _reach(held)) {
        return false;
      }
      _held = null;
      _free = held;
      _freeAt = now;
    }
    if (finger <= min || finger >= max) {
      value = finger.clamp(min, max);
      return false;
    }
    final fast = ((_speed - _slow) / (_fast - _slow)).clamp(0.0, 1.0);
    final fine = math.min(1.0, .5 / perPoint);
    var next = value + moved * (fine + (1 - fine) * fast);
    // A quick finger takes the thumb back under it, never backwards.
    next +=
        (finger - next) * fast * math.min(1, moved.abs() / perPoint / _grab);
    next = moved > 0 ? math.max(value, next) : math.min(value, next);
    value = next.clamp(min, max);
    return _speed < _passing && _catch(now);
  }

  bool _catch(Duration now) {
    for (final size in known) {
      final near = (value - size).abs() <= _reach(size);
      if (size == _free) {
        if (!near && now - _freeAt >= cooldown) _free = null;
        continue;
      }
      if (!near) continue;
      value = size;
      _held = size;
      _heldAt = now;
      _heldFinger = _finger!;
      return true;
    }
    return false;
  }
}

/// The size a photo is compressed to, as a share of its sides (IMG-78). The
/// thumb moves by pixels of the short side; the screen hears the choice where
/// the drag ends, as the quality slider's.
class DimensionsSlider extends StatefulWidget {
  const DimensionsSlider({
    required this.size,
    required this.scale,
    required this.minScale,
    required this.onChanged,
    super.key,
  });

  /// The photo's upright size; null until it is read.
  final ImageSize? size;
  final double scale;
  final double minScale;
  final ValueChanged<double> onChanged;

  static const knownSides = [2160, 1440, 1080, 720, 480];

  /// "67% (1280×720)": never 100% for a smaller size.
  static String label(ImageSize size, double scale) {
    final out = scaledSize(size.width, size.height, scale);
    return '${percent(scale)} (${out.width}×${out.height})';
  }

  static String percent(double scale) =>
      '${scale >= 1 ? 100 : (scale * 100).round().clamp(1, 99)}%';

  @override
  State<DimensionsSlider> createState() => _DimensionsSliderState();
}

class _DimensionsSliderState extends State<DimensionsSlider> {
  static final _clock = Stopwatch()..start();

  /// The drag under way; null when none is.
  SizeMagnet? _drag;

  /// Fingers down: without one, a change is a screen reader's or a key's.
  int _touches = 0;
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final size = widget.size;
    final short = size == null
        ? 100.0
        : math.min(size.width, size.height).toDouble();
    final min = math.max(1, (short * widget.minScale).round()).toDouble();
    final value = (_dragging ?? (short * widget.scale).roundToDouble()).clamp(
      min,
      short,
    );
    double scaleOf(double side) =>
        side >= short ? 1 : side.roundToDouble() / short;
    String text(double side) => size == null
        ? DimensionsSlider.percent(scaleOf(side))
        : DimensionsSlider.label(size, scaleOf(side));

    final slider = LayoutBuilder(
      builder: (context, box) => Listener(
        onPointerDown: (_) => _touches++,
        onPointerUp: (_) => _touches--,
        onPointerCancel: (_) => _touches--,
        child: HaynValueSlider(
          label: l.metaDimensions,
          // Kept left to right inside Arabic.
          valueLabel: '\u2066${text(value)}\u2069',
          semanticFormatter: text,
          value: value,
          min: min,
          max: short,
          haptics: false,
          onChangeStart: (_) => _drag = _touches == 0
              ? null
              : SizeMagnet(
                  value: value,
                  min: min,
                  max: short,
                  known: [
                    for (final side in DimensionsSlider.knownSides)
                      if (side >= min && side < short) side.toDouble(),
                  ],
                  // The track ends a thumb's halo before each side.
                  perPoint: (short - min) / math.max(1, box.maxWidth - 48),
                ),
          onChanged: (v) {
            final drag = _drag;
            if (drag != null && drag.move(v, _clock.elapsed)) {
              HapticFeedback.selectionClick();
            }
            setState(() => _dragging = drag?.value ?? v);
          },
          onChangeEnd: (_) {
            final side = _dragging;
            setState(() => _drag = _dragging = null);
            if (side == null) return;
            final scale = scaleOf(side);
            if (scale != widget.scale) widget.onChanged(scale);
          },
        ),
      ),
    );
    if (size != null && min < short) return slider;
    return IgnorePointer(child: Opacity(opacity: .5, child: slider));
  }
}

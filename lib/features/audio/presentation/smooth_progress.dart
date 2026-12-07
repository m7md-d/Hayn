import 'dart:math' as math;

// ─────────────────────────────────────────────────────────────────────────────
// KeyframeProgressInterpolator — turns coarse chunk-completion progress updates
// (e.g. 0.0 -> 0.05 -> 0.24 -> 0.57 -> 0.87 -> 1.0) into a continuous 60/120fps
// curve with zero sudden jumps.
//
// Each native update acts as a keyframe:
//   - Measures smoothed velocity from elapsed time between keyframes.
//   - Glides smoothly forward between keyframes up to a soft lookahead ceiling.
//   - Smoothly eases forward (never snaps) when a real keyframe arrives ahead.
//   - Never moves backwards.
// ─────────────────────────────────────────────────────────────────────────────

class KeyframeProgressInterpolator {
  KeyframeProgressInterpolator({double? estimatedDurationSeconds})
      : _velocity = estimatedDurationSeconds != null &&
                estimatedDurationSeconds > 0
            ? (1.0 / math.max(1.5, estimatedDurationSeconds)).clamp(0.004, 0.35)
            : 0.06;

  double _displayed = 0.0;
  double _keyframe = 0.0;
  double _ceiling = 0.14;
  double _lastStep = 0.14;
  double _velocity;
  bool _completed = false;

  Duration _lastKeyframeTime = Duration.zero;
  Duration? _lastTickTime;

  double get value => _displayed;
  bool get isSettledAtDone => _completed && _displayed >= 0.999;

  void reset({double? estimatedDurationSeconds}) {
    _displayed = 0.0;
    _keyframe = 0.0;
    _ceiling = 0.14;
    _lastStep = 0.14;
    _velocity = estimatedDurationSeconds != null && estimatedDurationSeconds > 0
        ? (1.0 / math.max(1.5, estimatedDurationSeconds)).clamp(0.004, 0.35)
        : 0.06;
    _completed = false;
    _lastKeyframeTime = Duration.zero;
    _lastTickTime = null;
  }

  /// Registers a real progress keyframe from the native engine (`0.0 .. 1.0`).
  void pushKeyframe(double progress, Duration now) {
    final p = progress.clamp(0.0, 1.0);
    if (p >= 0.999) {
      markCompleted(now);
      return;
    }
    if (p <= _keyframe) return;

    final deltaP = p - _keyframe;
    final dtSec = (now - _lastKeyframeTime).inMicroseconds / 1_000_000.0;
    if (dtSec > 0.05 && deltaP > 0.005) {
      final measuredV = (deltaP / dtSec).clamp(0.002, 1.5);
      _velocity = _velocity * 0.55 + measuredV * 0.45;
    }
    if (deltaP > 0.02) {
      _lastStep = deltaP;
    }
    _keyframe = p;
    _lastKeyframeTime = now;
    // Allow gentle lookahead toward the next expected chunk without hitting 1.0.
    _ceiling = math.min(0.985, _keyframe + math.max(0.06, _lastStep * 0.9));
  }

  /// Signals completion so the bar glides smoothly to 1.0 instead of snapping.
  void markCompleted(Duration now) {
    _completed = true;
    _keyframe = 1.0;
    _ceiling = 1.0;
    _lastKeyframeTime = now;
  }

  /// Advances the displayed progress by one frame at timestamp `now`.
  double tick(Duration now) {
    final prev = _lastTickTime;
    _lastTickTime = now;
    if (prev == null) return _displayed;
    final dt = ((now - prev).inMicroseconds / 1_000_000.0).clamp(0.0, 0.1);
    if (dt <= 0) return _displayed;

    if (_completed) {
      // Smooth ~160ms glide to 1.0 on finish.
      final alpha = 1.0 - math.exp(-dt / 0.085);
      _displayed += (1.0 - _displayed) * alpha;
      if (1.0 - _displayed < 0.0015) _displayed = 1.0;
      return _displayed;
    }

    if (_displayed < _keyframe) {
      // Catch up smoothly to a real keyframe that arrived ahead of prediction.
      final catchAlpha = 1.0 - math.exp(-dt / 0.14);
      final target = math.min(_ceiling, _keyframe + _velocity * 0.12);
      final next = _displayed + (target - _displayed) * catchAlpha;
      _displayed = math.max(_displayed, math.min(next, _ceiling));
    } else if (_displayed < _ceiling) {
      // Glide smoothly at observed velocity, easing down as we near ceiling.
      final remaining = (_ceiling - _displayed).clamp(0.0, 1.0);
      final span = math.max(0.05, _ceiling - _keyframe);
      final easeFactor = (remaining / span).clamp(0.08, 1.0);
      final step = _velocity * easeFactor * dt;
      _displayed = math.min(_ceiling, _displayed + step);
    }
    return _displayed;
  }
}

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../app/l10n/app_localizations.dart';
import '../../../../app/theme/app_theme_extension.dart';
import '../../../../app/theme/design_tokens.dart';
import '../../../../core/diagnostics/media_diagnostics.dart';
import '../../data/ffmpeg_runner.dart';
import '../../data/frame_times.dart';

class VideoTimeline extends StatefulWidget {
  const VideoTimeline({
    this.path,
    required this.duration,
    required this.start,
    required this.end,
    required this.onChanged,
    this.onTapPosition,
    this.minimumLength = 0.5,
    this.lower = 0,
    this.upper,
    super.key,
  });

  final String? path;
  final double duration;
  final double start;
  final double end;
  final double minimumLength;
  final void Function(double start, double end) onChanged;
  final ValueChanged<double>? onTapPosition;

  /// The part of the video the range may occupy; the whole video by default.
  final double lower;
  final double? upper;

  @override
  State<VideoTimeline> createState() => _VideoTimelineState();
}

class _VideoTimelineState extends State<VideoTimeline> {
  static const _handleWidth = 24.0;
  static const _stripHeight = 54.0;
  static const _holdDuration = Duration(milliseconds: 400);
  static const _stationaryRadius = 6.0;
  static const _sampleCount = 8;

  late List<double> _boundaries = [0, widget.duration];
  bool _indexed = false;
  final _thumbnails = <int, Future<Uint8List?>>{};

  /// The strip's keyframes by asked time, apart from the zoom's exact
  /// frames: one frame key must not hold the keyframe before it (T2).
  final _keyframes = <int, Future<Uint8List?>>{};
  // FFmpeg and FFprobe sessions here run one after another (UI follow-up,
  // 2026-12-08); the index from the tables is not one of them (T2).
  Future<void> _decoding = Future.value();
  FfmpegRun? _decodingFrame;
  FfmpegRun? _indexing;

  int? _pointer;
  bool? _opening;
  double _pointerX = 0;
  double _stationaryX = 0;
  double _anchorTime = 0;
  double _secondsPerPixel = 0;
  double _anchorFraction = 0;
  double? _zoomSpan;
  double? _dragPosition;
  Timer? _hold;

  // Moving the whole selection: the start and length when the drag began,
  // and the unsnapped distance travelled since.
  bool _shifting = false;
  double _shiftStart = 0;
  double _shiftLength = 0;
  double _shiftDistance = 0;

  static const _epsilon = .0000005;
  double get _lower => widget.lower.clamp(0.0, widget.duration);
  double get _upper =>
      (widget.upper ?? widget.duration).clamp(_lower, widget.duration);

  @override
  void initState() {
    super.initState();
    if (widget.path case final path?) unawaited(_index(path));
  }

  Future<void> _index(String path) async {
    try {
      var timestamps = await VideoFrameTimes.fromTables(path, allowHdr: true);
      if (timestamps == null && mounted) {
        // FFprobe after the thumbnails already asked for, and before the
        // next; cancelled when the strip goes (T1, VID-47).
        final probe = _decoding.then<List<int>>(
          (_) => mounted
              ? FfmpegRunner.stillFrameTimes(
                  path,
                  allowHdr: true,
                  onStarted: (run) {
                    _indexing = run;
                    if (!mounted) unawaited(run.cancel());
                  },
                )
              : const <int>[],
        );
        _decoding = probe.then<void>((_) {}, onError: (_) {});
        try {
          timestamps = await probe;
        } finally {
          _indexing = null;
        }
      }
      final times = timestamps;
      if (!mounted || times == null || times.isEmpty) return;
      final duration = widget.duration;
      setState(() {
        _boundaries = [
          0,
          for (final time in times)
            if (time > 0 && time / Duration.microsecondsPerSecond < duration)
              time / Duration.microsecondsPerSecond,
          duration,
        ];
        _indexed = true;
        // What was asked by time is now the frame it showed (T2).
        final asked = Map.of(_thumbnails);
        _thumbnails.clear();
        for (final MapEntry(:key, :value) in asked.entries) {
          _thumbnails.putIfAbsent(_frameKey(key), () => value);
        }
      });
      if (_pointer != null) _waitForHold();
    } catch (_) {
      if (!mounted) return;
      MediaDiagnostics.record(
        MediaBackend.ffmpeg,
        MediaOperation.probe,
        MediaDiagnosticCode.exception,
      );
    }
  }

  double _bound(double time, {required bool open}) {
    final min = open ? _lower : widget.start;
    final max = open ? widget.end : _upper;
    if (!_indexed) {
      final length = widget.minimumLength.clamp(0.0, max - min);
      return time.clamp(open ? min : min + length, open ? max - length : max);
    }
    final first = _atOrAfter(open ? min - _epsilon : min + _epsilon);
    final last = _atOrAfter(open ? max : max + _epsilon) - 1;
    if (first > last) return open ? widget.start : widget.end;
    final next = _atOrAfter(time).clamp(first, last);
    final before = math.max(first, next - 1);
    return (time - _boundaries[before]).abs() < (time - _boundaries[next]).abs()
        ? _boundaries[before]
        : _boundaries[next];
  }

  void _start(PointerDownEvent event, bool open, double width) {
    if (_pointer != null || width <= 0 || widget.duration <= 0) return;
    _pointer = event.pointer;
    _opening = open;
    _pointerX = event.position.dx;
    _anchorTime = open ? widget.start : widget.end;
    _secondsPerPixel = widget.duration / width;
    _waitForHold();
  }

  void _waitForHold() {
    _hold?.cancel();
    _stationaryX = _pointerX;
    if (!_indexed || _zoomSpan != null) return;
    _hold = Timer(_holdDuration, () {
      final open = _opening;
      if (open == null) return;
      _anchorTime = open ? widget.start : widget.end;
      _anchorFraction = (_anchorTime / widget.duration).clamp(0.0, 1.0);
      _dragPosition = _anchorTime;
      final frame = _nearestIndex(_anchorTime);
      final lastBoundary = _boundaries.length - 1;
      final first = (frame - 5)
          .clamp(0, math.max(0, lastBoundary - 10))
          .toInt();
      final last = math.min(lastBoundary, first + 10);
      final span = _boundaries[last] - _boundaries[first];
      if (span <= 0 || span >= widget.duration) return;
      setState(() => _zoomSpan = span);
    });
  }

  void _move(PointerMoveEvent event, double width) {
    final open = _opening;
    if (event.pointer != _pointer || open == null || width <= 0) return;
    _pointerX = event.position.dx;
    final span = _zoomSpan;
    final scale = span == null ? _secondsPerPixel : span / width;
    final previous = open ? widget.start : widget.end;
    // Keep sub-frame motion until it crosses a real frame boundary.
    _dragPosition = ((_dragPosition ?? previous) + event.delta.dx * scale)
        .clamp(open ? _lower : widget.start, open ? widget.end : _upper);
    final snapped = _bound(_dragPosition!, open: open);
    if (snapped != previous) {
      if (_indexed) unawaited(HapticFeedback.selectionClick());
      widget.onChanged(
        open ? snapped : widget.start,
        open ? widget.end : snapped,
      );
    }
    if (span == null && (_pointerX - _stationaryX).abs() > _stationaryRadius) {
      _waitForHold();
    }
  }

  void _finish(PointerEvent event) {
    if (event.pointer != _pointer) return;
    _hold?.cancel();
    setState(() {
      _pointer = null;
      _opening = null;
      _shifting = false;
      _zoomSpan = null;
      _dragPosition = null;
    });
  }

  // Raw pointer events like the handles: a gesture recognizer here competes
  // with the sheet and the page scroll and can lose the drag mid-way.
  void _startShift(PointerDownEvent event, double width) {
    if (_pointer != null || width <= 0 || widget.duration <= 0) return;
    _pointer = event.pointer;
    _shifting = true;
    _shiftStart = widget.start;
    _shiftLength = widget.end - widget.start;
    _shiftDistance = 0;
    _secondsPerPixel = widget.duration / width;
  }

  void _shift(PointerMoveEvent event) {
    if (event.pointer != _pointer || !_shifting) return;
    final origin = _shiftStart;
    final length = _shiftLength;
    // Keep the travelled distance inside the limits: pushing past an edge
    // must not store motion the finger then has to undo.
    _shiftDistance = (_shiftDistance + event.delta.dx * _secondsPerPixel)
        .clamp(_lower - origin, math.max(_lower, _upper - length) - origin)
        .toDouble();
    final wanted = origin + _shiftDistance;
    var start = wanted;
    var end = wanted + length;
    if (_indexed) {
      // Snap the leading edge, then the trailing edge to the frame nearest
      // the original length, so the length never creeps across drags.
      final last = _boundaries.length - 1;
      var first = _nearestIndex(wanted);
      if (_boundaries[first] < _lower - _epsilon) {
        first = math.min(last, first + 1);
      }
      start = _boundaries[first];
      var index = _nearestIndex(start + length);
      if (_boundaries[index] <= start) index = math.min(last, index + 1);
      if (_boundaries[index] > _upper + _epsilon) index -= 1;
      end = _boundaries[index];
      if (end <= start) return;
    }
    if (start == widget.start && end == widget.end) return;
    if (_indexed) unawaited(HapticFeedback.selectionClick());
    widget.onChanged(start, end);
  }

  int _atOrAfter(double value) {
    var low = 0;
    var high = _boundaries.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (_boundaries[mid] < value) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  int _nearestIndex(double value) {
    final next = math.min(_boundaries.length - 1, _atOrAfter(value));
    if (next > 0 &&
        value - _boundaries[next - 1] <= _boundaries[next] - value) {
      return next - 1;
    }
    return next;
  }

  /// The thumbnail's key, and the time read: a microsecond before [us],
  /// which FFmpeg answers with the first frame at or after it. Once indexed,
  /// that frame's own time, so the strip and the zoomed frames share one
  /// image of the same frame (T2).
  int _frameKey(int us) {
    if (!_indexed) return us;
    final at = _atOrAfter(us / Duration.microsecondsPerSecond);
    // The last boundary is the end of the video, not a frame.
    if (at >= _boundaries.length - 1) return us;
    return math.max(
      0,
      (_boundaries[at] * Duration.microsecondsPerSecond).round() - 1,
    );
  }

  /// [keyframe]: the strip's picture, the keyframe at or before [seconds],
  /// one frame decoded (user decision 2026-12-20, T2). Otherwise the exact
  /// frame, which the zoom asks for to trim to the frame.
  Future<Uint8List?> _thumbnail(double seconds, {bool keyframe = false}) {
    final us = (seconds * Duration.microsecondsPerSecond).round();
    final cache = keyframe ? _keyframes : _thumbnails;
    final timestamp = keyframe ? us : _frameKey(math.max(0, us - 1));
    final cached = cache.remove(timestamp);
    if (cached != null) {
      cache[timestamp] = cached;
      return cached;
    }
    // Still wanted while in the cache, under its time or, once indexed, its
    // frame: a position scrolled away is not read.
    late final Future<Uint8List?> next;
    next = _decoding.then((_) async {
      if (!mounted || !cache.containsValue(next)) return null;
      try {
        return await FfmpegRunner.videoStill(
          widget.path!,
          timestampUs: timestamp,
          maxEdge: 160,
          keyframe: keyframe,
          onStarted: (run) async {
            _decodingFrame = run;
            if (!mounted) await run.cancel();
          },
        );
      } catch (_) {
        // Keep the time selection usable when one thumbnail cannot decode.
        return null;
      } finally {
        _decodingFrame = null;
      }
    });
    cache[timestamp] = next;
    if (cache.length > 28) cache.remove(cache.keys.first);
    _decoding = next.then<void>((_) {});
    return next;
  }

  @override
  void dispose() {
    _hold?.cancel();
    unawaited(_decodingFrame?.cancel());
    unawaited(_indexing?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final l = AppLocalizations.of(context);
    final span = _zoomSpan ?? widget.duration;
    if (span <= 0) return const SizedBox(height: _stripHeight);
    final zoomed = _zoomSpan != null;
    final left = zoomed
        ? (_anchorTime - span * _anchorFraction).clamp(
            0.0,
            widget.duration - span,
          )
        : 0.0;

    return LayoutBuilder(
      builder: (context, constraints) {
        const inset = _handleWidth / 2;
        final width = constraints.maxWidth - _handleWidth;
        if (width <= 0) return const SizedBox(height: _stripHeight);
        double x(double time) => (time - left) / span * width;
        final start = x(widget.start).clamp(0.0, width);
        final end = x(widget.end).clamp(0.0, width);
        return SizedBox(
          height: _stripHeight,
          child: Stack(
            fit: StackFit.expand,
            clipBehavior: Clip.none,
            children: [
              Positioned.fill(
                left: inset,
                right: inset,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  child: ColoredBox(
                    color: hc.surfaceSunken,
                    child: widget.path == null
                        ? null
                        : _previewStrip(
                            width: width,
                            left: left,
                            span: span,
                            zoomed: zoomed,
                          ),
                  ),
                ),
              ),
              if (start > 0)
                Positioned(
                  left: inset,
                  width: start,
                  top: 0,
                  bottom: 0,
                  child: const ColoredBox(color: Colors.black54),
                ),
              if (end < width)
                Positioned(
                  left: end + inset,
                  right: inset,
                  top: 0,
                  bottom: 0,
                  child: const ColoredBox(color: Colors.black54),
                ),
              Positioned(
                left: start + inset,
                width: end - start,
                top: 0,
                bottom: 0,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border.symmetric(
                      horizontal: BorderSide(color: hc.accent, width: 2),
                    ),
                  ),
                ),
              ),
              if (widget.onTapPosition case final onTapPosition?)
                Positioned.fill(
                  left: inset,
                  right: inset,
                  child: GestureDetector(
                    key: const ValueKey('timeline-position'),
                    behavior: HitTestBehavior.opaque,
                    onTapUp: (details) {
                      final time =
                          left + span * details.localPosition.dx / width;
                      onTapPosition(
                        _indexed ? _boundaries[_nearestIndex(time)] : time,
                      );
                    },
                  ),
                ),
              if (!zoomed && end > start)
                Positioned(
                  left: start + inset,
                  width: end - start,
                  top: 0,
                  bottom: 0,
                  // Translucent: a tap without movement still reaches the
                  // position layer underneath.
                  child: Listener(
                    key: const ValueKey('trim-range'),
                    behavior: HitTestBehavior.translucent,
                    onPointerDown: (event) => _startShift(event, width),
                    onPointerMove: _shift,
                    onPointerUp: _finish,
                    onPointerCancel: _finish,
                  ),
                ),
              for (final open in [true, false])
                if (!zoomed || open == _opening)
                  Positioned(
                    left: open ? start : end,
                    width: _handleWidth,
                    top: 0,
                    bottom: 0,
                    child: Semantics(
                      label: open ? l.videoEditorStart : l.videoEditorEnd,
                      slider: true,
                      onIncrease: () => _adjust(open, 1),
                      onDecrease: () => _adjust(open, -1),
                      child: Listener(
                        key: ValueKey(open ? 'trim-start' : 'trim-end'),
                        onPointerDown: (event) => _start(event, open, width),
                        onPointerMove: (event) => _move(event, width),
                        onPointerUp: _finish,
                        onPointerCancel: _finish,
                        behavior: HitTestBehavior.opaque,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: hc.accent,
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                          ),
                          child: const Center(
                            child: SizedBox(
                              width: 3,
                              height: 18,
                              child: ColoredBox(color: Colors.white),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
            ],
          ),
        );
      },
    );
  }

  Widget _previewStrip({
    required double width,
    required double left,
    required double span,
    required bool zoomed,
  }) {
    if (!zoomed) {
      // Time runs left to right like the handles, in every language.
      return Row(
        textDirection: TextDirection.ltr,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < _sampleCount; i++)
            Expanded(
              child: _preview(span * (i + .5) / _sampleCount, keyframe: true),
            ),
        ],
      );
    }

    final atLeft = _atOrAfter(left);
    final first = atLeft > 0 && _boundaries[atLeft] > left
        ? atLeft - 1
        : atLeft;
    final last = _atOrAfter(
      left + span,
    ).clamp(first + 1, _boundaries.length - 1);
    double x(double time) => ((time - left) / span).clamp(0.0, 1.0) * width;
    return Stack(
      children: [
        for (var i = first; i < last; i++)
          Positioned(
            left: x(_boundaries[i]),
            right: width - x(_boundaries[i + 1]),
            top: 0,
            bottom: 0,
            child: _preview(_boundaries[i]),
          ),
      ],
    );
  }

  Widget _preview(double time, {bool keyframe = false}) =>
      FutureBuilder<Uint8List?>(
        future: _thumbnail(time, keyframe: keyframe),
        builder: (context, state) => switch (state.data) {
          final bytes? => Image.memory(
            bytes,
            fit: BoxFit.cover,
            cacheWidth: 120,
          ),
          null => const SizedBox.expand(),
        },
      );

  void _adjust(bool open, int direction) {
    final previous = open ? widget.start : widget.end;
    final index = (_nearestIndex(previous) + direction).clamp(
      0,
      _boundaries.length - 1,
    );
    final next = _bound(
      _indexed
          ? _boundaries[index]
          : previous + direction * widget.minimumLength,
      open: open,
    );
    if (next == previous) return;
    if (_indexed) unawaited(HapticFeedback.selectionClick());
    widget.onChanged(open ? next : widget.start, open ? widget.end : next);
  }
}

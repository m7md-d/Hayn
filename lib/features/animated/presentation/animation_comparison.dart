import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/presentation/widgets/animated_asset_image.dart';
import '../../settings/providers/advanced_preferences.dart';
import '../data/photo_animation.dart';
import '../data/photo_animation_task.dart';
import 'animation_comparison_player.dart';

/// A moving image against its real encode with the given settings, both on
/// one clock (ANIM-10). A change of settings encodes again. For the screen
/// that compresses one, and a batch's preview of one (AUD-57).
class AnimationComparison extends ConsumerStatefulWidget {
  const AnimationComparison({
    required this.assetId,
    required this.bytes,
    required this.sourceSize,
    required this.format,
    required this.maxEdge,
    required this.quality,
    required this.onEncoded,
    this.failed = false,
    this.onZoomStateChanged,
    super.key,
  });

  final String assetId;
  final Uint8List bytes;

  /// Null until it is read; nothing is encoded before.
  final Size? sourceSize;
  final PhotoFormat format;
  final int? maxEdge;
  final int quality;

  /// The encode's size in bytes, once it plays.
  final ValueChanged<int> onEncoded;

  /// The source could not be read.
  final bool failed;
  final ValueChanged<bool>? onZoomStateChanged;

  @override
  ConsumerState<AnimationComparison> createState() =>
      _AnimationComparisonState();
}

/// Whether [context]'s box is out of view in the list around it: past its
/// edge, or only kept alive.
@visibleForTesting
bool scrolledOut(BuildContext context) {
  final list = Scrollable.maybeOf(context)?.context.findRenderObject();
  final box = context.findRenderObject();
  if (list is! RenderBox || box is! RenderBox || !box.hasSize) return false;
  final at = MatrixUtils.transformRect(
    box.getTransformTo(list),
    Offset.zero & box.size,
  );
  // Only kept alive, it has no place in the list.
  return !at.isFinite || !at.overlaps(Offset.zero & list.size);
}

class _AnimationComparisonState extends ConsumerState<AnimationComparison>
    with TickerProviderStateMixin, AutomaticKeepAliveClientMixin {
  late final ImageProvider? _original = animatedAssetImage(widget.bytes);
  bool _failed = false;
  bool _previewReady = false;
  int _generation = 0;
  Timer? _debounce;
  PhotoAnimationTask? _previewTask;
  AnimationComparisonPlayer? _player;

  /// AVIF frames encoded, 0–1, and the time left at the rate since the
  /// first one (ANIM-11). Null until DarkLib reports.
  double? _encoded;
  Duration? _remaining;
  (Duration, double)? _firstEncoded;
  final Stopwatch _clock = Stopwatch()..start();

  /// Scrolled out of its screen's list, the encode and its frames stay.
  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void didUpdateWidget(AnimationComparison old) {
    super.didUpdateWidget(old);
    if (old.sourceSize != widget.sourceSize ||
        old.format != widget.format ||
        old.maxEdge != widget.maxEdge ||
        old.quality != widget.quality) {
      _refresh();
    }
  }

  void _refresh() {
    final generation = ++_generation;
    _debounce?.cancel();
    final previous = _previewTask;
    if (previous != null) unawaited(previous.cancel());
    _retire(_player);
    _failed = false;
    _previewReady = false;
    _player = null;
    _encoded = null;
    _remaining = null;
    _firstEncoded = null;
    final size = widget.sourceSize;
    if (size == null) return;
    _debounce = Timer(const Duration(milliseconds: 250), () async {
      final task = _previewTask = PhotoAnimationTask.recompress(
        sourceAssetId: widget.assetId,
        format: widget.format,
        maxEdge: widget.maxEdge,
        quality: widget.quality,
        smallAvif: ref.read(advancedSettingsProvider).smallAvif,
      )..onEncodeProgress = (done) => _onEncoded(generation, done);
      try {
        final preview = await task.preview(widget.bytes, size);
        bool stale() => !mounted || generation != _generation;
        if (stale()) return;
        // Both files decoded whole, then one clock for both (ANIM-10).
        final player = await AnimationComparisonPlayer.prepare(
          widget.bytes,
          preview,
          cancelled: stale,
        );
        if (stale()) {
          player.dispose();
          return;
        }
        // Keep the comparison widget mounted, including its zoom and divider.
        setState(() {
          _player = player;
          _previewReady = true;
        });
        player.play(this, hidden: () => scrolledOut(context));
        widget.onEncoded(preview.lengthInBytes);
      } catch (_) {
        if (mounted && generation == _generation) {
          MediaDiagnostics.record(
            MediaBackend.imageEncoder,
            MediaOperation.encode,
            MediaDiagnosticCode.exception,
          );
          setState(() => _failed = true);
        }
      } finally {
        if (identical(_previewTask, task)) _previewTask = null;
      }
    });
  }

  void _onEncoded(int generation, double done) {
    if (!mounted || generation != _generation) return;
    final now = _clock.elapsed;
    final first = _firstEncoded ??= (now, done);
    final (since, from) = first;
    setState(() {
      _encoded = done;
      _remaining = encodeRemaining(now - since, from, done);
    });
  }

  /// Disposed once the frame that still paints it has passed.
  void _retire(AnimationComparisonPlayer? player) {
    if (player == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => player.dispose());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    unawaited(_previewTask?.cancel());
    // The sides unmounted first and let go of their handles: this frees the
    // frames.
    _player?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final l = AppLocalizations.of(context);
    final player = _player;
    final remaining = _remaining;
    final failed = _failed || widget.failed;
    return HaynComparisonViewer(
      beforeLabel: l.compressOriginalLabel,
      afterLabel: l.compressPreviewLabel,
      before: player != null
          ? AnimationComparisonSide(player: player, after: false)
          : switch (_original) {
              final ImageProvider source => Image(
                image: source,
                width: double.infinity,
                height: double.infinity,
                fit: BoxFit.contain,
                gaplessPlayback: true,
                errorBuilder: (_, __, ___) => Text(l.compressPreviewFailed),
              ),
              _ => const SizedBox.shrink(),
            },
      after: player == null
          ? const SizedBox.shrink()
          : AnimationComparisonSide(player: player, after: true),
      afterReady: player != null,
      statusLabel: failed
          ? l.compressPreviewFailed
          : _previewReady
          ? null
          : remaining != null
          ? l.audioRemainingSeconds((remaining.inMilliseconds / 1000).ceil())
          : l.compressComputing,
      statusLoading: !failed && !_previewReady,
      statusProgress: failed || _previewReady ? null : _encoded,
      onZoomStateChanged: widget.onZoomStateChanged,
    );
  }
}

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/task_runner.dart';
import '../../../shared/file_size.dart';
import '../../../shared/widgets/widgets.dart';
import '../../image_ops/data/image_probe.dart';
import '../../library/presentation/widgets/animated_asset_image.dart';
import '../data/image_sequence.dart';
import '../data/photo_animation.dart';
import '../data/photo_animation_task.dart';
import 'animation_comparison_player.dart';

class CompressAnimationScreen extends ConsumerStatefulWidget {
  const CompressAnimationScreen({
    required this.assetId,
    required this.bytes,
    super.key,
  });

  final String assetId;
  final Uint8List bytes;

  @override
  ConsumerState<CompressAnimationScreen> createState() =>
      _CompressAnimationState();
}

class _CompressAnimationState extends ConsumerState<CompressAnimationScreen>
    with TickerProviderStateMixin {
  late final ImageProvider? _original = animatedAssetImage(widget.bytes);
  late PhotoFormat _format = switch (ImageProbe.sniff(widget.bytes)) {
    SniffedFormat.avif => PhotoFormat.avif,
    SniffedFormat.gif => PhotoFormat.gif,
    _ => PhotoFormat.webp,
  };
  int? _edge;
  double _quality = 75;
  Size? _sourceSize;
  bool _zoomLocked = false;
  bool _failed = false;
  bool _previewReady = false;
  int _generation = 0;
  Timer? _debounce;
  PhotoAnimationTask? _previewTask;
  AnimationComparisonPlayer? _player;
  int? _previewSize;

  /// AVIF frames encoded, 0–1, and the time left at the rate since the
  /// first one (ANIM-11). Null until DarkLib reports.
  double? _encoded;
  Duration? _remaining;
  (Duration, double)? _firstEncoded;
  final Stopwatch _clock = Stopwatch()..start();

  @override
  void initState() {
    super.initState();
    unawaited(_readSourceSize());
  }

  Future<void> _readSourceSize() async {
    try {
      final size = await animationDimensions(widget.bytes);
      if (!mounted) return;
      setState(() => _sourceSize = size);
      _refresh();
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.imageEncoder,
        MediaOperation.display,
        MediaDiagnosticCode.exception,
      );
      if (mounted) setState(() => _failed = true);
    }
  }

  PhotoAnimationTask _request() => PhotoAnimationTask.recompress(
    sourceAssetId: widget.assetId,
    format: _format,
    maxEdge: _edge,
    quality: _quality.round(),
  );

  void _refresh([VoidCallback? change]) {
    final generation = ++_generation;
    _debounce?.cancel();
    final previous = _previewTask;
    if (previous != null) unawaited(previous.cancel());
    _retire(_player);
    setState(() {
      change?.call();
      _failed = _sourceSize == null && _failed;
      _previewReady = false;
      _player = null;
      _previewSize = null;
      _encoded = null;
      _remaining = null;
      _firstEncoded = null;
    });
    final size = _sourceSize;
    if (size == null) return;
    _debounce = Timer(const Duration(milliseconds: 250), () async {
      final task = _previewTask = _request()
        ..onEncodeProgress = (done) => _onEncoded(generation, done);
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
          _previewSize = preview.lengthInBytes;
          _previewReady = true;
        });
        player.play(this);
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
      // The first frame's time includes the encoder starting up; measure
      // the rate from it on.
      _remaining = done > from && done < 1
          ? (now - since) * ((1 - done) / (done - from))
          : null;
    });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    unawaited(_previewTask?.cancel());
    // The sides unmounted first and let go of their handles: this frees the
    // frames, and only then does the save reach the memory gate.
    _player?.dispose();
    if (_pendingSave case (final runner, final task)) {
      unawaited(runner.enqueue(task));
    }
    super.dispose();
  }

  /// Saved when the screen goes ([dispose]), after the comparison frames
  /// are freed: the task's memory check would otherwise count them (ANIM-10).
  (TaskRunner, PhotoAnimationTask)? _pendingSave;

  void _save() {
    _pendingSave = (ref.read(taskRunnerProvider.notifier), _request());
    HaynSnack.success(context, AppLocalizations.of(context).compressQueued(1));
    Navigator.pop(context);
  }

  /// Disposed once the frame that still paints it has passed.
  void _retire(AnimationComparisonPlayer? player) {
    if (player == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => player.dispose());
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final player = _player;
    final sourceSize = _sourceSize;
    Widget image(ImageProvider provider) => Image(
      image: provider,
      width: double.infinity,
      height: double.infinity,
      fit: BoxFit.contain,
      gaplessPlayback: true,
      errorBuilder: (_, __, ___) => Text(l.compressPreviewFailed),
    );
    final remaining = _remaining;
    return HaynScaffold(
      appBar: HaynModalAppBar(
        title: l.compressTitle,
        doneLabel: l.commonSave,
        onDone: sourceSize == null ? null : _save,
      ),
      body: ListView(
        physics: _zoomLocked ? const NeverScrollableScrollPhysics() : null,
        padding: const EdgeInsets.all(AppSpacing.md),
        children: [
          AspectRatio(
            aspectRatio: 4 / 3,
            child: HaynComparisonViewer(
              beforeLabel: l.compressOriginalLabel,
              afterLabel: l.compressPreviewLabel,
              before: player != null
                  ? AnimationComparisonSide(player: player, after: false)
                  : switch (_original) {
                      final ImageProvider source => image(source),
                      _ => const SizedBox.shrink(),
                    },
              after: player == null
                  ? const SizedBox.shrink()
                  : AnimationComparisonSide(player: player, after: true),
              statusLabel: _failed
                  ? l.compressPreviewFailed
                  : _previewReady
                  ? null
                  : remaining != null
                  ? l.audioRemainingSeconds(
                      (remaining.inMilliseconds / 1000).ceil(),
                    )
                  : l.compressComputing,
              statusLoading: !_failed && !_previewReady,
              statusProgress: _failed || _previewReady ? null : _encoded,
              onZoomStateChanged: (locked) =>
                  setState(() => _zoomLocked = locked),
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Container(
            padding: const EdgeInsets.all(AppSpacing.s3),
            decoration: BoxDecoration(
              color: context.hc.surface2,
              borderRadius: BorderRadius.circular(AppRadius.md),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: _fileSize(
                    l.compressOriginalFileSize,
                    widget.bytes.lengthInBytes,
                  ),
                ),
                const SizedBox(width: AppSpacing.s3),
                Expanded(
                  child: _fileSize(l.compressResultFileSize, _previewSize),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Text(l.animatedFormat),
          Wrap(
            spacing: AppSpacing.s2,
            children: [
              for (final format in PhotoFormat.values)
                ChoiceChip(
                  label: Text(
                    format == PhotoFormat.webp
                        ? 'WebP'
                        : format.name.toUpperCase(),
                  ),
                  selected: format == _format,
                  onSelected: (_) {
                    if (format != _format) _refresh(() => _format = format);
                  },
                ),
            ],
          ),
          if (sourceSize != null) ...[
            const SizedBox(height: AppSpacing.md),
            Text(l.photoResolution),
            Wrap(
              spacing: AppSpacing.s2,
              children: [
                ChoiceChip(
                  label: Text(l.stillOriginalSize),
                  selected: _edge == null,
                  onSelected: (_) {
                    if (_edge != null) _refresh(() => _edge = null);
                  },
                ),
                for (final edge in [360, 480, 720, 1080, 1440, 2160])
                  if (edge < sourceSize.longestSide)
                    ChoiceChip(
                      label: Text(
                        _dimensionsLabel(fitAnimationSize(sourceSize, edge)),
                        textDirection: TextDirection.ltr,
                      ),
                      selected: edge == _edge,
                      onSelected: (_) {
                        if (_edge != edge) _refresh(() => _edge = edge);
                      },
                    ),
              ],
            ),
            Text(
              _dimensionsLabel(fitAnimationSize(sourceSize, _edge)),
              textDirection: TextDirection.ltr,
            ),
          ],
          if (_format != PhotoFormat.gif)
            HaynValueSlider(
              value: _quality,
              min: 1,
              max: 100,
              label: l.compressQuality,
              valueLabel: '${_quality.round()}%',
              onChanged: (value) => _refresh(() => _quality = value),
            ),
          if (_format == PhotoFormat.gif) Text(l.photoGifStep),
        ],
      ),
    );
  }

  String _dimensionsLabel(Size size) =>
      '${size.width.round()} × ${size.height.round()}';

  Widget _fileSize(String label, int? bytes) {
    final text = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: text.labelMedium?.copyWith(color: context.hc.text2)),
        const SizedBox(height: AppSpacing.s1),
        Text(
          bytes == null ? '—' : formatFileSize(bytes),
          textDirection: TextDirection.ltr,
          style: text.titleMedium?.copyWith(
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }
}

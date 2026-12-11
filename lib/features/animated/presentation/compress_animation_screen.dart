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
import 'animation_comparison_images.dart';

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

class _CompressAnimationState extends ConsumerState<CompressAnimationScreen> {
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
  AnimationComparisonImages? _comparison;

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
    _comparison?.evict();
    setState(() {
      change?.call();
      _failed = _sourceSize == null && _failed;
      _previewReady = false;
      _comparison = null;
    });
    final size = _sourceSize;
    if (size == null) return;
    _debounce = Timer(const Duration(milliseconds: 250), () async {
      final task = _previewTask = _request();
      try {
        final preview = await task.preview(widget.bytes, size);
        if (mounted && generation == _generation) {
          // Keep the comparison widget mounted, including its zoom and divider.
          setState(
            () =>
                _comparison = AnimationComparisonImages(widget.bytes, preview),
          );
        }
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

  @override
  void dispose() {
    _debounce?.cancel();
    unawaited(_previewTask?.cancel());
    _comparison?.evict();
    super.dispose();
  }

  void _save() {
    unawaited(ref.read(taskRunnerProvider.notifier).enqueue(_request()));
    HaynSnack.success(context, AppLocalizations.of(context).compressQueued(1));
    Navigator.pop(context);
  }

  void _finishPreview(
    AnimationComparisonImages comparison, {
    bool failed = false,
  }) {
    if (_previewReady || _failed) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _comparison != comparison || _previewReady || _failed) {
        return;
      }
      setState(() {
        _previewReady = !failed;
        _failed = failed;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final comparison = _comparison;
    final sourceSize = _sourceSize;
    Widget image(ImageProvider provider) => Image(
      image: provider,
      width: double.infinity,
      height: double.infinity,
      fit: BoxFit.contain,
      gaplessPlayback: true,
      errorBuilder: (_, __, ___) => Text(l.compressPreviewFailed),
    );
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
              before: switch (comparison?.before ?? _original) {
                final ImageProvider source => image(source),
                _ => const SizedBox.shrink(),
              },
              after: comparison == null
                  ? const SizedBox.shrink()
                  : Image(
                      image: comparison.after,
                      width: double.infinity,
                      height: double.infinity,
                      fit: BoxFit.contain,
                      frameBuilder: (_, child, frame, _) {
                        if (frame != null) _finishPreview(comparison);
                        return child;
                      },
                      errorBuilder: (_, __, ___) {
                        _finishPreview(comparison, failed: true);
                        return const SizedBox.shrink();
                      },
                    ),
              statusLabel: _failed
                  ? l.compressPreviewFailed
                  : _previewReady
                  ? null
                  : l.compressComputing,
              statusLoading: !_failed && !_previewReady,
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
                  child: _fileSize(
                    l.compressResultFileSize,
                    comparison?.previewSizeBytes,
                  ),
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

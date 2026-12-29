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
import '../../settings/providers/advanced_preferences.dart';
import '../data/image_sequence.dart';
import '../data/photo_animation.dart';
import '../data/photo_animation_task.dart';
import 'animation_comparison.dart';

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
  int? _previewSize;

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
    smallAvif: ref.read(advancedSettingsProvider).smallAvif,
  );

  /// Applies [change] to the settings: the size shown was not theirs.
  void _change(VoidCallback change) => setState(() {
    change();
    _previewSize = null;
  });

  @override
  void dispose() {
    // The comparison went first and freed its frames: only then does the
    // save reach the memory gate.
    if (_pendingSave case (final runner, final task)) {
      // After this frame: no provider may change while the tree is torn down.
      scheduleMicrotask(() => unawaited(runner.enqueue(task)));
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

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final sourceSize = _sourceSize;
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
            child: AnimationComparison(
              assetId: widget.assetId,
              bytes: widget.bytes,
              sourceSize: sourceSize,
              format: _format,
              maxEdge: _edge,
              quality: _quality.round(),
              failed: _failed,
              onEncoded: (bytes) => setState(() => _previewSize = bytes),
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
                    if (format != _format) _change(() => _format = format);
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
                    if (_edge != null) _change(() => _edge = null);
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
                        if (_edge != edge) _change(() => _edge = edge);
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
              semanticFormatter: (v) => '${v.round()}%',
              onChanged: (value) => _change(() => _quality = value),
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

import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';
import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../shared/widgets/widgets.dart';
import '../../image_ops/presentation/widgets/aspect_ratio_chips.dart';
import '../../image_ops/presentation/widgets/crop_canvas.dart';
import '../data/video_failure.dart';
import '../data/video_selection.dart';
import '../data/video_source.dart';

// ─────────────────────────────────────────────────────────────────────────────
// CropVideoScreen — uses the same CropCanvas as the image flow, fed with a
// high-resolution thumbnail of the source video (upright, as shown).
// ─────────────────────────────────────────────────────────────────────────────

class CropVideoScreen extends StatefulWidget {
  const CropVideoScreen({
    required this.asset,
    required this.path,
    required this.width,
    required this.height,
    this.initialCrop,
    super.key,
  });
  final AssetEntity asset;
  final String path;
  final int width;
  final int height;
  final Rect? initialCrop;

  @override
  State<CropVideoScreen> createState() => _CropVideoScreenState();
}

class _CropVideoScreenState extends State<CropVideoScreen> {
  Uint8List? _bytes;
  bool _failed = false;
  CropAspectRatio _ratio = CropAspectRatio.free;
  late Rect _cropFraction = widget.initialCrop ?? VideoSelection.fullFrame;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _failed = false);
    try {
      final data = await VideoSource.previewFrame(
        widget.asset,
        path: widget.path,
        width: widget.width,
        height: widget.height,
      );
      if (data == null || data.isEmpty) throw VideoFailure.preview;
      if (mounted) setState(() => _bytes = data);
    } catch (error) {
      VideoFailure.from(
        error,
        VideoFailure.preview,
      ).record(MediaOperation.thumbnail);
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final bytes = _bytes;

    return HaynScaffold(
      appBar: HaynModalAppBar(
        title: l.toolCropVideo,
        onDone: bytes == null
            ? null
            : () => Navigator.of(context).pop(_cropFraction),
        doneLabel: l.commonDone,
      ),
      body: Column(
        children: [
          // ── Canvas (thumbnail-based) ─────────────────────────────────
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.md),
              child: _failed
                  ? HaynErrorState(
                      title: l.toolCropVideo,
                      message: l.videoPreviewFailed,
                      retryLabel: l.commonRetry,
                      onRetry: _load,
                    )
                  : bytes == null
                  ? Container(
                      decoration: BoxDecoration(
                        color: hc.surfaceSunken,
                        borderRadius: BorderRadius.circular(AppRadius.lg),
                      ),
                      child: const Center(
                        child: CircularProgressIndicator(strokeWidth: 2.4),
                      ),
                    )
                  : ClipRRect(
                      borderRadius: BorderRadius.circular(AppRadius.lg),
                      child: Container(
                        color: Colors.black,
                        child: CropCanvas(
                          imageBytes: bytes,
                          imageWidth: widget.width,
                          imageHeight: widget.height,
                          rotationQuarters: 0,
                          flipH: false,
                          flipV: false,
                          aspectRatio: aspectRatioValue(
                            _ratio,
                            imageWidth: widget.width,
                            imageHeight: widget.height,
                            rotationQuarters: 0,
                          ),
                          initialFraction: widget.initialCrop,
                          onChange: (r) => setState(() => _cropFraction = r),
                        ),
                      ),
                    ),
            ),
          ),

          if (bytes != null)
            _OutputReadout(
              width: widget.width,
              height: widget.height,
              cropFraction: _cropFraction,
            ),

          // ── Aspect chips ────────────────────────────────────────────
          Container(
            decoration: BoxDecoration(
              color: hc.surface,
              border: Border(
                top: BorderSide(color: hc.border, width: AppHairline.thickness),
              ),
            ),
            child: SafeArea(
              top: false,
              child: AspectRatioChips(
                value: _ratio,
                onChanged: (v) => setState(() => _ratio = v),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _OutputReadout extends StatelessWidget {
  const _OutputReadout({
    required this.width,
    required this.height,
    required this.cropFraction,
  });

  final int width;
  final int height;
  final Rect cropFraction;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);
    final pixels = cropFraction == VideoSelection.fullFrame
        ? Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble())
        : VideoSelection.encoderCrop(cropFraction, width, height);
    final outW = pixels.width.toInt();
    final outH = pixels.height.toInt();
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.s2,
      ),
      child: Align(
        alignment: Alignment.center,
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.s3,
            vertical: 4,
          ),
          decoration: BoxDecoration(
            color: hc.surfaceSunken,
            borderRadius: BorderRadius.circular(AppRadius.full),
          ),
          child: Text(
            '$outW × $outH',
            style: theme.textTheme.labelSmall?.copyWith(
              color: hc.text2,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ),
    );
  }
}

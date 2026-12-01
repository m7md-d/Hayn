import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart';
import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../core/capabilities/format_capabilities.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/task_runner.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/presentation/providers/asset_entity_cache.dart';
import '../../settings/providers/preferences_providers.dart';
import '../../trash/data/trash_repository.dart';
import '../data/image_crop_task.dart';
import '../data/native_image_encoder.dart';
import '../data/native_in_place_editor.dart';
import '../data/original_rendition.dart';
import '../domain/image_format_policy.dart';
import 'widgets/aspect_ratio_chips.dart';
import 'widgets/crop_canvas.dart';
import 'widgets/rotate_flip_bar.dart';
import '../data/current_asset_bytes.dart';

// ─────────────────────────────────────────────────────────────────────────────
// CropScreen — single-image crop + rotate + flip editor.
//
//   ┌────────────────────────────────────────────────────────┐
//   │ [Cancel]    Crop                              [Done]   │
//   ├────────────────────────────────────────────────────────┤
//   │                                                        │
//   │                                                        │
//   │              [Image + crop rect overlay]               │
//   │                                                        │
//   │                                                        │
//   ├────────────────────────────────────────────────────────┤
//   │  ⟲   ⟳   ⇋   ⇕   ↺                                    │
//   ├────────────────────────────────────────────────────────┤
//   │  [Free] [Original] [1:1] [4:3] [3:4] [16:9] [9:16]    │
//   └────────────────────────────────────────────────────────┘
// ─────────────────────────────────────────────────────────────────────────────

class CropScreen extends ConsumerStatefulWidget {
  const CropScreen({required this.assetId, super.key});
  final String assetId;

  @override
  ConsumerState<CropScreen> createState() => _CropScreenState();
}

class _CropScreenState extends ConsumerState<CropScreen> {
  AssetEntity? _asset;
  Uint8List? _bytes;
  bool _loadFailed = false;

  int _rotation = 0;
  bool _flipH = false;
  bool _flipV = false;
  int _resetToken = 0;
  CropAspectRatio _ratio = CropAspectRatio.free;
  Rect _cropFraction = const Rect.fromLTRB(0, 0, 1, 1);

  // Export options chosen before saving (seeded from user defaults; preserved
  // if the user dismisses the export sheet to keep editing crop/rotation).
  late DefaultFormat _exportFormat;
  late double _exportQuality;
  bool _keepMetadata = true;
  bool _keepOriginalTime = false;
  int _bitDepth = 0;
  bool _replaceOriginal = true;

  @override
  void initState() {
    super.initState();
    _exportFormat = ref.read(defaultFormatProvider);
    _exportQuality = qualityIntFor(ref.read(defaultQualityProvider)).toDouble();
    final cached = AssetEntityCache.get(widget.assetId);
    _asset = cached;
    if (cached == null) {
      AssetEntityCache.load(widget.assetId).then((a) {
        if (!mounted) return;
        if (a == null) {
          setState(() => _loadFailed = true);
          return;
        }
        setState(() => _asset = a);
        _load();
      });
    } else {
      _load();
    }
  }

  Future<void> _load() async {
    final a = _asset;
    if (a == null) return;
    // 2048-px preview is plenty for an editor without ballooning memory.
    Uint8List? data;
    try {
      data = await a.thumbnailDataWithSize(const ThumbnailSize.square(2048));
    } catch (_) {
      data = null;
    }
    // No thumbnail from the library (UI-10): the original's own rendition.
    if (data == null || data.isEmpty) {
      MediaDiagnostics.record(
        MediaBackend.gallery,
        MediaOperation.display,
        MediaDiagnosticCode.unavailable,
      );
      final origin = await CurrentAssetBytes.read(a);
      data = origin == null
          ? null
          : await OriginalRendition.png(origin, maxEdge: 2048);
    }
    if (mounted) {
      setState(() {
        _bytes = data;
        _loadFailed = data == null || data.isEmpty;
      });
    }
  }

  void _rotateCw() {
    HapticFeedback.selectionClick();
    setState(() => _rotation = (_rotation + 1) % 4);
  }

  void _rotateCcw() {
    HapticFeedback.selectionClick();
    setState(() => _rotation = (_rotation + 3) % 4);
  }

  void _toggleFlipH() {
    HapticFeedback.selectionClick();
    setState(() => _flipH = !_flipH);
  }

  void _toggleFlipV() {
    HapticFeedback.selectionClick();
    setState(() => _flipV = !_flipV);
  }

  void _reset() {
    HapticFeedback.lightImpact();
    setState(() {
      _rotation = 0;
      _flipH = false;
      _flipV = false;
      _ratio = CropAspectRatio.free;
      _cropFraction = const Rect.fromLTRB(0, 0, 1, 1);
      _resetToken++;
    });
  }

  (int, int) _outputDimensions() {
    final asset = _asset;
    if (asset == null) return (0, 0);
    final rotated = _rotation.isOdd;
    final iw = (rotated ? asset.orientatedHeight : asset.orientatedWidth)
        .toDouble();
    final ih = (rotated ? asset.orientatedWidth : asset.orientatedHeight)
        .toDouble();
    return (
      (iw * _cropFraction.width).round().clamp(1, iw.round().clamp(1, 1 << 20)),
      (ih * _cropFraction.height).round().clamp(1, ih.round().clamp(1, 1 << 20)),
    );
  }

  /// Opens the save/export options sheet without saving immediately, so the
  /// user can finish cropping/rotating, pick output format/quality/metadata,
  /// or dismiss the sheet to keep refining their edits.
  Future<void> _openExportSheet() async {
    HapticFeedback.selectionClick();
    final (outW, outH) = _outputDimensions();
    final giant = ImageFormatPolicy.isGiant(width: outW, height: outH);

    final confirmed = await showHaynSheet<bool>(
      context: context,
      builder: (ctx) => _CropExportSheet(
        outW: outW,
        outH: outH,
        giant: giant,
        initialFormat: _exportFormat,
        initialQuality: _exportQuality,
        initialKeepMetadata: _keepMetadata,
        initialKeepOriginalTime: _keepOriginalTime,
        initialBitDepth: _bitDepth,
        initialReplaceOriginal: _replaceOriginal,
        onChanged: (fmt, q, keepMeta, keepTime, depth, replace) {
          _exportFormat = fmt;
          _exportQuality = q;
          _keepMetadata = keepMeta;
          _keepOriginalTime = keepTime;
          _bitDepth = depth;
          _replaceOriginal = replace;
        },
      ),
    );
    if (confirmed == true && mounted) {
      _apply();
    }
  }

  void _apply() {
    HapticFeedback.lightImpact();
    final l = AppLocalizations.of(context);
    final id = _asset?.id ?? widget.assetId;
    final caps = ref.read(formatCapabilitiesProvider);
    final (outW, outH) = _outputDimensions();
    final giant = ImageFormatPolicy.isGiant(width: outW, height: outH);
    bool offered(DefaultFormat f) =>
        ImageFormatPolicy.offers(f, giant: giant, hasAlpha: null, caps: caps) &&
        (!_replaceOriginal || NativeInPlaceEditor.supportsFormat(f));
    final chosenFormat = offered(_exportFormat)
        ? _exportFormat
        : DefaultFormat.auto;
    final resolved = ImageFormatPolicy.resolve(
      choice: chosenFormat,
      hasAlpha: null,
      caps: caps,
      giant: giant,
    ).format;
    final effectiveDepth =
        ImageFormatPolicy.depthFor(_bitDepth, resolved, caps);

    unawaited(
      ref.read(taskRunnerProvider.notifier).enqueue(
            ImageCropTask(
              assetId: id,
              rotationQuarters: _rotation,
              flipH: _flipH,
              flipV: _flipV,
              cropFraction: _cropFraction,
              format: chosenFormat,
              quality: _exportQuality.round(),
              keepMetadata: _keepMetadata,
              keepOriginalTime: _replaceOriginal ? true : _keepOriginalTime,
              bitDepth: effectiveDepth,
              replaceOriginal: _replaceOriginal,
              trash: ref.read(trashRepositoryProvider),
              caps: caps,
            ),
          ),
    );
    HaynSnack.success(context, l.cropApplied);
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final asset = _asset;
    final bytes = _bytes;

    return HaynScaffold(
      appBar: HaynModalAppBar(
        title: l.toolCrop,
        onDone: (asset != null && bytes != null) ? _openExportSheet : null,
        doneLabel: l.commonContinue,
      ),
      body: Column(
        children: [
          // ── Canvas ───────────────────────────────────────────────────
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.md),
              child: _loadFailed
                  ? Container(
                      decoration: BoxDecoration(
                        color: hc.surfaceSunken,
                        borderRadius: BorderRadius.circular(AppRadius.lg),
                      ),
                      child: Center(
                        child: Text(
                          l.viewerUnshowable,
                          style: Theme.of(context)
                              .textTheme
                              .bodyMedium
                              ?.copyWith(color: hc.text2),
                        ),
                      ),
                    )
                  : (asset == null || bytes == null)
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
                        color: hc.surfaceSunken,
                        child: CropCanvas(
                          imageBytes: bytes,
                          imageWidth: asset.orientatedWidth,
                          imageHeight: asset.orientatedHeight,
                          rotationQuarters: _rotation,
                          flipH: _flipH,
                          flipV: _flipV,
                          resetToken: _resetToken,
                          aspectRatio: aspectRatioValue(
                            _ratio,
                            imageWidth: asset.orientatedWidth,
                            imageHeight: asset.orientatedHeight,
                            rotationQuarters: _rotation,
                          ),
                          onChange: (r) {
                            if (_cropFraction == r) return;
                            setState(() => _cropFraction = r);
                          },
                        ),
                      ),
                    ),
            ),
          ),

          // ── Crop output dimensions readout ───────────────────────────
          if (asset != null && bytes != null)
            _DimensionsReadout(
              asset: asset,
              cropFraction: _cropFraction,
              rotation: _rotation,
            ),

          // ── Rotate/Flip bar ─────────────────────────────────────────
          Container(
            decoration: BoxDecoration(
              color: hc.surface,
              border: Border(
                top: BorderSide(color: hc.border, width: AppHairline.thickness),
              ),
            ),
            child: RotateFlipBar(
              onRotateCcw: _rotateCcw,
              onRotateCw: _rotateCw,
              onFlipH: _toggleFlipH,
              onFlipV: _toggleFlipV,
              onReset: _reset,
            ),
          ),

          // ── Aspect ratio strip ──────────────────────────────────────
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

// ─────────────────────────────────────────────────────────────────────────────
// _DimensionsReadout — small chip above the toolbar that surfaces the output
// dimensions in pixels. Helps the user understand whether their crop will
// still produce a usable resolution.
// ─────────────────────────────────────────────────────────────────────────────

class _DimensionsReadout extends StatelessWidget {
  const _DimensionsReadout({
    required this.asset,
    required this.cropFraction,
    required this.rotation,
  });

  final AssetEntity asset;
  final Rect cropFraction;
  final int rotation;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);
    final rotated = rotation.isOdd;
    final iw = (rotated ? asset.orientatedHeight : asset.orientatedWidth).toDouble();
    final ih = (rotated ? asset.orientatedWidth : asset.orientatedHeight).toDouble();
    final outW = (iw * cropFraction.width).round();
    final outH = (ih * cropFraction.height).round();
    return Padding(
      padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md, vertical: AppSpacing.s2),
      child: Align(
        alignment: Alignment.center,
        child: Container(
          padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.s3, vertical: 4),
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

// ─────────────────────────────────────────────────────────────────────────────
// _CropExportSheet — format, quality, bit depth, metadata & original time
// choices shown when the user finishes cropping/rotating, before saving.
// Dismissing returns to CropScreen with all edits preserved.
// ─────────────────────────────────────────────────────────────────────────────

class _CropExportSheet extends ConsumerStatefulWidget {
  const _CropExportSheet({
    required this.outW,
    required this.outH,
    required this.giant,
    required this.initialFormat,
    required this.initialQuality,
    required this.initialKeepMetadata,
    required this.initialKeepOriginalTime,
    required this.initialBitDepth,
    required this.initialReplaceOriginal,
    required this.onChanged,
  });

  final int outW;
  final int outH;
  final bool giant;
  final DefaultFormat initialFormat;
  final double initialQuality;
  final bool initialKeepMetadata;
  final bool initialKeepOriginalTime;
  final int initialBitDepth;
  final bool initialReplaceOriginal;
  final void Function(
    DefaultFormat format,
    double quality,
    bool keepMetadata,
    bool keepOriginalTime,
    int bitDepth,
    bool replaceOriginal,
  ) onChanged;

  @override
  ConsumerState<_CropExportSheet> createState() => _CropExportSheetState();
}

class _CropExportSheetState extends ConsumerState<_CropExportSheet> {
  late DefaultFormat _format;
  late double _quality;
  late bool _keepMetadata;
  late bool _keepOriginalTime;
  late int _bitDepth;
  late bool _replaceOriginal;

  @override
  void initState() {
    super.initState();
    _format = widget.initialFormat;
    _quality = widget.initialQuality;
    _keepMetadata = widget.initialKeepMetadata;
    _keepOriginalTime = widget.initialKeepOriginalTime;
    _bitDepth = widget.initialBitDepth;
    _replaceOriginal = widget.initialReplaceOriginal;
  }

  void _notify() => widget.onChanged(
        _format,
        _quality,
        _keepMetadata,
        _keepOriginalTime,
        _bitDepth,
        _replaceOriginal,
      );

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final theme = Theme.of(context);
    final caps = ref.watch(formatCapabilitiesProvider);
    bool offered(DefaultFormat f) =>
        ImageFormatPolicy.offers(
          f,
          giant: widget.giant,
          hasAlpha: null,
          caps: caps,
        ) &&
        (!_replaceOriginal || NativeInPlaceEditor.supportsFormat(f));
    final shownFormat = offered(_format) ? _format : DefaultFormat.auto;
    final autoResolved = widget.giant
        ? ImageFormatPolicy.resolve(
            choice: DefaultFormat.auto,
            hasAlpha: null,
            caps: caps,
            giant: true,
          ).format
        : DefaultFormat.resolveAuto(caps);

    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.md,
          0,
          AppSpacing.md,
          AppSpacing.md,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            HaynSheetHeader(
              title: l.cropExportTitle,
              subtitle: '${widget.outW} × ${widget.outH}',
            ),
            HaynSegmentedPill<bool>(
              value: _replaceOriginal,
              onChanged: (v) {
                setState(() => _replaceOriginal = v);
                _notify();
              },
              items: [
                HaynSegmentItem(value: true, label: l.cropSaveModeOriginal),
                HaynSegmentItem(value: false, label: l.cropSaveModeCopy),
              ],
            ),
            if (_replaceOriginal) ...[
              const SizedBox(height: AppSpacing.s2),
              Text(
                NativeImageEncoder.android
                    ? l.cropReplaceOriginalAndroidHint
                    : l.cropReplaceOriginalIosHint,
                style: theme.textTheme.bodySmall?.copyWith(color: hc.text2),
                textAlign: TextAlign.center,
              ),
            ],
            const SizedBox(height: AppSpacing.s3),
            HaynAdvancedSettingsCard(
              format: shownFormat,
              offered: offered,
              autoResolved: autoResolved,
              quality: _quality,
              keepMetadata: _keepMetadata,
              // An edited original keeps its capture time on both platforms:
              // Photos keeps creationDate, and on Android the output carries
              // DateTimeOriginal (EDIT-11). No toggle to ignore.
              keepOriginalTime: _replaceOriginal ? null : _keepOriginalTime,
              bitDepth: _bitDepth,
              onFormatChanged: (v) {
                setState(() => _format = v);
                _notify();
              },
              onQualityChanged: (v) {
                setState(() => _quality = v);
                _notify();
              },
              onKeepMetaChanged: (v) {
                setState(() => _keepMetadata = v);
                _notify();
              },
              onKeepOriginalTimeChanged: _replaceOriginal
                  ? null
                  : (v) {
                      setState(() => _keepOriginalTime = v);
                      _notify();
                    },
              onBitDepthChanged: (v) {
                setState(() => _bitDepth = v);
                _notify();
              },
            ),
            const SizedBox(height: AppSpacing.md),
            HaynPrimaryButton(
              label: l.commonSave,
              icon: Icons.check_rounded,
              onPressed: () => Navigator.of(context).pop(true),
              size: HaynButtonSize.large,
            ),
          ],
        ),
      ),
    );
  }
}

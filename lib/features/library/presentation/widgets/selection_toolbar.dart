import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../app/l10n/app_localizations.dart';
import '../../../../app/theme/app_theme_extension.dart';
import '../../../../app/theme/design_tokens.dart';
import '../../../../core/batch/batch_savings_estimator.dart';
import '../../../../core/capabilities/format_capabilities.dart';
import '../../../../data/index/index_providers.dart';
import '../../../settings/providers/preferences_providers.dart';
import '../../../../shared/widgets/bar_tray.dart';
import '../providers/asset_entity_cache.dart';
import '../providers/library_provider.dart';
import '../providers/thumbnail_cache.dart';
import 'bar_slots.dart';

// ─────────────────────────────────────────────────────────────────────────────
// SelectionToolbar — replaces the bottom nav while the user is selecting
// items. Two-layer structure:
//
//   ┌─ Savings chip ──────────────────────────────────────┐
//   │  ≈ 1.2 GB → 320 MB · −73%   ⓘ approximate           │
//   └─────────────────────────────────────────────────────┘
//   ┌─ Action row ────────────────────────────────────────┐
//   │  four cells: the tools that fit, or three + [More]   │
//   └─────────────────────────────────────────────────────┘
//
// The savings chip is asynchronous (file-size lookups happen in parallel)
// and uses the user's default format + quality as the projection target.
// ─────────────────────────────────────────────────────────────────────────────

/// A tool beyond the selection's fixed ones; the toolbar places it on the
/// bar or in "more" by the same rule as the viewer (UI-45).
typedef SelectionMoreAction = ({
  IconData icon,
  String label,
  VoidCallback onTap,
  bool destructive,
});

class SelectionToolbar extends ConsumerStatefulWidget {
  const SelectionToolbar({
    required this.hasSelection,
    required this.isVideo,
    required this.onCompress,
    required this.onStripMetadata,
    required this.onVideoEdit,
    required this.onTrim,
    required this.onRemoveAudio,
    this.onRemoveMusic,
    required this.moreActions,
    super.key,
  });

  /// Whether anything is selected. The actual ids/assets are pulled by id where
  /// needed (estimate, downstream screens), never materialised here — so a
  /// 10k "select all" never builds a 10k AssetEntity list.
  final bool hasSelection;

  /// The selection is videos (single-type lock guarantees it's all-or-nothing).
  /// Drives which action set shows — image tools would be wrong for a video.
  final bool isVideo;

  final VoidCallback onCompress;
  final VoidCallback onStripMetadata;
  final VoidCallback onVideoEdit;

  /// Null hides trimming: several videos are processed together (VID-33),
  /// and a trim is chosen per video.
  final VoidCallback? onTrim;
  final VoidCallback onRemoveAudio;

  /// Shown for several videos, which open the batch screen on its tab.
  final VoidCallback? onRemoveMusic;

  /// The tools after the fixed ones, built with the toolbar so they follow
  /// the selection.
  final List<SelectionMoreAction> Function() moreActions;

  @override
  ConsumerState<SelectionToolbar> createState() => _SelectionToolbarState();
}

class _SelectionToolbarState extends ConsumerState<SelectionToolbar> {
  /// The bar's cells, as in the viewer (UI-45).
  static const _slots = 4;

  /// The tools a row of "more" holds; it is not bound by [_slots].
  static const _trayColumns = 5;

  bool _moreOpen = false;

  @override
  void didUpdateWidget(SelectionToolbar old) {
    super.didUpdateWidget(old);
    // Its tools were for the previous selection.
    if (!widget.hasSelection || old.isVideo != widget.isVideo) {
      _moreOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final l = AppLocalizations.of(context);
    final hasSelection = widget.hasSelection;
    final fixed = widget.isVideo
        ? [
            _ToolbarAction(
              icon: Icons.video_settings_rounded,
              label: l.selectionCompress,
              tone: _ToolbarTone.primary,
              enabled: hasSelection,
              onTap: widget.onVideoEdit,
            ),
            if (widget.onTrim case final onTrim?)
              _ToolbarAction(
                icon: Icons.content_cut_rounded,
                label: l.toolTrim,
                enabled: hasSelection,
                onTap: onTrim,
              ),
            if (widget.onRemoveMusic case final onRemoveMusic?)
              _ToolbarAction(
                icon: Icons.music_off_rounded,
                label: l.toolSeparateMusic,
                enabled: hasSelection,
                onTap: onRemoveMusic,
              ),
            _ToolbarAction(
              icon: Icons.volume_off_rounded,
              label: l.toolRemoveAudio,
              enabled: hasSelection,
              onTap: widget.onRemoveAudio,
            ),
          ]
        : [
            _ToolbarAction(
              icon: Icons.compress_rounded,
              label: l.selectionCompress,
              tone: _ToolbarTone.primary,
              enabled: hasSelection,
              onTap: widget.onCompress,
            ),
            _ToolbarAction(
              icon: Icons.auto_fix_high_rounded,
              label: l.selectionStripMetadata,
              enabled: hasSelection,
              onTap: widget.onStripMetadata,
            ),
          ];
    final tools = [
      ...fixed,
      for (final action in widget.moreActions())
        _ToolbarAction(
          icon: action.icon,
          label: action.label,
          tone: action.destructive ? _ToolbarTone.danger : _ToolbarTone.neutral,
          enabled: hasSelection,
          onTap: () {
            if (_moreOpen) setState(() => _moreOpen = false);
            action.onTap();
          },
        ),
    ];
    final (:bar, :more) = splitBarTools(tools, slots: _slots);
    final open = _moreOpen && more.isNotEmpty;
    final cells = [
      ...bar,
      if (more.isNotEmpty)
        _ToolbarAction(
          icon: open ? Icons.close_rounded : Icons.more_horiz_rounded,
          label: l.selectionMore,
          enabled: hasSelection,
          onTap: () => setState(() => _moreOpen = !_moreOpen),
        ),
    ];
    // A row's tools share its whole width evenly, never packed to one side.
    Widget row(List<Widget> items) => SizedBox(
      height: 64,
      child: Row(children: [for (final item in items) Expanded(child: item)]),
    );

    final decoration = BoxDecoration(
      color: hc.surface,
      border: Border(
        top: BorderSide(color: hc.border, width: AppHairline.thickness),
      ),
    );
    // "More" lays its tools over the grid above the toolbar, so the toolbar
    // and the grid stay where they are.
    return HaynBarTray(
      open: open,
      tray: DecoratedBox(
        decoration: decoration,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final items in trayRows(more, columns: _trayColumns))
              row(items),
          ],
        ),
      ),
      child: Container(
        decoration: decoration,
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // ── Savings chip (image selections only — it's a compression
              // estimate; videos go through their own pipeline). ────────────
              if (hasSelection && !widget.isVideo)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.md,
                    AppSpacing.s2,
                    AppSpacing.md,
                    0,
                  ),
                  child: const _SavingsChip(),
                ),
              // ── Action row — image vs video. ─────────────────────────────
              row(cells),
            ],
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// _SavingsChip — async estimate from the BatchSavingsEstimator, projected
// using the user's default format + quality preferences.
// ─────────────────────────────────────────────────────────────────────────────

class _SavingsChip extends ConsumerStatefulWidget {
  const _SavingsChip();

  @override
  ConsumerState<_SavingsChip> createState() => _SavingsChipState();
}

class _SavingsChipState extends ConsumerState<_SavingsChip> {
  Future<BatchSavingsEstimate>? _future;
  int? _lastKey;

  // Kept while selecting, so a tap reads its own photo and not the whole
  // selection again (AUD-52).
  final _facts = <String, AssetSizeFacts>{};

  /// The grid's own, which it mostly holds already. None once another
  /// selection has taken over.
  static Future<Uint8List?> _thumbnail(String id, bool Function() stale) async {
    final held = ThumbnailCache.get(id);
    if (held != null || stale()) return held;
    final asset = await AssetEntityCache.load(id, cancelled: stale);
    return asset == null ? null : ThumbnailCache.load(asset, cancelled: stale);
  }

  Future<BatchSavingsEstimate> _estimate(
    List<String> ids,
    DefaultFormat format,
    int quality,
    int key,
  ) async {
    // Mime-aware facts from the index, so the chip classifies each source the
    // SAME way the compress screen does — spanning the WHOLE selection (even
    // select-all over thousands), not just the loaded grid pages.
    final rows = await ref.read(mediaIndexDatabaseProvider).estimateFactsFor([
      for (final id in ids)
        if (!_facts.containsKey(id)) id,
    ]);
    for (final r in rows) {
      _facts[r.id] = BatchSavingsEstimator.factsFrom(
        sizeBytes: r.sizeBytes,
        width: r.width,
        height: r.height,
        mimeType: r.mimeType,
        title: r.title,
      );
    }
    final known = [
      for (final id in ids)
        if (_facts.containsKey(id)) id,
    ];
    return BatchSavingsEstimator.estimate(
      facts: [for (final id in known) _facts[id]!],
      thumbnail: (i) => _thumbnail(known[i], () => !mounted || key != _lastKey),
      format: format,
      quality: quality,
      caps: ref.read(formatCapabilitiesProvider),
    );
  }

  @override
  Widget build(BuildContext context) {
    final format = ref.watch(defaultFormatProvider);
    final quality = qualityIntFor(ref.watch(defaultQualityProvider));
    final ids = ref.watch(libraryProvider.select((s) => s.selectedIds));
    final key = Object.hash(Object.hashAllUnordered(ids), format, quality);
    if (key != _lastKey) {
      _lastKey = key;
      _future = _estimate(ids.toList(), format, quality, key);
    }

    return FutureBuilder<BatchSavingsEstimate>(
      future: _future,
      builder: (ctx, snap) {
        final hc = ctx.hc;
        final theme = Theme.of(ctx);
        if (!snap.hasData) {
          return _ChipShell(
            child: SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(
                strokeWidth: 1.6,
                color: hc.text3,
              ),
            ),
          );
        }
        final est = snap.data!;
        if (est.totalOriginalBytes == 0) {
          return const SizedBox.shrink();
        }
        return _ChipShell(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                est.isApproximation ? '≈ ' : '',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: hc.text2,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(
                _formatBytes(est.totalOriginalBytes),
                style: theme.textTheme.labelMedium?.copyWith(
                  color: hc.text3,
                  decoration: TextDecoration.lineThrough,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(width: 6),
              Icon(Icons.arrow_forward_rounded, size: 12, color: hc.text3),
              const SizedBox(width: 6),
              Text(
                _formatBytes(est.estimatedNewBytes),
                style: theme.textTheme.labelMedium?.copyWith(
                  color: hc.successColor,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: hc.successSoft,
                  borderRadius: BorderRadius.circular(AppRadius.full),
                ),
                child: Text(
                  '\u2066−${est.savedPercent}%\u2069',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: hc.successColor,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  // Left-to-right isolate keeps number before unit in RTL (UI-54).
  static String _formatBytes(int b) => '\u2066${_formatBytesRaw(b)}\u2069';

  static String _formatBytesRaw(int b) {
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) {
      return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

class _ChipShell extends StatelessWidget {
  const _ChipShell({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.s3,
          vertical: 6,
        ),
        decoration: BoxDecoration(
          color: hc.surfaceSunken,
          borderRadius: BorderRadius.circular(AppRadius.full),
        ),
        child: child,
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// _ToolbarAction — single icon + label cell. Subscript dot marks actions
// that don't support batches (currently none, but the affordance is wired
// for the next round of tools).
// ─────────────────────────────────────────────────────────────────────────────

enum _ToolbarTone { neutral, primary, danger }

class _ToolbarAction extends StatefulWidget {
  const _ToolbarAction({
    required this.icon,
    required this.label,
    required this.enabled,
    required this.onTap,
    this.tone = _ToolbarTone.neutral,
  });

  final IconData icon;
  final String label;
  final bool enabled;
  final VoidCallback onTap;
  final _ToolbarTone tone;

  @override
  State<_ToolbarAction> createState() => _ToolbarActionState();
}

class _ToolbarActionState extends State<_ToolbarAction> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);
    final baseColor = switch (widget.tone) {
      _ToolbarTone.primary => hc.accent,
      _ToolbarTone.danger => hc.dangerColor,
      _ToolbarTone.neutral => hc.text2,
    };
    final color = widget.enabled
        ? baseColor
        : baseColor.withValues(alpha: 0.35);

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: widget.enabled ? (_) => setState(() => _pressed = true) : null,
      onTapUp: widget.enabled ? (_) => setState(() => _pressed = false) : null,
      onTapCancel: widget.enabled
          ? () => setState(() => _pressed = false)
          : null,
      onTap: widget.enabled
          ? () {
              HapticFeedback.lightImpact();
              widget.onTap();
            }
          : null,
      child: AnimatedContainer(
        duration: AppDuration.micro,
        decoration: BoxDecoration(
          color: _pressed && widget.enabled
              ? hc.surfaceSunken
              : Colors.transparent,
        ),
        child: AnimatedScale(
          duration: AppDuration.micro,
          scale: _pressed && widget.enabled ? 0.94 : 1.0,
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(widget.icon, size: 22, color: color),
                const SizedBox(height: 4),
                Text(
                  widget.label,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: color,
                    fontWeight: widget.tone == _ToolbarTone.primary
                        ? FontWeight.w600
                        : FontWeight.w500,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

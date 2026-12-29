import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../app/l10n/app_localizations.dart';
import '../../../../app/theme/app_theme_extension.dart';
import '../../../../app/theme/design_tokens.dart';
import '../../../image_ops/data/compress_estimate_controller.dart';
import '../../../settings/providers/preferences_providers.dart';
import '../../../../shared/widgets/bar_tray.dart';
import '../providers/library_provider.dart';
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
// The savings chip is asynchronous (it reads some of the photos) and uses the
// user's default format + quality as the projection target.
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
// _SavingsChip — what compressing the selection with the default format and
// quality would save, by the compress screen's estimator. It reads the photos
// themselves: a number before that would be the thumbnails', which promise too
// much (IMG-97), so until then the chip waits, or keeps the number of a
// selection one photo away.
// ─────────────────────────────────────────────────────────────────────────────

class _SavingsChip extends ConsumerStatefulWidget {
  const _SavingsChip();

  @override
  ConsumerState<_SavingsChip> createState() => _SavingsChipState();
}

typedef _Ask = ({List<String> ids, DefaultFormat format, int quality, int key});

class _SavingsChipState extends ConsumerState<_SavingsChip> {
  late final _estimator = CompressEstimateController(ref, onLooked: _answer);
  _Ask? _asked;

  /// The last number, and how many photos it is of. Null when there is nothing
  /// to promise.
  ({EstimateResult? result, int count})? _shown;
  bool _settled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Under another screen, which may read the same photos, it stops.
    if (ModalRoute.isCurrentOf(context) == false && !_settled) {
      _asked = null;
      _estimator.close();
    }
  }

  @override
  void dispose() {
    _estimator.close();
    super.dispose();
  }

  Future<void> _answer() async {
    final asked = _asked;
    if (!mounted || asked == null) return;
    final result = await _estimator.estimate(
      ids: asked.ids,
      target: asked.format,
      quality: asked.quality,
    );
    if (!mounted || asked != _asked || (result?.refining ?? false)) return;
    setState(() {
      _settled = true;
      _shown = (result: result, count: asked.ids.length);
    });
  }

  @override
  Widget build(BuildContext context) {
    final format = ref.watch(defaultFormatProvider);
    final quality = qualityIntFor(ref.watch(defaultQualityProvider));
    final ids = ref.watch(libraryProvider.select((s) => s.selectedIds));
    final key = Object.hash(Object.hashAllUnordered(ids), format, quality);
    if (key != _asked?.key && (ModalRoute.isCurrentOf(context) ?? true)) {
      _asked = (ids: ids.toList(), format: format, quality: quality, key: key);
      _settled = false;
      unawaited(_answer());
    }

    final hc = context.hc;
    final theme = Theme.of(context);
    final shown = _shown;
    if (shown == null || !_settled && (ids.length - shown.count).abs() > 1) {
      return _ChipShell(
        child: SizedBox(
          width: 12,
          height: 12,
          child: CircularProgressIndicator(strokeWidth: 1.6, color: hc.text3),
        ),
      );
    }
    final result = shown.result;
    // One GIF opens its own screen, which keeps it a GIF unless told
    // otherwise: nothing to promise (AUD-56).
    if (result == null || result.originalBytes == 0 || result.loneGif) {
      return const SizedBox.shrink();
    }
    final original = result.originalBytes;
    // A format that would grow the whole shows 0%, not a negative.
    final output = math.min(result.size.expected, original);
    final saved = ((1 - output / original) * 100).round();
    return _ChipShell(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '≈ ',
            style: theme.textTheme.labelSmall?.copyWith(
              color: hc.text2,
              fontWeight: FontWeight.w600,
            ),
          ),
          Text(
            _formatBytes(original),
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
            _formatBytes(output),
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
              '\u2066−$saved%\u2069',
              style: theme.textTheme.labelSmall?.copyWith(
                color: hc.successColor,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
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

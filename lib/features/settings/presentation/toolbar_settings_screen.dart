import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/presentation/widgets/bar_slots.dart';
import '../providers/advanced_preferences.dart';

// ─────────────────────────────────────────────────────────────────────────────
// ToolbarSettingsScreen (SET-01) — for photos, videos and animated photos:
// which tools the viewer shows, in what order, and whether its bar has 4 or 5
// cells. The bar on top is the viewer's, split by the same rule (UI-45).
// ─────────────────────────────────────────────────────────────────────────────

class ToolbarSettingsScreen extends ConsumerStatefulWidget {
  const ToolbarSettingsScreen({super.key});

  @override
  ConsumerState<ToolbarSettingsScreen> createState() =>
      _ToolbarSettingsScreenState();
}

class _ToolbarSettingsScreenState extends ConsumerState<ToolbarSettingsScreen> {
  var _kind = ViewerKind.photo;

  /// The columns "more" holds, as in the viewer.
  static const _trayColumns = 5;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final theme = Theme.of(context);
    final settings = ref.watch(advancedSettingsProvider);
    final notifier = ref.read(advancedSettingsProvider.notifier);
    final tools = settings.toolsFor(_kind);
    final shown = tools.shown;
    final hidden = [
      for (final tool in tools.order)
        if (tools.hidden.contains(tool)) tool,
    ];
    final (:bar, :more) = splitBarTools(shown, slots: settings.barSlots);
    void update(ViewerToolOrder next) {
      HapticFeedback.selectionClick();
      notifier.setTools(_kind, next);
    }

    Widget label(String text) => Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.md,
        AppSpacing.lg,
        AppSpacing.md,
        AppSpacing.s2,
      ),
      child: Text(
        text,
        style: theme.textTheme.bodySmall?.copyWith(color: hc.text2),
      ),
    );

    return Scaffold(
      appBar: HaynDetailAppBar(title: l.advancedToolbar),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.md,
          0,
          AppSpacing.md,
          AppSpacing.xl,
        ),
        children: [
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.s2),
            child: HaynSegmentedPill<ViewerKind>(
              value: _kind,
              onChanged: (kind) {
                HapticFeedback.selectionClick();
                setState(() => _kind = kind);
              },
              items: [
                HaynSegmentItem(
                  value: ViewerKind.photo,
                  label: l.toolbarKindPhoto,
                ),
                HaynSegmentItem(
                  value: ViewerKind.video,
                  label: l.toolbarKindVideo,
                ),
                HaynSegmentItem(
                  value: ViewerKind.animated,
                  label: l.toolbarKindAnimated,
                ),
              ],
            ),
          ),
          label(l.toolbarPreview),
          _BarPreview(
            bar: bar,
            more: more,
            trayColumns: _trayColumns,
            moreLabel: l.selectionMore,
          ),
          const SizedBox(height: AppSpacing.md),
          HaynListSection(
            children: [
              HaynListCell(
                label: l.toolbarSlots,
                showChevron: false,
                trailing: SizedBox(
                  width: 120,
                  child: HaynSegmentedPill<int>(
                    value: settings.barSlots,
                    height: 36,
                    onChanged: (slots) {
                      HapticFeedback.selectionClick();
                      notifier.setBarSlots(slots);
                    },
                    items: [
                      for (final n in AdvancedSettings.slotChoices)
                        HaynSegmentItem(value: n, label: '$n'),
                    ],
                  ),
                ),
              ),
            ],
          ),
          label(l.toolbarShown),
          HaynListSection(
            children: [
              for (final (i, tool) in shown.indexed)
                _ShownRow(
                  key: ValueKey(tool),
                  tool: tool,
                  place: i < bar.length ? l.toolbarOnBar : l.selectionMore,
                  onHide: shown.length > 1
                      ? () => update(tools.hide(tool))
                      : null,
                  onEarlier: i > 0 ? () => update(tools.move(tool, -1)) : null,
                  onLater: i < shown.length - 1
                      ? () => update(tools.move(tool, 1))
                      : null,
                ),
            ],
          ),
          if (hidden.isNotEmpty) ...[
            label(l.toolbarHidden),
            HaynListSection(
              children: [
                for (final tool in hidden)
                  HaynListCell(
                    key: ValueKey(tool),
                    leading: Semantics(
                      label: l.toolbarShow(viewerToolLabel(tool, l)),
                      child: Icon(
                        Icons.add_circle_rounded,
                        color: hc.successColor,
                      ),
                    ),
                    label: viewerToolLabel(tool, l),
                    showChevron: false,
                    trailing: Icon(viewerToolIcon(tool), color: hc.text3),
                    onTap: () => update(tools.show(tool)),
                  ),
              ],
            ),
          ],
          const SizedBox(height: AppSpacing.md),
          Center(
            child: TextButton(
              onPressed: () {
                HapticFeedback.selectionClick();
                notifier.resetTools();
              },
              child: Text(l.toolbarReset),
            ),
          ),
        ],
      ),
    );
  }
}

class _ShownRow extends StatelessWidget {
  const _ShownRow({
    required this.tool,
    required this.place,
    required this.onHide,
    required this.onEarlier,
    required this.onLater,
    super.key,
  });

  final ViewerTool tool;
  final String place;
  final VoidCallback? onHide;
  final VoidCallback? onEarlier;
  final VoidCallback? onLater;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final theme = Theme.of(context);
    final name = viewerToolLabel(tool, l);
    return SizedBox(
      height: 52,
      child: Row(
        children: [
          IconButton(
            tooltip: l.toolbarHide(name),
            onPressed: onHide,
            icon: Icon(
              Icons.remove_circle_rounded,
              color: onHide == null ? hc.text3 : hc.dangerColor,
            ),
          ),
          Icon(
            viewerToolIcon(tool),
            size: 20,
            color: theme.colorScheme.onSurface,
          ),
          const SizedBox(width: AppSpacing.s3),
          Expanded(
            child: Text(
              name,
              style: theme.textTheme.bodyLarge,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Text(
            place,
            style: theme.textTheme.labelSmall?.copyWith(color: hc.text3),
          ),
          IconButton(
            tooltip: l.toolbarEarlier(name),
            onPressed: onEarlier,
            icon: const Icon(Icons.keyboard_arrow_up_rounded),
            color: hc.accent,
          ),
          IconButton(
            tooltip: l.toolbarLater(name),
            onPressed: onLater,
            icon: const Icon(Icons.keyboard_arrow_down_rounded),
            color: hc.accent,
          ),
        ],
      ),
    );
  }
}

/// The viewer's bar for these tools, with what "more" holds above it.
class _BarPreview extends StatelessWidget {
  const _BarPreview({
    required this.bar,
    required this.more,
    required this.trayColumns,
    required this.moreLabel,
  });

  final List<ViewerTool> bar;
  final List<ViewerTool> more;
  final int trayColumns;
  final String moreLabel;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    Widget cell(IconData icon, String label) => Expanded(
      child: SizedBox(
        height: 62,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 22, color: hc.text2),
            const SizedBox(height: 4),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(
                context,
              ).textTheme.labelSmall?.copyWith(color: hc.text2),
            ),
          ],
        ),
      ),
    );
    return ExcludeSemantics(
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.lg),
        child: ColoredBox(
          color: hc.surfaceSunken,
          child: Column(
            children: [
              if (more.isNotEmpty)
                ColoredBox(
                  color: Colors.black.withValues(alpha: 0.88),
                  child: Column(
                    children: [
                      for (final row in trayRows(more, columns: trayColumns))
                        Row(
                          children: [
                            for (final tool in row)
                              cell(
                                viewerToolIcon(tool),
                                viewerToolLabel(tool, l),
                              ),
                          ],
                        ),
                    ],
                  ),
                ),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: hc.surface,
                  border: Border(top: BorderSide(color: hc.border, width: 0.5)),
                ),
                child: Row(
                  children: [
                    for (final tool in bar)
                      cell(viewerToolIcon(tool), viewerToolLabel(tool, l)),
                    if (more.isNotEmpty)
                      cell(Icons.more_horiz_rounded, moreLabel),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

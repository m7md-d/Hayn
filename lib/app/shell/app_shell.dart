import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:photo_manager/photo_manager.dart' show AssetType;
import '../../core/isolates/task_runner.dart';
import '../../features/image_ops/data/strip_metadata_task.dart';
import '../../features/library/data/gallery_delete.dart';
import '../../features/library/data/native_share.dart';
import '../../features/library/presentation/providers/asset_entity_cache.dart';
import '../l10n/app_localizations.dart';
import '../theme/app_theme_extension.dart';
import '../theme/design_tokens.dart';
import '../theme/motion.dart';
import '../../features/library/presentation/providers/library_provider.dart';
import '../../features/library/presentation/widgets/selection_toolbar.dart';
import '../../shared/widgets/widgets.dart';
import '../../features/video_ops/presentation/confirm_remove_audio.dart';
import '../../features/video_ops/presentation/video_batch_screen.dart';
import '../../features/tasks/presentation/widgets/tasks_tab_icon.dart';
import '../../features/image_ops/data/current_asset_bytes.dart';

// ─────────────────────────────────────────────────────────────────────────────
// AppShell — outer scaffold + animated bottom navigation. The bottom row
// switches between the standard NavigationBar and the Library
// SelectionToolbar.
//
// Custom transitions:
//   • Tab content slides in from the appropriate side (RTL-aware) on swap.
//   • The bottom NavigationBar's indicator slides smoothly between tabs.
// ─────────────────────────────────────────────────────────────────────────────

class AppShell extends ConsumerStatefulWidget {
  const AppShell({required this.navigationShell, super.key});
  final StatefulNavigationShell navigationShell;

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell> {
  void _switchTo(int newIndex) {
    if (newIndex == widget.navigationShell.currentIndex) {
      // Re-tapping the active tab. For Library, jump its grid to the top — the
      // reliable stand-in for the iOS status-bar tap (which the new scene-based
      // iOS template doesn't deliver to the app). Other tabs pop to root.
      if (newIndex == 0) {
        final controller = ref.read(libraryScrollControllerProvider);
        if (controller != null && controller.hasClients) {
          HapticFeedback.selectionClick();
          controller.animateTo(
            0,
            duration: const Duration(milliseconds: 450),
            curve: Curves.easeOutCubic,
          );
          return;
        }
      }
      widget.navigationShell.goBranch(newIndex, initialLocation: true);
      return;
    }
    HapticFeedback.selectionClick();
    widget.navigationShell.goBranch(newIndex);
    // The PageView (SwipeableTabs) animates itself to match.
  }

  // One selected video opens its tool; several open the batch screen on the
  // tool's tab (VID-33).
  void _withSelectedVideo(
    BuildContext context,
    VideoBatchTool tool,
    ValueChanged<String> single,
  ) {
    HapticFeedback.lightImpact();
    final ids = ref.read(libraryProvider).selectedIds.toList();
    if (ids.isEmpty) return;
    if (ids.length == 1) return single(ids.single);
    unawaited(_openBatch(context, ids, tool));
  }

  Future<void> _openBatch(
    BuildContext context,
    List<String> ids,
    VideoBatchTool tool,
  ) async {
    final started = await context.push<bool>(
      '/video-batch',
      extra: (ids: ids, tool: tool),
    );
    if (started == true) ref.read(libraryProvider.notifier).clearSelection();
  }

  /// Selection "more" → animate photos, share or delete the whole selection.
  List<SelectionMoreAction> _selectionMore(
    BuildContext context,
    List<String> ids,
    AppLocalizations l,
  ) => [
    if (ids.length >= 2 &&
        ref.read(libraryProvider).selectionType == AssetType.image)
      (
        icon: Icons.collections_outlined,
        label: l.toolAnimateFromPhotos,
        onTap: () => context.push('/animate/photos', extra: ids),
        destructive: false,
      ),
    (
      icon: Icons.ios_share_rounded,
      label: l.actionShare,
      onTap: () => _shareSelection(context, ids, l),
      destructive: false,
    ),
    (
      icon: Icons.delete_outline_rounded,
      label: l.commonDelete,
      onTap: () => _deleteSelection(context, ids, l),
      destructive: true,
    ),
  ];

  /// Delete the selection from the device gallery. iOS shows ONE batch
  /// confirmation; on confirm we drop them from the index/view at once.
  Future<void> _deleteSelection(
    BuildContext context,
    List<String> ids,
    AppLocalizations l,
  ) async {
    final List<String> deleted;
    try {
      deleted = await deleteFromGallery(ids);
    } catch (_) {
      if (context.mounted) HaynSnack.info(context, l.actionFailed);
      return;
    }
    if (!context.mounted) return;
    if (deleted.isEmpty) return; // user cancelled iOS's dialog
    await ref.read(libraryProvider.notifier).removeAssets(deleted.toSet());
    if (!context.mounted) return;
    HaynSnack.success(context, l.deleteDone);
    ref.read(libraryProvider.notifier).clearSelection();
  }

  /// Share the selection via the OS sheet. Sharing exports each original to a
  /// temp file — fine for a handful, but hundreds is infeasible and would hang
  /// the sheet. Over the cap we ASK first and trim to the first [shareCap], so
  /// the user knows exactly what gets shared instead of a silent subset.
  Future<void> _shareSelection(
    BuildContext context,
    List<String> ids,
    AppLocalizations l,
  ) async {
    const shareCap = 12;
    if (ids.length > shareCap) {
      final ok = await showHaynConfirm(
        context: context,
        title: l.shareLimitTitle,
        message: l.shareLimitMessage(ids.length, shareCap),
        confirmLabel: l.shareLimitConfirm(shareCap),
        cancelLabel: l.commonCancel,
        icon: Icons.ios_share_rounded,
      );
      if (!ok || !context.mounted) return;
    }
    // Resolving originFile exports the files (a beat of work); show a hint so
    // the wait before the OS sheet never reads as a freeze.
    HaynSnack.info(context, l.sharePreparing);
    final take = ids.take(shareCap).toList();
    final paths = <String>[];
    for (final id in take) {
      final entity = await AssetEntityCache.load(id);
      final file = entity == null ? null : await CurrentAssetBytes.file(entity);
      if (file != null) paths.add(file.path);
    }
    if (paths.isEmpty) {
      if (context.mounted) HaynSnack.info(context, l.actionFailed);
      return;
    }
    if (!await NativeShare.shareFiles(paths) && context.mounted) {
      HaynSnack.info(context, l.actionFailed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final libraryState = ref.watch(libraryProvider);
    final isSelecting =
        libraryState.isSelecting && widget.navigationShell.currentIndex == 0;
    if (widget.navigationShell.currentIndex == 1 &&
        !ref.watch(tasksAcknowledgedProvider)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.navigationShell.currentIndex == 1) {
          ref.read(tasksAcknowledgedProvider.notifier).state = true;
        }
      });
    }

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: widget.navigationShell,
      bottomNavigationBar: AnimatedSwitcher(
        duration: AppDuration.normal,
        switchInCurve: AppCurves.decelerate,
        switchOutCurve: AppCurves.accelerate,
        transitionBuilder: slideUpFadeTransition,
        layoutBuilder: (current, previous) => Stack(
          alignment: Alignment.bottomCenter,
          children: [...previous, if (current != null) current],
        ),
        child: isSelecting
            ? SelectionToolbar(
                key: const ValueKey('selection-bar'),
                hasSelection: libraryState.selectedIds.isNotEmpty,
                // Single-type lock guarantees the whole selection is one kind,
                // so the toolbar shows the right tools (image vs video).
                isVideo: libraryState.selectionType == AssetType.video,
                onCompress: () {
                  HapticFeedback.lightImpact();
                  context.push(
                    '/compress',
                    extra: libraryState.selectedIds.toList(),
                  );
                },
                onVideoEdit: () => _withSelectedVideo(
                  context,
                  VideoBatchTool.compress,
                  (id) =>
                      context.push('/video-edit/${Uri.encodeComponent(id)}'),
                ),
                onTrim: libraryState.selectedIds.length > 1
                    ? null
                    : () => _withSelectedVideo(
                        context,
                        VideoBatchTool.compress,
                        (id) =>
                            context.push('/trim/${Uri.encodeComponent(id)}'),
                      ),
                onRemoveMusic: libraryState.selectedIds.length > 1
                    ? () => _withSelectedVideo(
                        context,
                        VideoBatchTool.removeMusic,
                        (_) {},
                      )
                    : null,
                onRemoveAudio: () => _withSelectedVideo(
                  context,
                  VideoBatchTool.removeSound,
                  (id) => unawaited(confirmRemoveAudio(context, ref, id)),
                ),
                onStripMetadata: () async {
                  HapticFeedback.lightImpact();
                  final ok = await showHaynDestructiveConfirm(
                    context: context,
                    title: l.toolStripMetadata,
                    message: l.toolStripDesc,
                    confirmLabel: l.commonContinue,
                    cancelLabel: l.commonCancel,
                    icon: Icons.auto_fix_high_rounded,
                  );
                  if (ok && context.mounted) {
                    final ids = libraryState.selectedIds.toList();
                    unawaited(
                      ref
                          .read(taskRunnerProvider.notifier)
                          .enqueue(StripMetadataTask(assetIds: ids)),
                    );
                    HaynSnack.success(
                      context,
                      l.stripMetadataQueued(ids.length),
                    );
                    ref.read(libraryProvider.notifier).clearSelection();
                  }
                },
                moreActions: () => _selectionMore(
                  context,
                  ref.read(libraryProvider).selectedIds.toList(),
                  l,
                ),
              )
            : _HaynNavBar(
                key: const ValueKey('nav-bar'),
                currentIndex: widget.navigationShell.currentIndex,
                onSelect: _switchTo,
                destinations: [
                  _NavDest(
                    icon: Icons.photo_library_outlined,
                    activeIcon: Icons.photo_library_rounded,
                    label: l.tabLibrary,
                  ),
                  _NavDest(
                    icon: Icons.task_alt_outlined,
                    activeIcon: Icons.task_alt_rounded,
                    label: l.tasksTitle,
                    showsTaskStatus: true,
                  ),
                  _NavDest(
                    icon: Icons.settings_outlined,
                    activeIcon: Icons.settings_rounded,
                    label: l.tabSettings,
                  ),
                ],
              ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// _HaynNavBar — custom navigation bar with a sliding indicator pill that
// glides between tabs (Material's NavigationBar fades in/out, which feels
// abrupt). Same look-and-feel otherwise: icon + label + accent-soft pill.
// ─────────────────────────────────────────────────────────────────────────────

class _NavDest {
  const _NavDest({
    required this.icon,
    required this.activeIcon,
    required this.label,
    this.showsTaskStatus = false,
  });
  final IconData icon;
  final IconData activeIcon;
  final String label;
  final bool showsTaskStatus;
}

class _HaynNavBar extends StatelessWidget {
  const _HaynNavBar({
    required this.currentIndex,
    required this.onSelect,
    required this.destinations,
    super.key,
  });

  final int currentIndex;
  final ValueChanged<int> onSelect;
  final List<_NavDest> destinations;

  // Indicator wraps the whole tab content (icon + label) so the active tab
  // looks like a single rounded chip, not a circle behind just the icon.
  static const _indicatorWidth = 64.0;
  static const _indicatorHeight = 50.0;
  static const _navHeight = 64.0;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);

    return Container(
      decoration: BoxDecoration(
        color: hc.surface,
        border: Border(
          top: BorderSide(color: hc.border, width: AppHairline.thickness),
        ),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: _navHeight,
          child: LayoutBuilder(
            builder: (ctx, c) {
              final tabWidth = c.maxWidth / destinations.length;
              final indicatorStart =
                  currentIndex * tabWidth + (tabWidth - _indicatorWidth) / 2;
              const indicatorTop = (_navHeight - _indicatorHeight) / 2;
              return Stack(
                children: [
                  // Sliding indicator pill — large enough to wrap icon + label.
                  AnimatedPositionedDirectional(
                    duration: AppDuration.normal,
                    curve: AppCurves.emphasized,
                    start: indicatorStart,
                    top: indicatorTop,
                    width: _indicatorWidth,
                    height: _indicatorHeight,
                    child: Container(
                      decoration: BoxDecoration(
                        color: hc.accentSoft,
                        borderRadius: BorderRadius.circular(AppRadius.full),
                      ),
                    ),
                  ),
                  // Tab buttons
                  Row(
                    children: [
                      for (var i = 0; i < destinations.length; i++)
                        Expanded(
                          child: _NavTab(
                            dest: destinations[i],
                            selected: i == currentIndex,
                            onTap: () => onSelect(i),
                            theme: theme,
                            hc: hc,
                          ),
                        ),
                    ],
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _NavTab extends StatelessWidget {
  const _NavTab({
    required this.dest,
    required this.selected,
    required this.onTap,
    required this.theme,
    required this.hc,
  });

  final _NavDest dest;
  final bool selected;
  final VoidCallback onTap;
  final ThemeData theme;
  final HaynColors hc;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      button: true,
      selected: selected,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            AnimatedSwitcher(
              duration: AppDuration.fast,
              switchInCurve: AppCurves.decelerate,
              transitionBuilder: (child, anim) => FadeTransition(
                opacity: anim,
                child: ScaleTransition(
                  scale: Tween<double>(begin: 0.9, end: 1).animate(anim),
                  child: child,
                ),
              ),
              child: dest.showsTaskStatus
                  ? TasksTabIcon(
                      icon: selected ? dest.activeIcon : dest.icon,
                      key: ValueKey(selected),
                      color: selected ? hc.accent : hc.text3,
                    )
                  : Icon(
                      selected ? dest.activeIcon : dest.icon,
                      key: ValueKey(selected),
                      size: 22,
                      color: selected ? hc.accent : hc.text3,
                    ),
            ),
            const SizedBox(height: 4),
            // The bar's height is fixed: large text shrinks to fit (UI-49).
            Flexible(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: AnimatedDefaultTextStyle(
                  duration: AppDuration.fast,
                  curve: AppCurves.standard,
                  // From the theme, so the labels keep the app's typeface — a bare
                  // TextStyle here falls back to the platform font.
                  style: theme.textTheme.labelSmall!.copyWith(
                    fontSize: 10,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? hc.accent : hc.text3,
                    height: 1.2,
                    letterSpacing: 0,
                  ),
                  child: Text(dest.label, maxLines: 1),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

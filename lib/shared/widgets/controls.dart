import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import '../../app/theme/app_theme_extension.dart';
import '../../app/theme/design_tokens.dart';
import 'badges.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Controls — segmented pill, value slider, toggle row, list cell.
// ─────────────────────────────────────────────────────────────────────────────

// ── HaynSegmentedPill ───────────────────────────────────────────────────────
//
// iOS-style segmented control. Sunken track with a raised pill behind the
// selected item that animates between positions.
//
// Usage:
//   HaynSegmentedPill<MediaFilter>(
//     value: state.filter,
//     onChanged: (f) => notifier.setFilter(f),
//     items: const [
//       HaynSegmentItem(value: MediaFilter.all,    label: 'All'),
//       HaynSegmentItem(value: MediaFilter.photos, label: 'Photos'),
//       HaynSegmentItem(value: MediaFilter.videos, label: 'Videos'),
//     ],
//   )

class HaynSegmentItem<T> {
  const HaynSegmentItem({required this.value, required this.label, this.icon});
  final T value;
  final String label;
  final IconData? icon;
}

class HaynSegmentedPill<T> extends StatelessWidget {
  const HaynSegmentedPill({
    required this.value,
    required this.onChanged,
    required this.items,
    this.height = 36,
    super.key,
  });

  final T value;
  final ValueChanged<T> onChanged;
  final List<HaynSegmentItem<T>> items;
  final double height;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);
    final selectedIndex = items.indexWhere((it) => it.value == value);

    return HaynTapTarget(
      child: LayoutBuilder(
        builder: (ctx, c) {
          final segWidth = (c.maxWidth - 6) / items.length;
          return Container(
            height: height,
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              color: hc.surfaceSunken,
              borderRadius: BorderRadius.circular(AppRadius.sm + 1),
            ),
            child: Stack(
              children: [
                AnimatedPositionedDirectional(
                  duration: AppDuration.fast,
                  curve: AppCurves.standard,
                  start: selectedIndex * segWidth,
                  top: 0,
                  bottom: 0,
                  width: segWidth,
                  child: Container(
                    decoration: BoxDecoration(
                      color: hc.surface,
                      borderRadius: BorderRadius.circular(AppRadius.sm - 1),
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x14000000),
                          blurRadius: 2,
                          offset: Offset(0, 1),
                        ),
                      ],
                    ),
                  ),
                ),
                Row(
                  children: items.map((item) {
                    final selected = item.value == value;
                    return Expanded(
                      child: Semantics(
                        container: true,
                        button: true,
                        selected: selected,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            if (!selected) {
                              HapticFeedback.selectionClick();
                              onChanged(item.value);
                            }
                          },
                          // Large text that does not fit its segment shrinks
                          // to fit, as iOS's own segmented control does (UI-48).
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: AppSpacing.s1,
                            ),
                            child: Center(
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (item.icon != null) ...[
                                      Icon(
                                        item.icon,
                                        size: 14,
                                        color: selected
                                            ? theme.colorScheme.onSurface
                                            : hc.text2,
                                      ),
                                      const SizedBox(width: AppSpacing.s1),
                                    ],
                                    AnimatedDefaultTextStyle(
                                      duration: AppDuration.fast,
                                      curve: AppCurves.standard,
                                      style: theme.textTheme.labelLarge!
                                          .copyWith(
                                            fontWeight: selected
                                                ? FontWeight.w600
                                                : FontWeight.w500,
                                            color: selected
                                                ? theme.colorScheme.onSurface
                                                : hc.text2,
                                          ),
                                      child: Text(item.label, maxLines: 1),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  }).toList(),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

// ── HaynValueSlider ─────────────────────────────────────────────────────────
//
// Slider with a live label header (e.g., "Quality — 78%") and an optional
// helper line (e.g., "Estimated size: 1.2 MB").

class HaynValueSlider extends StatelessWidget {
  const HaynValueSlider({
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    required this.label,
    this.onChangeStart,
    this.onChangeEnd,
    this.haptics = true,
    this.semanticFormatter,
    this.step,
    this.valueLabel,
    this.helper,
    this.divisions,
    this.trailing,
    super.key,
  });

  final double value;
  final double min;
  final double max;
  final ValueChanged<double> onChanged;

  final ValueChanged<double>? onChangeStart;

  /// A tick on every new value; off where the caller gives its own.
  final bool haptics;

  /// What a screen reader says for a value, as [valueLabel] shows it; the
  /// track's percentage when null.
  final String Function(double value)? semanticFormatter;

  /// The value where a drag or tap ended.
  final ValueChanged<double>? onChangeEnd;

  /// Values come rounded to this step on an undivided track. A divided track
  /// eases its thumb 75 ms toward every new value, and with many steps that
  /// restarts each frame and leaves the thumb behind the finger; undivided,
  /// the thumb is drawn under it. Replaces [divisions] when set.
  final double? step;

  double _snap(double v) {
    final s = step;
    return s == null ? v : ((v / s).round() * s).clamp(min, max);
  }

  final String label;
  final String? valueLabel;
  final String? helper;
  final int? divisions;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            // Both are the slider's own name and value below.
            Expanded(
              child: ExcludeSemantics(
                child: Text(label, style: theme.textTheme.bodyMedium),
              ),
            ),
            if (valueLabel != null)
              ExcludeSemantics(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.s2,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: hc.accentSoft,
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                  ),
                  child: Text(
                    valueLabel!,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: hc.onAccentSoft,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
            if (trailing != null) ...[
              const SizedBox(width: AppSpacing.s2),
              trailing!,
            ],
          ],
        ),
        const SizedBox(height: AppSpacing.s1),
        // Wrap the Slider in a vertical-drag claimer so a parent ListView
        // can't steal an accidental sub-horizontal motion as a scroll. The
        // empty callbacks just register the recognizer in the gesture arena
        // — Material's Slider keeps the horizontal axis for itself.
        _SliderDragGuard(
          child: MergeSemantics(
            child: Semantics(
              label: label,
              child: Slider(
                value: value.clamp(min, max),
                min: min,
                max: max,
                divisions: step == null ? divisions : null,
                semanticFormatterCallback: semanticFormatter,
                onChangeStart: onChangeStart,
                onChangeEnd: onChangeEnd == null
                    ? null
                    : (v) => onChangeEnd!(_snap(v)),
                onChanged: (v) {
                  final snapped = _snap(v);
                  // Undivided, a drag reports every pixel: tick on a new value.
                  if (snapped == value.clamp(min, max)) return;
                  if (haptics) HapticFeedback.selectionClick();
                  onChanged(snapped);
                },
              ),
            ),
          ),
        ),
        if (helper != null)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.s1),
            child: Text(
              helper!,
              style: theme.textTheme.labelSmall?.copyWith(color: hc.text2),
            ),
          ),
      ],
    );
  }
}

// ── _SliderDragGuard ────────────────────────────────────────────────────────
//
// Registers a no-op vertical drag recognizer over the slider's hit area so
// the gesture arena can't hand a sub-horizontal motion off to an outer
// ListView/PageView as a scroll. The Slider's own HorizontalDragGesture
// recognizer still wins horizontal motion.

class _SliderDragGuard extends StatelessWidget {
  const _SliderDragGuard({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return RawGestureDetector(
      behavior: HitTestBehavior.translucent,
      gestures: {
        VerticalDragGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<VerticalDragGestureRecognizer>(
              () => VerticalDragGestureRecognizer(),
              (instance) {
                // Empty callbacks — we only register the recognizer to claim
                // vertical drags in the arena and stop a parent scroll from
                // hijacking the slider thumb. No actual reaction.
                instance.onStart = (_) {};
                instance.onUpdate = (_) {};
                instance.onEnd = (_) {};
              },
            ),
      },
      child: child,
    );
  }
}

// ── HaynToggleRow ───────────────────────────────────────────────────────────
//
// Settings row with switch on the trailing edge.

class HaynToggleRow extends StatelessWidget {
  const HaynToggleRow({
    required this.label,
    required this.value,
    required this.onChanged,
    this.description,
    this.warning,
    this.leading,
    super.key,
  });

  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;
  final String? description;
  final String? warning;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);
    return MergeSemantics(
      child: InkWell(
        onTap: () {
          HapticFeedback.selectionClick();
          onChanged(!value);
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.md,
            vertical: AppSpacing.s3,
          ),
          child: Row(
            children: [
              if (leading != null) ...[
                leading!,
                const SizedBox(width: AppSpacing.s3),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: theme.textTheme.bodyLarge),
                    if (description != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        description!,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: hc.text2,
                          height: 1.4,
                        ),
                      ),
                    ],
                    if (warning case final text?) ...[
                      const SizedBox(height: 4),
                      HaynWarningBadge(text),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.s3),
              Switch.adaptive(value: value, onChanged: onChanged),
            ],
          ),
        ),
      ),
    );
  }
}

// ── HaynTapTarget ───────────────────────────────────────────────────────────

/// Takes the taps that fall just around a smaller [child], up to the 44 pt of
/// docs/07, without moving or resizing it. A tap around it, or on its very
/// edge, goes to its nearest point inside. Only the part inside the parent
/// counts, so wrap a row of small controls rather than each of them.
class HaynTapTarget extends SingleChildRenderObjectWidget {
  const HaynTapTarget({required super.child, super.key});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderTapTarget();
}

class _RenderTapTarget extends RenderProxyBox {
  static const _min = 44.0;

  /// The least space between two controls, so none reaches into another. All
  /// of it on each side: a 36 pt control at its parent's edge still gets 44.
  static const _gap = AppSpacing.s2;

  /// Past a control's own border and padding.
  static const _inset = 4.0;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    double around(double side) => math.max(_gap, (_min - side) / 2);
    final reach = EdgeInsets.symmetric(
      horizontal: around(size.width),
      vertical: around(size.height),
    ).inflateRect(Offset.zero & size);
    if (size.shortestSide <= 2 * _inset) {
      return super.hitTest(result, position: position);
    }
    if (!reach.contains(position)) return false;
    final near = Offset(
      position.dx.clamp(_inset, size.width - _inset),
      position.dy.clamp(_inset, size.height - _inset),
    );
    // Shifted, not pinned to one point: a drag from here still moves a list.
    return result.addWithPaintOffset(
      offset: position - near,
      position: position,
      hitTest: (result, near) => super.hitTest(result, position: near),
    );
  }
}

// ── HaynListCell ────────────────────────────────────────────────────────────
//
// Settings/menu row with leading icon, label, trailing (value + chevron, or
// any widget). Use inside a card or a sectioned list.

class HaynListCell extends StatelessWidget {
  const HaynListCell({
    required this.label,
    this.leading,
    this.leadingIcon,
    this.value,
    this.description,
    this.trailing,
    this.onTap,
    this.showChevron = true,
    this.danger = false,
    super.key,
  });

  final String label;
  final Widget? leading;
  final IconData? leadingIcon;
  final String? value;
  final String? description;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool showChevron;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);
    final color = danger ? hc.dangerColor : theme.colorScheme.onSurface;
    // Beside a large value the label had no room left (AUD-71).
    final valueBelow = MediaQuery.textScalerOf(context).scale(16) > 21;

    final iconLeading = leadingIcon != null
        ? Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: danger ? hc.dangerSoft : hc.accentSoft,
              borderRadius: BorderRadius.circular(AppRadius.sm),
            ),
            alignment: Alignment.center,
            child: Icon(
              leadingIcon,
              size: 18,
              color: danger ? hc.dangerColor : hc.accent,
            ),
          )
        : null;

    return InkWell(
      onTap: onTap == null
          ? null
          : () {
              HapticFeedback.selectionClick();
              onTap!();
            },
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.s3,
        ),
        child: HaynTapTarget(
          child: Row(
            children: [
              if (leading != null) ...[
                leading!,
                const SizedBox(width: AppSpacing.s3),
              ] else if (iconLeading != null) ...[
                iconLeading,
                const SizedBox(width: AppSpacing.s3),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: theme.textTheme.bodyLarge?.copyWith(color: color),
                    ),
                    for (final below in [
                      ?description,
                      if (valueBelow) ?value,
                    ]) ...[
                      const SizedBox(height: 2),
                      Text(
                        below,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: hc.text2,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (value != null && !valueBelow)
                Padding(
                  padding: const EdgeInsetsDirectional.only(
                    start: AppSpacing.s2,
                  ),
                  child: Text(
                    value!,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: hc.text2,
                    ),
                  ),
                ),
              if (trailing != null) ...[
                const SizedBox(width: AppSpacing.s2),
                trailing!,
              ] else if (showChevron && onTap != null)
                Padding(
                  padding: const EdgeInsetsDirectional.only(
                    start: AppSpacing.s2,
                  ),
                  child: Icon(
                    // chevron_right_rounded sets matchTextDirection: true and
                    // mirrors automatically in RTL.
                    Icons.chevron_right_rounded,
                    size: 20,
                    color: hc.text3,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

// ── HaynListSection ─────────────────────────────────────────────────────────
//
// Groups list cells inside a rounded card with hairline dividers.

class HaynListSection extends StatelessWidget {
  const HaynListSection({
    required this.children,
    this.title,
    this.footer,
    super.key,
  });

  final String? title;
  final List<Widget> children;
  final String? footer;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (title != null)
          Padding(
            padding: const EdgeInsetsDirectional.only(
              start: AppSpacing.md,
              bottom: AppSpacing.s2,
            ),
            child: Text(
              title!.toUpperCase(),
              style: theme.textTheme.labelSmall?.copyWith(
                color: hc.text2,
                letterSpacing: 0.4,
              ),
            ),
          ),
        Container(
          decoration: BoxDecoration(
            color: hc.surface,
            borderRadius: BorderRadius.circular(AppRadius.lg),
          ),
          clipBehavior: Clip.antiAlias,
          // No touch ink on the rows: it paints on the page's Material,
          // under this card, so only the square corners outside its radius
          // lit up (user decision 2026-12-12: no effect).
          child: Theme(
            data: theme.copyWith(
              splashFactory: NoSplash.splashFactory,
              highlightColor: Colors.transparent,
              splashColor: Colors.transparent,
            ),
            child: Column(
              children: [
                for (var i = 0; i < children.length; i++) ...[
                  children[i],
                  if (i < children.length - 1)
                    Padding(
                      padding: const EdgeInsetsDirectional.only(start: 60),
                      child: Divider(
                        color: hc.border,
                        thickness: AppHairline.thickness,
                        height: AppHairline.thickness,
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
        if (footer != null)
          Padding(
            padding: const EdgeInsetsDirectional.only(
              start: AppSpacing.md,
              top: AppSpacing.s2,
              end: AppSpacing.md,
            ),
            child: Text(
              footer!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: hc.text2,
                height: 1.5,
              ),
            ),
          ),
      ],
    );
  }
}

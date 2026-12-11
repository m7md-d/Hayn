import 'package:flutter/material.dart';

import '../../../../app/l10n/app_localizations.dart';
import '../../../../app/theme/app_theme_extension.dart';
import '../../../../app/theme/design_tokens.dart';
import 'video_timeline.dart';

/// The trim timeline with the start, length and end under it, in seconds.
/// [onChanged] gives the new range and the edge that moved, for the preview.
class VideoTrimControls extends StatelessWidget {
  const VideoTrimControls({
    required this.path,
    required this.duration,
    required this.minimumLength,
    required this.start,
    required this.end,
    required this.onChanged,
    this.onTapPosition,
    this.lower = 0,
    this.upper,
    super.key,
  });

  final String path;
  final double duration;
  final double minimumLength;
  final double start;
  final double end;
  final void Function(double start, double end, double moved) onChanged;
  final ValueChanged<double>? onTapPosition;
  final double lower;
  final double? upper;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        VideoTimeline(
          path: path,
          duration: duration,
          minimumLength: minimumLength,
          start: start,
          end: end,
          onChanged: (s, e) => onChanged(s, e, s != start ? s : e),
          onTapPosition: onTapPosition,
          lower: lower,
          upper: upper,
        ),
        const SizedBox(height: AppSpacing.s2),
        Row(
          children: [
            _TimeReadout(
              label: l.videoEditorStart,
              value: _formatTime(start),
              color: hc.text2,
            ),
            const Spacer(),
            Text(
              _formatTime(end - start),
              style: theme.textTheme.titleLarge?.copyWith(
                color: hc.accent,
                fontWeight: FontWeight.w800,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const Spacer(),
            _TimeReadout(
              label: l.videoEditorEnd,
              value: _formatTime(end),
              color: hc.text2,
            ),
          ],
        ),
      ],
    );
  }

  static String _formatTime(double s) {
    final m = s ~/ 60;
    final sec = (s % 60).floor();
    final ms = ((s - s.floor()) * 1000).round().clamp(0, 999);
    return '$m:${sec.toString().padLeft(2, '0')}.${ms.toString().padLeft(3, '0')}';
  }
}

class _TimeReadout extends StatelessWidget {
  const _TimeReadout({
    required this.label,
    required this.value,
    required this.color,
  });
  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label.toUpperCase(),
          style: theme.textTheme.labelSmall?.copyWith(
            color: color,
            letterSpacing: 0.3,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          value,
          style: theme.textTheme.bodyLarge?.copyWith(
            fontFeatures: const [FontFeature.tabularFigures()],
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );
  }
}

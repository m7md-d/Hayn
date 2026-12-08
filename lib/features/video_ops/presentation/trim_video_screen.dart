import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';
import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/presentation/widgets/asset_video_player.dart';
import '../data/video_selection.dart';
import 'widgets/video_timeline.dart';

class TrimVideoScreen extends StatefulWidget {
  const TrimVideoScreen({
    required this.asset,
    required this.duration,
    required this.frameDuration,
    required this.path,
    this.initialTrim,
    this.crop,
    super.key,
  });
  final AssetEntity asset;
  final Duration duration;
  final Duration frameDuration;
  final String path;
  final VideoTrim? initialTrim;
  final Rect? crop;

  @override
  State<TrimVideoScreen> createState() => _TrimVideoScreenState();
}

class _TrimVideoScreenState extends State<TrimVideoScreen> {
  late double _start = _seconds(widget.initialTrim?.start ?? Duration.zero);
  late double _end = _seconds(widget.initialTrim?.end ?? widget.duration);
  Duration? _previewPosition;

  static double _seconds(Duration duration) =>
      duration.inMicroseconds / Duration.microsecondsPerSecond;

  void _apply() {
    Duration at(double seconds) => Duration(
      microseconds: (seconds * Duration.microsecondsPerSecond).round(),
    );
    Navigator.of(context).pop<VideoTrim>((start: at(_start), end: at(_end)));
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final theme = Theme.of(context);
    final duration = _seconds(widget.duration);
    final trimmed = _end - _start;

    return HaynScaffold(
      appBar: HaynModalAppBar(
        title: l.toolTrim,
        onDone: _apply,
        doneLabel: l.commonDone,
      ),
      body: Column(
        children: [
          // ── Preview ─────────────────────────────────────────────────
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.md),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(AppRadius.lg),
                child: Container(
                  color: Colors.black,
                  child: Center(
                    child: AssetVideoPlayer(
                      asset: widget.asset,
                      path: widget.path,
                      crop: widget.crop,
                      start: Duration(microseconds: (_start * 1000000).round()),
                      end: Duration(microseconds: (_end * 1000000).round()),
                      previewPosition: _previewPosition,
                    ),
                  ),
                ),
              ),
            ),
          ),

          // ── Controls ────────────────────────────────────────────────
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.md,
                0,
                AppSpacing.md,
                AppSpacing.md,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  VideoTimeline(
                    path: widget.path,
                    duration: duration,
                    minimumLength: _seconds(widget.frameDuration),
                    start: _start,
                    end: _end,
                    onChanged: (s, e) => setState(() {
                      final position = s != _start ? s : e;
                      _previewPosition = Duration(
                        microseconds: (position * 1000000).round(),
                      );
                      _start = s;
                      _end = e;
                    }),
                  ),
                  const SizedBox(height: AppSpacing.s2),

                  // Time readouts
                  Row(
                    children: [
                      _TimeReadout(
                        label: l.videoEditorStart,
                        value: _formatTime(_start),
                        color: hc.text2,
                      ),
                      const Spacer(),
                      Text(
                        _formatTime(trimmed),
                        style: theme.textTheme.titleLarge?.copyWith(
                          color: hc.accent,
                          fontWeight: FontWeight.w800,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      const Spacer(),
                      _TimeReadout(
                        label: l.videoEditorEnd,
                        value: _formatTime(_end),
                        color: hc.text2,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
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

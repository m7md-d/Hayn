import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../../app/l10n/app_localizations.dart';
import '../../../../app/theme/design_tokens.dart';
import '../../../../shared/widgets/widgets.dart';
import '../../data/video_selection.dart';
import 'video_trim_controls.dart';

Future<VideoTrim?> pickVideoSample(
  BuildContext context, {
  required String path,
  required Duration duration,
  required VideoTrim bounds,
  VideoTrim? initial,
  Duration frame = const Duration(milliseconds: 40),
}) {
  double seconds(Duration d) =>
      d.inMicroseconds / Duration.microsecondsPerSecond;
  Duration time(double s) =>
      Duration(microseconds: (s * Duration.microsecondsPerSecond).round());
  final span = (bounds.end - bounds.start).inMicroseconds;
  if (span <= 0) return Future.value();
  final minimumLength = math.min(span, frame.inMicroseconds);
  final defaultLength = math.max(
    minimumLength,
    math.min(span ~/ 2, const Duration(seconds: 5).inMicroseconds),
  );
  var range =
      initial != null &&
          initial.start >= bounds.start &&
          initial.end <= bounds.end
      ? initial
      : (
          start: bounds.start,
          end: bounds.start + Duration(microseconds: defaultLength),
        );

  return showHaynSheet<VideoTrim>(
    context: context,
    builder: (context) {
      final l = AppLocalizations.of(context);
      return StatefulBuilder(
        builder: (context, setState) => SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(AppSpacing.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                HaynSheetHeader(title: l.videoReviewSample),
                VideoTrimControls(
                  path: path,
                  duration: seconds(duration),
                  minimumLength: minimumLength / Duration.microsecondsPerSecond,
                  start: seconds(range.start),
                  end: seconds(range.end),
                  lower: seconds(bounds.start),
                  upper: seconds(bounds.end),
                  onTapPosition: (position) {
                    final length = range.end - range.start;
                    final lastStart = bounds.end - length;
                    final tapped = time(position);
                    final start = tapped < bounds.start
                        ? bounds.start
                        : (tapped > lastStart ? lastStart : tapped);
                    setState(() => range = (start: start, end: start + length));
                  },
                  onChanged: (start, end, _) {
                    final nextStart = time(start) < bounds.start
                        ? bounds.start
                        : time(start);
                    final nextEnd = time(end) > bounds.end
                        ? bounds.end
                        : time(end);
                    if ((nextEnd - nextStart).inMicroseconds < minimumLength) {
                      return;
                    }
                    setState(() => range = (start: nextStart, end: nextEnd));
                  },
                ),
                const SizedBox(height: AppSpacing.md),
                HaynPrimaryButton(
                  label: l.videoReviewAction,
                  icon: Icons.compare_rounded,
                  onPressed: () => Navigator.of(context).pop(range),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

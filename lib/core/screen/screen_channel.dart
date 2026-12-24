import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../isolates/task_runner.dart';

/// What the screen does while Hayn is in front.
abstract final class ScreenChannel {
  static const _channel = MethodChannel('hayn/screen');
  static final _busy = <Object>{};

  /// Keeps the screen on while any [work] runs: once it locks, a batch pauses
  /// and iOS may end an export (AUD-33). End it with [release].
  static void keepOn(Object work) {
    if (_busy.add(work) && _busy.length == 1) _invoke('keepOn', true);
  }

  static void release(Object work) {
    if (_busy.remove(work) && _busy.isEmpty) _invoke('keepOn', false);
  }

  /// Android: where a drag from the screen's side is not "back" (AUD-50), in
  /// physical pixels. An empty list gives the sides back.
  static void excludeBack(List<Rect> areas) => _invoke('excludeBack', [
    for (final a in areas) ...[a.left, a.top, a.right, a.bottom],
  ]);

  static Future<void> _invoke(String method, Object argument) async {
    try {
      await _channel.invokeMethod<void>(method, argument);
    } on MissingPluginException {
      // No side gesture on iOS, and no platform in unit tests.
    }
  }
}

/// Holds the screen while a queued task runs; the app keeps it alive.
final screenWhileTasksRunProvider = Provider<void>((ref) {
  ref.listen(taskRunnerProvider, (_, tasks) {
    final running = tasks.any((t) => t.status == TaskStatus.running);
    running
        ? ScreenChannel.keepOn(taskRunnerProvider)
        : ScreenChannel.release(taskRunnerProvider);
  });
});

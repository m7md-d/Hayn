import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../core/isolates/task_runner.dart';
import '../../../shared/widgets/widgets.dart';
import '../data/remove_audio_task.dart';

Future<void> confirmRemoveAudio(
  BuildContext context,
  WidgetRef ref,
  String assetId,
) async {
  final l = AppLocalizations.of(context);
  final confirmed = await showHaynConfirm(
    context: context,
    title: l.toolRemoveAudio,
    message: l.removeAudioConfirmMessage,
    confirmLabel: l.removeAudioConfirmAction,
    cancelLabel: l.commonCancel,
  );
  if (!confirmed || !context.mounted) return;
  unawaited(
    ref
        .read(taskRunnerProvider.notifier)
        .enqueue(RemoveAudioTask(assetId: assetId)),
  );
  HaynSnack.success(context, l.removeAudioQueued);
}

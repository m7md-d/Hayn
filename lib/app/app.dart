import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../core/isolates/task_runner.dart';
import '../core/screen/screen_channel.dart';
import '../core/storage/app_temp_cleanup.dart';
import '../features/settings/providers/preferences_providers.dart';
import '../features/trash/data/trash_repository.dart';
import 'l10n/app_localizations.dart';
import 'providers/locale_provider.dart';
import 'providers/theme_provider.dart';
import 'router/app_router.dart';
import 'theme/app_theme.dart';
import 'theme/design_tokens.dart';
import 'widgets/smooth_switch.dart';

class HaynApp extends ConsumerStatefulWidget {
  const HaynApp({super.key});

  @override
  ConsumerState<HaynApp> createState() => _HaynAppState();
}

class _HaynAppState extends ConsumerState<HaynApp> {
  // Leaving the app pauses running batches, as the Pause button does
  // (docs/36); they go on from their next file on Resume.
  late final AppLifecycleListener _lifecycle = AppLifecycleListener(
    onHide: () => ref.read(taskRunnerProvider.notifier).pauseAll(),
  );

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _lifecycle;
    // Trash recovery and retention sweep, once at launch — wait for persisted retention
    // days before dropping backups so a longer user setting is honoured.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_launchHousekeeping());
    });
  }

  Future<void> _launchHousekeeping() async {
    try {
      await AppTempCleanup.sweepOnLaunch();
    } catch (_) {}
    if (!mounted) return;
    try {
      await _purgeExpiredTrash();
    } catch (_) {}
    if (!mounted) return;
    try {
      await ref.read(trashRepositoryProvider).purgeOrphanedBackups();
    } catch (_) {}
    if (!mounted) return;
    // Batches the app was closed on, back in the queue paused (docs/36).
    await ref.read(taskRunnerProvider.notifier).restoreJournal();
  }

  Future<void> _purgeExpiredTrash() async {
    // First keep the backups of replacements a crash interrupted (EDIT-03):
    // committed now, so the purge below dates them from today.
    await ref.read(trashRepositoryProvider).recoverPending();
    if (!mounted) return;
    final days = await ref.read(trashRetentionProvider.notifier).ensureLoaded();
    if (!mounted) return;
    await ref.read(trashRepositoryProvider).purgeExpired(days);
  }

  @override
  Widget build(BuildContext context) {
    final preferredTheme = ref.watch(themeProvider);
    final themeMode = ref.watch(appliedThemeProvider) ?? preferredTheme;
    final locale = ref.watch(localeProvider);
    final router = ref.watch(appRouterProvider);
    ref.watch(screenWhileTasksRunProvider);

    return MaterialApp.router(
      title: 'Hayn',
      debugShowCheckedModeBanner: false,
      themeMode: themeMode,
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      // Stretch Material's built-in theme tween so colour swaps feel smooth
      // instead of snapping. SmoothSwitch handles the locale/theme dim.
      themeAnimationDuration: AppDuration.normal,
      themeAnimationCurve: AppCurves.standard,
      locale: locale,
      supportedLocales: const [Locale('ar'), Locale('en')],
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      routerConfig: router,
      builder: (context, child) => SmoothSwitch(child: child!),
    );
  }
}

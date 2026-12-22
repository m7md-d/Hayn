import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../providers/advanced_preferences.dart';
import '../providers/preferences_providers.dart';

// ─────────────────────────────────────────────────────────────────────────────
// AdvancedSettingsScreen (SET-01) — opened from a row in Settings: the
// viewer's toolbar, compressing photos down to quality 1, smaller animated
// AVIF, upscaling large videos, and haptics.
// ─────────────────────────────────────────────────────────────────────────────

class AdvancedSettingsScreen extends ConsumerWidget {
  const AdvancedSettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final settings = ref.watch(advancedSettingsProvider);
    final notifier = ref.read(advancedSettingsProvider.notifier);
    final largeVideoUpscale = ref.watch(largeVideoUpscaleProvider).valueOrNull;

    return Scaffold(
      appBar: HaynDetailAppBar(title: l.settingsSectionAdvanced),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.md,
          AppSpacing.s2,
          AppSpacing.md,
          AppSpacing.lg,
        ),
        children: [
          HaynListSection(
            children: [
              HaynListCell(
                leadingIcon: Icons.view_week_outlined,
                label: l.advancedToolbar,
                description: l.advancedToolbarHint(settings.barSlots),
                onTap: () {
                  HapticFeedback.selectionClick();
                  context.push('/advanced/toolbar');
                },
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.lg),
          HaynListSection(
            title: l.advancedSectionPhotos,
            children: [
              HaynToggleRow(
                label: l.advancedLowQuality,
                description: l.advancedLowQualityHint,
                value: settings.lowQuality,
                onChanged: notifier.setLowQuality,
              ),
              HaynToggleRow(
                label: l.advancedSmallAvif,
                description: l.advancedSmallAvifHint,
                value: settings.smallAvif,
                onChanged: notifier.setSmallAvif,
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.lg),
          HaynListSection(
            title: l.advancedSectionVideo,
            children: [
              HaynListCell(
                label: l.settingsLargeVideoUpscale,
                description: l.settingsLargeVideoUpscaleHint,
                showChevron: false,
                onTap: largeVideoUpscale == null
                    ? null
                    : () => ref
                          .read(largeVideoUpscaleProvider.notifier)
                          .setAllowed(!largeVideoUpscale),
                trailing: Switch.adaptive(
                  value: largeVideoUpscale ?? false,
                  onChanged: largeVideoUpscale == null
                      ? null
                      : ref.read(largeVideoUpscaleProvider.notifier).setAllowed,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.lg),
          HaynListSection(
            title: l.advancedSectionInterface,
            children: [
              HaynToggleRow(
                label: l.advancedHaptics,
                value: settings.haptics,
                onChanged: notifier.setHaptics,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

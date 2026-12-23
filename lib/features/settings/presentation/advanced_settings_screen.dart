import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../providers/advanced_preferences.dart';
import '../providers/avif_pace.dart';
import '../providers/preferences_providers.dart';

// ─────────────────────────────────────────────────────────────────────────────
// AdvancedSettingsScreen (SET-01) — opened from a row in Settings: the
// viewer's toolbar, compressing photos down to quality 1, upscaling large
// photos, the time and size of AVIF, upscaling large videos, the model that
// upscales videos, and haptics. The AVIF examples show
// this phone's own time (avif_pace.dart, IMG-74).
// ─────────────────────────────────────────────────────────────────────────────

class AdvancedSettingsScreen extends ConsumerWidget {
  const AdvancedSettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final settings = ref.watch(advancedSettingsProvider);
    final notifier = ref.read(advancedSettingsProvider.notifier);
    final pace = ref.watch(avifPaceProvider((strongest: false))).valueOrNull;
    final strongestPace = settings.stillAvif == 2
        ? ref.watch(avifPaceProvider((strongest: true))).valueOrNull
        : null;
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
                label: l.advancedSmallDimensions,
                description: l.advancedSmallDimensionsHint,
                value: settings.smallDimensions,
                onChanged: notifier.setSmallDimensions,
              ),
              HaynToggleRow(
                label: l.advancedLargeUpscale,
                description: l.advancedLargeUpscaleHint,
                value: settings.largeUpscale,
                onChanged: notifier.setLargeUpscale,
              ),
              _StrengthSlider(
                label: l.advancedSmallAvif,
                example: l.advancedSmallAvifHint,
                costs: const [(2.9, 323), (5.3, 288), (8.7, 275)],
                paces: [pace, pace, pace],
                usual: 0,
                strength: settings.smallAvif,
                onChanged: notifier.setSmallAvif,
              ),
              _StrengthSlider(
                label: l.advancedStillAvif,
                example: l.advancedStillAvifHint,
                costs: const [(0.7, 275), (0.9, 235), (7.6, 218)],
                paces: [pace, pace, strongestPace],
                usual: 1,
                strength: settings.stillAvif,
                onChanged: notifier.setStillAvif,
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
              HaynToggleRow(
                label: l.advancedPhotoModelVideo,
                warning: l.advancedPhotoModelVideoCost,
                value: settings.photoModelVideo,
                onChanged: notifier.setPhotoModelVideo,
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

/// AVIF compression from the fastest to the strongest, with what each costs on
/// one example: the usual setting's time and size, then the chosen one's.
class _StrengthSlider extends StatelessWidget {
  const _StrengthSlider({
    required this.label,
    required this.example,
    required this.costs,
    required this.paces,
    required this.usual,
    required this.strength,
    required this.onChanged,
  });

  final String label;
  final String Function(String time, String size) example;

  /// Seconds on an iPhone 13 Pro and KB at each strength.
  final List<(double, int)> costs;

  /// This phone's time next to that at each strength; null until it is timed.
  final List<double?> paces;

  /// The strength used until the user picks one.
  final int usual;
  final int strength;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final arrow = Directionality.of(context) == TextDirection.rtl ? '←' : '→';
    // Isolated: "720p" or "KB" before a number turns the numbers and the arrow
    // around in Arabic, and the change reads backwards (IMG-74).
    String isolated(String value) => '\u2066$value\u2069';
    String seconds(int at) => switch (paces[at]) {
      null => '…',
      final pace => (costs[at].$1 * pace).toStringAsFixed(
        costs[at].$1 * pace < 10 ? 1 : 0,
      ),
    };
    final shown = [
      for (final at in {usual, strength})
        (isolated(seconds(at)), isolated('${costs[at].$2} KB')),
    ];
    final notes = [
      if (strength == usual) l.advancedAvifDefault,
      if (strength == 0) l.advancedAvifFastest,
      if (strength == costs.length - 1) l.advancedAvifStrongest,
    ];
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.s3,
      ),
      child: HaynValueSlider(
        label: label,
        helper: [
          example(
            shown.map((c) => c.$1).join(' $arrow '),
            shown.map((c) => c.$2).join(' $arrow '),
          ),
          if (notes.isNotEmpty) '(${notes.join(' · ')})',
        ].join(' '),
        value: strength.toDouble(),
        min: 0,
        max: costs.length - 1,
        divisions: costs.length - 1,
        onChanged: (v) => onChanged(v.round()),
      ),
    );
  }
}

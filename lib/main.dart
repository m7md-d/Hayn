import 'core/isolates/batch_journal.dart';
import 'features/tasks/data/batch_restorers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'app/app.dart';
import 'app/haptics_gate.dart';
import 'app/rust_licenses.dart';
import 'app/app_orientation.dart';
import 'core/capabilities/format_capabilities.dart';
import 'features/image_ops/data/native_image_encoder.dart';
import 'features/onboarding/providers/onboarding_provider.dart';
import 'features/settings/providers/advanced_preferences.dart';
import 'features/settings/providers/preferences_providers.dart';

Future<void> main() async {
  HaynBinding.ensureInitialized();
  await lockAppToPortrait();
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(const [
      'DarkLib image models',
    ], await rootBundle.loadString('tool/upscale/NOTICE.txt'));
    yield LicenseEntryWithLineBreaks(const [
      'QuickSRNet-Small ×2',
    ], await rootBundle.loadString('tool/upscale/QUICKSRNET-NOTICE.txt'));
    yield LicenseEntryWithLineBreaks(const [
      'TIGER-DnR music removal model',
    ], await rootBundle.loadString('tool/music_removal/NOTICE.txt'));
    yield* Stream.fromIterable(
      rustLicenseEntries(
        await rootBundle.loadString('tool/licenses/RUST-NOTICES.txt'),
      ),
    );
  });

  // Pre-load onboarding flag so the first frame already knows whether to
  // show the welcome flow or jump straight to the app.
  // Whether HEIC can be 10-bit here, for the bit-depth picker (IMG-23):
  // asked first so the codec enumeration overlaps the preference read (RUN-11).
  final tenBit = NativeImageEncoder.android
      ? NativeImageEncoder.heicTenBit()
      : null;
  final onboardingDone = await loadOnboardingCompleted();
  // Read before the first frame: the viewer's bar is built from it (SET-01).
  final advanced = await AdvancedSettings.load();
  HapticsGate.enabled = advanced.haptics;
  final defaultFormat = await DefaultFormatNotifier.load();
  final defaultQuality = await DefaultQualityNotifier.load();
  if (tenBit != null) FormatCapabilities.androidHeicTenBit = await tenBit;

  runApp(
    ProviderScope(
      overrides: [
        onboardingCompletedProvider.overrideWith(
          () => OnboardingNotifier(initial: onboardingDone),
        ),
        advancedSettingsProvider.overrideWith(
          () => AdvancedSettingsNotifier(initial: advanced),
        ),
        defaultFormatProvider.overrideWith(
          () => DefaultFormatNotifier(initial: defaultFormat),
        ),
        defaultQualityProvider.overrideWith(
          () => DefaultQualityNotifier(initial: defaultQuality),
        ),
        batchRestorersProvider.overrideWithValue(batchRestorers),
      ],
      child: const HaynApp(),
    ),
  );
}

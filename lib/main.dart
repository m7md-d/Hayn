import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'app/app.dart';
import 'core/capabilities/format_capabilities.dart';
import 'features/image_ops/data/native_image_encoder.dart';
import 'features/onboarding/providers/onboarding_provider.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Pre-load onboarding flag so the first frame already knows whether to
  // show the welcome flow or jump straight to the app.
  // Whether HEIC can be 10-bit here, for the bit-depth picker (IMG-23):
  // asked first so the codec enumeration overlaps the preference read (RUN-11).
  final tenBit = NativeImageEncoder.android
      ? NativeImageEncoder.heicTenBit()
      : null;
  final onboardingDone = await loadOnboardingCompleted();
  if (tenBit != null) FormatCapabilities.androidHeicTenBit = await tenBit;

  runApp(
    ProviderScope(
      overrides: [
        onboardingCompletedProvider.overrideWith(
          () => OnboardingNotifier(initial: onboardingDone),
        ),
      ],
      child: const HaynApp(),
    ),
  );
}

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/image_ops/domain/image_format_policy.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';

FormatCapabilities _caps({
  bool heic = false,
  bool heif = false,
  bool webp = true,
}) => FormatCapabilities(
  supportsHeic: heic,
  supportsHeif: heif,
  supportsWebp: webp,
);

ResolvedImageFormat _auto(bool alpha, FormatCapabilities caps) =>
    ImageFormatPolicy.resolve(
      choice: DefaultFormat.auto,
      hasAlpha: alpha,
      caps: caps,
    );

void main() {
  group('ImageFormatPolicy.resolve — Auto', () {
    test('is AVIF on every phone, transparent or not', () {
      for (final caps in [_caps(heic: true), _caps(heif: true), _caps()]) {
        for (final alpha in [true, false]) {
          expect(_auto(alpha, caps).format, DefaultFormat.avif);
        }
      }
      expect(ImageFormatPolicy.keepsAlpha(DefaultFormat.avif), isTrue);
    });

    test('is HEIC where the caller prefers it and there is one', () {
      DefaultFormat preferred(FormatCapabilities caps) =>
          ImageFormatPolicy.resolve(
            choice: DefaultFormat.auto,
            hasAlpha: false,
            caps: caps,
            preferHeic: true,
          ).format;
      expect(preferred(_caps(heic: true)), DefaultFormat.heic);
      expect(preferred(_caps(heif: true)), DefaultFormat.heic);
      expect(preferred(_caps()), DefaultFormat.avif);
    });
  });

  group('SourceFacts.autoPrefersHeic', () {
    bool prefers(
      FormatCapabilities caps, {
      bool gainMap = false,
      int depth = 8,
      bool avif = false,
      bool keepMetadata = true,
      int chosen = 0,
    }) =>
        SourceFacts(
          alpha: false,
          directHdr: false,
          gainMap: gainMap,
          bitDepth: depth,
        ).autoPrefersHeic(
          caps: caps,
          sourceIsAvif: avif,
          keepMetadata: keepMetadata,
          bitDepth: chosen,
        );
    final ios = _caps(heic: true), android = _caps(heif: true);

    test('an iPhone photo with HDR keeps it', () {
      expect(prefers(ios), isFalse);
      expect(prefers(ios, gainMap: true), isTrue);
      // HEIC would not keep it either.
      expect(prefers(ios, gainMap: true, keepMetadata: false), isFalse);
      expect(prefers(android, gainMap: true), isFalse);
      // DarkLib keeps an AVIF's own.
      expect(prefers(ios, gainMap: true, avif: true), isFalse);
    });

    test('10 bits stay visible in Photos on iOS (IMG-23)', () {
      expect(prefers(ios, depth: 10), isTrue);
      expect(prefers(ios, chosen: 10), isTrue);
      expect(prefers(ios, depth: 10, chosen: 8), isFalse);
      expect(prefers(android, depth: 10), isFalse);
    });
  });

  group('ImageFormatPolicy.resolve — forced format', () {
    test('a forced format is honoured verbatim', () {
      final caps = _caps();
      expect(
        ImageFormatPolicy.resolve(
          choice: DefaultFormat.webp,
          hasAlpha: false,
          caps: caps,
        ).format,
        DefaultFormat.webp,
      );
    });

    test('forced JPEG on an alpha image stays JPEG (flattened)', () {
      final r = ImageFormatPolicy.resolve(
        choice: DefaultFormat.jpeg,
        hasAlpha: true,
        caps: _caps(),
      );
      expect(r.format, DefaultFormat.jpeg);
    });
  });

  group('ImageFormatPolicy.losses — light format note', () {
    FormatLosses losses(
      DefaultFormat f, {
      bool alpha = false,
      bool pq = false,
      bool gainMap = false,
      bool keepMetadata = true,
      bool ios = true,
      bool avifSource = false,
    }) => ImageFormatPolicy.losses(
      format: f,
      sourceAlpha: alpha,
      sourceDirectHdr: pq,
      sourceGainMap: gainMap,
      sourceIsAvif: avifSource,
      keepMetadata: keepMetadata,
      platformCopiesGainMap: ios,
    );

    test('nothing to lose, no note', () {
      for (final f in DefaultFormat.values.where(
        (f) => f != DefaultFormat.auto,
      )) {
        expect(losses(f), (alpha: false, hdr: false), reason: '$f');
      }
    });

    test('only JPEG loses transparency', () {
      expect(losses(DefaultFormat.jpeg, alpha: true).alpha, isTrue);
      for (final f in [
        DefaultFormat.avif,
        DefaultFormat.heic,
        DefaultFormat.webp,
        DefaultFormat.png,
      ]) {
        expect(losses(f, alpha: true).alpha, isFalse, reason: '$f');
      }
    });

    test('HDR survives only through ImageIO gain-map copy', () {
      expect(losses(DefaultFormat.heic, gainMap: true).hdr, isFalse);
      expect(losses(DefaultFormat.jpeg, gainMap: true).hdr, isFalse);
      expect(losses(DefaultFormat.webp, gainMap: true).hdr, isTrue);
      expect(losses(DefaultFormat.avif, gainMap: true).hdr, isTrue);
      expect(
        losses(DefaultFormat.avif, gainMap: true, avifSource: true).hdr,
        isFalse,
        reason: 'DarkLib keeps an AVIF gain map (IMG-10)',
      );
      expect(
        losses(DefaultFormat.heic, gainMap: true, keepMetadata: false).hdr,
        isTrue,
      );
      expect(losses(DefaultFormat.heic, gainMap: true, ios: false).hdr, isTrue);
      expect(losses(DefaultFormat.heic, pq: true).hdr, isTrue);
      expect(losses(DefaultFormat.jpeg, gainMap: true, alpha: true), (
        alpha: true,
        hdr: true,
      ));
    });
  });

  group('ImageFormatPolicy.keepsAlpha', () {
    test('only JPEG drops alpha', () {
      expect(ImageFormatPolicy.keepsAlpha(DefaultFormat.jpeg), isFalse);
      for (final f in [
        DefaultFormat.avif,
        DefaultFormat.heic,
        DefaultFormat.webp,
        DefaultFormat.png,
      ]) {
        expect(ImageFormatPolicy.keepsAlpha(f), isTrue);
      }
    });
  });

  // IMG-23: the encoder holds an output to the depth it is given, so the
  // screen never gives one the format cannot write. A 10 picked for AVIF,
  // then HEIC on a device without Main10, was sent as 10 while the picker
  // showed none: an 8-bit HEIC in silence before, a failed encode after the
  // depth check.
  group('ImageFormatPolicy.depthFor', () {
    const noTen = FormatCapabilities(
      supportsHeic: false,
      supportsHeif: true,
      supportsWebp: true,
    );
    const ten = FormatCapabilities(
      supportsHeic: false,
      supportsHeif: true,
      supportsWebp: true,
      heicTenBit: true,
    );
    test('the choice, within what the format offers', () {
      expect(ImageFormatPolicy.depthFor(10, DefaultFormat.heic, noTen), 8);
      expect(ImageFormatPolicy.depthFor(10, DefaultFormat.heic, ten), 10);
      expect(ImageFormatPolicy.depthFor(10, DefaultFormat.avif, noTen), 10);
      for (final chosen in [0, 8]) {
        expect(
          ImageFormatPolicy.depthFor(chosen, DefaultFormat.heic, noTen),
          chosen,
        );
      }
    });
  });
}

import 'dart:io';
import 'dart:ui' show Rect;

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/features/image_ops/data/image_crop_task.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/image_probe.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';

// RUN-06: the crop's memory admission follows the path that will run, so two
// heavy crops are not admitted together on an estimate a fraction of their
// real peak.
void main() {
  const caps = FormatCapabilities(
    supportsAvifHardware: false,
    supportsHeic: true,
    supportsHeif: false,
    supportsWebp: true,
    heicTenBit: true,
  );
  const mp200 = 16128 * 12096;
  SourceFacts facts({
    bool gainMap = false,
    bool directHdr = false,
    bool alpha = false,
  }) => SourceFacts(
    alpha: alpha,
    directHdr: directHdr,
    gainMap: gainMap,
    width: 16128,
    height: 12096,
  );
  int mb(
    SourceFacts f,
    SniffedFormat source,
    DefaultFormat format, {
    bool android = true,
  }) =>
      ImageCropTask.memoryEstimate(
        f,
        40 << 20,
        format: format,
        caps: caps,
        source: source,
        android: android,
      ) >>
      20;

  test('an Ultra HDR (gain map) JPEG stays on the bounded HEIC path', () {
    expect(
      mb(facts(gainMap: true), SniffedFormat.jpeg, DefaultFormat.heic),
      lessThan(600),
    );
  });

  test('a PNG source is decoded whole before the tiles', () {
    final png = mb(facts(), SniffedFormat.png, DefaultFormat.heic);
    expect(png, greaterThan((mp200 * 4) >> 20));
    expect(png, lessThan((mp200 * 21) >> 20));
  });

  // IMG-19: Android crops a transparent PNG/WebP to HEIC on the tiles (the
  // source whole once, colour then alpha grid); a transparent HEIF is
  // declined there and takes the full path.
  test(
    'a transparent PNG to HEIC on Android is the tiles, not the full path',
    () {
      final png = mb(facts(alpha: true), SniffedFormat.png, DefaultFormat.heic);
      expect(png, greaterThan((mp200 * 4) >> 20));
      expect(png, lessThan((mp200 * 21) >> 20));
      expect(
        mb(facts(alpha: true), SniffedFormat.heic, DefaultFormat.heic),
        greaterThanOrEqualTo((mp200 * 21) >> 20),
      );
    },
  );

  test('JPEG from AVIF on Android is the full-RGBA path', () {
    expect(
      mb(facts(), SniffedFormat.avif, DefaultFormat.jpeg),
      greaterThanOrEqualTo((mp200 * 21) >> 20),
    );
  });

  test('JPEG from PNG decodes by region on Android, not on iOS', () {
    final android = mb(facts(), SniffedFormat.png, DefaultFormat.jpeg);
    final ios = mb(
      facts(),
      SniffedFormat.png,
      DefaultFormat.jpeg,
      android: false,
    );
    expect(android, lessThan((mp200 * 11) >> 20));
    expect(ios, greaterThanOrEqualTo((mp200 * 21) >> 20));
  });

  test('PQ/HLG on Android is the full path, never the region crop', () {
    expect(
      mb(facts(directHdr: true), SniffedFormat.jpeg, DefaultFormat.jpeg),
      greaterThanOrEqualTo((mp200 * 21) >> 20),
    );
  });

  // G1: an unknown size estimated nothing, and the full-RGBA fallback skipped
  // its memory request.
  test('an unknown size plans for the largest image, not nothing', () {
    int estimate(int? w, int? h) => ImageCropTask.memoryEstimate(
      SourceFacts(
        alpha: false,
        directHdr: false,
        gainMap: false,
        width: w,
        height: h,
      ),
      1 << 20,
      source: SniffedFormat.png,
      caps: caps,
      android: false,
    );
    final largest = estimate(16384, 16384);
    expect(estimate(null, null), largest);
    expect(estimate(4000, null), largest);
    expect(estimate(0, 3000), largest);
    expect(estimate(4000, 3000), lessThan(largest));
  });

  // G1 review: 2^62 pixels wrapped once multiplied by the bytes per pixel.
  test('sides past any decoder plan a huge positive crop estimate', () {
    for (final android in [false, true]) {
      for (final format in DefaultFormat.values) {
        for (final source in SniffedFormat.values) {
          for (final alpha in [false, true]) {
            for (final crop in const [
              Rect.fromLTRB(0, 0, 1, 1),
              Rect.fromLTRB(.25, .25, .75, .75),
            ]) {
              final bytes = ImageCropTask.memoryEstimate(
                SourceFacts(
                  alpha: alpha,
                  directHdr: false,
                  gainMap: false,
                  width: 0xFFFFFFFF,
                  height: 0xFFFFFFFF,
                ),
                1 << 20,
                format: format,
                cropFraction: crop,
                source: source,
                caps: caps,
                android: android,
              );
              expect(
                bytes,
                greaterThanOrEqualTo(1 << 46),
                reason:
                    '$format from $source, alpha $alpha, $crop, '
                    'android $android',
              );
            }
          }
        }
      }
    }
  });

  test('an unknown source counts as not decodable by region', () {
    expect(
      mb(facts(), SniffedFormat.unknown, DefaultFormat.heic),
      greaterThan((mp200 * 4) >> 20),
    );
  });

  test(
    'iOS 10-bit HEIC tiles only from a region-decodable source (RUN-07)',
    () {
      NativeImageEncoder.onAndroid = false;
      addTearDown(() => NativeImageEncoder.onAndroid = Platform.isAndroid);
      int heic10(SniffedFormat source) =>
          ImageEncoder.memoryEstimate(
            facts(),
            DefaultFormat.heic,
            40 << 20,
            bitDepth: 10,
            source: source,
          ) >>
          20;
      expect(heic10(SniffedFormat.jpeg), lessThan(600));
      expect(heic10(SniffedFormat.png), greaterThan((mp200 * 16) >> 20));
    },
  );
}

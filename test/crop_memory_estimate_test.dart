import 'dart:io';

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

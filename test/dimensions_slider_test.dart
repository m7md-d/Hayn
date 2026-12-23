import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/image_ops/domain/image_scale.dart';
import 'package:hayn/shared/widgets/dimensions_slider.dart';

// IMG-78: the compress screen's dimensions slider.

/// A 12 MP photo on a 300-point track: nine image pixels in each point.
SizeMagnet _photo({double value = 3024}) => SizeMagnet(
  value: value,
  min: 302,
  max: 3024,
  known: const [2160, 1440, 1080, 720, 480],
  perPoint: (3024 - 302) / 300,
);

class _Finger {
  _Finger(this.magnet, this.at) {
    magnet.move(at, now);
  }
  final SizeMagnet magnet;
  double at;
  Duration now = Duration.zero;
  int catches = 0;

  /// To [target] at [speed] points a second, an event each 8 ms.
  void go(double target, double speed) {
    final step = speed * .008 * magnet.perPoint;
    while (at != target) {
      at = target > at
          ? math.min(target, at + step)
          : math.max(target, at - step);
      now += const Duration(milliseconds: 8);
      if (magnet.move(at, now)) catches++;
    }
  }

  void rest(int ms) => now += Duration(milliseconds: ms);
}

void main() {
  test('sizes: exact at a known side, rounded elsewhere, never nothing', () {
    expect(scaledSize(1920, 1080, 720 / 1080), (width: 1280, height: 720));
    expect(scaledSize(3024, 4032, 1080 / 3024), (width: 1080, height: 1440));
    expect(scaledSize(1000, 2, .01), (width: 10, height: 1));
    expect(scaledSize(4032, 3024, 1), (width: 4032, height: 3024));
    for (var short = 302; short < 3024; short++) {
      expect(scaledSize(4032, 3024, short / 3024).height, short);
    }
    expect(
      DimensionsSlider.label((width: 1920, height: 1080), 720 / 1080),
      '67% (1280×720)',
    );
    // A smaller size never claims to be the whole one.
    expect(DimensionsSlider.percent(3020 / 3024), '99%');
    expect(DimensionsSlider.percent(1), '100%');
  });

  test('facts follow the size, turned photos by their upright one', () {
    const facts = SourceFacts(
      alpha: false,
      directHdr: false,
      gainMap: false,
      width: 16320,
      height: 12240,
      orientation: 6,
    );
    expect(facts.giant, isTrue);
    expect(facts.upright, (width: 12240, height: 16320));
    final small = facts.scaled(.5);
    expect(small.giant, isFalse);
    expect(small.upright, (width: 6120, height: 8160));
    expect(identical(facts.scaled(1), facts), isTrue);
  });

  test('a known size catches a thumb that comes near, once', () {
    final finger = _Finger(_photo(), 3024)..go(740, 250);
    expect(finger.magnet.value, 720);
    // 2160, 1440 and 1080 were on the way.
    expect(finger.catches, inInclusiveRange(1, 4));
  });

  test('after the catch the sizes beside it can be picked: 721', () {
    final finger = _Finger(_photo(), 3024)..go(740, 250);
    final caught = finger.catches;
    finger.rest(400);
    final seen = <int>{};
    for (var i = 0; i < 60; i++) {
      finger.go(finger.at + finger.magnet.perPoint / 4, 20);
      seen.add(finger.magnet.value.round());
    }
    expect(seen, containsAll([721, 722, 723, 725]));
    expect(finger.catches, caught, reason: 'not caught again beside it');
  });

  test('it catches again once left and after a while', () {
    final finger = _Finger(_photo(), 3024)..go(720, 250);
    expect(finger.magnet.value, 720);
    finger
      ..rest(400)
      ..go(900, 250)
      ..rest(1300)
      ..go(880, 250)
      ..go(725, 250);
    expect(finger.magnet.value, 720);
  });

  test('at an ordinary pace the thumb is under the finger', () {
    for (final speed in [80.0, 150.0, 300.0]) {
      final finger = _Finger(_photo(), 3024)..go(1900, speed);
      expect(
        (finger.at - finger.magnet.value).abs() / finger.magnet.perPoint,
        lessThan(4),
        reason: '$speed',
      );
    }
  });

  test('a finger passing quickly is not stopped, and ends are reached', () {
    final finger = _Finger(_photo(), 3024)..go(302, 1500);
    expect(finger.catches, 0);
    expect(finger.magnet.value, 302);
    finger.go(3024, 1500);
    expect(finger.magnet.value, 3024);
  });

  test('a drag that starts on a known size starts free of it', () {
    final finger = _Finger(_photo(value: 720), 760);
    expect(finger.magnet.value, 720, reason: 'taken hold of, not moved');
    for (var i = 0; i < 12; i++) {
      finger.go(finger.at + finger.magnet.perPoint / 4, 20);
    }
    expect(finger.magnet.value.round(), inInclusiveRange(721, 730));
    expect(finger.catches, 0);
  });

  test('the thumb never goes against the finger, at any speed', () {
    for (final speed in [15.0, 60.0, 120.0, 400.0, 900.0]) {
      final magnet = _photo();
      final finger = _Finger(magnet, 3024);
      var last = magnet.value;
      while (finger.at > 1700) {
        finger.go(finger.at - magnet.perPoint, speed);
        // A catch may bring it back by its reach.
        expect(magnet.value, lessThanOrEqualTo(last + 6 * magnet.perPoint));
        last = magnet.value;
      }
    }
  });

  for (final dir in TextDirection.values) {
    testWidgets('drag, tap and keys report once, at the end ($dir)', (
      tester,
    ) async {
      final chosen = <double>[];
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light,
            locale: Locale(dir == TextDirection.rtl ? 'ar' : 'en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) => DimensionsSlider(
                  size: (width: 1920, height: 1080),
                  scale: chosen.lastOrNull ?? 1,
                  minScale: .1,
                  onChanged: (v) => setState(() => chosen.add(v)),
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.textContaining('100% (1920×1080)'), findsOneWidget);
      final track = tester.getRect(find.byType(Slider));
      final middle = track.center;
      await tester.tapAt(middle);
      await tester.pumpAndSettle();
      expect(chosen, hasLength(1));
      expect(chosen.single, closeTo(.55, .02));

      final toEnd = dir == TextDirection.rtl ? -1.0 : 1.0;
      await tester.dragFrom(middle, Offset(toEnd * track.width, 0));
      await tester.pumpAndSettle();
      expect(chosen, hasLength(2));
      expect(chosen.last, 1);

      final semantics = tester.ensureSemantics();
      final node = find.semantics.byValue('100% (1920×1080)');
      expect(node, findsOne);
      // A screen reader's step is taken as it is, not held to the thumb.
      tester.semantics.decrease(node);
      await tester.pumpAndSettle();
      expect(chosen, hasLength(3));
      expect(chosen.last, lessThan(.97));
      semantics.dispose();
    });
  }

  testWidgets('before the photo is read it shows its share and takes nothing', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: DimensionsSlider(
            size: null,
            scale: .5,
            minScale: .1,
            onChanged: (_) => fail('no photo to size'),
          ),
        ),
      ),
    );
    expect(find.textContaining('50%'), findsOneWidget);
    await tester.tapAt(tester.getCenter(find.byType(Slider)));
    await tester.pumpAndSettle();
  });
}

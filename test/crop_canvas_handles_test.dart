import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/image_ops/presentation/widgets/crop_canvas.dart';
import 'package:image/image.dart' as img;

// AUD-34: a handle dragged past the image stops at its edge; the edge across
// from it stays where the user put it.
void main() {
  testWidgets('Android: a drag from a handle is not "back" (AUD-50)', (
    tester,
  ) async {
    const channel = MethodChannel('hayn/screen');
    final sent = <List<Object?>>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      expect(call.method, 'excludeBack');
      sent.add(call.arguments as List<Object?>);
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        theme: AppTheme.light,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const SizedBox(),
      ),
    );
    // Opened as the crop screen is, with the page's slide.
    navigator.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => CropCanvas(
          imageBytes: Uint8List.fromList(
            img.encodePng(img.Image(width: 4, height: 4)),
          ),
          imageWidth: 400,
          imageHeight: 400,
          rotationQuarters: 0,
          flipH: false,
          flipV: false,
          aspectRatio: null,
          onChange: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    // Where the handles stand once the page has settled: a square image
    // centred on the 800×600 screen.
    final dpr = tester.view.devicePixelRatio;
    expect(sent.last.take(4), [
      (100 - 28) * dpr,
      (0 - 28) * dpr,
      (100 + 28) * dpr,
      (0 + 28) * dpr,
    ]);
    // Left and right, three handles each; one side within the system's 200 dp.
    expect(sent.last, hasLength(6 * 4));
    final heights = [
      for (var i = 0; i < 12; i += 4)
        (sent.last[i + 3]! as double) - (sent.last[i + 1]! as double),
    ];
    expect(heights.reduce((a, b) => a + b) / dpr, lessThanOrEqualTo(200));
    // Another page on top has its sides back; so does leaving.
    navigator.currentState!.push(
      MaterialPageRoute<void>(builder: (_) => const SizedBox()),
    );
    await tester.pumpAndSettle();
    expect(sent.last, isEmpty);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(sent.last, hasLength(6 * 4));
    await tester.pumpWidget(const SizedBox());
    expect(sent.last, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  // A [width]×[height] canvas with the image centred in it. Returns the
  // canvas origin and the latest crop, as fractions of the image.
  Future<(Offset, Rect Function())> pump(
    WidgetTester tester, {
    required int imageWidth,
    required int imageHeight,
    double width = 300,
    double height = 400,
    double? ratio,
    Rect? initial,
  }) async {
    var latest = Rect.zero;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Align(
          alignment: Alignment.center,
          child: SizedBox(
            width: width,
            height: height,
            child: CropCanvas(
              imageBytes: Uint8List.fromList(
                img.encodePng(img.Image(width: 4, height: 4)),
              ),
              imageWidth: imageWidth,
              imageHeight: imageHeight,
              rotationQuarters: 0,
              flipH: false,
              flipV: false,
              aspectRatio: ratio,
              initialFraction: initial,
              onChange: (r) => latest = r,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    return (tester.getTopLeft(find.byType(CropCanvas)), () => latest);
  }

  Future<void> drag(WidgetTester tester, Offset from, Offset to) async {
    final finger = await tester.startGesture(from);
    for (var i = 1; i <= 10; i++) {
      await finger.moveTo(Offset.lerp(from, to, i / 10)!);
      await tester.pump();
    }
    await finger.up();
    await tester.pump();
    expect(tester.takeException(), isNull);
  }

  Matcher rect(Rect r) => isA<Rect>()
      .having((a) => a.left, 'left', closeTo(r.left, 0.01))
      .having((a) => a.top, 'top', closeTo(r.top, 0.01))
      .having((a) => a.right, 'right', closeTo(r.right, 0.01))
      .having((a) => a.bottom, 'bottom', closeTo(r.bottom, 0.01));

  // The image fills 300×200 of the 300×400 canvas, from y = 100.
  const start = Rect.fromLTRB(0.2, 0.2, 0.7, 0.7);
  Offset at(Offset origin, double x, double y) =>
      origin + Offset(300 * x, 100 + 200 * y);

  final cases = <String, (Offset, Offset, Rect)>{
    'top': (
      const Offset(0.45, 0.2),
      const Offset(0.45, -0.45),
      const Rect.fromLTRB(0.2, 0, 0.7, 0.7),
    ),
    'bottom': (
      const Offset(0.45, 0.7),
      const Offset(0.45, 1.45),
      const Rect.fromLTRB(0.2, 0.2, 0.7, 1),
    ),
    'left': (
      const Offset(0.2, 0.45),
      const Offset(-0.3, 0.45),
      const Rect.fromLTRB(0, 0.2, 0.7, 0.7),
    ),
    'right': (
      const Offset(0.7, 0.45),
      const Offset(1.3, 0.45),
      const Rect.fromLTRB(0.2, 0.2, 1, 0.7),
    ),
    'top left': (
      const Offset(0.2, 0.2),
      const Offset(-0.3, -0.4),
      const Rect.fromLTRB(0, 0, 0.7, 0.7),
    ),
    'bottom right': (
      const Offset(0.7, 0.7),
      const Offset(1.3, 1.4),
      const Rect.fromLTRB(0.2, 0.2, 1, 1),
    ),
  };
  for (final MapEntry(key: name, value: (from, to, want)) in cases.entries) {
    testWidgets('$name handle stops at the image (AUD-34)', (tester) async {
      final (origin, crop) = await pump(
        tester,
        imageWidth: 300,
        imageHeight: 200,
        initial: start,
      );
      expect(crop(), rect(start));
      await drag(
        tester,
        at(origin, from.dx, from.dy),
        at(origin, to.dx, to.dy),
      );
      expect(crop(), rect(want));
    });
  }

  testWidgets('a locked ratio keeps the opposite edge too', (tester) async {
    // A 100×100 square on a 300×200 image, 30 from its right edge.
    final (origin, crop) = await pump(
      tester,
      imageWidth: 300,
      imageHeight: 200,
      ratio: 1,
      initial: const Rect.fromLTRB(0.9 - 1 / 3, 0.25, 0.9, 0.75),
    );
    await drag(tester, at(origin, 0.9 - 1 / 3, 0.5), at(origin, -0.3, 0.5));
    // It grows until it is as tall as the image; the right edge stays.
    expect(crop(), rect(const Rect.fromLTRB(0.9 - 2 / 3, 0, 0.9, 1)));
  });

  testWidgets('a frame as large as the image never throws', (tester) async {
    // Sizes whose image rect does not land on whole pixels.
    for (final (w, h) in [(4032, 3024), (3000, 1999), (1179, 2556), (97, 53)]) {
      for (final ratio in [null, w / h]) {
        await tester.pumpWidget(const SizedBox());
        final (origin, crop) = await pump(
          tester,
          imageWidth: w,
          imageHeight: h,
          width: 361.3,
          height: 487.7,
          ratio: ratio,
        );
        for (final to in const [Offset(-50, 243), Offset(420, 243)]) {
          await drag(
            tester,
            origin + Offset(to.dx < 0 ? 2 : 359, 243),
            origin + to,
          );
          expect(crop(), rect(const Rect.fromLTRB(0, 0, 1, 1)));
        }
      }
    }
  });
}

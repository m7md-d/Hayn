import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/library/presentation/providers/thumbnail_cache.dart';
import 'package:hayn/features/library/presentation/widgets/media_thumbnail.dart';

Future<void> _cacheWideThumb(WidgetTester tester) => tester.runAsync(() async {
  final recorder = ui.PictureRecorder();
  Canvas(
    recorder,
  ).drawRect(const Rect.fromLTWH(0, 0, 360, 180), Paint()..color = Colors.blue);
  final image = await recorder.endRecording().toImage(360, 180);
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  ThumbnailCache.put('wide', png!.buffer.asUint8List());
});

Hero _hero(Widget child) => Hero(
  tag: 'asset-wide',
  createRectTween: (a, b) => RectTween(begin: a, end: b),
  flightShuttleBuilder: assetHeroShuttle('wide'),
  child: child,
);

void main() {
  testWidgets('the flight starts on the tile crop and reshapes to the photo', (
    tester,
  ) async {
    await _cacheWideThumb(tester);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox.square(
              dimension: 120,
              child: _hero(const ColoredBox(color: Colors.red)),
            ),
          ),
        ),
      ),
    );
    navigator.currentState!.push(
      PageRouteBuilder<void>(
        transitionDuration: const Duration(milliseconds: 300),
        pageBuilder: (_, _, _) => Scaffold(
          body: Center(
            child: AspectRatio(
              aspectRatio: 2,
              child: _hero(const ColoredBox(color: Colors.green)),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    Rect shuttle() {
      final images = find.byWidgetPredicate(
        (w) => w is Image && w.fit == BoxFit.cover,
      );
      expect(images, findsOneWidget);
      return tester.getRect(images);
    }

    // First frame: the tile's own square, filled like the tile (cover).
    expect(shuttle(), const Rect.fromLTWH(0, 0, 120, 120));

    // Midway the frame is changing shape between the square and 2:1.
    await tester.pump(const Duration(milliseconds: 150));
    final middle = shuttle();
    expect(middle.width / middle.height, inExclusiveRange(1.0, 2.0));

    // Just before landing it is the viewer's frame: the whole photo.
    await tester.pump(const Duration(milliseconds: 149));
    final end = shuttle();
    final screen = tester.getSize(find.byType(MaterialApp));
    expect(end.width, closeTo(screen.width, 1));
    expect(end.width / end.height, closeTo(2, .02));
    await tester.pumpAndSettle();
    ThumbnailCache.evict('wide');
  });
}

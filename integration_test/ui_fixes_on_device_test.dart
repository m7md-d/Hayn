import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/about/presentation/app_icon_mark.dart';
import 'package:integration_test/integration_test.dart';

import '../test/bar_slots_test.dart' as bar;
import '../test/video_player_route_test.dart' as player;
import '../test/video_timeline_direction_test.dart' as timeline;

// The widget tests of UI-40, UI-41 (timeline), UI-42, VID-22 (player) and
// UI-45 (viewer bar), and UI-53's icon from the real platform, run on a phone's own engine, renderer and fonts
// instead of the host's. UI-43's flight test measures single frames on the
// test clock; on a device frames run in real time, so it stays on the host.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  timeline.main();
  player.main();
  bar.main();

  testWidgets('About shows the app icon itself (UI-53)', (tester) async {
    for (final brightness in Brightness.values) {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: brightness),
          home: const Scaffold(body: Center(child: AppIconMark())),
        ),
      );
      // The launcher icon arrives from the channel, and a theme change
      // animates for a moment: give both real time.
      for (var i = 0; i < 25; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump();
      }
      final image = tester.widget<Image>(find.byType(Image)).image;
      final Uint8List bytes;
      if (Platform.isAndroid) {
        // The launcher icon from the channel, not the generated fallback.
        expect(image, isA<MemoryImage>());
        bytes = (image as MemoryImage).bytes;
      } else {
        final asset = (image as AssetImage).assetName;
        expect(
          asset,
          brightness == Brightness.dark
              ? AppIconMark.darkAsset
              : AppIconMark.lightAsset,
        );
        bytes = (await rootBundle.load(asset)).buffer.asUint8List();
      }
      final size = await tester.runAsync(() async {
        final codec = await ui.instantiateImageCodec(bytes);
        final frame = await codec.getNextFrame();
        return (frame.image.width, frame.image.height);
      });
      debugPrint('UI53 $brightness: ${image.runtimeType} $size');
      expect(size!.$1, greaterThan(0));
    }
  });
}
